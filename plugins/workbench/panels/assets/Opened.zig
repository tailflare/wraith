//! An open asset: its picture if a plugin handles the type, with a list if there are several, or its bytes. Bytes are read in parts, as some files are huge.

const std = @import("std");
const lib_view = @import("lib_view");
const rt = @import("skry_rt_zig");
const bytes_ = @import("../../places/bytes.zig");
const cells = @import("../hex/cells.zig");
const ids = @import("ids.zig");
const numbers = @import("../hex/numbers.zig");
const units = @import("../../units.zig");
const Code = @import("../../places/Code.zig");
const Described = @import("../../Described.zig").Described;
const Facts = @import("../../places/Facts.zig");
const Grid = @import("../hex/Grid.zig");
const Items = @import("Items.zig");
const Picked = @import("../../places/Picked.zig");
const Shared = @import("../../Shared.zig");
const Span = @import("../../places/Span.zig");
const Texture = @import("Texture.zig");
const Text = lib_view.Text;
const Ui = @import("wraith_ui").Wraith.Ui;
const Vec2 = @import("wraith_math").Wraith.Math.Vec2;
const wraith = @import("wraith");
const W = wraith.Wraith;
const Skry = wraith.Skry;
const skry = wraith.skry;

const Opened = @This();

const io = std.Io.Threaded.global_single_threaded.io();
const Asking = @TypeOf(@as(W.Assets, undefined).read(0, 0, 0));
const row_h = cells.row_h;

/// How much is read at a time.
const part = 256 << 10;

/// Reads more when the view is this close to the end of what's loaded.
const near = 16 << 10;

/// More than this isn't copied, as text three times its size.
const most_copied = 64 << 20;

view: Described(Opened),
shared: *Shared,

/// `W.Asset.number`.
number: u32 = 0,
name: Text = .{},

/// Its tab's, if `name` is too long for that.
title: Text = .{},

/// For types with a handler.
items: Items,
texture: Texture,

/// Of `items`, the one in `texture`, and which of its layers.
shown: ?u64 = null,
layer: u32 = 0,
handled: bool = false,
as_hex: bool = false,

/// Its size, once that's known.
size: ?usize = null,

/// The loaded part, from `start`.
there: ?Skry.Blob = null,
start: usize = 0,
asking: ?Asking = null,
asked: usize = 0,

/// Why it can't be read, or empty. It isn't retried until it's asked to.
problem: Text = .{},

/// Where it's typed to go to.
to: Text = .{},

/// What to copy once it's read, and whether as text.
copying: ?Asking = null,
copies_text: bool = false,

top: usize = 0,
picked: Picked = .{},

/// That side was last clicked.
as_text: bool = false,

// As of the last frame
rows: usize = 1,
per: usize = 16,
wheel: Span.Rows = .{},
edge: Span.Rows = .{},

/// For a frame's text.
said: std.heap.ArenaAllocator,

pub fn open(p: *Opened, shared: *Shared) void {
    p.* = .{ .view = undefined, .shared = shared, .items = .init(shared), .texture = .init(shared), .said = .init(shared.a) };
    p.view.open(shared, p, .{ .key = .from("asset"), .title = .from("Asset"), .icon = .from("binary"), .document = true });
}

pub fn close(p: *Opened) void {
    p.view.close();
    p.texture.deinit();
    p.items.deinit();
    p.forget();
    p.name.deinit();
    p.title.deinit();
    p.problem.deinit();
    p.to.deinit();
    p.said.deinit();
}

pub fn shows(p: *const Opened, to: Shared.AssetGo) bool {
    return p.number == to.number and std.meta.eql(p.items.alone, to.item);
}

/// Drops everything loaded, or being read.
fn forget(p: *Opened) void {
    if (p.asking) |x| x.drop();
    if (p.copying) |x| x.drop();
    p.asking = null;
    p.copying = null;
    p.setThere(null);
}

fn setThere(p: *Opened, to: ?Skry.Blob) void {
    if (p.there) |blob| if (blob.owner.table != null) blob.owner.drop();
    p.there = to;
}

/// Shows it from the start, or only one of its items.
pub fn show(p: *Opened, number: u32, item: ?u64) void {
    p.forget();
    p.number = number;
    p.problem.clear();
    p.top = 0;
    p.picked = .{};
    const x = p.asset() orelse return;
    p.size = if (x.size.get()) |n| std.math.cast(usize, n) orelse std.math.maxInt(usize) else null;
    _ = p.said.reset(.retain_capacity);
    p.name.set(p.shared.a, ids.nameOf(p.said.allocator(), x.ids.slice())) catch return;
    p.entitle();
    p.handled = x.isHandled;
    p.as_hex = !x.isHandled;
    p.shown = null;
    p.layer = 0;
    p.items.alone = item;
    if (x.isHandled) p.items.show(number, item);
}

