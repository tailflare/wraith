//! A hex view of memory around an address, live or original, coloured by owner. Bytes can be selected, copied and edited as hex or text.

const std = @import("std");
const fixed = @import("lib_view").keys.fixed;
const W = @import("wraith").Wraith;
const AddressBar = @import("../../places/AddressBar.zig");
const Marks = @import("../../places/Marks.zig");
const Picked = @import("../../places/Picked.zig");
const Span = @import("../../places/Span.zig");
const bytes_ = @import("../../places/bytes.zig");
const Grid = @import("Grid.zig");
const cells = @import("cells.zig");
const Facts = @import("../../places/Facts.zig");
const Inspector = @import("Inspector.zig");
const Code = @import("../../places/Code.zig");
const Described = @import("../../Described.zig").Described;
const Vec2f = @import("wraith_math").Wraith.Math.Vec2f;
const Ui = @import("wraith_ui").Wraith.Ui;
const Shared = @import("../../Shared.zig");
const kinds = @import("../../kinds.zig");
const units = @import("../../units.zig");

const Hex = @This();

pub const label = "Hex";

view: Described(Hex),
shared: *Shared,

bar: AddressBar,
span: Span = .{},
inspector: Inspector,
marks: Marks,

/// The first address shown, or null until it's first drawn.
top: ?usize = null,
picked: Picked = .{},
source: W.CodeSource = .live,

/// The byte the mouse is on, as of the last frame.
over: ?usize = null,

/// As of it too.
rows: usize = 1,
per: usize = 16,
wheel: Span.Rows = .{},
edge: Span.Rows = .{},

/// Typing enters text, as the text side was last clicked.
as_text: bool = false,

/// The first digit typed of a byte, until the second.
half: ?u8 = null,

/// For a frame's text.
said: std.heap.ArenaAllocator,

const row_h = cells.row_h;
const head_h = cells.head_h;

/// How many rows to show above the target.
const above = 4;

/// More than this isn't copied, as text three times its size.
const most_copied = 64 << 20;

pub fn open(p: *Hex, shared: *Shared) void {
    p.* = .{
        .view = undefined,
        .shared = shared,
        .bar = .{ .shared = shared },
        .inspector = .init(shared),
        .marks = .init(shared.a),
        .said = .init(shared.a),
    };
    p.view.open(shared, p, .{ .key = .from(label), .title = .from(label), .icon = .from("binary"), .document = true });
}

pub fn close(p: *Hex) void {
    p.view.close();
    p.said.deinit();
    p.bar.deinit();
    p.inspector.deinit();
    p.marks.deinit();
}

fn of(ctx: *anyopaque) *Hex {
    return @ptrCast(@alignCast(ctx));
}

/// Picks `n` bytes from `address`, in `source`.
pub fn show(p: *Hex, address: usize, n: usize, source: W.CodeSource) void {
    p.source = source;
    p.bar.source = source;
    p.visit(address);
    p.picked.at = address +| (n -| 1);
}

fn visit(p: *Hex, address: usize) void {
    p.bar.visit(address);
    p.goTo(address);
}

fn goTo(p: *Hex, address: usize) void {
    p.picked.to(address, false);
    p.half = null;
    p.top = address -| above * p.per;
    p.span.around(address);
}

pub fn used(p: *Hex) void {
    p.shared.inspect(.{ .ctx = p, .page = &p.view.page, .build = inspect });
}

/// The game keeps running, so read it again each frame.
pub fn seen(p: *Hex) void {
    p.view.changed();
}

pub fn build(p: *Hex, a: std.mem.Allocator, in: Ui.View) !void {
    // The game's exe at first
    if (p.top == null) p.show(p.shared.api.memory().main().base, 1, .live);
    if (p.bar.went()) |to| p.goTo(to);
    if (p.bar.source != p.source) p.pickSource(p.bar.source);
    const ui = in.with(.{ .spacing = 0 }).column();
    try p.bar.build(a, ui);
    const claim = if (p.over) |address| p.marks.on(address, 1) else null;
    ui.with(.{ .key = .from("bytes"), .tip = if (claim) |x| .from(Marks.say(a, &p.shared.titles, x)) else .empty }).canvas(0, .init(p, draw));
    try p.commands(a, in);
}

