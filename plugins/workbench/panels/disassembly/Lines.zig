//! The visible instructions and a few around them. Decoded again as the view moves, and twice a second for live code.

const std = @import("std");
const W = @import("wraith").Wraith;
const Marks = @import("../../places/Marks.zig");
const Shared = @import("../../Shared.zig");

const Lines = @This();

shared: *Shared,
arena: std.heap.ArenaAllocator,
all: std.ArrayList(Line) = .empty,

/// Which of them is at the top.
first: usize = 0,
marks: Marks,
made: ?Made = null,

/// What they were made for.
const Made = struct { top: usize, rows: usize, source: W.CodeSource, changes: u32, at: f64 };

pub const Line = struct {
    address: usize,
    is: enum {
        code,

        /// A byte that isn't.
        data,

        /// Up to the next 16 that might be read.
        unreadable,
    },
    size: usize,
    bytes: []const u8 = "",

    /// The decoded instruction.
    text: []const u8 = "",

    flow: W.InstructionFlow = .next,

    /// The address it jumps to, calls or points at, and its name.
    target: ?usize = null,
    name: []const u8 = "",

    /// Who changed it, like `; Drift Trainer's hook`.
    claim: ?W.ClaimKind = null,

    whose: []const u8 = "",

    pub fn end(l: Line) usize {
        return l.address +| l.size;
    }

    pub fn parts(l: Line) Parts {
        return switch (l.is) {
            .code => .of(l.text, l.target, l.name),
            .data => .{ .word = "db" },
            .unreadable => .{ .word = "??" },
        };
    }
};

/// An instruction's text, with its target's name in place of its address.
pub const Parts = struct {
    /// What it does, like `call`.
    word: []const u8,

    before: []const u8 = "",
    name: []const u8 = "",
    after: []const u8 = "",

    pub fn of(text: []const u8, target: ?usize, name: []const u8) Parts {
        const space = std.mem.findScalar(u8, text, ' ') orelse return .{ .word = text };
        const rest = text[space + 1 ..];
        const out: Parts = .{ .word = text[0..space], .before = rest };
        if (name.len == 0) return out;
        const from, const to = whereIs(rest, target orelse return out) orelse return out;
        return .{ .word = out.word, .before = rest[0..from], .name = name, .after = rest[to..] };
    }

    pub fn write(p: Parts, w: *std.Io.Writer) std.Io.Writer.Error!void {
        const space = if (p.before.len + p.name.len + p.after.len > 0) " " else "";
        try w.print("{s}{s}{s}{s}{s}", .{ p.word, space, p.before, p.name, p.after });
    }

    /// Where `number` is in `text`, however many zeros it starts with.
    fn whereIs(text: []const u8, number: usize) ?[2]usize {
        var i: usize = 0;
        while (std.mem.findPos(u8, text, i, "0x")) |from| {
            var to = from + 2;
            while (to < text.len and std.ascii.isHex(text[to])) to += 1;
            if ((std.fmt.parseInt(usize, text[from + 2 .. to], 16) catch null) == number) return .{ from, to };
            i = to;
        }
        return null;
    }
};

/// How far above the top instructions are looked for.
const back = 50;

/// Seconds between decoding live code again.
const every = 0.5;

/// Extra rows decoded past the visible ones, for moving the cursor down.
const spare = 4;

pub fn init(shared: *Shared) Lines {
    return .{ .shared = shared, .arena = .init(shared.a), .marks = .init(shared.a) };
}

pub fn deinit(l: *Lines) void {
    l.all.deinit(l.shared.a);
    l.arena.deinit();
    l.marks.deinit();
}

/// Decodes `rows` rows from `top`, if needed.
pub fn make(l: *Lines, top: usize, rows: usize, source: W.CodeSource, now: f64) void {
    const changes = l.shared.patches.changes.load(.monotonic);
    if (l.made) |m| {
        const same = m.top == top and m.rows == rows and m.source == source and m.changes == changes;
        if (same and (source != .live or now - m.at < every)) return;
    }
    l.made = .{ .top = top, .rows = rows, .source = source, .changes = changes, .at = now };
    l.all.clearRetainingCapacity();
    _ = l.arena.reset(.retain_capacity);
    l.first = 0;
    // Out of memory, there are fewer
    l.decode(top, rows, source) catch {};
}

/// They're decoded again the next time they're needed.
pub fn again(l: *Lines) void {
    l.made = null;
}

fn decode(l: *Lines, top: usize, rows: usize, source: W.CodeSource) !void {
    var start = top -| back;
    while (start < top) : (start += 1) if (try l.above(start, top, source)) break;
    l.first = l.all.items.len;
    var at = top;
    const want = l.first + rows + spare;
    while (l.all.items.len < want) at = try l.below(at, want - l.all.items.len, source) orelse break;
    try l.nameAll(source);
}

