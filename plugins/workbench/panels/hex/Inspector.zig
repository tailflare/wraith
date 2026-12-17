//! The selected bytes as numbers, which can be edited, a pointer, text and an instruction, plus their memory region.

const std = @import("std");
const lib_view = @import("lib_view");
const W = @import("wraith").Wraith;
const Facts = @import("../../places/Facts.zig");
const Marks = @import("../../places/Marks.zig");
const Uses = @import("../../places/Uses.zig");
const Shared = @import("../../Shared.zig");
const numbers = @import("numbers.zig");
const units = @import("../../units.zig");
const Ui = @import("wraith_ui").Wraith.Ui;
const Text = lib_view.Text;

const Inspector = @This();

shared: *Shared,

/// The number being typed, and its text.
typing: ?usize = null,
typed: Text = .{},

/// Why the typed value wasn't written, or empty.
problem: Text = .{},
seen: Seen,
marks: Marks,

/// The selected pointer's target, if it can be read.
pointer: ?usize = null,

/// What takes a little finding, so it's found twice a second.
const Seen = struct {
    arena: std.heap.ArenaAllocator,
    at: usize = 0,
    source: W.CodeSource = .live,
    when: u64 = 0,
    name: []const u8 = "",
    memory: []const u8 = "",
    code: []const u8 = "",
    points: []const u8 = "",

    fn find(s: *Seen, api: W.Api, pointer: ?usize) !void {
        _ = s.arena.reset(.retain_capacity);
        s.name, s.memory, s.code, s.points = .{ "", "", "", "" };
        const a = s.arena.allocator();
        if (api.addresses().nameOf(s.at).optional()) |name| s.name = try a.dupe(u8, name);
        if (pointer) |to| s.points = if (api.addresses().nameOf(to).optional()) |name| try a.dupe(u8, name) else try std.fmt.allocPrint(a, "0x{X}", .{to});
        if (api.memory().regionAt(s.at).get()) |region| {
            s.memory = try std.fmt.allocPrint(a, "{s}{s}{s}{s}{s}", .{
                region.module.slice(),
                if (region.section.slice().len > 0) " " else "",
                region.section.slice(),
                if (region.module.slice().len > 0) ", " else "",
                if (region.executable) (if (region.writable) "writable, executable" else "code") else if (region.writable) "writable" else "read only",
            });
        } else |_| {}
        if (api.code().disassemble(s.at, 1, s.source).get()) |all| {
            if (all.slice().len > 0) s.code = try a.dupe(u8, all.slice()[0].text.slice());
        } else |_| {}
    }
};

pub fn init(shared: *Shared) Inspector {
    return .{ .shared = shared, .seen = .{ .arena = .init(shared.a) }, .marks = .init(shared.a) };
}

pub fn deinit(x: *Inspector) void {
    x.typed.deinit();
    x.problem.deinit();
    x.seen.arena.deinit();
    x.marks.deinit();
}