fn inspect(ctx: *anyopaque, a: std.mem.Allocator, ui: Ui.View) !void {
    const p = of(ctx);
    const first = p.picked.first();
    try p.inspector.build(a, ui, first, if (first) |at| p.picked.last().? - at + 1 else 0, p.source, .{ .ctx = p, .func = went });
}

fn went(ctx: *anyopaque, go: Facts.Go) void {
    const p = of(ctx);
    switch (go) {
        .hex => |x| {
            p.visit(x.address);
            p.shared.raise = &p.view.page;
        },
        .code => go.open(p.shared),
    }
}

/// The copies have only the exe's code, so from outside that it's where its code starts.
fn pickSource(p: *Hex, source: W.CodeSource) void {
    p.source = source;
    p.half = null;
    const memory = p.shared.api.memory();
    if (source == .live or memory.readAvailable(p.picked.at, 1, source).len > 0) return;
    p.visit(codeOf(memory, p.shared.a) orelse return);
}

fn codeOf(memory: W.Memory, a: std.mem.Allocator) ?usize {
    const name = a.dupe(u8, memory.main().name.slice()) catch return null;
    defer a.free(name);
    const all = memory.regions(name, false) catch return null;
    for (all) |region| if (region.executable) return region.start;
    return null;
}

/// By whole rows, as far as there are addresses.
fn scroll(p: *Hex, by: isize) void {
    const last = std.mem.alignBackward(usize, std.math.maxInt(usize), p.per) - (p.rows - 1) * p.per;
    p.top = Picked.moved(p.top.?, by * @as(isize, @intCast(p.per)), last);
}

/// With the cursor in sight.
fn reveal(p: *Hex) void {
    p.top = p.picked.reveal(p.top.?, p.per, p.rows);
}

fn draw(p: *Hex, d: Ui.Draw, all: Vec2f) void {
    if (p.top == null) return;
    _ = p.said.reset(.retain_capacity);
    var code: Code = .of(d);
    const g: Grid = .of(code.char, all.x - Span.wide);
    cells.heads(code, p.said.allocator(), all.x, g);
    const in: Vec2f = .{ .x = all.x, .y = @max(all.y - head_h, 1) };
    code.d = d.within(.{ .x = 0, .y = head_h }, in);
    p.body(code, in, g);
}

fn body(p: *Hex, code: Code, in: Vec2f, g: Grid) void {
    const d = code.d;
    p.per = g.per;
    p.rows = @trunc(@max(in.y / row_h, 1));
    p.top = std.mem.alignBackward(usize, p.top.?, g.per);
    const area = d.area(1, .{}, .{ .x = in.x - Span.wide, .y = in.y });
    if (p.span.draw(d, in, p.top.?, p.rows * g.per)) |to| p.top = std.mem.alignBackward(usize, to, g.per);
    p.scroll(p.wheel.take(area.wheel * Span.wheel_rows));
    p.mouse(area, g);
    if (d.focused()) p.keys(d);

    p.over = if (area.over and !area.held) p.under(area, g) else null;
    p.marks.take(p.shared.api, p.top.?, (p.rows + 1) * g.per, p.source);
    var region: ?W.MemoryRegion = null;
    const colors = d.colors();
    for (0..p.rows + 1) |i| {
        const address = std.math.add(usize, p.top.?, i * g.per) catch break;
        if (p.source == .live and (region == null or address - region.?.start >= region.?.size)) region = p.shared.api.memory().regionAt(address) catch null;
        const locked = p.source == .live and region != null and !region.?.writable;
        p.drawRow(code, g, @as(f32, @floatFromInt(i)) * row_h, address, if (locked) colors.secondLight else colors.text);
    }
}

