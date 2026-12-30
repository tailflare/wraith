//! Syntax colours for a file's lines. Only changed lines are redone, within a time limit.

const std = @import("std");
const os = @import("lib_os");
const highlight = @import("highlight.zig");
const Languages = @import("Languages.zig");
const Buffer = @import("Buffer.zig");

const Colours = @This();
const Span = highlight.Span;
const State = highlight.State;

const Line = struct {
    /// Of its text.
    hash: u64,

    /// The state at its start and end, from when it was last scanned.
    states: ?struct { State, State } = null,

    spans: std.ArrayList(Span) = .empty,
};

a: std.mem.Allocator,
languages: *Languages,
language: *const Languages.Language,
lines: std.ArrayList(Line) = .empty,
hashes: std.ArrayList(u64) = .empty,

/// As many from the first as are right.
known: usize = 0,

changes: ?u32 = null,

/// The most it takes of a frame, in nanoseconds.
const most = 2 * std.time.ns_per_ms;

/// `language` is one of `languages`, which have to outlast it.
pub fn init(a: std.mem.Allocator, languages: *Languages, language: *const Languages.Language) Colours {
    return .{ .a = a, .languages = languages, .language = language };
}

pub fn deinit(x: *Colours) void {
    for (x.lines.items) |*l| l.spans.deinit(x.a);
    x.lines.deinit(x.a);
    x.hashes.deinit(x.a);
}

/// Scans up to the line before `to`, if there's time.
pub fn follow(x: *Colours, b: *const Buffer, to: usize) error{OutOfMemory}!void {
    if (x.changes != b.changes) {
        try x.change(b);
        x.changes = b.changes;
    }
    const until = os.time.nanos() + most;
    while (x.known < @min(to, x.lines.items.len)) : (x.known += 1) {
        const l = &x.lines.items[x.known];
        const before = if (x.known == 0) State{} else x.lines.items[x.known - 1].states.?[1];
        if (l.states) |s| if (std.meta.eql(s[0], before)) continue;
        if (os.time.nanos() > until) return;
        l.states = null;
        const n: u32 = @intCast(x.known);
        l.states = .{ before, try highlight.line(x.a, x.languages, x.language, b.text.items[b.lineStart(n)..b.lineEnd(n)], before, &l.spans) };
    }
}

/// Lines that are the same at its start and end are still theirs.
fn change(x: *Colours, b: *const Buffer) error{OutOfMemory}!void {
    const n = b.lines.items.len;
    try x.hashes.resize(x.a, n);
    for (x.hashes.items, 0..) |*h, i| h.* = std.hash.Wyhash.hash(0, b.text.items[b.lineStart(@intCast(i))..b.lineEnd(@intCast(i))]);
    const old = x.lines.items;
    const least = @min(old.len, n);
    const first = for (0..least) |i| {
        if (old[i].hash != x.hashes.items[i]) break i;
    } else least;
    const last = for (0..least - first) |i| {
        if (old[old.len - 1 - i].hash != x.hashes.items[n - 1 - i]) break i;
    } else least - first;

    const was = old.len - first - last;
    const now = n - first - last;
    if (now > was) {
        try x.lines.ensureUnusedCapacity(x.a, now - was);
        for (x.lines.addManyAtAssumeCapacity(first + was, now - was)) |*l| l.* = .{ .hash = 0 };
    } else {
        for (old[first + now ..][0 .. was - now]) |*l| l.spans.deinit(x.a);
        x.lines.replaceRangeAssumeCapacity(first + now, was - now, &.{});
    }
    for (x.lines.items[first..][0..now], x.hashes.items[first..][0..now]) |*l, h| {
        l.hash = h;
        // Keep showing the old colors until there's time
        l.states = null;
    }
    x.known = @min(x.known, first);
}

/// The colors of `line`, which may be out of date, or none.
pub fn of(x: *const Colours, line: usize) []const Span {
    return if (line < x.lines.items.len) x.lines.items[line].spans.items else &.{};
}

const tests = struct {
    const testing = std.testing;

    fn all(x: *Colours, b: *const Buffer) !void {
        try x.follow(b, 0);
        while (x.known < x.lines.items.len) try x.follow(b, x.lines.items.len);
    }

    test "an edit works out only what it changes" {
        var languages: Languages = try .init(testing.allocator);
        defer languages.deinit();
        var x = init(testing.allocator, &languages, languages.of("a.js").?);
        defer x.deinit();
        var b: Buffer = .init(testing.allocator);
        defer b.deinit();
        try b.set("let a\nlet b\nlet c\nlet d");
        try all(&x, &b);
        const first = x.lines.items[0].spans.items.ptr;
        const c = x.lines.items[2].spans.items.ptr;

        // An added line moves the rest
        b.move(5, false);
        try b.insert("\n1", .other);
        try all(&x, &b);
        try testing.expectEqual(first, x.of(0).ptr);
        try testing.expectEqual(c, x.of(3).ptr);
        try testing.expectEqual(.number, x.of(1)[0].kind);

        // One that opens a comment changes all after it, and closing it changes them back
        try b.insert(" /*", .other);
        try all(&x, &b);
        for (2..5) |i| try testing.expectEqual(.comment, x.of(i)[0].kind);
        try b.undoOnce();
        try all(&x, &b);
        for (2..5) |i| try testing.expectEqual(.keyword, x.of(i)[0].kind);

        try b.set("");
        try x.follow(&b, 1);
        try testing.expectEqual(1, x.lines.items.len);
        try testing.expectEqual(0, x.of(0).len);
    }
};

test {
    _ = tests;
}
