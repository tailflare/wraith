//! ES modules: `./x` is `x.js` beside the file, a plain id that plugin's `lib.js`. Each runs once per script.
//! QuickJS can't load one while another's code is out on a call, so `import()` waits for its turn.

const std = @import("std");
const script = @import("shared_script");
const qjs = @import("qjs.zig");
const values = @import("values.zig");
const Engine = @import("Engine.zig");

const c = qjs.c;
const Value = qjs.Value;
const Call = values.Call;
const Fail = script.Fail;
const Required = script.Required;

/// An `import()` that hasn't been done yet.
const Import = struct { base: [:0]const u8, name: [:0]const u8, token: Value };

pub const State = struct {
    /// Whose file each loaded module is, by its name.
    files: std.StringHashMapUnmanaged(Required) = .empty,

    waiting: std.ArrayList(Import) = .empty,

    /// One's code is running, or out on a call.
    running: bool = false,

    pub fn deinit(s: *State, e: *Engine) void {
        for (s.waiting.items) |x| free(e, x);
        s.waiting.deinit(e.core.gpa);
        s.files.deinit(e.core.gpa);
    }
};

extern fn wraith_js_forget_unlinked(ctx: qjs.Context) void;

pub fn install(e: *Engine) void {
    c.JS_SetModuleLoaderFunc(e.jrt, normalize, load, e);
    c.JS_SetDynamicImportFunc(e.jrt, import, e);
}

/// Runs a compiled module, taking it. Its Promise, or an exception.
pub fn run(e: *Engine, module: Value) Value {
    e.imports.running = true;
    defer e.imports.running = false;
    defer wraith_js_forget_unlinked(e.ctx);
    return c.JS_EvalFunction(e.ctx, module);
}

/// `text` as a module named `file`, with what it imports, or an exception.
pub fn compile(e: *Engine, a: std.mem.Allocator, file: []const u8, text: []const u8) error{OutOfMemory}!Value {
    const module = try e.evaluate(a, file, text, c.JS_EVAL_TYPE_MODULE | c.JS_EVAL_FLAG_COMPILE_ONLY);
    if (c.JS_IsException(module)) wraith_js_forget_unlinked(e.ctx);
    return module;
}

/// Does the first waiting `import()`. False if none can be done now.
pub fn importNext(e: *Engine) bool {
    const s = &e.imports;
    if (s.running or s.waiting.items.len == 0) return false;
    const x = s.waiting.orderedRemove(0);
    defer {
        e.core.gpa.free(x.base);
        e.core.gpa.free(x.name);
    }
    s.running = true;
    const promise = c.JS_LoadModule(e.ctx, x.base, x.name, qjs.undefined_value);
    s.running = false;
    wraith_js_forget_unlinked(e.ctx);
    finish(e.ctx, x.token, promise);
    return true;
}

/// Settles an `import()` as `promise` does, or with what was thrown.
fn finish(ctx: qjs.Context, token: Value, promise: Value) void {
    const why = if (c.JS_IsException(promise)) c.JS_GetException(ctx) else qjs.undefined_value;
    if (c.JS_FinishDynamicImport(ctx, token, promise, why) < 0) qjs.forget(ctx);
}

fn free(e: *Engine, x: Import) void {
    e.core.gpa.free(x.base);
    e.core.gpa.free(x.name);
    c.JS_FreeValue(e.ctx, x.token);
}

fn import(context: ?*c.JSContext, base: [*c]const u8, name: [*c]const u8, token: Value, _: Value, _: ?*anyopaque) callconv(.c) void {
    const ctx = context.?;
    wait(Engine.from(ctx), std.mem.span(base), std.mem.span(name), token) catch finish(ctx, token, c.JS_ThrowOutOfMemory(ctx));
}

fn wait(e: *Engine, base: []const u8, name: []const u8, token: Value) error{OutOfMemory}!void {
    const gpa = e.core.gpa;
    try e.imports.waiting.ensureUnusedCapacity(gpa, 1);
    const from = try gpa.dupeSentinel(u8, base, 0);
    errdefer gpa.free(from);
    e.imports.waiting.appendAssumeCapacity(.{ .base = from, .name = try gpa.dupeSentinel(u8, name, 0), .token = token });
}

/// The module's own name for `name`, as `base` imports it. Null if it threw.
fn normalize(ctx: ?*c.JSContext, base: [*c]const u8, name: [*c]const u8, _: ?*anyopaque) callconv(.c) [*c]u8 {
    const given = values.guarded(ctx, struct {
        fn run(cx: *Call, from: []const u8, wanted: []const u8) Fail!Value {
            const e = Engine.of(cx.core);
            const a = cx.core.arena.allocator();
            // Anything else is the script's own code
            const in = e.imports.files.get(from) orelse Required{ .path = e.source.file() };
            const r = try Required.of(cx.scratch, in, wanted, ".js");
            const key = try r.key(cx.scratch);
            if (!e.imports.files.contains(key)) try e.imports.files.put(cx.core.gpa, try a.dupe(u8, key), .{ .plugin = try a.dupe(u8, r.plugin), .path = try a.dupe(u8, r.path) });
            return qjs.string(cx.on, key);
        }
    }.run, .{ std.mem.span(base), std.mem.span(name) });
    if (c.JS_IsException(given)) return null;
    defer c.JS_FreeValue(ctx, given);
    const text = qjs.toString(ctx.?, given) orelse return null;
    defer text.free();
    return c.js_strndup(ctx, text.ptr, text.len);
}

/// The module called `key`, compiled. Null if it threw.
fn load(ctx: ?*c.JSContext, key: [*c]const u8, _: ?*anyopaque) callconv(.c) ?*c.JSModuleDef {
    const module = values.guarded(ctx, struct {
        fn run(cx: *Call, name: []const u8) Fail!Value {
            const e = Engine.of(cx.core);
            const a = cx.scratch;
            const r = e.imports.files.get(name).?;
            const blob = e.source.read(r.plugin, r.path) catch |err| return cx.fail("{s}: {s}", .{ name, try script.whyOf(a, cx.core.runtime, err) });
            defer blob.owner.drop();
            return e.evaluate(a, name, blob.bytes.slice(), c.JS_EVAL_TYPE_MODULE | c.JS_EVAL_FLAG_COMPILE_ONLY);
        }
    }.run, .{std.mem.span(key)});
    if (c.JS_IsException(module)) return null;
    // The context has it from here
    defer c.JS_FreeValue(ctx, module);
    return @ptrFromInt(qjs.pointer(module));
}