/// The byte the mouse is nearest to.
fn under(p: *const Hex, area: Ui.Area, g: Grid) usize {
    const i = std.math.clamp(@floor(area.at.y / row_h), 0, @as(f32, @floatFromInt(p.rows - 1)));
    return p.top.? +| @as(usize, @trunc(i)) * g.per +| g.byteAt(area.at.x);
}

fn mouse(p: *Hex, area: Ui.Area, g: Grid) void {
    if (!area.held) p.edge = .{};
    const over = p.under(area, g);
    if (area.pressed or area.right) {
        p.half = null;
        if (!area.right or !p.picked.has(over)) {
            p.picked.to(over, area.pressed and area.shift);
            p.as_text = g.onText(area.at.x);
        }
    } else if (area.held) {
        p.scroll(p.edge.take(area.edge / row_h));
        p.picked.to(p.under(area, g), true);
    }
}

fn keys(p: *Hex, d: Ui.Draw) void {
    if (p.picked.from == null) return;
    for (d.typed()) |letter| p.typeOne(letter);
    if (p.half != null and d.pressed(fixed("Escape").slice())) p.half = null;
    if (p.picked.step(d, p.per, p.rows, std.math.maxInt(usize))) {
        p.half = null;
        p.reveal();
    }
}

/// Types over the selection from its start.
fn typeOne(p: *Hex, letter: u8) void {
    const first = p.picked.first() orelse return;
    const digit = if (p.as_text) null else std.fmt.charToDigit(letter, 16) catch return;
    if (!std.ascii.isPrint(letter)) return;
    if (p.source != .live) return p.bar.problem.set(p.shared.a, "Snapshots can't be edited") catch {};
    if (p.half == null) p.picked.to(first, false);
    const one = digit orelse return p.store(&.{letter});
    const high = p.half orelse {
        p.half = one;
        return;
    };
    p.half = null;
    p.store(&.{(high << 4) | one});
}

/// Writes `bytes` at the cursor, and moves past them.
fn store(p: *Hex, bytes: []const u8) void {
    p.shared.patches.write(p.picked.at, bytes) catch |err| return p.bar.complain("Can't write it: ", err);
    p.bar.problem.clear();
    p.picked.to(p.picked.at +| bytes.len, false);
    p.reveal();
}

fn drawRow(p: *Hex, code: Code, g: Grid, y: f32, address: usize, text: u32) void {
    const d = code.d;
    const a = p.said.allocator();
    const colors = d.colors();
    _ = code.say(Grid.pad, y, row_h, colors.dim, Grid.address(a, address));
    const got = p.shared.api.memory().readAvailable(address, @intCast(g.per), p.source);
    for (0..g.per) |i| {
        const one = std.math.add(usize, address, i) catch return;
        const hex = g.hexX(i);
        cells.behind(code, g, y, i, one, p.picked, p.as_text);
        if (p.half) |high| if (one == p.picked.at) {
            _ = code.say(hex, y, row_h, colors.accentLight, units.say(a, "{X}_", .{high}));
            continue;
        };
        if (i >= got.len) {
            _ = code.say(hex, y, row_h, colors.mute, "??");
            continue;
        }
        const claim = p.marks.on(one, 1);
        cells.byte(code, a, g, y, i, got[i], text, if (claim) |x| Marks.color(x.kind, colors) else null);
    }
}

const Does = enum { copy, paste, copy_address, restore, pointer, new_hex, code, list };
const O = @import("../../offers.zig").Offers(Hex, Does, do);