/// `at`, or the start of the character it's in.
fn boundary(text: []const u8, at: usize) usize {
    var i = at;
    while (i > 0 and text[i] & 0xC0 == 0x80) i -= 1;
    return i;
}

/// Loads the picture of the selected item, or of the whole asset.
fn follow(p: *Opened) void {
    const is_new = p.items.follow();
    if (!p.items.is_known) return;
    const one = p.items.current() orelse return if (is_new) p.texture.show(p.number, 0, 0, p.name.get());
    if (!is_new and p.shown == one.id()) return;
    p.shown = one.id();
    p.showOne(one);
    if (p.items.alone == null) return;
    p.name.set(p.shared.a, one.name) catch return;
    p.entitle();
}

/// Its tab's has only the ends of a long one, as some are hashes. The Inspector has all of it.
fn entitle(p: *Opened) void {
    const name = p.name.get();
    const most = 28;
    if (name.len <= most) return p.view.page.entitle(name);
    _ = p.said.reset(.retain_capacity);
    const start = boundary(name, 14);
    const end = boundary(name, name.len - 10);
    p.title.set(p.shared.a, units.say(p.said.allocator(), "{s}...{s}", .{ name[0..start], name[end..] })) catch return p.view.page.entitle(name);
    p.view.page.entitle(p.title.get());
}

fn showOne(p: *Opened, one: Items.Item) void {
    p.layer = if (p.layer < one.layers.len) p.layer else 0;
    _ = p.said.reset(.retain_capacity);
    const name = if (one.layers.len > 1) units.say(p.said.allocator(), "{s}_{s}", .{ one.name, one.layers[p.layer].slice() }) else one.name;
    p.texture.show(p.number, one.id(), p.layer, name);
}

/// Valid until the second next call.
fn asset(p: *const Opened) ?W.Asset {
    const all = p.shared.api.assets().get(.from(&[_]u32{p.number})).slice();
    return if (all.len > 0) all[0] else null;
}

pub fn used(p: *Opened) void {
    p.shared.inspect(.{ .ctx = p, .page = &p.view.page, .build = inspect });
}

pub fn seen(p: *Opened) void {
    if (p.as_hex) p.read() else p.follow();
    p.copied() catch |err| p.fail("Can't copy it: ", err);
    p.view.changed();
}

// Reading

fn bytes(p: *const Opened) []const u8 {
    return if (p.there) |blob| blob.bytes.slice() else "";
}

fn read(p: *Opened) void {
    if (p.asking) |x| {
        if (!x.settled()) return;
        p.asking = null;
        p.take(x) catch |err| return p.fail("", err);
    }
    if (p.problem.get().len > 0) return;
    const page = (p.rows + 1) * p.per;
    if (p.there != null and covers(p.start, p.bytes().len, p.size, p.top, page)) return;
    p.asked = std.mem.alignBackward(usize, p.top -| part / 2, 4096);
    const x = p.shared.api.assets().read(p.number, p.asked, part);
    if (x.table != null) p.asking = x;
}

/// Whether `len` bytes from `start` include the `page` bytes from `top`, and some around them.
fn covers(start: usize, len: usize, size: ?usize, top: usize, page: usize) bool {
    const end = top +| page +| near;
    return (start == 0 or top -| near >= start) and @min(end, size orelse end) <= start + len;
}

fn take(p: *Opened, x: Asking) !void {
    const blob = try (try rt.await(io, x)).get();
    p.setThere(blob);
    p.start = p.asked;
    const there = blob.bytes.len;
    // It can be shorter than its source said
    if (there < part) p.size = p.start + @as(usize, @intCast(there));
}

fn fail(p: *Opened, comptime what: []const u8, err: anyerror) void {
    _ = p.said.reset(.retain_capacity);
    p.problem.set(p.shared.a, units.say(p.said.allocator(), what ++ "{s}", .{p.shared.why(err)})) catch {};
}

fn again(p: *Opened) void {
    p.problem.clear();
}

/// Its size, as far as it's known.
fn length(p: *const Opened) usize {
    return p.size orelse (p.start + p.bytes().len);
}

