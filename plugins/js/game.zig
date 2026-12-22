//! Game code in JS. Each namespace is a global: `Game.spawn(3)` calls, `Game.count` reads and `Game.count = 2` writes.
//! `Game.Mob.at(address)` views memory as a struct, through Wraith's guarded memory.
//! A view's value is its address, so `+a === +b` compares two. `Game.addresses.spawn()` gives an address.

const std = @import("std");
const script = @import("shared_script");
const qjs = @import("qjs.zig");
const values = @import("values.zig");
const Engine = @import("Engine.zig");

const c = qjs.c;
const Value = qjs.Value;
const Context = qjs.Context;
const Call = values.Call;
const Fail = script.Fail;
const DeclId = script.DeclId;
const G = values.S.Game;

/// What a game object is. Names are the core's.
pub const Thing = union(enum) {
    space: []const u8,

    /// A struct or trait itself.
    type: DeclId,
    view: script.View,

    /// A namespace's addresses.
    addresses: []const u8,

    /// What a `.wrs`'s part has as `data`.
    data: u32,
};

const exotic: c.JSClassExoticMethods = .{ .get_property = getProperty, .set_property = setProperty };
pub const thing_class: c.JSClassDef = .{ .class_name = "WraithGame", .finalizer = finalize, .exotic = @constCast(&exotic) };
pub const function_class: c.JSClassDef = .{ .class_name = "WraithGameFunction", .finalizer = finalizeFunction, .call = callGame };

/// A global for each namespace.
pub fn install(e: *Engine, global: Value) error{OutOfMemory}!void {
    const a = e.core.arena.allocator();
    for (try G.tops(&e.core, a)) |name| qjs.set(e.ctx, global, try a.dupeSentinel(u8, name, 0), make(e.ctx, .{ .space = name }));
}

pub fn make(ctx: Context, t: Thing) Value {
    return made(Thing, ctx, t, Engine.from(ctx).classes.thing);
}

fn made(comptime T: type, ctx: Context, x: T, class: c.JSClassID) Value {
    const v = c.JS_NewObjectClass(ctx, class);
    if (!c.JS_IsException(v)) values.attach(T, Engine.from(ctx), v, x) catch {
        c.JS_FreeValue(ctx, v);
        return c.JS_ThrowOutOfMemory(ctx);
    };
    return v;
}

pub fn thingAt(ctx: Context, v: Value) ?*Thing {
    return values.attached(Thing, v, Engine.from(ctx).classes.thing);
}

pub fn viewAt(ctx: Context, v: Value) ?script.View {
    const t = thingAt(ctx, v) orelse return null;
    return if (t.* == .view) t.view else null;
}

/// The function `v` is, if it's one of the game's.
pub fn functionAt(ctx: Context, v: Value) ?DeclId {
    return (values.attached(DeclId, v, Engine.from(ctx).classes.game_function) orelse return null).*;
}

fn finalize(jrt: ?*c.JSRuntime, v: Value) callconv(.c) void {
    const e = Engine.ofRuntime(jrt);
    e.core.gpa.destroy(values.attached(Thing, v, e.classes.thing) orelse return);
}

fn finalizeFunction(jrt: ?*c.JSRuntime, v: Value) callconv(.c) void {
    const e = Engine.ofRuntime(jrt);
    e.core.gpa.destroy(values.attached(DeclId, v, e.classes.game_function) orelse return);
}

/// What `G` found, as JS.
pub fn valueOf(ctx: Context, part: G.Part) Value {
    return switch (part) {
        .value => |v| v,
        .function => |d| made(DeclId, ctx, d, Engine.from(ctx).classes.game_function),
        .type => |d| make(ctx, .{ .type = d }),
        .space => |name| make(ctx, .{ .space = name }),
        .addresses => |name| make(ctx, .{ .addresses = name }),
        .at => |d| c.JS_NewCClosure(ctx, viewOf, "at", null, 1, @intCast(@backingInt(d)), null),
    };
}

/// `thing[key]`.
fn getProperty(context: ?*c.JSContext, o: Value, atom: c.JSAtom, _: Value) callconv(.c) Value {
    const ctx = context.?;
    const t = thingAt(ctx, o) orelse return qjs.undefined_value;
    const name = c.JS_AtomToCString(ctx, atom) orelse return qjs.exception;
    defer c.JS_FreeCString(ctx, name);
    return values.guarded(ctx, struct {
        fn run(cx: *Call, thing: Thing, key: []const u8) Fail!Value {
            const found: ?G.Part = switch (thing) {
                .space => |s| try G.inSpace(cx, s, key),
                .type => |d| try G.inType(cx, d, key),
                .view => |v| if (try G.inView(cx, v, key)) |field| .{ .value = field } else if (try G.methodOf(cx, v, key)) |d|
                    .{ .value = c.JS_NewCClosure(cx.on, callOnView, "method", null, 0, @intCast(@backingInt(d)), null) }
                else
                    null,
                .addresses => |s| {
                    const d = try G.located(cx, s, key) orelse return common(cx.on, key);
                    return c.JS_NewCClosure(cx.on, addressOf, "address", null, 0, @intCast(@backingInt(d)), null);
                },
                .data => |part| try values.S.Parts.data(cx, part, key),
            };
            return if (found) |part| valueOf(cx.on, part) else common(cx.on, key);
        }
    }.run, .{ t.*, std.mem.span(name) });
}

