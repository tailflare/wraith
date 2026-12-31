//! An open asset, or one of the items in it, with a list of them if there are several: its picture, its sound, its animation, its text or its bytes. Bytes are read in parts, as some files are huge.

const std = @import("std");
const lib_view = @import("lib_view");
const answered = lib_view.answered;
const bytes_ = @import("../../places/bytes.zig");
const cells = @import("../hex/cells.zig");
const ids = @import("ids.zig");
const numbers = @import("../hex/numbers.zig");
const units = @import("../../units.zig");
const Animation = @import("Animation.zig");
const Code = @import("../../places/Code.zig");
const Described = @import("../../Described.zig").Described;
const Facts = @import("../../places/Facts.zig");
const Grid = @import("../hex/Grid.zig");
const Items = @import("Items.zig");
const Picked = @import("../../places/Picked.zig");
const Shared = @import("../../Shared.zig");
const Sound = @import("Sound.zig");
const Span = @import("../../places/Span.zig");
const Texture = @import("Texture.zig");
const Text = lib_view.Text;
const Ui = @import("wraith_ui").Wraith.Ui;
const Vec2f = @import("wraith_math").Wraith.Math.Vec2f;
const wraith = @import("wraith");
const W = wraith.Wraith;
const Skry = wraith.Skry;
const skry = wraith.skry;

const Opened = @This();

const Opening = @TypeOf(@as(W.Assets, undefined).openAsync(0));
const Unpacking = @TypeOf(@as(W.Assets, undefined).readItemAsync(0, 0));
const Asking = @TypeOf(@as(W.ByteReader, undefined).readAsync(0, 0));
const row_h = cells.row_h;

/// How much is read at a time.
const part = 256 << 10;

/// Reads more when the view is this close to the end of what's loaded.
const near = 16 << 10;

/// More than this is only shown as bytes, as an editor has all of it at once.
const most_text = 16 << 20;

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
sound: Sound,
animation: Animation,

/// Of `items`, the one in `texture`, `sound` or `animation`, and which of its layers.
shown: ?u64 = null,
layer: u32 = 0,
handled: bool = false,

/// It has a picture, or what's in it can.
pictured: bool = false,

/// Likewise, a sound.
sounded: bool = false,

/// Likewise, an animation or a skeleton.
animated: bool = false,

as: As = .best,

/// The item whose bytes these are, or null for all of the asset's.
of: ?u64 = null,

/// Its text, if that's what it is, once all of it's read.
text: ?Ui.Editor = null,
texting: ?Asking = null,

/// Whether its start's been looked at.
is_sniffed: bool = false,

/// Its size, once that's known.
size: ?usize = null,

/// Open while its bytes are shown.
reader: ?W.ByteReader = null,

opening: ?Opening = null,
unpacking: ?Unpacking = null,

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

/// How it's shown: its picture, sound, animation or text if it has one, its bytes, or those of all the asset.
const As = enum { best, hex, whole };

pub fn open(p: *Opened, shared: *Shared) void {
    p.* = .{ .view = undefined, .shared = shared, .items = .init(shared), .texture = .init(shared), .sound = .init(shared), .animation = .init(shared), .said = .init(shared.a) };
    p.view.open(shared, p, .{ .key = .from("asset"), .title = .from("Asset"), .icon = .from("binary"), .document = true });
}