// Building

pub fn build(p: *Opened, a: std.mem.Allocator, in: Ui.View) !void {
    const ui = in.with(.{ .spacing = 0 }).column();
    if (p.handled) {
        const tools = ui.with(.{ .key = .from("tools"), .spacing = 6, .padding = 5 }).flow();
        tools.with(.{ .key = .from("as") }).tabs(.from(&[_]skry.String{ .from("Picture"), .from("Hex") }), @intFromBool(p.as_hex), .init(p, setAs));
        if (!p.as_hex) {
            if (p.items.current()) |one| if (one.layers.len > 1)
                tools.with(.{ .key = .from("layer"), .width = 110, .tip = .from("Which picture") }).choice(.empty, .from(one.layers), p.layer, .init(p, setLayer));
            try p.texture.build(a, ui, tools);
            if (p.items.problem.get().len > 0) {
                const row = ui.with(.{ .key = .from("no items"), .padding = 4, .spacing = 8 }).row();
                row.with(.{ .tone = .danger, .grow = 1 }).text(.from(p.items.problem.get()));
                row.with(.{ .size = .small }).button(.from("Try again"), .init(&p.items, Items.again));
            }
            const parts = ui.with(.{ .key = .from("parts") }).sides(0.3);
            if (p.items.isListed()) try p.items.build(parts.with(.{ .key = .from("list"), .spacing = 4 }).column(), .init(p, openItem));
            parts.with(.{ .key = .from("picture") }).canvas(0, .init(p, drawPicture));
            return O.inView(p, a, in, &.{.{ .does = .browse, .label = "Show in Assets" }});
        }
    }
    const top = ui.with(.{ .key = .from("bytes' tools"), .spacing = 6 }).toolbar();
    top.with(.{ .key = .from("to"), .width = 190, .tip = .from("Like 0x1F0 or 496") }).field(.from("Go to offset"), .from(p.to.get()), .init(p, setTo), .init(p, go), .none);
    top.with(.{ .key = .from("size"), .tone = .quiet, .grow = 1, .cut = true }).text(.from(if (p.size) |n| units.say(a, "{s} ({s} bytes)", .{ units.size(a, n), units.count(a, n) }) else ""));
    if (p.problem.get().len > 0) {
        const row = ui.with(.{ .key = .from("problem"), .padding = 4, .spacing = 8 }).row();
        row.with(.{ .tone = .danger, .grow = 1 }).text(.from(p.problem.get()));
        row.with(.{ .size = .small }).button(.from("Try again"), .init(p, again));
    }
    if (p.size == 0) ui.with(.{ .key = .from("none"), .padding = 8 }).row().with(.{ .tone = .quiet }).text(.from("Empty."));
    ui.with(.{ .key = .from("bytes") }).canvas(0, .init(p, draw));

    const any = p.picked.first() != null;
    try O.inView(p, a, in, &.{
        .{ .does = .copy, .label = "Copy", .keys = p.shared.keys.panel.now.copy, .enabled = any, .tip = "Copies hex, or text if you clicked that side" },
        .{ .does = .copy_offset, .label = "Copy offset", .keys = p.shared.keys.panel.now.copyAddress, .enabled = any },
        .line,
        .{ .does = .browse, .label = "Show in Assets" },
    });
}

fn drawPicture(p: *Opened, d: Ui.Draw, all: Vec2) void {
    _ = p.said.reset(.retain_capacity);
    p.texture.draw(p.said.allocator(), d, all);
}

