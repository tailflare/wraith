//! The console's output: code that was run, what it printed and returned, and errors. Values show as trees, and blocks can be selected and copied. Tool thread only.

const std = @import("std");
const fixed = @import("lib_view").keys.fixed;
const lib_view = @import("lib_view");
const Scripts = @import("Scripts.zig");
const Shared = @import("../../Shared.zig");
const Value = @import("Value.zig");
const W = @import("wraith").Wraith;
const Ui = @import("wraith_ui").Wraith.Ui;
const Script = Scripts.Script;
const wrap = lib_view.wrap;

const Transcript = @This();

pub const draw = @import("shown.zig").draw;

shared: *Shared,
blocks: std.ArrayList(*Block) = .empty,

/// The key of the first of `blocks`, with the rest's after it.
first: u64 = 0,

/// Only shows this script's blocks, if it's set.
only: ?*const Script = null,

/// What scripts write in the log is too.
logs: bool = true,

/// The visible rows' keys and rows, computed for `laid` of `blocks` at `across` letters wide.
keys: std.ArrayList(u64) = .empty,
rows: std.ArrayList(Row) = .empty,
laid: usize = 0,
across: usize = 0,

/// They aren't all one script's.
mixed: bool = false,

/// They're to be laid out again.
stale: bool = false,

picks: lib_view.Picks,

/// It's at its newest row, and stays there as more come.
following: bool = true,

/// How far down it's scrolled.
top: f32 = 0,

/// Rows that went from the start since it was last drawn.
gone: usize = 0,

/// The value last right clicked, while its block's there.
on: ?*const Value = null,

/// How much memory they take, past some of which the oldest go.
bytes: usize = 0,

pub const Kind = enum { code, log, values, raised, note };

pub const Block = struct {
    arena: std.heap.ArenaAllocator,
    kind: Kind,
    from: *Script,

    /// Of the log's.
    level: W.Level,

    text: []const u8,
    values: []Value,

    /// Doesn't count expanded values, as those are opened by hand.
    fn size(b: *const Block) usize {
        var n = @sizeOf(Block) + b.text.len;
        for (b.values) |v| n += @sizeOf(Value) + v.name.len + v.text.len + v.kind.len;
        return n;
    }
};

pub const Row = struct {
    block: u32,
    what: union(enum) {
        /// This much of its text.
        text: struct { start: u32, len: u32 },

        value: struct { of: *Value, depth: u16 },

        /// Shown instead of a value's contents.
        instead: struct { text: []const u8, depth: u16, wrong: bool = false },
    },
};

pub fn init(shared: *Shared) Transcript {
    return .{ .shared = shared, .picks = .{ .a = shared.a } };
}

pub fn deinit(t: *Transcript) void {
    for (t.blocks.items) |b| t.free(b);
    t.blocks.deinit(t.shared.a);
    t.keys.deinit(t.shared.a);
    t.rows.deinit(t.shared.a);
    t.picks.deinit();
}

fn free(t: *Transcript, b: *Block) void {
    t.bytes -= b.size();
    for (b.values) |*v| v.cancel();
    b.arena.deinit();
    t.shared.a.destroy(b);
}

pub fn say(t: *Transcript, from: *Script, kind: Kind, text: []const u8) void {
    t.add(from, kind, .info, text, &.{});
}

pub fn logged(t: *Transcript, from: *Script, level: W.Level, text: []const u8) void {
    t.add(from, .log, level, text, &.{});
}

pub fn give(t: *Transcript, from: *Script, values: []const W.ScriptValue) void {
    if (values.len > 0) t.add(from, .values, .info, "", values);
}

/// Out of memory, it's lost.
fn add(t: *Transcript, from: *Script, kind: Kind, level: W.Level, text: []const u8, values: []const W.ScriptValue) void {
    t.tryAdd(from, kind, level, text, values) catch {};
}

