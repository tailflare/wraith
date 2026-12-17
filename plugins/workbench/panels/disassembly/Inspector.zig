//! The selected instruction: what it does, its target, the original bytes and who changed them, and search results.

const std = @import("std");
const lib_view = @import("lib_view");
const copied = @import("lib_memory").copied;
const W = @import("wraith").Wraith;
const Facts = @import("../../places/Facts.zig");
const Marks = @import("../../places/Marks.zig");
const Uses = @import("../../places/Uses.zig");
const Break = @import("Break.zig");
const Debugging = @import("../../Debugging.zig");
const Shared = @import("../../Shared.zig");
const Found = @import("Found.zig");
const bytes_ = @import("../../places/bytes.zig");
const signed = @import("../hex/numbers.zig").signed;
const units = @import("../../units.zig");
const Ui = @import("wraith_ui").Wraith.Ui;

const Inspector = @This();

shared: *Shared,
found: Found,
marks: Marks,
breaks: Break,
seen: Seen,

/// What takes a little finding, so it's found twice a second.
const Seen = struct {
    arena: std.heap.ArenaAllocator,
    at: ?usize = null,
    source: W.CodeSource = .live,
    changes: u32 = 0,
    when: u64 = 0,

    /// Null if it isn't code.
    insn: ?W.Instruction = null,

    /// What was there before it was changed, else empty.
    was: []const u8 = "",
    name: []const u8 = "",

    /// The function it's in, and its offset there, by name.
    function: ?usize = null,
    in: []const u8 = "",
    branch: []const u8 = "",
    reference: []const u8 = "",

    fn find(s: *Seen, api: W.Api, at: usize) !void {
        _ = s.arena.reset(.retain_capacity);
        s.insn, s.function = .{ null, null };
        s.was, s.name, s.in, s.branch, s.reference = .{ "", "", "", "", "" };
        const a = s.arena.allocator();
        s.name = try named(a, api, at);
        if (api.code().functionStart(at).get()) |start| {
            s.function = start;
            s.in = try std.fmt.allocPrint(a, "{s} +0x{x}", .{ try named(a, api, start), at - start });
        } else |_| {}
        const insn = (try decoded(a, api, at, s.source)) orelse return;
        s.insn = insn;
        if (insn.branch.get()) |to| s.branch = try named(a, api, to);
        if (insn.reference.get()) |to| s.reference = try named(a, api, to);
        if (s.source != .live) return;
        for ([_]W.CodeSource{ .snapshot, .disk }) |source| {
            const was = (try decoded(a, api, at, source)) orelse continue;
            if (std.mem.eql(u8, was.bytes.slice(), insn.bytes.slice())) continue;
            s.was = was.text.slice();
            return;
        }
    }

    fn decoded(a: std.mem.Allocator, api: W.Api, at: usize, source: W.CodeSource) !?W.Instruction {
        const all = api.code().disassemble(at, 1, source).get() catch return null;
        return if (all.slice().len > 0) try copied(a, all.slice()[0]) else null;
    }
};

pub fn init(shared: *Shared) Inspector {
    return .{ .shared = shared, .found = .{ .shared = shared }, .marks = .init(shared.a), .breaks = .{ .shared = shared }, .seen = .{ .arena = .init(shared.a) } };
}

pub fn deinit(x: *Inspector) void {
    x.found.deinit();
    x.marks.deinit();
    x.breaks.deinit();
    x.seen.arena.deinit();
}

fn named(a: std.mem.Allocator, api: W.Api, address: usize) ![]const u8 {
    if (api.addresses().nameOf(address).optional()) |name| return a.dupe(u8, name);
    return std.fmt.allocPrint(a, "0x{X}", .{address});
}

/// Of the instruction at `at` in `source`.
pub fn build(x: *Inspector, a: std.mem.Allocator, ui: Ui.View, at: ?usize, source: W.CodeSource, goes: Facts.Goes) !void {
    const start = at orelse return ui.with(.{ .tone = .quiet }).text(.from("Select an instruction to see what it does."));
    x.found.of(start);
    x.found.take();
    const s = &x.seen;
    const changes = x.shared.patches.changes.load(.monotonic);
    const time = units.nanos(x.shared.api);
    if (s.at != start or s.source != source or s.changes != changes or time - s.when > std.time.ns_per_s / 2) {
        s.at, s.source, s.changes, s.when = .{ start, source, changes, time };
        s.find(x.shared.api, start) catch {};
    }
    const looking = &x.found.looking;
    const f: Facts = .init(ui, a, x.shared, goes);
    _ = f.heading(if (s.in.len > 0) units.say(a, "Instruction in {s}", .{s.in}) else "Instruction", if (s.insn) |insn| insn.text.slice() else "None");
    const tools = ui.with(.{ .key = .from("tools"), .spacing = 6 }).flow();
    tools.with(.{ .key = .from("references"), .enabled = looking.references != .going, .tip = .from("Find code in this module that uses this address") }).button(.from(if (looking.references == .going) "Looking..." else "Find references"), try lib_view.handlers.press(a, Found.findReferences, .{ &x.found, start }));
    tools.with(.{ .key = .from("signature"), .enabled = looking.signature != .going, .tip = .from("A short pattern that finds this code in other versions of the game") }).button(.from(if (looking.signature == .going) "Working..." else "Make signature"), try lib_view.handlers.press(a, Found.makeSignature, .{ &x.found, start }));

    const first, const second = f.halves();
    if (source == .live) {
        if (x.shared.debugging.current()) |t| if (Debugging.ipOf(&t.cpu) == start) try Break.next(&first, t);
        try x.breaks.build(&first, start);
    }
    x.does(&first, start);
    if (s.insn) |insn| if (source == .live and (insn.reads or insn.writes)) try Uses.ofCode(&first, start);
    x.around(&second, start);
}