/// The members every one has, unless it has its own by that name.
fn common(ctx: Context, key: []const u8) Value {
    if (std.mem.eql(u8, key, "toString")) return c.JS_NewCFunction(ctx, toString, "toString", 0);
    if (std.mem.eql(u8, key, "valueOf")) return c.JS_NewCFunction(ctx, primitive, "valueOf", 0);
    return qjs.undefined_value;
}

/// `thing[key] = v`, for a static or a view's field.
fn setProperty(context: ?*c.JSContext, o: Value, atom: c.JSAtom, v: Value, _: Value, _: c_int) callconv(.c) c_int {
    const ctx = context.?;
    const t = thingAt(ctx, o) orelse return 0;
    const name = c.JS_AtomToCString(ctx, atom) orelse return -1;
    defer c.JS_FreeCString(ctx, name);
    const done = values.guarded(ctx, struct {
        fn run(cx: *Call, thing: Thing, key: []const u8, value: Value) Fail!Value {
            switch (thing) {
                .space => |s| try G.setInSpace(cx, s, key, value),
                .view => |x| try G.setInView(cx, x, key, value),
                .data => |part| try values.S.Parts.setData(cx, part, key, value),
                .type, .addresses => return cx.fail("can't set {s}", .{key}),
            }
            return qjs.undefined_value;
        }
    }.run, .{ t.*, std.mem.span(name), v });
    return if (c.JS_IsException(done)) -1 else 1;
}

fn toString(context: ?*c.JSContext, this: Value, _: c_int, _: [*c]Value) callconv(.c) Value {
    const ctx = context.?;
    const core = &Engine.from(ctx).core;
    const t = thingAt(ctx, this) orelse return qjs.string(ctx, "[object]");
    return qjs.string(ctx, switch (t.*) {
        .space, .addresses => |s| s,
        .data => "data",
        .type => |d| core.unit.decl(d).name,
        .view => |v| {
            const said = G.viewText(core, core.gpa, v) catch return c.JS_ThrowOutOfMemory(ctx);
            defer core.gpa.free(said);
            return qjs.string(ctx, said);
        },
    });
}

/// A view's address, or anything else unchanged.
fn primitive(context: ?*c.JSContext, this: Value, _: c_int, _: [*c]Value) callconv(.c) Value {
    const ctx = context.?;
    const v = viewAt(ctx, this) orelse return c.JS_DupValue(ctx, this);
    return values.Lang.uint(ctx, v.at);
}

/// `T.at(address)`: a view of a `T` there, null for null or 0.
fn viewOf(ctx: ?*c.JSContext, _: Value, argc: c_int, argv: [*c]Value, magic: c_int, _: ?*anyopaque) callconv(.c) Value {
    return values.guarded(ctx, struct {
        fn run(cx: *Call, d: DeclId, v: Value) Fail!Value {
            const at = try G.viewOf(cx, v) orelse return qjs.null_value;
            return make(cx.on, .{ .view = .{ .at = at, .type = d } });
        }
    }.run, .{ @as(DeclId, @fromBackingInt(@intCast(magic))), qjs.arg(qjs.args(argc, argv), 0) });
}

fn callGame(ctx: ?*c.JSContext, function: Value, _: Value, argc: c_int, argv: [*c]Value, _: c_int) callconv(.c) Value {
    return values.guarded(ctx, G.callFunction, .{ functionAt(ctx.?, function).?, qjs.args(argc, argv) });
}

/// `view.name(...)`, for a function of its type's that takes it as `this`.
fn callOnView(ctx: ?*c.JSContext, this: Value, argc: c_int, argv: [*c]Value, magic: c_int, _: ?*anyopaque) callconv(.c) Value {
    return values.guarded(ctx, struct {
        fn run(cx: *Call, d: DeclId, view: Value, given: []const Value) Fail!Value {
            if (viewAt(cx.on, view) == null) return cx.fail("call {s} on its view", .{script.lastName(cx.core.unit.decl(d).name)});
            return G.callFunction(cx, d, try std.mem.concat(cx.scratch, Value, &.{ &.{view}, given }));
        }
    }.run, .{ @as(DeclId, @fromBackingInt(@intCast(magic))), this, qjs.args(argc, argv) });
}

/// The current address of `this`.
fn addressOf(ctx: ?*c.JSContext, _: Value, _: c_int, _: [*c]Value, magic: c_int, _: ?*anyopaque) callconv(.c) Value {
    return values.guarded(ctx, struct {
        fn run(cx: *Call, d: DeclId) Fail!Value {
            return values.Lang.uint(cx.on, try G.addressOf(cx, d));
        }
    }.run, .{@as(DeclId, @fromBackingInt(@intCast(magic)))});
}