fn tryAdd(t: *Transcript, from: *Script, kind: Kind, level: W.Level, text: []const u8, values: []const W.ScriptValue) !void {
    const a = t.shared.a;
    const b = try a.create(Block);
    errdefer a.destroy(b);
    b.* = .{ .arena = .init(a), .kind = kind, .from = from, .level = level, .text = "", .values = &.{} };
    errdefer b.arena.deinit();
    b.text = try b.arena.allocator().dupe(u8, text);
    b.values = try Value.copies(b.arena.allocator(), values);
    try t.blocks.append(a, b);
    t.bytes += b.size();
}

/// Past `limit` bytes, drops the oldest until an eighth of it is free.
pub fn fit(t: *Transcript, limit: usize) void {
    if (t.bytes <= limit) return;
    var n: usize = 0;
    while (n < t.blocks.items.len and t.bytes > limit - limit / 8) : (n += 1) t.free(t.blocks.items[n]);
    for (0..n) |i| _ = t.picks.keys.remove(t.first + i);
    for (t.rows.items) |row| {
        if (row.block >= n) break;
        t.gone += 1;
    }
    t.blocks.replaceRangeAssumeCapacity(0, n, &.{});
    t.first += n;
    t.changed();
}

pub fn clear(t: *Transcript) void {
    for (t.blocks.items) |b| t.free(b);
    t.first += t.blocks.items.len;
    t.blocks.clearRetainingCapacity();
    t.picks.clear();
    t.only = null;
    t.following = true;
    t.changed();
}

/// Blocks or values went, so nothing of them is looked at again.
fn changed(t: *Transcript) void {
    t.on = null;
    t.rows.clearRetainingCapacity();
    t.stale = true;
}

/// What there is now, in `across` letters.
pub fn lay(t: *Transcript, across: usize) !void {
    const a = t.shared.a;
    if (t.across != across or t.stale) {
        t.across = across;
        t.keys.clearRetainingCapacity();
        t.rows.clearRetainingCapacity();
        t.laid = 0;
        t.mixed = false;
    }
    t.stale = false;
    errdefer t.stale = true;
    while (t.laid < t.blocks.items.len) : (t.laid += 1) {
        const b = t.blocks.items[t.laid];
        if ((t.only != null and t.only != b.from) or (b.kind == .log and !t.logs)) continue;
        if (t.keys.items.len > 0 and t.blocks.items[@intCast(t.keys.items[0] - t.first)].from != b.from) t.mixed = true;
        try t.keys.append(a, t.first + t.laid);
        const i: u32 = @intCast(t.laid);
        if (b.kind == .values) {
            for (b.values) |*v| try t.layValue(i, v, 0);
            continue;
        }
        var at: usize = 0;
        while (true) {
            const row = wrap.next(b.text[at..], @max(across, 8));
            try t.rows.append(a, .{ .block = i, .what = .{ .text = .{ .start = @intCast(at), .len = @intCast(row.len) } } });
            at += row.past;
            if (at >= b.text.len) break;
        }
    }
}

fn layValue(t: *Transcript, i: u32, v: *Value, depth: u16) !void {
    const a = t.shared.a;
    try t.rows.append(a, .{ .block = i, .what = .{ .value = .{ .of = v, .depth = depth } } });
    if (!v.open) return;
    if (v.in) |in| for (in) |*one| try t.layValue(i, one, depth + 1);
    if (v.in != null and v.in.?.len > 0) return;
    const wrong = v.problem.len > 0;
    const text = if (wrong) v.problem else if (v.in == null) "Looking\u{2026}" else "Nothing";
    try t.rows.append(a, .{ .block = i, .what = .{ .instead = .{ .text = text, .depth = depth + 1, .wrong = wrong } } });
}

pub fn toggle(t: *Transcript, b: *const Block, v: *Value) void {
    v.toggle(b.from.session);
    t.on = null;
    t.stale = true;
}