fn draw(p: *Opened, d: Ui.Draw, all: Vec2) void {
    _ = p.said.reset(.retain_capacity);
    const a = p.said.allocator();
    var code: Code = .of(d);
    const g: Grid = .of(code.char, all.x - Span.wide);
    cells.heads(code, a, all.x, g);
    const in: Vec2 = .{ .x = all.x, .y = @max(all.y - cells.head_h, 1) };
    code.d = d.within(.{ .x = 0, .y = cells.head_h }, in);
    p.per = g.per;
    p.rows = @trunc(@max(in.y / row_h, 1));
    p.setTop(p.top);
    const area = code.d.area(1, .{}, .{ .x = in.x - Span.wide, .y = in.y });
    const len = p.length();
    if (code.d.scrollbar(0, .{ .x = in.x - Span.wide, .y = 0 }, .{ .x = Span.wide, .y = in.y }, @floatFromInt(p.top), @floatFromInt(p.rows * g.per), @floatFromInt(len)).get()) |to| p.setTop(@trunc(@max(to, 0)));
    p.scroll(p.wheel.take(area.wheel * Span.wheel_rows));
    if (len == 0) return;
    p.mouse(area, g);
    if (p.picked.from != null and code.d.focused() and p.picked.step(code.d, g.per, p.rows, len - 1)) p.setTop(p.picked.reveal(p.top, g.per, p.rows));

    const there = p.bytes();
    const colors = code.d.colors();
    for (0..p.rows + 1) |i| {
        const row = p.top +| i * g.per;
        if (row >= len) break;
        const y = @as(f32, @floatFromInt(i)) * row_h;
        _ = code.say(Grid.pad, y, row_h, colors.dim, Grid.address(a, row));
        for (0..@min(g.per, len - row)) |n| {
            const at = row + n;
            cells.behind(code, g, y, n, at, p.picked, p.as_text);
            // The rest is being read
            if (at >= p.start and at - p.start < there.len) cells.byte(code, a, g, y, n, there[at - p.start], colors.text, null);
        }
    }
}

/// On a row, with the last of them at the end at most.
fn setTop(p: *Opened, to: usize) void {
    const all = std.mem.alignForward(usize, @min(p.length(), std.math.maxInt(usize) - p.per), p.per);
    p.top = std.mem.alignBackward(usize, @min(to, all -| p.rows * p.per), p.per);
}

fn scroll(p: *Opened, by: isize) void {
    if (by != 0) p.setTop(Picked.moved(p.top, by * @as(isize, @intCast(p.per)), std.math.maxInt(usize)));
}

fn mouse(p: *Opened, area: Ui.Area, g: Grid) void {
    if (!area.held) p.edge = .{};
    if (area.pressed or area.right) {
        const over = p.under(area, g);
        if (!area.right or !p.picked.has(over)) {
            p.picked.to(over, area.pressed and area.shift);
            p.as_text = g.onText(area.at.x);
        }
    } else if (area.held) {
        p.scroll(p.edge.take(area.edge / row_h));
        p.picked.to(p.under(area, g), true);
    }
}

/// The byte the mouse is nearest to.
fn under(p: *const Opened, area: Ui.Area, g: Grid) usize {
    const i = std.math.clamp(@floor(area.at.y / row_h), 0, @as(f32, @floatFromInt(p.rows - 1)));
    return @min(p.top +| @as(usize, @trunc(i)) * g.per +| g.byteAt(area.at.x), p.length() - 1);
}

fn inspect(ctx: *anyopaque, a: std.mem.Allocator, ui: Ui.View) !void {
    const p: *Opened = @ptrCast(@alignCast(ctx));
    if (!p.as_hex) return p.inspectPicture(a, ui);
    const first = p.picked.first() orelse return ui.with(.{ .tone = .quiet }).text(.from("Select a byte to see its values."));
    const f: Facts = .init(ui, a, p.shared, null);
    const top = f.heading("At", units.say(a, "0x{X}", .{first}));
    const n = p.picked.last().? - first +| 1;
    if (n > 1) top.with(.{ .key = .from("count"), .tone = .soft }).text(.from(units.say(a, "{s} bytes", .{units.count(a, n)})));
    const there = p.bytes();
    if (first < p.start or first - p.start >= there.len) return;
    const from = there[first - p.start ..];
    const as_numbers = f.head("numbers", "As numbers");
    for (numbers.rows) |row| {
        const room = as_numbers.room(row.label);
        for (row.fields, 0..) |field, i| {
            const text = numbers.say(field, from, a);
            const one = room.with(.{ .key = .from(std.mem.asBytes(&i)), .grow = 1 }).row();
            one.with(.{ .cut = true }).text(.from(text));
            if (text.len > 0) one.press(try lib_view.handlers.press(a, Shared.copy, .{ p.shared, text }));
        }
    }
    const text = for (from[0..@min(from.len, 256)], 0..) |one, i| {
        if (!std.ascii.isPrint(one)) break from[0..i];
    } else from[0..@min(from.len, 256)];
    f.head("is", "Type").say("Text", if (text.len > 0) .plain else .quiet, if (text.len > 0) text else "none");
}

