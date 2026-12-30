//! A `Wraith.Log` that writes under one scope.
const wraith = @import("wraith");
const Log = @import("shared_log");
const explain = @import("skry_rt").explain;
const Answers = @import("game/Answers.zig");
const W = wraith.Wraith;

const ScopedLog = @This();

log: *Log,
scope: []const u8,

pub fn write(s: *ScopedLog, level: W.Level, message: []const u8) void {
    s.log.write(level, s.scope, message);
}

pub fn failed(s: *ScopedLog, what: []const u8) void {
    const told = explain.last() orelse return s.log.write(.err, s.scope, what);
    const why = if (told.message().len > 0) told.message() else told.name();
    s.log.print(.err, s.scope, "{s}: {s}", .{ what, why });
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

const tests = struct {
    const std = @import("std");

    test "entries keep their scope" {
        var l: Log = .init(std.testing.allocator);
        defer l.deinit();
        var scoped: ScopedLog = .{ .log = &l, .scope = "example" };
        W.Log.from(&scoped).write(.warn, "hello");
        try std.testing.expectEqualStrings("example", l.at(0).?.scope);
        try std.testing.expectEqualStrings("hello", l.at(0).?.message);
        try std.testing.expectEqual(.warn, l.at(0).?.level);
    }

    test "a failure says why, from what the task was last told" {
        var l: Log = .init(std.testing.allocator);
        defer l.deinit();
        var scoped: ScopedLog = .{ .log = &l, .scope = "example" };
        const log: W.Log = .from(&scoped);
        explain.explain("NotFound", "nothing at 0x10");
        log.failed("can't hook");
        try std.testing.expectEqualStrings("can't hook: nothing at 0x10", l.at(0).?.message);
        try std.testing.expectEqual(.err, l.at(0).?.level);
        explain.explain("Failed", "");
        log.failed("can't patch");
        try std.testing.expectEqualStrings("can't patch: Failed", l.at(1).?.message);
        log.failed("can't load");
        try std.testing.expectEqualStrings("can't load", l.at(2).?.message);
        explain.letGo();
    }

    test "read a page at a time" {
        defer Answers.letGo();
        var l: Log = .init(std.testing.allocator);
        defer l.deinit();
        var scoped: ScopedLog = .{ .log = &l, .scope = "example" };
        const log: W.Log = .from(&scoped);
        try std.testing.expectEqual(0, log.since(0).entries.slice().len);
        for (0..Log.page + 1) |_| log.write(.info, "hello");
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
        for (0..10) |i| log.write(.info, try std.fmt.bufPrint(&buf, "{d}", .{i}));
        const each = l.size / 10;
        const read = log.since(0).next;
        log.setLimit(each * 4);
        try std.testing.expectEqual(each * 4, log.limit());
        try std.testing.expectEqualStrings("6", l.at(0).?.message);
        log.write(.info, "a");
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
};

test {
    _ = tests;
}