pub fn commands(t: *Transcript, a: std.mem.Allocator, ui: Ui.View) !void {
    const any = t.picks.any(t.keys.items);
    const some = t.keys.items.len > 0;
    try O.inView(t, a, ui, &.{
        .{ .does = .copy, .label = if (any) "Copy" else "Copy all", .keys = t.shared.keys.panel.now.copy, .enabled = some },
        .{ .does = .copy_value, .label = "Copy value", .enabled = t.on != null, .tip = "The one you right clicked" },
        .{ .does = .all, .label = "Select all", .keys = fixed("Ctrl+A"), .enabled = some },
        .{ .does = .newest, .label = "Newest", .keys = fixed("End"), .enabled = some, .on = t.following },
        .line,
        .{ .does = .logs, .label = "Log lines", .on = t.logs, .tip = "Show log lines from scripts" },
    });
}

const Does = enum { copy, copy_value, all, newest, logs };
const O = @import("plugins_shared").offers.Offers(Transcript, Does, do);

fn do(t: *Transcript, what: Does) void {
    switch (what) {
        .copy => t.copy(t.picks.any(t.keys.items)) catch {},
        .copy_value => t.copyValue(t.on orelse return) catch {},
        .all => t.picks.all(t.keys.items),
        .newest => t.following = true,
        .logs => {
            t.logs = !t.logs;
            t.stale = true;
        },
    }
}

/// Copies the selected rows, or every visible one.
fn copy(t: *const Transcript, only_picked: bool) !void {
    const a = t.shared.a;
    var out: std.ArrayList(u8) = .empty;
    defer out.deinit(a);
    for (t.keys.items) |key| {
        if (only_picked and !t.picks.has(key)) continue;
        const b = t.blocks.items[@intCast(key - t.first)];
        for (b.values) |*v| try v.write(&out, a, 0);
        if (b.kind != .values) try out.print(a, "{s}{s}\n", .{ if (b.kind == .code) "> " else "", b.text });
    }
    t.shared.copy(std.mem.trimEnd(u8, out.items, "\n"));
}

fn copyValue(t: *const Transcript, v: *const Value) !void {
    if (v.in == null) return t.shared.copy(if (v.text.len > 0) v.text else v.kind);
    const a = t.shared.a;
    var out: std.ArrayList(u8) = .empty;
    defer out.deinit(a);
    try v.write(&out, a, 0);
    t.shared.copy(std.mem.trimEnd(u8, out.items, "\n"));
}

const tests = struct {
    test "laid out by whose they are, with what's in a value under it" {
        const testing = std.testing;
        var shared: Shared = undefined;
        shared.a = testing.allocator;
        var one: Script = .{ .session = .none, .id = "one", .title = "One", .language = "lua", .console = true, .stops = true };
        var two = one;
        var t: Transcript = .init(&shared);
        defer t.deinit();
        t.say(&one, .code, "{ 1 }\n+ 1");
        t.logged(&two, .info, "from another");
        t.give(&one, &.{.{ .text = .from("table"), .kind = .from("table"), .id = 3 }});
        try t.lay(80);
        try testing.expectEqual(3, t.keys.items.len);
        try testing.expectEqual(4, t.rows.items.len);

        const b = t.blocks.items[2];
        t.toggle(b, &b.values[0]);
        try t.lay(80);
        try testing.expectEqualStrings("its script has stopped", t.rows.items[4].what.instead.text);
        b.values[0].problem = "";
        b.values[0].in = try Value.copies(b.arena.allocator(), &.{ .{ .name = .from("[1]"), .kind = .from("number") }, .{ .name = .from("[2]"), .kind = .from("number") } });
        t.stale = true;
        t.only = &one;
        try t.lay(80);
        try testing.expectEqual(2, t.keys.items.len);
        try testing.expectEqual(5, t.rows.items.len);
        try testing.expectEqual(1, t.rows.items[4].what.value.depth);

        t.logs = false;
        t.only = null;
        t.stale = true;
        try t.lay(80);
        try testing.expectEqual(2, t.keys.items.len);
        t.fit(t.bytes - 1);
        try testing.expectEqual(1, t.first);
        try testing.expectEqual(2, t.gone);
        try t.lay(80);
        t.clear();
        try testing.expectEqual(0, t.bytes);
    }
};

test {
    _ = tests;
}
