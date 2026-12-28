//! Disassembly of the code around an address, live or original, with names for targets and who changed it. Code can be edited.

const std = @import("std");
const fixed = @import("lib_view").keys.fixed;
const lib_view = @import("lib_view");
const W = @import("wraith").Wraith;
const AddressBar = @import("../../places/AddressBar.zig");
const Marks = @import("../../places/Marks.zig");
const Picked = @import("../../places/Picked.zig");
const Span = @import("../../places/Span.zig");
const signs = @import("../../places/signs.zig");
const Debugging = @import("../../Debugging.zig");
const Grid = @import("../hex/Grid.zig");
const Asm = @import("Asm.zig");
const Facts = @import("../../places/Facts.zig");
const Inspector = @import("Inspector.zig");
const Ui = @import("wraith_ui").Wraith.Ui;
const Lines = @import("Lines.zig");
const Shared = @import("../../Shared.zig");
const bytes_ = @import("../../places/bytes.zig");
const units = @import("../../units.zig");
const Code = @import("../../places/Code.zig");
const Described = @import("../../Described.zig").Described;
const Vec2f = @import("wraith_math").Wraith.Math.Vec2f;

const Disassembly = @This();

pub const label = "Disassembly";

view: Described(Disassembly),
shared: *Shared,

bar: AddressBar,
span: Span = .{},
lines: Lines,
inspector: Inspector,
writing: Asm,

/// It shows where a thread stops.
follows: bool = true,

/// The first row's address, or null until it's first drawn.
top: ?usize = null,
picked: Picked = .{},

/// Rows to add above the top once they're decoded, as it just went there.
lift: usize = 0,

/// As of the last frame.
rows: usize = 1,
wheel: Span.Rows = .{},
edge: Span.Rows = .{},

/// For a frame's text.
said: std.heap.ArenaAllocator,

const row_h = 18;

/// Where breakpoints and stopped threads are marked, at a row's left. A click there puts a breakpoint.
const margin = 34;

/// How many rows to show above the target.
const above = 4;

/// Longer instructions' end in two dots.
const most_bytes = 8;

/// In characters, from the margin.
const bytes_at = 14;
const code_at = bytes_at + 3 * most_bytes + 2;
const operands_at = code_at + 8;

pub fn open(p: *Disassembly, shared: *Shared) void {
    p.* = .{
        .view = undefined,
        .shared = shared,
        .bar = .{ .shared = shared, .more = .{ .ctx = p, .func = tools } },
        .lines = .init(shared),
        .inspector = .init(shared),
        .writing = .init(shared),
        .said = .init(shared.a),
    };
    p.view.open(shared, p, .{ .key = .from(label), .title = .from(label), .icon = .from("cpu"), .document = true });
}

pub fn close(p: *Disassembly) void {
    p.shared.debugging.cursor = null;
    p.view.close();
    p.said.deinit();
    p.bar.deinit();
    p.lines.deinit();
    p.inspector.deinit();
    p.writing.deinit();
}

fn of(ctx: *anyopaque) *Disassembly {
    return @ptrCast(@alignCast(ctx));
}

/// The instruction at `address`, in `source`.
pub fn show(p: *Disassembly, address: usize, _: usize, source: W.CodeSource) void {
    p.bar.source = source;
    p.goTo(address);
}

/// Shows the live instruction at `address`, without scrolling if it's visible.
pub fn reveal(p: *Disassembly, address: usize) void {
    const there = if (p.bar.source == .live) p.lines.find(address) else null;
    const in_sight = if (there) |i| i >= p.lines.first and i + 1 < p.lines.first + p.rows else false;
    p.bar.source = .live;
    if (!in_sight) return p.goTo(address);
    p.bar.visit(address);
    p.picked.to(address, false);
}

fn goTo(p: *Disassembly, address: usize) void {
    p.bar.visit(address);
    p.look(address);
}

