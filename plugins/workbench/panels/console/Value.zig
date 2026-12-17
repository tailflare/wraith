//! A result as a tree, whose branches are loaded when they're opened. Allocated in its block's arena.

const std = @import("std");
const wraith = @import("wraith");
const Shared = @import("../../Shared.zig");
const W = wraith.Wraith;
const skry = wraith.skry;

const Value = @This();

name: []const u8,
text: []const u8,
kind: []const u8,

/// 0 if it's empty.
id: u64,
open: bool = false,

/// Its contents, once they're loaded.
in: ?[]Value = null,
asked: Promise = .none,

/// Why that didn't.
problem: []const u8 = "",

const Result = skry.Result(W.ScriptError, skry.Slice(W.ScriptValue));
const Promise = wraith.Skry.Promise(Result);

/// Copies of `all`, in `a`.
pub fn copies(a: std.mem.Allocator, all: []const W.ScriptValue) error{OutOfMemory}![]Value {
    const out = try a.alloc(Value, all.len);
    for (out, all) |*to, *v| to.* = .{
        .name = try a.dupe(u8, v.name.slice()),
        .text = try a.dupe(u8, v.text.slice()),
        .kind = try a.dupe(u8, v.kind.slice()),
        .id = v.id,
    };
    return out;
}

/// Before its arena's freed.
pub fn cancel(v: *Value) void {
    if (v.asked.table != null) _ = v.asked.cancel();
    v.asked = .none;
    if (v.in) |in| for (in) |*one| one.cancel();
}

/// Opens or closes it. Its contents are read again each time, as the game changes them.
pub fn toggle(v: *Value, session: W.ScriptSession) void {
    v.open = !v.open;
    v.cancel();
    v.in = null;
    v.problem = "";
    if (!v.open) return;
    if (session.table == null) v.problem = "its script has stopped" else v.asked = session.expand(v.id);
}

/// True once its contents are loaded.
pub fn follow(v: *Value, a: std.mem.Allocator, shared: *const Shared) bool {
    if (v.asked.table == null or !v.asked.settled()) return false;
    v.take(a) catch |err| {
        v.problem = a.dupe(u8, shared.why(err)) catch "out of memory";
    };
    return true;
}

fn take(v: *Value, a: std.mem.Allocator) !void {
    const p = v.asked;
    defer p.drop();
    v.asked = .none;
    var out: Result = undefined;
    try p.take(&out).check();
    v.in = try copies(a, (try out.get()).slice());
}

/// Writes it on one line, with its visible contents on the lines after.
pub fn write(v: *const Value, out: *std.ArrayList(u8), a: std.mem.Allocator, depth: usize) error{OutOfMemory}!void {
    try out.appendNTimes(a, ' ', 2 * depth);
    if (v.name.len > 0) try out.print(a, "{s} = ", .{v.name});
    try out.print(a, "{s}\n", .{if (v.text.len > 0) v.text else v.kind});
    if (v.in) |in| for (in) |*one| try one.write(out, a, depth + 1);
}

test "written as it's shown" {
    const a = std.testing.allocator;
    var in = [_]Value{ .{ .name = "x", .text = "1", .kind = "number", .id = 0 }, .{ .name = "f", .text = "", .kind = "function", .id = 0 } };
    const v: Value = .{ .name = "", .text = "table", .kind = "table", .id = 1, .open = true, .in = &in };
    var out: std.ArrayList(u8) = .empty;
    defer out.deinit(a);
    try v.write(&out, a, 0);
    try std.testing.expectEqualStrings("table\n  x = 1\n  f = function\n", out.items);
}