fn inspectPicture(p: *Opened, a: std.mem.Allocator, ui: Ui.View) !void {
    const x = p.asset() orelse return;
    const all = x.ids.slice();
    const f: Facts = .init(ui, a, p.shared, null);
    if (p.items.current()) |one| {
        const name = try a.dupe(u8, one.name);
        _ = f.heading(units.say(a, "A texture in {s}, from {s}", .{ ids.nameOf(a, all), x.plugin.slice() }), name);
        f.say("Name", .plain, name);
        if (one.layers.len > 1) f.say("Layer", .plain, try a.dupe(u8, one.layers[p.layer].slice()));
    } else _ = f.heading(units.say(a, "A texture, from {s}", .{x.plugin.slice()}), try a.dupe(u8, p.name.get()));
    for (all) |id| f.say(ids.kindName(id.kind), .plain, ids.scoped(a, id));
    f.say("Type", .soft, ids.typeOf(x.type.slice(), all));
    p.texture.inspect(a, f);
}

// Actions

fn setAs(p: *Opened, to: u32) void {
    p.as_hex = to == 1;
}

fn setLayer(p: *Opened, to: u32) void {
    p.layer = to;
    if (p.items.current()) |one| p.showOne(one);
}

/// Opens it in its own document, by its row's key.
fn openItem(p: *Opened, key: u64) void {
    p.shared.asset = .{ .number = p.number, .in = .opened, .item = key -% 1 };
}

fn setTo(p: *Opened, text: skry.String) void {
    p.to.set(p.shared.a, text.slice()) catch {};
}

fn go(p: *Opened, text: skry.String) void {
    p.setTo(text);
    const at = offsetIn(text.slice()) orelse return p.problem.set(p.shared.a, "Not a valid offset. Try something like 0x1F0 or 496") catch {};
    if (at >= p.length()) return p.problem.set(p.shared.a, "That's past the end") catch {};
    p.problem.clear();
    p.picked.to(at, false);
    p.setTop(at -| 4 * p.per);
}

fn offsetIn(text: []const u8) ?usize {
    return std.fmt.parseInt(usize, std.mem.trim(u8, text, " "), 0) catch null;
}

const Does = enum { copy, copy_offset, browse };
const O = @import("../../offers.zig").Offers(Opened, Does, do);

fn do(p: *Opened, what: Does) void {
    switch (what) {
        .copy => {
            const first = p.picked.first() orelse return;
            const n = p.picked.last().? - first +| 1;
            if (n > most_copied) return p.problem.set(p.shared.a, "Too much to copy as text") catch {};
            if (p.copying) |x| x.drop();
            const x = p.shared.api.assets().read(p.number, first, n);
            p.copying = if (x.table != null) x else null;
            p.copies_text = p.as_text;
        },
        .copy_offset => {
            var text: [18]u8 = undefined;
            p.shared.copy(std.fmt.bufPrint(&text, "0x{X}", .{p.picked.first() orelse return}) catch unreachable);
        },
        .browse => p.shared.asset = .{ .number = p.number, .in = .browser },
    }
}

/// Copies it once it's been read.
fn copied(p: *Opened) !void {
    const x = p.copying orelse return;
    if (!x.settled()) return;
    p.copying = null;
    const blob = try (try rt.await(io, x)).get();
    defer if (blob.owner.table != null) blob.owner.drop();
    var out: std.Io.Writer.Allocating = .init(p.shared.a);
    defer out.deinit();
    if (p.copies_text) {
        for (blob.bytes.slice()) |one| try out.writer.writeByte(if (std.ascii.isPrint(one)) one else '.');
    } else try bytes_.write(&out.writer, blob.bytes.slice());
    p.shared.copy(out.written());
}

const testing = std.testing;

test "read again as what's shown nears the end of what's there" {
    const k = 1 << 10;
    // From its start, and all of a small one
    try testing.expect(covers(0, part, 1000 * k, 0, 4 * k));
    try testing.expect(covers(0, 100, 100, 0, 4 * k));
    try testing.expect(!covers(0, part, null, part - 4 * k, 4 * k));
    try testing.expect(covers(100 * k, part, 1000 * k, 200 * k, 4 * k));
    try testing.expect(!covers(100 * k, part, 1000 * k, 110 * k, 4 * k));
    try testing.expect(!covers(100 * k, part, 1000 * k, 50 * k, 4 * k));
    try testing.expect(!covers(100 * k, part, 1000 * k, 345 * k, 4 * k));
    try testing.expect(covers(800 * k, 200 * k, 1000 * k, 996 * k, 4 * k));
}

test offsetIn {
    for ([_][]const u8{ "0x1F0", " 496 ", "1F0" }, [_]?usize{ 496, 496, null }) |text, at| try testing.expectEqual(at, offsetIn(text));
}