fn look(p: *Disassembly, address: usize) void {
    p.picked.to(address, false);
    p.top = address;
    p.lift = above;
    p.span.around(address);
    p.lines.again();
}

pub fn used(p: *Disassembly) void {
    p.shared.inspect(.{ .ctx = p, .page = &p.view.page, .build = inspect });
    p.shared.debugging.cursor = p.picked.first();
}

/// The game keeps running, so read it again each frame.
pub fn seen(p: *Disassembly) void {
    if (p.follows and p.shared.debugging.cursor == null) p.shared.debugging.cursor = p.picked.first();
    p.view.changed();
}

pub fn build(p: *Disassembly, a: std.mem.Allocator, in: Ui.View) !void {
    // Where the game starts, at first
    if (p.top == null) p.goTo(entryOf(p.shared.api.memory()));
    if (p.bar.went()) |to| p.look(to);
    const ui = in.with(.{ .spacing = 0 }).column();
    try p.bar.build(a, ui);
    ui.with(.{ .key = .from("code") }).canvas(0, .init(p, draw));
    try p.commands(a, in);
}

/// The instruction at the cursor, or the asm being written over it.
fn inspect(ctx: *anyopaque, a: std.mem.Allocator, ui: Ui.View) !void {
    const p = of(ctx);
    if (p.writing.over != null) return p.writing.build(a, ui.with(.{ .key = .from("asm") }).column());
    try p.inspector.build(a, ui.with(.{ .key = .from("instruction"), .spacing = 4 }).column(), p.picked.first(), p.bar.source, .{ .ctx = p, .func = went });
}

fn went(ctx: *anyopaque, go: Facts.Go) void {
    const p = of(ctx);
    switch (go) {
        .code => |to| {
            p.goTo(to);
            p.shared.raise = &p.view.page;
        },
        .hex => go.open(p.shared),
    }
}

/// As the exe's header says, or where it's loaded if that can't be read.
pub fn entryOf(memory: W.Memory) usize {
    const base = memory.main().base;
    const header = memory.readU32(base + 0x3C) catch return base;
    return base + (memory.readU32(base + header + 0x28) catch return base);
}

fn tools(ctx: *anyopaque, a: std.mem.Allocator, t: Ui.View) error{OutOfMemory}!void {
    const p = of(ctx);
    const point = if (p.picked.first()) |at| p.shared.debugging.pointAt(at) != null else false;
    t.with(.{ .key = .from("accesses"), .enabled = p.accesses() != null, .tip = .from("Find every address it reads or writes") }).button("What it accesses", .init(p, watchIt));
    t.with(.{ .key = .from("breakpoint"), .on = point, .enabled = point or p.canBreak(), .marked = true, .tip = .from(try lib_view.keys.tipped(a, "Stop at the selected instruction", p.shared.keys.debug.now.breakpoint.slice())) }).button("Breakpoint", .init(p, toggleIt));
    t.with(.{ .key = .from("asm"), .enabled = p.canWrite(), .marked = true, .tip = .from(try lib_view.keys.tipped(a, "Change the selected instructions", p.shared.keys.panel.now.editAsm.slice())) }).button("Edit asm", .init(p, write));
    t.with(.{ .key = .from("follow"), .tip = .from("Follow the stopped thread") }).toggle("Follow", p.follows, .init(p, setFollows));
}

fn watchIt(p: *Disassembly) void {
    p.shared.watch(.used, p.accesses() orelse return, 1);
}

fn toggleIt(p: *Disassembly) void {
    p.toggle(p.picked.first() orelse return, .software);
}

fn setFollows(p: *Disassembly, on: bool) void {
    p.follows = on;
}

fn canBreak(p: *const Disassembly) bool {
    const i = p.lines.find(p.picked.first() orelse return false) orelse return false;
    return p.bar.source == .live and p.lines.all.items[i].is == .code;
}