/// What it does and to what.
fn does(x: *Inspector, all: *const Facts, at: usize) void {
    const s = &x.seen;
    const f = all.head("does", "Effect");
    const a = f.a;
    f.say("Address", .plain, units.say(a, "0x{X}", .{at}));
    const insn = s.insn orelse return f.note(.quiet, "No instruction here.");
    const bytes = insn.bytes.slice();
    f.say("Bytes", .plain, bytes_.say(a, bytes) catch "");
    f.say("Original", .main, s.was);
    const uses = insn.reads or insn.writes;
    f.say("Flow", .soft, switch (insn.flow) {
        .next => "continues",
        .call => "calls",
        .jump => "jumps",
        .conditional => "may jump",
        .ret => "returns",
        .trap => "traps",
        _ => "",
    });
    if (uses) f.say("Memory", .soft, if (!insn.writes) "reads" else if (insn.reads) "reads and writes" else "writes");
    if (insn.branch.get()) |to| f.to("Goes to", s.branch, .{ .code = to });
    if (insn.reference.get()) |to| {
        f.to(if (uses) "Uses" else "Address of", s.reference, .{ .hex = .{ .address = to, .size = 1 } });
        x.now(&f, to);
    }
    for (insn.values.slice(), 1..) |value, i| {
        if (value.size == 0 or value.size > 8 or value.offset + value.size > bytes.len) continue;
        const raw = std.mem.readVarInt(u64, bytes[value.offset..][0..value.size], .little);
        f.say(units.say(a, "Value {d}", .{i}), .second, units.say(a, "0x{X}  {d}  at byte {d}", .{ raw, signed(raw, value.size), value.offset }));
    }
}

/// The current bytes at `at`, as different types.
fn now(x: *const Inspector, f: *const Facts, at: usize) void {
    const memory = x.shared.api.memory();
    const bytes = memory.readAvailable(at, 4, .live).slice();
    if (bytes.len < 4) return f.say("Now", .quiet, "can't be read");
    const raw = std.mem.readInt(u32, bytes[0..4], .little);
    f.say("Now", .second, units.say(f.a, "{d}  0x{X}  {d}f", .{ @as(i32, @bitCast(raw)), raw, @as(f32, @bitCast(raw)) }));
    const text = (memory.readText(at, std.math.maxInt(u32)).get() catch return).slice();
    const n = for (text, 0..) |one, i| {
        if (!std.ascii.isPrint(one)) break i;
    } else text.len;
    if (n >= 4) f.say("", .plain, units.say(f.a, "\"{s}\"", .{text[0..n]}));
}

/// Its module, its owner, and the results.
fn around(x: *Inspector, all: *const Facts, at: usize) void {
    const s = &x.seen;
    const f = all.head("where", "Location");
    f.say("Name", .plain, s.name);
    if (s.function) |start| f.to("In", s.in, .{ .code = start });
    x.marks.take(x.shared.api, at, if (s.insn) |insn| insn.bytes.slice().len else 1, .live);
    for (x.marks.all, 0..) |*claim, i| {
        f.say(if (i == 0) "Claims" else "", Marks.tone(claim.kind), Marks.say(f.a, &x.shared.titles, claim));
        if (claim.kind != .code) continue;
        if (claim.hooked.get()) |to| f.to("", units.say(f.a, "for 0x{X}", .{to}), .{ .code = to });
    }
    if (s.source != .live) f.note(.quiet, "A snapshot of the code. Claims and references are live.");

    const found = &x.found;
    if (found.problem.get().len > 0) f.note(.danger, found.problem.get());
    if (found.looking.signature == .done) {
        const signature = found.signature.get();
        f.say("Signature", if (signature.len > 0) .plain else .quiet, if (signature.len > 0) signature else "nothing unique");
    }
    if (found.looking.references != .done) return;
    const n = found.references.items.len;
    f.say("Used by", .soft, if (n == 0) "nothing in this module" else units.count(f.a, n));
    if (n == 0) return;
    const r = f.a.create(References) catch return;
    r.* = .{ .of = x, .facts = f };
    f.ui.with(.{ .key = .from("references") }).list(n, 21, .init(r, References.row));
}

/// A row for each, built when it's visible.
const References = struct {
    of: *Inspector,
    facts: Facts,

    fn row(r: *References, ui: Ui.View, i: u64) void {
        const all = r.of.found.references.items;
        if (i >= all.len) return;
        const from = all[@intCast(i)];
        const name = r.of.shared.api.addresses().nameOf(from).optional() orelse "";
        r.facts.link(ui, units.say(r.facts.a, "{X}  {s}", .{ from, name }), .{ .code = from });
    }
};