/// Of the `size` bytes from `at` in `source`.
pub fn build(x: *Inspector, a: std.mem.Allocator, ui: Ui.View, at: ?usize, size: usize, source: W.CodeSource, goes: Facts.Goes) !void {
    const start = at orelse {
        x.pointer = null;
        return ui.with(.{ .tone = .quiet }).text(.from("Select a byte to see its values."));
    };
    const api = x.shared.api;
    var there: [64]u8 = undefined;
    const got = api.memory().readAvailable(start, there.len, source).slice();
    const bytes = there[0..got.len];
    @memcpy(bytes, got);
    x.pointer = pointerIn(api, bytes);
    const now = units.nanos(api);
    if (x.seen.at != start or x.seen.source != source or now - x.seen.when > std.time.ns_per_s / 2) {
        if (x.seen.at != start) {
            x.problem.clear();
            x.typing = null;
        }
        x.seen.at = start;
        x.seen.source = source;
        x.seen.when = now;
        x.seen.find(api, x.pointer) catch {};
    }
    x.marks.take(api, start, size, source);

    const f: Facts = .init(ui, a, x.shared, goes);
    const where = units.say(a, "0x{X}", .{start});
    const is = if (bytes.len == 0) "can't be read" else x.seen.memory;
    const top = f.heading(units.say(a, "Memory{s}{s}", .{ if (is.len > 0) ", " else "", is }), where);
    if (size > 1) top.with(.{ .key = .from("size"), .tone = .soft }).text(.from(units.say(a, "{d} bytes", .{size})));
    if (x.problem.get().len > 0) f.note(.danger, x.problem.get());
    const first, const second = f.halves();
    const as_numbers = first.head("numbers", "As numbers");
    const live = source == .live;
    var i: usize = 0;
    for (numbers.rows) |row| {
        const room = as_numbers.room(row.label);
        for (row.fields) |field| {
            try x.box(a, room, i, numbers.say(field, bytes, a), live);
            i += 1;
        }
    }
    const word = @sizeOf(usize);
    try x.box(a, as_numbers.room("pointer"), i, if (bytes.len >= word) units.say(a, "0x{X}", .{std.mem.readInt(usize, bytes[0..word], .little)}) else "", live);

    const what = second.head("is", "Type");
    what.say("Name", if (x.seen.name.len > 0) .plain else .quiet, if (x.seen.name.len > 0) x.seen.name else "none");
    // Always shown, so the rest doesn't move when the bytes change
    if (x.pointer) |to| what.to("Points to", x.seen.points, .{ .hex = .{ .address = to, .size = 1 } }) else what.say("Points to", .quiet, "nothing");
    const text = try a.dupe(u8, textIn(bytes));
    what.say("Text", if (text.len > 0) .plain else .quiet, if (text.len > 0) text else "none");
    what.say("Code", if (x.seen.code.len > 0) .plain else .quiet, if (x.seen.code.len > 0) x.seen.code else "none");
    for (x.marks.all, 0..) |*claim, n| what.say(if (n == 0) "Claims" else "", Marks.tone(claim.kind), Marks.say(a, &x.shared.titles, claim));
    if (!live) what.note(.quiet, "This snapshot can't be edited.");
    if (live) try Uses.ofMemory(&second, start, size, null);
}

/// The target of the pointer at their start, if it can be read.
fn pointerIn(api: W.Api, bytes: []const u8) ?usize {
    if (bytes.len < @sizeOf(usize)) return null;
    const to = std.mem.readInt(usize, bytes[0..@sizeOf(usize)], .little);
    return if (to != 0 and api.memory().isReadable(to, 1)) to else null;
}

fn textIn(bytes: []const u8) []const u8 {
    for (bytes, 0..) |one, i| if (!std.ascii.isPrint(one)) return bytes[0..i];
    return bytes;
}

/// A box for number `i`, showing `shown` until it's typed in. Enter applies it.
fn box(x: *Inspector, a: std.mem.Allocator, ui: Ui.View, i: usize, shown: []const u8, live: bool) !void {
    const text = if (x.typing == i) x.typed.get() else shown;
    ui.with(.{ .key = .from(std.mem.asBytes(&i)), .grow = 1, .enabled = live and shown.len > 0 }).field(.empty, .from(text), try lib_view.handlers.typed(a, type_, .{ x, i }), try lib_view.handlers.typed(a, entered, .{ x, i }), .init(x, done));
}

fn type_(x: *Inspector, i: usize, text: []const u8) void {
    x.typing = i;
    x.typed.set(x.shared.a, text) catch {};
}

fn entered(x: *Inspector, i: usize, text: []const u8) void {
    x.put(i, std.mem.trim(u8, text, " "));
}

/// Without Enter, nothing changes.
fn done(x: *Inspector, _: bool) void {
    x.typing = null;
}

fn put(x: *Inspector, i: usize, text: []const u8) void {
    x.problem.clear();
    x.tryPut(i, text) catch |err| x.problem.set(x.shared.a, if (err == error.NotOne) "Not a valid number" else x.shared.why(err)) catch {};
}

fn tryPut(x: *Inspector, i: usize, text: []const u8) !void {
    const patches = &x.shared.patches;
    var n = i;
    for (numbers.rows) |row| {
        if (n < row.fields.len) return patches.write(x.seen.at, (try numbers.read(row.fields[n], text))[0..row.fields[n].size]);
        n -= row.fields.len;
    }
    const to = try x.shared.api.addresses().find(.from(text), .empty).get();
    return patches.write(x.seen.at, std.mem.asBytes(&to));
}