fn commands(p: *Hex, a: std.mem.Allocator, ui: Ui.View) !void {
    const any = p.picked.first() != null;
    const live = p.source == .live;
    try O.inView(p, a, ui, &.{
        .{ .does = .copy, .label = "Copy", .keys = p.shared.keys.panel.now.copy, .enabled = any },
        .{ .does = .paste, .label = "Paste", .keys = p.shared.keys.panel.now.paste, .enabled = any and live, .tip = "Pastes hex like 48 8B 05, or text if you clicked that side" },
        .{ .does = .copy_address, .label = "Copy address", .keys = p.shared.keys.panel.now.copyAddress, .enabled = any },
        .{ .does = .restore, .label = "Restore original", .enabled = any and p.shared.patches.any(p.picked.first().?, p.count()), .tip = "Undo changes made here" },
        .line,
        .{ .does = .pointer, .label = "Follow pointer", .enabled = p.inspector.pointer != null },
        .{ .does = .new_hex, .label = "Show in a new hex view", .keys = p.shared.keys.any.now.newHex, .enabled = any },
        .{ .does = .code, .label = "Show in disassembly", .keys = p.shared.keys.any.now.disassembly, .enabled = any },
        .{ .does = .list, .label = "Add to address list", .keys = p.shared.keys.panel.now.addToList, .enabled = any },
        .line,
    });
    Shared.finding(ui, any and live, p, spot);
    ui.line();
    p.bar.commands(ui);
}

/// The number of selected bytes, if there are any.
fn count(p: *const Hex) usize {
    return p.picked.last().? - p.picked.first().? +| 1;
}

fn spot(p: *Hex) ?Shared.Spot {
    return .{ .address = p.picked.first() orelse return null, .size = p.count() };
}

fn do(p: *Hex, what: Does) void {
    const first = p.picked.first() orelse return;
    switch (what) {
        .copy => {
            if (p.count() > most_copied) return p.bar.problem.set(p.shared.a, "Too much to copy as text") catch {};
            p.copy(first, p.count()) catch |err| p.bar.complain("Can't copy it: ", err);
        },
        .paste => p.paste(first) catch |err| p.bar.complain("Can't paste it: ", err),
        .copy_address => p.shared.copyAddress(first),
        .restore => p.shared.patches.restore(first, p.count()) catch |err| p.bar.complain("Can't restore it: ", err),
        .pointer => p.visit(p.inspector.pointer orelse return),
        .new_hex => p.shared.go = .{ .in = .hex, .address = first, .size = p.count(), .source = p.source, .new = true },
        .code => p.shared.go = .{ .in = .disassembly, .address = first, .source = p.source },
        .list => p.shared.list(.{ .address = first, .kind = kinds.ofSize(p.count()), .size = p.count() }),
    }
}

/// As hex, with `??` for what can't be read, or as text.
fn copy(p: *Hex, from: usize, n: usize) !void {
    var out: std.Io.Writer.Allocating = .init(p.shared.a);
    defer out.deinit();
    var done: usize = 0;
    while (done < n) {
        // Within a page, so one that can't be read hides no other
        const want = @min(n - done, 4096 - (from + done) % 4096);
        const got = p.shared.api.memory().readAvailable(from + done, @intCast(want), p.source);
        if (p.as_text) {
            for (got) |one| try out.writer.writeByte(if (std.ascii.isPrint(one)) one else '.');
            try out.writer.splatByteAll('?', want - got.len);
        } else {
            if (done > 0) try out.writer.writeByte(' ');
            try bytes_.write(&out.writer, got);
            for (got.len..want) |i| try out.writer.writeAll(if (i == 0) "??" else " ??");
        }
        done += want;
    }
    p.shared.copy(out.written());
}

fn paste(p: *Hex, to: usize) !void {
    const text = try p.shared.api.clipboard().text();
    if (text.len == 0) return;
    p.half = null;
    const bytes = if (p.as_text) try p.shared.a.dupe(u8, text) else try bytes_.parse(p.shared.a, text);
    defer p.shared.a.free(bytes);
    if (bytes.len == 0) return;
    p.picked.to(to, false);
    p.store(bytes);
}