pub fn close(p: *Opened) void {
    p.view.close();
    p.texture.deinit();
    p.sound.deinit();
    p.animation.deinit();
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

/// Drops all bytes loaded, or being read.
fn forget(p: *Opened) void {
    if (p.asking) |x| x.drop();
    if (p.copying) |x| x.drop();
    p.asking = null;
    p.copying = null;
    if (p.opening) |x| x.drop();
    if (p.reader) |x| x.drop();
    p.opening = null;
    if (p.unpacking) |x| x.drop();
    p.unpacking = null;
    p.reader = null;
    if (p.texting) |x| x.drop();
    p.texting = null;
    if (p.text) |x| x.drop();
    p.text = null;
    p.is_sniffed = false;
    p.setThere(null);
}

fn setThere(p: *Opened, to: ?Skry.Blob) void {
    if (p.there) |blob| blob.owner.drop();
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
    p.pictured = x.hasPicture;
    p.sounded = x.hasSound;
    p.animated = x.hasAnimation;
    p.sound.clear();
    p.animation.clear();
    p.as = .best;
    p.of = null;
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

/// Loads the picture, sound or animation of the selected item, or of the whole asset.
fn follow(p: *Opened) void {
    const is_new = p.items.follow();
    if (!p.items.is_known) return;
    const one = p.items.current() orelse {
        if (!is_new) return;
        if (p.pictured) return p.texture.show(p.number, 0, 0, p.name.get());
        if (p.sounded) return p.sound.show(p.number, 0, std.fs.path.stem(p.name.get()));
        if (p.animated) p.animation.show(p.number, 0, p.name.get());
        return;
    };
    if (!is_new and p.shown == one.id()) return;
    p.shown = one.id();
    if (p.as == .whole) p.as = .best;
    if (p.hasPicture()) p.showOne(one) else if (p.hasSound()) {
        const x = p.asset() orelse return;
        _ = p.said.reset(.retain_capacity);
        const a = p.said.allocator();
        p.sound.show(p.number, one.id(), Sound.nameOf(a, x.ids.slice(), one.name));
    } else p.sound.clear();
    if (p.hasAnimation()) p.animation.show(p.number, one.id(), one.name) else p.animation.clear();
    if (p.items.alone == null) return;
    p.name.set(p.shared.a, one.name) catch return;
    p.entitle();
}

/// The item shown, if its bytes can be read.
fn file(p: *const Opened) ?Items.Item {
    const one = p.items.current() orelse return null;
    return if (one.file_size != null) one else null;
}

/// Starts over if its bytes are to be another's.
fn turn(p: *Opened) void {
    const one = if (p.as == .whole) null else p.file();
    const of = if (one) |x| x.id() else null;
    if (std.meta.eql(p.of, of)) return;
    p.again();
    p.of = of;
    p.top = 0;
    p.picked = .{};
    const size = if (one) |x| x.file_size else if (p.asset()) |x| x.size.get() else null;
    p.size = if (size) |n| std.math.cast(usize, n) orelse std.math.maxInt(usize) else null;
}

fn hasPicture(p: *const Opened) bool {
    return p.pictured and if (p.items.current()) |one| one.has_picture else true;
}

fn hasSound(p: *const Opened) bool {
    return p.sounded and if (p.items.current()) |one| one.has_sound else true;
}

fn hasAnimation(p: *const Opened) bool {
    return p.animated and if (p.items.current()) |one| one.has_animation else true;
}

/// More than its text or bytes.
fn isShown(p: *const Opened) bool {
    return p.hasPicture() or p.hasSound() or p.hasAnimation();
}

fn isHex(p: *const Opened) bool {
    return p.as != .best or !(p.isShown() or p.text != null);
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
    const all = p.shared.api.assets().get(&[_]u32{p.number});
    return if (all.len > 0) all[0] else null;
}

pub fn used(p: *Opened) void {
    p.shared.inspect(.{ .ctx = p, .page = &p.view.page, .build = inspect });
}

pub fn seen(p: *Opened) void {
    if (p.handled) {
        p.follow();
        p.turn();
    }
    if (p.isHex()) p.read() else if (p.hasAnimation()) p.animation.follow();
    p.takeText();
    p.copied() catch |err| p.fail("Can't copy it: ", err);
    p.view.changed();
}

// Reading

fn bytes(p: *const Opened) []const u8 {
    return if (p.there) |blob| blob.bytes.slice() else "";
}

fn read(p: *Opened) void {
    if (p.asking != null) {
        const got = answered(&p.asking) orelse return;
        p.take(got) catch |err| return p.fail("", err);
    }
    if (p.problem.get().len > 0) return;
    if (p.opening != null) {
        const got = answered(&p.opening) orelse return;
        p.reader = got catch |err| return p.fail("", err);
        if (p.reader.?.size()) |n| p.size = std.math.cast(usize, n) orelse std.math.maxInt(usize);
    }
    if (p.unpacking != null) {
        const got = answered(&p.unpacking) orelse return;
        p.unpacked(got) catch |err| return p.fail("", err);
    }
    const reader = p.reader orelse {
        if (p.of) |item| {
            const x = p.shared.api.assets().readItemAsync(p.number, item);
            if (x.table != null) p.unpacking = x;
            return;
        }
        const x = p.shared.api.assets().openAsync(p.number);
        if (x.table != null) p.opening = x;
        return;
    };
    const page = (p.rows + 1) * p.per;
    if (p.there != null and covers(p.start, p.bytes().len, p.size, p.top, page)) return;
    p.asked = std.mem.alignBackward(usize, p.top -| part / 2, 4096);
    const x = reader.readAsync(p.asked, part);
    if (x.table != null) p.asking = x;
}

fn unpacked(p: *Opened, got: anyerror!Skry.Blob) !void {
    const blob = try got;
    defer blob.owner.drop();
    p.reader = try p.shared.api.bytes().reader(blob);
    p.size = @intCast(blob.bytes.len);
}

/// Whether `len` bytes from `start` include the `page` bytes from `top`, and some around them.
fn covers(start: usize, len: usize, size: ?usize, top: usize, page: usize) bool {
    const end = top +| page +| near;
    return (start == 0 or top -| near >= start) and @min(end, size orelse end) <= start + len;
}

fn take(p: *Opened, got: anyerror!Skry.Blob) !void {
    const blob = try got;
    p.setThere(blob);
    p.start = p.asked;
    const there = blob.bytes.len;
    // It can be shorter than its source said
    if (there < part) p.size = p.start + @as(usize, @intCast(there));
    if (p.as != .whole and !p.isShown() and p.start == 0 and !p.is_sniffed) try p.sniff(blob.bytes.slice());
}

/// Shows it as text if its first bytes are, once the rest is read.
fn sniff(p: *Opened, first: []const u8) !void {
    p.is_sniffed = true;
    const size = p.length();
    if (size == 0 or size > most_text or !isText(first, first.len < size)) return;
    if (first.len >= size) return p.showText(first);
    const x = p.reader.?.readAsync(0, size);
    if (x.table != null) p.texting = x;
}

fn takeText(p: *Opened) void {
    // Its bytes are there anyway, and say why if it can't be read
    const blob = (answered(&p.texting) orelse return) catch return;
    defer blob.owner.drop();
    if (isText(blob.bytes.slice(), false)) p.showText(blob.bytes.slice()) catch {};
}

fn showText(p: *Opened, all: []const u8) !void {
    const a = p.shared.a;
    const wide = if (isWide(all)) try fromWide(a, all[utf16_mark..]) else null;
    defer if (wide) |x| a.free(x);
    const text = wide orelse if (std.mem.startsWith(u8, all, utf8_mark)) all[utf8_mark.len..] else all;
    const ending = std.fs.path.extension(if (p.file()) |one| one.name else p.name.get());
    const editor = p.shared.api.editors().make(.{ .text = .from(text), .language = .from(if (ending.len > 0) ending[1..] else ""), .numbers = true, .readOnly = true });
    if (editor.table == null) return;
    editor.select(.{ .start = 0, .end = 0 });
    p.text = editor;
}

const utf8_mark = "\xEF\xBB\xBF";

const utf16_mark = 2;

fn fromWide(a: std.mem.Allocator, all: []const u8) ![]u8 {
    // Copied, as it can be at any address
    const letters = try a.alloc(u16, all.len / 2);
    defer a.free(letters);
    @memcpy(std.mem.sliceAsBytes(letters), all);
    return std.unicode.wtf16LeToWtf8Alloc(a, letters);
}

/// UTF-16, which says so in its first two bytes.
fn isWide(all: []const u8) bool {
    return all.len >= 2 and all.len % 2 == 0 and all[0] == 0xFF and all[1] == 0xFE;
}

/// Whether it's UTF-8 or UTF-16 text. The last letter of one that's `cut` can be partly there.
fn isText(all: []const u8, cut: bool) bool {
    if (isWide(all)) {
        for (0..all.len / 2) |i| {
            const c = std.mem.readInt(u16, all[i * 2 ..][0..2], .little);
            if (c < 0x80 and isControl(@intCast(c))) return false;
        }
        return true;
    }
    for (all) |c| if (isControl(c)) return false;
    var end = all.len;
    if (cut) {
        end = boundary(all, all.len - @min(all.len, 1));
        if (all.len - end >= (std.unicode.utf8ByteSequenceLength(all[end]) catch return false)) end = all.len;
    }
    return std.unicode.utf8ValidateSlice(all[0..end]);
}

fn isControl(c: u8) bool {
    return c < 0x20 and c != '\t' and c != '\r' and c != '\n' and c != 0x0C;
}

fn fail(p: *Opened, comptime what: []const u8, err: anyerror) void {
    _ = p.said.reset(.retain_capacity);
    p.problem.set(p.shared.a, units.say(p.said.allocator(), what ++ "{s}", .{p.shared.why(err)})) catch {};
}

fn again(p: *Opened) void {
    p.forget();
    p.problem.clear();
}

/// Its size, as far as it's known.
fn length(p: *const Opened) usize {
    return p.size orelse (p.start + p.bytes().len);
}

// Building

pub fn build(p: *Opened, a: std.mem.Allocator, in: Ui.View) !void {
    const ui = in.with(.{ .spacing = 0 }).column();
    if (p.items.problem.get().len > 0) {
        const row = ui.with(.{ .key = .from("no items"), .padding = 4, .spacing = 8 }).row();
        row.with(.{ .tone = .danger, .grow = 1 }).text(p.items.problem.get());
        row.with(.{ .size = .small }).button("Try again", .init(&p.items, Items.again));
    }
    if (!p.items.isListed()) return p.buildOne(a, in, ui);
    const parts = ui.with(.{ .key = .from("parts") }).sides(0.3);
    try p.items.build(parts.with(.{ .key = .from("list"), .spacing = 4 }).column(), .init(p, openItem));
    try p.buildOne(a, in, parts.with(.{ .key = .from("one"), .spacing = 0 }).column());
}

/// What's shown, without the list.
fn buildOne(p: *Opened, a: std.mem.Allocator, in: Ui.View, ui: Ui.View) !void {
    const tools = p.tabs(ui);
    if (!p.isHex()) {
        if (p.hasPicture()) {
            const row = tools.?;
            if (p.items.current()) |one| if (one.layers.len > 1)
                row.with(.{ .key = .from("layer"), .width = 110, .tip = .from("Which picture") }).choice("", one.layers, p.layer, .init(p, setLayer));
            try p.texture.build(a, ui, row);
            ui.with(.{ .key = .from("picture") }).canvas(0, .init(p, drawPicture));
        } else if (p.hasSound()) {
            try p.sound.build(a, ui, tools.?);
            ui.with(.{ .key = .from("sound") }).canvas(0, .init(p, drawSound));
        } else if (p.hasAnimation()) {
            try p.animation.build(a, ui, tools.?);
            ui.with(.{ .key = .from("animation") }).canvas(0, .init(p, drawAnimation));
        } else _ = ui.editor(p.text.?, 0);
        return O.inView(p, a, in, &.{.{ .does = .browse, .label = "Show in Assets" }});
    }
    const top = ui.with(.{ .key = .from("bytes' tools"), .spacing = 6 }).toolbar();
    top.with(.{ .key = .from("to"), .width = 190, .tip = .from("Like 0x1F0 or 496") }).field("Go to offset", p.to.get(), .init(p, setTo), .init(p, go), .none);
    top.with(.{ .key = .from("size"), .tone = .quiet, .grow = 1, .cut = true }).text(if (p.size) |n| units.say(a, "{s} ({s} bytes)", .{ units.size(a, n), units.count(a, n) }) else "");
    if (p.problem.get().len > 0) {
        const row = ui.with(.{ .key = .from("problem"), .padding = 4, .spacing = 8 }).row();
        row.with(.{ .tone = .danger, .grow = 1 }).text(p.problem.get());
        row.with(.{ .size = .small }).button("Try again", .init(p, again));
    }
    if (p.size == 0) ui.with(.{ .key = .from("none"), .padding = 8 }).row().with(.{ .tone = .quiet }).text("Empty.");
    ui.with(.{ .key = .from("bytes") }).canvas(0, .init(p, draw));

    const any = p.picked.first() != null;
    try O.inView(p, a, in, &.{
        .{ .does = .copy, .label = "Copy", .keys = p.shared.keys.panel.now.copy, .enabled = any, .tip = "Copies hex, or text if you clicked that side" },
        .{ .does = .copy_offset, .label = "Copy offset", .keys = p.shared.keys.panel.now.copyAddress, .enabled = any },
        .line,
        .{ .does = .browse, .label = "Show in Assets" },
    });
}

/// The ways to see it, for what's put after them. Null if there's only one.
fn tabs(p: *Opened, ui: Ui.View) ?Ui.View {
    const all = p.ways();
    if (all.len < 2) return null;
    const tools = ui.with(.{ .key = .from("tools"), .spacing = 6, .padding = 5 }).flow();
    var names: [3]skry.String = undefined;
    for (all, names[0..all.len]) |as, *name| name.* = .from(switch (as) {
        .best => if (p.hasPicture()) "Picture" else if (p.hasSound()) "Sound" else if (!p.hasAnimation()) "Text" else if (p.animation.isStill()) "Skeleton" else "Animation",
        .hex => "Hex",
        .whole => "Whole file",
    });
    const now = if (p.as == .best and p.isHex()) .hex else p.as;
    tools.with(.{ .key = .from("as") }).tabs(names[0..all.len], @intCast(std.mem.findScalar(As, all, now) orelse 0), .init(p, setAs));
    return tools;
}

fn ways(p: *const Opened) []const As {
    const all: []const As = if (p.file() != null) &.{ .best, .hex, .whole } else &.{ .best, .hex };
    return if (p.isShown() or p.text != null) all else all[1..];
}

fn drawPicture(p: *Opened, d: Ui.Draw, all: Vec2f) void {
    _ = p.said.reset(.retain_capacity);
    _ = p.texture.draw(p.said.allocator(), d, all);
}

fn drawSound(p: *Opened, d: Ui.Draw, all: Vec2f) void {
    _ = p.said.reset(.retain_capacity);
    p.sound.draw(p.said.allocator(), d, all);
}

fn drawAnimation(p: *Opened, d: Ui.Draw, all: Vec2f) void {
    _ = p.said.reset(.retain_capacity);
    p.animation.draw(p.said.allocator(), d, all);
}

fn draw(p: *Opened, d: Ui.Draw, all: Vec2f) void {
    _ = p.said.reset(.retain_capacity);
    const a = p.said.allocator();
    var code: Code = .of(d);
    const g: Grid = .of(code.char, all.x - Span.wide);
    cells.heads(code, a, all.x, g);
    const in: Vec2f = .{ .x = all.x, .y = @max(all.y - cells.head_h, 1) };
    code.d = d.within(.{ .x = 0, .y = cells.head_h }, in);
    p.per = g.per;
    p.rows = @trunc(@max(in.y / row_h, 1));
    p.setTop(p.top);
    const area = code.d.area(1, .{}, .{ .x = in.x - Span.wide, .y = in.y });
    const len = p.length();
    if (code.d.scrollbar(0, .{ .x = in.x - Span.wide, .y = 0 }, .{ .x = Span.wide, .y = in.y }, @floatFromInt(p.top), @floatFromInt(p.rows * g.per), @floatFromInt(len))) |to| p.setTop(@trunc(@max(to, 0)));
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
    if (!p.isHex()) return if (p.hasPicture()) p.inspectPicture(a, ui) else if (p.hasSound()) p.inspectSound(a, ui) else if (p.hasAnimation()) p.inspectAnimation(a, ui) else p.inspectText(a, ui);
    const first = p.picked.first() orelse return ui.with(.{ .tone = .quiet }).text("Select a byte to see its values.");
    const f: Facts = .init(ui, a, p.shared, null);
    const top = f.heading("At", units.say(a, "0x{X}", .{first}));
    const n = p.picked.last().? - first +| 1;
    if (n > 1) top.with(.{ .key = .from("count"), .tone = .soft }).text(units.say(a, "{s} bytes", .{units.count(a, n)}));
    const there = p.bytes();
    if (first < p.start or first - p.start >= there.len) return;
    const from = there[first - p.start ..];
    const as_numbers = f.head("numbers", "As numbers");
    for (numbers.rows) |row| {
        const room = as_numbers.room(row.label);
        for (row.fields, 0..) |field, i| {
            const text = numbers.say(field, from, a);
            const one = room.with(.{ .key = .from(std.mem.asBytes(&i)), .grow = 1 }).row();
            one.with(.{ .cut = true }).text(text);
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
    called(a, f, x);
    p.texture.inspect(a, f);
    p.putDetails(ui, x);
}

fn inspectSound(p: *Opened, a: std.mem.Allocator, ui: Ui.View) !void {
    const x = p.asset() orelse return;
    const f: Facts = .init(ui, a, p.shared, null);
    _ = if (p.items.current()) |one|
        f.heading(units.say(a, "A sound in {s}, from {s}", .{ ids.nameOf(a, x.ids.slice()), x.plugin.slice() }), try a.dupe(u8, one.name))
    else
        f.heading(units.say(a, "A sound, from {s}", .{x.plugin.slice()}), try a.dupe(u8, p.name.get()));
    called(a, f, x);
    p.sound.inspect(a, f);
    p.putDetails(ui, x);
}

fn inspectAnimation(p: *Opened, a: std.mem.Allocator, ui: Ui.View) !void {
    const x = p.asset() orelse return;
    const f: Facts = .init(ui, a, p.shared, null);
    const what = if (p.animation.isStill()) "A skeleton" else "An animation";
    _ = if (p.items.current()) |one|
        f.heading(units.say(a, "{s} in {s}, from {s}", .{ what, ids.nameOf(a, x.ids.slice()), x.plugin.slice() }), try a.dupe(u8, one.name))
    else
        f.heading(units.say(a, "{s}, from {s}", .{ what, x.plugin.slice() }), try a.dupe(u8, p.name.get()));
    called(a, f, x);
    p.animation.inspect(a, f);
    p.putDetails(ui, x);
}

fn inspectText(p: *Opened, a: std.mem.Allocator, ui: Ui.View) !void {
    const x = p.asset() orelse return;
    const f: Facts = .init(ui, a, p.shared, null);
    _ = if (p.file()) |one|
        f.heading(units.say(a, "Text in {s}, from {s}", .{ ids.nameOf(a, x.ids.slice()), x.plugin.slice() }), try a.dupe(u8, one.name))
    else
        f.heading(units.say(a, "Text, from {s}", .{x.plugin.slice()}), try a.dupe(u8, p.name.get()));
    called(a, f, x);
    f.say("Size", .plain, units.size(a, p.length()));
    p.putDetails(ui, x);
}

fn putDetails(p: *Opened, ui: Ui.View, x: W.Asset) void {
    p.shared.explore.putDetails(ui, x, ids.typeOf(x.type.slice(), x.ids.slice()), if (p.items.current()) |one| one.id() else 0);
}

fn called(a: std.mem.Allocator, f: Facts, x: W.Asset) void {
    const all = x.ids.slice();
    for (all) |id| f.say(ids.kindName(id.kind), .plain, ids.scoped(a, id));
    f.say("Type", .soft, ids.typeOf(x.type.slice(), all));
}

// Actions

fn setAs(p: *Opened, to: u32) void {
    const all = p.ways();
    if (to < all.len) p.as = all[to];
}

fn setLayer(p: *Opened, to: u32) void {
    p.layer = to;
    if (p.items.current()) |one| p.showOne(one);
}

/// Opens it in its own document, by its row's key.
fn openItem(p: *Opened, key: u64) void {
    p.shared.asset = .{ .number = p.number, .in = .opened, .item = key -% 1 };
}

fn setTo(p: *Opened, text: []const u8) void {
    p.to.set(p.shared.a, text) catch {};
}

fn go(p: *Opened, text: []const u8) void {
    p.setTo(text);
    const at = offsetIn(text) orelse return p.problem.set(p.shared.a, "Not a valid offset. Try something like 0x1F0 or 496") catch {};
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
            const reader = p.reader orelse return;
            if (p.copying) |x| x.drop();
            const x = reader.readAsync(first, n);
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
    const blob = try (answered(&p.copying) orelse return);
    defer blob.owner.drop();
    var out: std.Io.Writer.Allocating = .init(p.shared.a);
    defer out.deinit();
    if (p.copies_text) {
        for (blob.bytes.slice()) |one| try out.writer.writeByte(if (std.ascii.isPrint(one)) one else '.');
    } else try bytes_.write(&out.writer, blob.bytes.slice());
    p.shared.copy(out.written());
}

const tests = struct {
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

    test isText {
        try testing.expect(isText("<a b=\"1\">\r\n\t\xC3\xA9</a>", false));
        try testing.expect(isText("\xFF\xFEa\x00\n\x00", false));
        // Cut in the middle of a letter
        try testing.expect(isText("a\xC3", true));
        try testing.expect(isText("a\xC3\xA9", true));
        try testing.expect(!isText("a\xC3", false));
        for ([_][]const u8{ "DDS \x00", "a\x01", "\x89PNG", "\xFF\xFE\x01\x00" }) |x| try testing.expect(!isText(x, false));
    }

    test offsetIn {
        for ([_][]const u8{ "0x1F0", " 496 ", "1F0" }, [_]?usize{ 496, 496, null }) |text, at| try testing.expectEqual(at, offsetIn(text));
    }
};

test {
    _ = tests;
}
