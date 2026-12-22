//! A little Zig on top of QuickJS's C API.

const std = @import("std");

pub const c = @import("quickjs");

pub const Value = c.JSValue;
pub const Context = *c.JSContext;

pub const undefined_value: Value = special(c.JS_TAG_UNDEFINED);
pub const null_value: Value = special(c.JS_TAG_NULL);
pub const exception: Value = special(c.JS_TAG_EXCEPTION);

// translate-c can't evaluate these when the value is a struct, as on x64
fn special(tag: c_int) Value {
    if (@typeInfo(Value) == .@"struct") return .{ .u = .{ .uint64 = 0 }, .tag = tag };
    return @as(u64, @as(u32, @bitCast(tag))) << 32;
}

/// Where an object is, the same for each value of it.
pub fn pointer(v: Value) usize {
    if (@typeInfo(Value) == .@"struct") return @intFromPtr(v.u.ptr);
    return @truncate(v);
}

pub fn string(ctx: Context, s: []const u8) Value {
    return c.JS_NewStringLen(ctx, s.ptr, s.len);
}

/// Borrowed from QuickJS until `free`.
pub const String = struct {
    ctx: Context,
    ptr: [*]const u8,
    len: usize,

    pub fn slice(s: String) []const u8 {
        return s.ptr[0..s.len];
    }

    pub fn free(s: String) void {
        c.JS_FreeCString(s.ctx, s.ptr);
    }
};

/// Null if it threw. The error is dropped.
pub fn toString(ctx: Context, v: Value) ?String {
    var len: usize = 0;
    const ptr = c.JS_ToCStringLen2(ctx, &len, v, false);
    if (ptr == null) {
        forget(ctx);
        return null;
    }
    return .{ .ctx = ctx, .ptr = ptr, .len = len };
}

/// Clears the last error.
pub fn forget(ctx: Context) void {
    c.JS_FreeValue(ctx, c.JS_GetException(ctx));
}

/// `v`, or undefined if getting it threw.
pub fn got(ctx: Context, v: Value) Value {
    if (!c.JS_IsException(v)) return v;
    forget(ctx);
    return undefined_value;
}

/// `o`'s `name`, or undefined if getting it throws.
pub fn get(ctx: Context, o: Value, name: [*:0]const u8) Value {
    return got(ctx, c.JS_GetPropertyStr(ctx, o, name));
}

/// Takes `v`.
pub fn set(ctx: Context, o: Value, name: [*:0]const u8, v: Value) void {
    if (c.JS_SetPropertyStr(ctx, o, name, v) < 0) forget(ctx);
}

pub fn newError(ctx: Context, text: []const u8) Value {
    const e = c.JS_NewError(ctx);
    set(ctx, e, "message", string(ctx, text));
    return e;
}

/// A function's arguments.
pub fn args(argc: c_int, argv: [*c]Value) []const Value {
    if (argc <= 0 or argv == null) return &.{};
    return argv[0..@intCast(argc)];
}

/// The `i`th, undefined past the last.
pub fn arg(given: []const Value, i: usize) Value {
    return if (i < given.len) given[i] else undefined_value;
}

/// An Error with a name of its own, like `NotFound`, and what else it says.
pub const Named = struct { name: []const u8, said: []const u8 };

/// `v`'s name if it's an Error given one, not only its class's. In `a`.
pub fn named(ctx: Context, v: Value, a: std.mem.Allocator) ?Named {
    if (!c.JS_IsError(v)) return null;
    const atom = c.JS_NewAtom(ctx, "name");
    defer c.JS_FreeAtom(ctx, atom);
    const own = c.JS_GetOwnProperty(ctx, null, v, atom);
    if (own < 0) forget(ctx);
    if (own <= 0) return null;
    const name = partOf(ctx, v, "name", a);
    const said = partOf(ctx, v, "message", a);
    return if (name.len == 0) null else .{ .name = name, .said = if (std.mem.eql(u8, name, said)) "" else said };
}

/// What `thrown` says: an Error's name if it has its own, and message, its stack after if `stack`, else it as text. In `a`.
pub fn thrownText(ctx: Context, thrown: Value, a: std.mem.Allocator, stack: bool) []const u8 {
    if (!c.JS_IsError(thrown)) return textOf(ctx, thrown, a);
    const said = partOf(ctx, thrown, "message", a);
    const where = partOf(ctx, thrown, "where", a);
    var pieces: [3][]const u8 = undefined;
    var n: usize = 0;
    const own = named(ctx, thrown, a);
    for ([_][]const u8{ where, if (own) |x| x.name else "", if (own) |x| x.said else said }) |piece| if (piece.len > 0) {
        pieces[n] = piece;
        n += 1;
    };
    const message = std.mem.join(a, ": ", pieces[0..n]) catch said;
    if (!stack) return message;
    const trace = std.mem.trimEnd(u8, partOf(ctx, thrown, "stack", a), "\n");
    if (trace.len == 0) return message;
    return std.fmt.allocPrint(a, "{s}\n{s}", .{ message, trace }) catch message;
}

/// `o`'s `name` as text, in `a`.
pub fn partOf(ctx: Context, o: Value, name: [*:0]const u8, a: std.mem.Allocator) []const u8 {
    const v = get(ctx, o, name);
    defer c.JS_FreeValue(ctx, v);
    return if (c.JS_IsUndefined(v)) "" else textOf(ctx, v, a);
}

/// `v` as text, copied to `a`.
pub fn textOf(ctx: Context, v: Value, a: std.mem.Allocator) []const u8 {
    const s = toString(ctx, v) orelse return "<unprintable>";
    defer s.free();
    return a.dupe(u8, s.slice()) catch "";
}