/// A breakpoint there, or none if there is one.
fn toggle(p: *Disassembly, address: usize, kind: W.BreakpointKind) void {
    const d = &p.shared.debugging;
    d.toggle(address, kind);
    const problem = d.problem.get();
    if (problem.len > 0) p.bar.problem.set(p.shared.a, problem) catch {};
}

/// What marks the one at `address`: a breakpoint, and a stopped thread.
fn signsOf(p: *const Disassembly, address: usize) [2]signs.Sign {
    if (p.bar.source != .live) return .{ .none, .none };
    const d = &p.shared.debugging;
    const point: signs.Sign = if (d.pointAt(address)) |b| (if (b.options.on) .breakpoint else .off) else .none;
    const here = if (d.current()) |t| Debugging.ipOf(&t.cpu) == address else false;
    const other = for (d.stopped) |*t| {
        if (Debugging.ipOf(&t.cpu) == address) break true;
    } else false;
    return .{ point, if (here) .here else if (other) .other else .none };
}

/// The instruction at the cursor, if it uses memory.
fn accesses(p: *const Disassembly) ?usize {
    const s = &p.inspector.seen;
    const insn = s.insn orelse return null;
    return if (p.bar.source == .live and s.at == p.picked.first() and (insn.reads or insn.writes)) s.at else null;
}

fn draw(p: *Disassembly, d: Ui.Draw, all: Vec2f) void {
    if (p.top == null) return;
    _ = p.said.reset(.retain_capacity);
    const code: Code = .of(d);
    const wide = all.x - Span.wide;
    p.rows = @trunc(@max(all.y / row_h, 1));
    const area = d.area(1, .{}, .{ .x = wide, .y = all.y });
    p.make();
    if (p.lift > 0) p.scroll(-@as(isize, @intCast(@min(p.lift, p.lines.first))));
    p.lift = 0;
    p.scroll(p.wheel.take(area.wheel * Span.wheel_rows));
    p.mouse(area);
    if (d.focused()) p.keys(d);

    p.make();
    const now = p.lines.all.items[p.lines.first..];
    const page = if (now.len > 0) now[@min(p.rows, now.len) - 1].end() - p.top.? else 1;
    if (p.span.draw(d, all, p.top.?, page)) |to| {
        p.top = to;
        p.make();
    }
    for (p.lines.all.items[p.lines.first..], 0..) |*one, i| {
        if (i > p.rows) break;
        const y = @as(f32, @floatFromInt(i)) * row_h;
        if (p.picked.has(one.address)) d.rect(.{ .x = 0, .y = y }, .{ .x = wide, .y = row_h }, d.colors().selected, 0, 0);
        if (p.picked.from != null and p.picked.at == one.address) d.rect(.{ .x = 0, .y = y }, .{ .x = 2, .y = row_h }, d.colors().accent, 0, 0);
        for (p.signsOf(one.address), 0..) |sign, k| signs.draw(d, 5 + signs.wide * @as(f32, @floatFromInt(k)), y + row_h / 2, sign);
        p.row(code, y, one);
    }
}

/// The rows from the top there is now.
fn make(p: *Disassembly) void {
    p.lines.make(p.top.?, p.rows, p.bar.source, p.shared.api.time().real());
}

fn scroll(p: *Disassembly, by: isize) void {
    if (by == 0) return;
    p.top = p.lines.scrolled(p.lines.first, by);
    p.make();
}