/// Adds the ones from `start`, if they end exactly at `top`.
fn above(l: *Lines, start: usize, top: usize, source: W.CodeSource) !bool {
    const got = l.shared.api.code().disassemble(start, back, source) catch return false;
    const all = got;
    const n = for (all, 1..) |one, n| {
        const end = one.address +| one.bytes.slice().len;
        if (end == top) break n;
        if (end > top) return false;
    } else return false;
    for (all[0..n]) |one| try l.add(one);
    return true;
}

/// Adds up to `most` from `at`, and gives where the next would be.
fn below(l: *Lines, at: usize, most: usize, source: W.CodeSource) !?usize {
    const got = l.shared.api.code().disassemble(at, @intCast(most), source) catch {
        const there = l.shared.api.memory().readAvailable(at, 1, source);
        const size = if (there.len > 0) 1 else 16 - at % 16;
        try l.all.append(l.shared.a, .{ .address = at, .is = if (there.len > 0) .data else .unreadable, .size = size, .bytes = try l.arena.allocator().dupe(u8, there) });
        return std.math.add(usize, at, size) catch null;
    };
    for (got) |one| try l.add(one);
    const last = l.all.items[l.all.items.len - 1];
    return std.math.add(usize, last.address, last.size) catch null;
}

fn add(l: *Lines, one: W.Instruction) !void {
    const a = l.arena.allocator();
    try l.all.append(l.shared.a, .{
        .address = one.address,
        .is = .code,
        .size = one.bytes.slice().len,
        .bytes = try a.dupe(u8, one.bytes.slice()),
        .text = try a.dupe(u8, one.text.slice()),
        .flow = one.flow,
        .target = one.branch.get() orelse one.reference.get(),
    });
}

/// Finds their targets' names and owners.
fn nameAll(l: *Lines, source: W.CodeSource) !void {
    const all = l.all.items;
    if (all.len == 0) return;
    const a = l.arena.allocator();
    l.marks.take(l.shared.api, all[0].address, all[all.len - 1].end() - all[0].address, source);
    for (all) |*one| {
        if (one.target) |to| if (l.shared.api.addresses().nameOf(to)) |found| {
            one.name = try a.dupe(u8, found);
        };
        const claim = l.marks.on(one.address, one.size) orelse continue;
        one.claim = claim.kind;
        one.whose = try std.fmt.allocPrint(a, "; {s}", .{Marks.say(a, &l.shared.titles, claim)});
    }
}

/// The address `by` rows from row `i`, down positive, as far as there are any below.
pub fn scrolled(l: *const Lines, i: usize, by: isize) usize {
    const all = l.all.items;
    if (all.len == 0) return l.made.?.top;
    const to = @as(isize, @intCast(i)) + by;
    if (to >= 0) return all[@min(@as(usize, @intCast(to)), all.len - 1)].address;
    // Nothing before the first of them is code
    const more: usize = @intCast(-to);
    const first = all[0].address;
    return if (l.shared.api.memory().isReadable(first -| 1, 1)) first -| more else std.mem.alignForward(usize, first, 16) -| 16 * more;
}

pub fn find(l: *const Lines, address: usize) ?usize {
    for (l.all.items, 0..) |one, i| if (one.address == address) return i;
    return null;
}

const tests = struct {
    test "a target's name in place of its address" {
        const testing = std.testing;
        const expect = struct {
            fn expect(text: []const u8, target: ?usize, called: []const u8, wanted: Parts) !void {
                const got: Parts = .of(text, target, called);
                try testing.expectEqualStrings(wanted.word, got.word);
                try testing.expectEqualStrings(wanted.before, got.before);
                try testing.expectEqualStrings(wanted.name, got.name);
                try testing.expectEqualStrings(wanted.after, got.after);
            }
        }.expect;
        try expect("ret", null, "", .{ .word = "ret" });
        try expect("call 0x1234", 0x1234, "Game.Run", .{ .word = "call", .name = "Game.Run" });
        try expect("mov [0x00001234], 0x12345", 0x1234, "Game.speed", .{ .word = "mov", .before = "[", .name = "Game.speed", .after = "], 0x12345" });
        try expect("mov eax, 0x12345", 0x1234, "Game.speed", .{ .word = "mov", .before = "eax, 0x12345" });
        try expect("jmp 0x1234", 0x1234, "", .{ .word = "jmp", .before = "0x1234" });
    }
};

test {
    _ = tests;
}
