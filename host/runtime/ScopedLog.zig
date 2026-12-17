//! A `Wraith.Log` that writes under one scope.

const std = @import("std");
const wraith = @import("wraith");
const Log = @import("shared_log");
const Answers = @import("game/Answers.zig");
const W = wraith.Wraith;

const ScopedLog = @This();

log: *Log,
scope: []const u8,

pub fn write(s: *ScopedLog, level: W.Level, message: wraith.skry.String) void {
    s.log.write(level, s.scope, message.slice());
}

pub fn since(s: *ScopedLog, from: u64) W.LogPage {
    const none: W.LogPage = .{ .entries = .empty, .next = from };
    return s.log.since(Answers.fresh() catch return none, from) catch none;
}

pub fn limit(s: *ScopedLog) u64 {
    s.log.lock.lock();
    defer s.log.lock.unlock();
    return s.log.limit;
}

pub fn setLimit(s: *ScopedLog, bytes: u64) void {
    s.log.setLimit(bytes);
}

test "entries keep their scope" {
    var l: Log = .init(std.testing.allocator);
    defer l.deinit();
    var scoped: ScopedLog = .{ .log = &l, .scope = "example" };
    W.Log.from(&scoped).write(.warn, .from("hello"));
    try std.testing.expectEqualStrings("example", l.at(0).?.scope);
    try std.testing.expectEqualStrings("hello", l.at(0).?.message);
    try std.testing.expectEqual(.warn, l.at(0).?.level);
}

test "read a page at a time" {
    defer Answers.letGo();
    var l: Log = .init(std.testing.allocator);
    defer l.deinit();
    var scoped: ScopedLog = .{ .log = &l, .scope = "example" };
    const log: W.Log = .from(&scoped);
    try std.testing.expectEqual(0, log.since(0).entries.slice().len);
    for (0..Log.page + 1) |_| log.write(.info, .from("hello"));
    const first = log.since(0);
    try std.testing.expectEqual(Log.page, first.entries.slice().len);
    const rest = log.since(first.next);
    try std.testing.expectEqual(1, rest.entries.slice().len);
    try std.testing.expectEqualStrings("hello", rest.entries.slice()[0].message.slice());
    try std.testing.expect(rest.entries.slice()[0].at > 0);
    try std.testing.expectEqual(0, log.since(rest.next).entries.slice().len);
}

test "past its limit the oldest go, and what's read goes on from those left" {
    defer Answers.letGo();
    var l: Log = .init(std.testing.allocator);
    defer l.deinit();
    var scoped: ScopedLog = .{ .log = &l, .scope = "example" };
    const log: W.Log = .from(&scoped);
    var buf: [8]u8 = undefined;
    for (0..10) |i| log.write(.info, .from(try std.fmt.bufPrint(&buf, "{d}", .{i})));
    const each = l.size / 10;
    const read = log.since(0).next;
    log.setLimit(each * 4);
    try std.testing.expectEqual(each * 4, log.limit());
    try std.testing.expectEqualStrings("6", l.at(0).?.message);
    log.write(.info, .from("a"));
    try std.testing.expectEqual(4, l.entries.len);
    // From where it was read to, and from before dropped ones
    const new = log.since(read);
    try std.testing.expectEqual(1, new.entries.slice().len);
    try std.testing.expectEqualStrings("a", new.entries.slice()[0].message.slice());
    const all = log.since(2);
    try std.testing.expectEqual(4, all.entries.slice().len);
    try std.testing.expectEqualStrings("7", all.entries.slice()[0].message.slice());
    try std.testing.expectEqual(11, all.next);
    // A single longer entry
    log.setLimit(1);
    try std.testing.expectEqual(1, l.entries.len);
}