fn row(p: *Disassembly, code: Code, y: f32, one: *const Lines.Line) void {
    const d = code.d;
    const a = p.said.allocator();
    const colors = d.colors();
    const quiet = colors.dim;
    const mute = colors.mute;
    _ = code.say(margin, y, row_h, quiet, Grid.address(a, one.address));
    _ = code.say(margin + bytes_at * code.char, y, row_h, if (one.claim) |kind| Marks.color(kind, colors) else mute, bytesOf(one, a));
    const parts = one.parts();
    const ink = if (one.is != .code) mute else switch (one.flow) {
        .call, .jump, .conditional, .ret => colors.warn,
        else => colors.secondLight,
    };
    _ = code.say(margin + code_at * code.char, y, row_h, ink, parts.word);
    // After a longer one, like with a prefix
    var at = margin + @as(f32, @floatFromInt(@max(operands_at, code_at + parts.word.len + 1))) * code.char;
    const plain = colors.text;
    if (one.is == .data) at = code.say(at, y, row_h, mute, bytes_.say(a, one.bytes) catch "");
    at = code.say(at, y, row_h, plain, parts.before);
    at = code.say(at, y, row_h, colors.accentLight, parts.name);
    at = code.say(at, y, row_h, plain, parts.after);
    at = code.say(at, y, row_h, quiet, arrow(one));
    const bare = one.is != .data and parts.before.len + parts.name.len + parts.after.len == 0;
    _ = code.say(if (bare) at else at + 2 * code.char, y, row_h, quiet, one.whose);
}

/// The direction of a jump.
fn arrow(one: *const Lines.Line) []const u8 {
    if (one.flow != .jump and one.flow != .conditional) return "";
    return if ((one.target orelse return "") > one.address) " ↓" else " ↑";
}

fn bytesOf(one: *const Lines.Line, a: std.mem.Allocator) []const u8 {
    if (one.is != .code) return "";
    const said = bytes_.say(a, one.bytes[0..@min(one.bytes.len, most_bytes)]) catch return "";
    return if (one.bytes.len > most_bytes) units.say(a, "{s}..", .{said}) else said;
}

/// The address of the row the mouse is on, or nearest to.
fn under(p: *const Disassembly, area: Ui.Area) ?usize {
    const there = p.lines.all.items[p.lines.first..];
    if (there.len == 0) return null;
    const i = std.math.clamp(@floor(area.at.y / row_h), 0, @as(f32, @floatFromInt(@min(p.rows, there.len) - 1)));
    return there[@as(usize, @trunc(i))].address;
}

fn mouse(p: *Disassembly, area: Ui.Area) void {
    if (!area.held) p.edge = .{};
    const address = p.under(area) orelse return;
    if (area.right) {
        if (!p.picked.has(address)) p.picked.to(address, false);
    } else if (area.pressed and p.bar.source == .live and area.at.x < margin - 4) {
        p.picked.to(address, false);
        if (p.canBreak() or p.shared.debugging.pointAt(address) != null) p.toggle(address, .software);
    } else if (area.pressed) {
        p.picked.to(address, area.shift);
        if (area.doubled) p.follow();
    } else if (area.held) {
        p.scroll(p.edge.take(area.edge / row_h));
        if (p.under(area)) |now| p.picked.to(now, true);
    }
}

fn keys(p: *Disassembly, d: Ui.Draw) void {
    if (p.picked.from == null) return;
    const page: isize = @intCast(@max(p.rows - 1, 1));
    const by = [_]isize{ -1, 1, -page, page };
    inline for (.{ "Up", "Down", "PageUp", "PageDown" }, by) |key, n| {
        const more = d.pressed(fixed("Shift+" ++ key).slice());
        if (more or d.pressed(fixed(key).slice())) p.move(n, more);
    }
}

/// Moves the cursor by rows, and keeps it visible.
fn move(p: *Disassembly, by: isize, more: bool) void {
    const from = p.lines.find(p.picked.at) orelse back: {
        // It was scrolled away from
        p.top = p.picked.at;
        p.make();
        break :back p.lines.first;
    };
    p.picked.to(p.lines.scrolled(from, by), more);
    const at = p.lines.find(p.picked.at) orelse {
        p.top = p.picked.at;
        return p.make();
    };
    const first = p.lines.first;
    if (at < first) {
        p.top = p.picked.at;
        p.make();
    } else if (at >= first + p.rows) p.scroll(@intCast(at + 1 - first - p.rows));
}

fn target(p: *const Disassembly) ?usize {
    return p.lines.all.items[p.lines.find(p.picked.at) orelse return null].target;
}

/// Where the one at the cursor jumps, calls or points.
fn follow(p: *Disassembly) void {
    p.goTo(p.target() orelse return);
}

/// The selected ones, or none if some have no row.
fn chosen(p: *const Disassembly) []const Lines.Line {
    const from = p.lines.find(p.picked.first() orelse return &.{}) orelse return &.{};
    const to = p.lines.find(p.picked.last().?) orelse return &.{};
    return p.lines.all.items[from .. to + 1];
}

fn canWrite(p: *const Disassembly) bool {
    if (p.bar.source != .live or p.writing.over != null) return false;
    const all = p.chosen();
    for (all) |one| if (one.is == .unreadable) return false;
    return all.len > 0;
}

/// Starts writing asm over the selected instructions.
fn write(p: *Disassembly) void {
    p.tryWrite(p.chosen()) catch |err| return p.bar.complain("Can't change it: ", err);
    p.shared.inspecting = true;
}

fn tryWrite(p: *Disassembly, all: []const Lines.Line) !void {
    var text: std.Io.Writer.Allocating = .init(p.shared.a);
    defer text.deinit();
    for (all, 0..) |one, i| {
        if (i > 0) try text.writer.writeByte('\n');
        if (one.is == .data) {
            try text.writer.print("db 0x{X:0>2}", .{one.bytes[0]});
            continue;
        }
        // Only use the name if it's the exact address, and asm accepts it
        const plain = std.mem.findNone(u8, one.name, "abcdefghijklmnopqrstuvwxyzABCDEFGHIJKLMNOPQRSTUVWXYZ0123456789_.") == null;
        const parts: Lines.Parts = .of(one.text, one.target, if (plain) one.name else "");
        try parts.write(&text.writer);
    }
    try p.writing.start(all[0].address, all[all.len - 1].end() - all[0].address, text.written());
}

const Does = enum { follow, follow_hex, hex, new, write, restore, references, signature, accesses, breakpoint, hardware, turn, run_to, next, copy, copy_address };
const O = @import("../../offers.zig").Offers(Disassembly, Does, do);

fn commands(p: *Disassembly, a: std.mem.Allocator, ui: Ui.View) !void {
    const first = p.picked.first();
    const any = first != null;
    const has = p.target() != null;
    try O.inView(p, a, ui, &.{
        .{ .does = .follow, .label = "Follow", .keys = fixed("Enter"), .enabled = has, .tip = "Go to its target. Same as double click" },
        .{ .does = .follow_hex, .label = "Follow in hex", .enabled = has },
        .{ .does = .hex, .label = "Show in hex", .keys = p.shared.keys.any.now.hex, .enabled = any },
        .{ .does = .new, .label = "Show in a new disassembly", .keys = p.shared.keys.any.now.newDisassembly, .enabled = any },
        .line,
        .{ .does = .write, .label = "Edit asm", .keys = p.shared.keys.panel.now.editAsm, .enabled = p.canWrite() },
        .{ .does = .restore, .label = "Restore original", .enabled = any and p.shared.patches.any(first.?, p.chosenSize()), .tip = "Undo changes made here" },
        .{ .does = .references, .label = "Find references", .enabled = any },
        .{ .does = .signature, .label = "Make signature", .enabled = any },
        .{ .does = .accesses, .label = "Find what it accesses", .enabled = p.accesses() != null, .tip = "Find every address it reads or writes" },
        .line,
    });
    // What the debugger does here
    const d = &p.shared.debugging;
    const point = if (first) |x| d.pointAt(x) else null;
    const can = p.canBreak();
    try O.inView(p, a, ui, &.{
        .{ .does = .breakpoint, .label = if (point != null) "Remove breakpoint" else "Breakpoint", .keys = p.shared.keys.debug.now.breakpoint, .enabled = point != null or can, .tip = "Uses an int3 in the code" },
        .{ .does = .hardware, .label = "Hardware breakpoint", .keys = p.shared.keys.debug.now.hardwareBreakpoint, .enabled = point == null and can, .tip = "Uses one of four CPU debug registers, shared with watches. Doesn't change the code" },
    });
    if (point) |b| try O.inView(p, a, ui, &.{.{ .does = .turn, .label = if (b.options.on) "Turn breakpoint off" else "Turn breakpoint on", .keys = p.shared.keys.debug.now.turnBreakpoint }});
    // The rest are over this, in the Debug menu and on their keys
    if (d.any()) try O.inView(p, a, ui, &.{
        .{ .does = .run_to, .label = "Run to here", .enabled = can and d.can(.to), .tip = try lib_view.keys.tipped(a, "", p.shared.keys.debug.now.toCursor.slice()) },
        .{ .does = .next, .label = "Continue from here", .keys = p.shared.keys.debug.now.goOnFromHere, .enabled = can and d.can(.run), .tip = "Jumps the thread here without running what's between. The stack stays the same" },
    });
    try O.inView(p, a, ui, &.{
        .line,
        .{ .does = .copy, .label = "Copy", .keys = p.shared.keys.panel.now.copy, .enabled = p.chosen().len > 0 },
        .{ .does = .copy_address, .label = "Copy address", .keys = p.shared.keys.panel.now.copyAddress, .enabled = any },
        .line,
    });
    p.bar.commands(ui);
}

/// The selected instructions' size in bytes.
fn chosenSize(p: *const Disassembly) usize {
    const all = p.chosen();
    return if (all.len > 0) all[all.len - 1].end() - all[0].address else 1;
}

fn do(p: *Disassembly, what: Does) void {
    const first = p.picked.first() orelse return;
    const d = &p.shared.debugging;
    switch (what) {
        .follow => p.follow(),
        .follow_hex => p.shared.go = .{ .in = .hex, .address = p.target() orelse return },
        .hex => p.shared.go = .{ .in = .hex, .address = first, .size = p.chosenSize(), .source = p.bar.source },
        .new => p.shared.go = .{ .in = .disassembly, .address = first, .source = p.bar.source, .new = true },
        .write => p.write(),
        .restore => p.shared.patches.restore(first, p.chosenSize()) catch |err| p.bar.complain("Can't restore it: ", err),
        .references => p.inspector.found.findReferences(first),
        .signature => p.inspector.found.makeSignature(first),
        .accesses => p.watchIt(),
        .breakpoint => p.toggle(first, .software),
        .hardware => p.toggle(first, .hardware),
        .turn => {
            const b = d.pointAt(first) orelse return;
            var options = b.options;
            options.on = !options.on;
            d.set(b.address, options);
        },
        .run_to => d.runTo(first),
        .next => d.setNext(first),
        .copy => p.copy(p.chosen()) catch |err| p.bar.complain("Can't copy it: ", err),
        .copy_address => p.shared.copyAddress(first),
    }
}

/// As shown, with all their bytes.
fn copy(p: *Disassembly, all: []const Lines.Line) !void {
    var out: std.Io.Writer.Allocating = .init(p.shared.a);
    defer out.deinit();
    const w = &out.writer;
    for (all, 0..) |*one, i| {
        if (i > 0) try w.writeByte('\n');
        try Grid.writeAddress(w, one.address);
        try w.writeAll("  ");
        if (one.is == .unreadable) {
            try w.writeAll("??");
            continue;
        }
        try bytes_.write(w, one.bytes);
        try w.splatByteAll(' ', @max((3 * most_bytes + 1) -| 3 * one.bytes.len, 2));
        if (one.is == .data) try w.print("db {X:0>2}", .{one.bytes[0]}) else try one.parts().write(w);
        if (one.whose.len > 0) try w.print("  {s}", .{one.whose});
    }
    p.shared.copy(out.written());
}
