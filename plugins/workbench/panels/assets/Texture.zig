//! Shows an asset's picture or one of the game's textures: channels, levels, zoom, pan and the pixel under the mouse.

const std = @import("std");
const lib_view = @import("lib_view");
const rt = @import("skry_rt_zig");
const disk = @import("../../disk.zig");
const units = @import("../../units.zig");
const Facts = @import("../../places/Facts.zig");
const Ghost = @import("../../Ghost.zig");
const Shared = @import("../../Shared.zig");
const Text = lib_view.Text;
const Ui = @import("wraith_ui").Wraith.Ui;
const Vec2f = @import("wraith_math").Wraith.Math.Vec2f;
const Gpu = @import("wraith_gpu").Wraith.Gpu;
const wraith = @import("wraith");
const W = wraith.Wraith;
const skry = wraith.skry;
const press = lib_view.handlers.press;

const Texture = @This();

const io = @import("shared_builtin").io;
const min_zoom = 1.0 / 64.0;
const max_zoom = 64;

/// The size of the checkerboard behind transparent parts, in texels.
const checker = 8;
const most_checks = 4000;
const status_h = 22;

/// How long the last of the game's textures stays while the next one's drawn.
const last_ns = 150 * std.time.ns_per_ms;

/// The game's textures are read as it draws, which it may not be doing.
const read_within: std.Io.Timeout = .{ .duration = .{ .raw = .fromMilliseconds(5000), .clock = .awake } };

shared: *Shared,
group: W.TaskGroup,

/// The file name to export.
name: Text = .{},

/// Over what the task and the panel both have.
lock: std.Io.Mutex = .init,

/// What to show, and what was last tried.
wanted: Want = .{},
tried: Want = .{},
working: bool = false,
exporting: ?Export = null,

/// The asset's images: the original level with smaller ones made from it, and the displayed ones. `has` says which exist.
image: W.Image = .none,
level: W.Image = .none,
picture: Ui.Picture = .none,
has: Want = .{},

/// What `picture` is of, which is made some time after `level`.
shown: Want = .{},

/// One of the game's textures, instead of an asset. Only an export reads it back.
view: W.TextureView = .none,
source: Source = undefined,

/// `view` has been there, and its range has.
is_seen: bool = false,
is_ranged: bool = false,

/// Shown until `view` is there.
last: ?struct { view: W.TextureView, look: W.ImageEdit, since: u64 } = null,

/// `level` was made without alpha, which its smaller ones are weighted by.
is_solid: bool = false,

ranges: Ranges = @splat(.{ 0, 0 }),

/// Why it couldn't be read, else empty.
problem: Text = .{},

/// How the last export went, and where that is if it did.
told: Text = .{},
saved: Text = .{},

/// Screen pixels per texel, or 0 to fit it.
zoom: f32 = 0,

/// The offset of its center from the view's center.
pan: Vec2f = .zero,

was: Vec2f = .zero,

/// Where it was pressed, until it's released.
down: ?Vec2f = null,

filter: Filter = .auto,

const Filter = enum(u32) { auto, nearest, smooth };

const Read = @TypeOf(@as(W.Graphics, undefined).capture(false));

/// What an export of `view` reads.
pub const Source = union(enum) {
    texture: u64,

    /// Of the frame that's stopped on, by its number.
    after: struct { number: u32, pass: u32, handle: u64 },
    frame: u32,

    /// Null once its frame's gone.
    fn read(s: Source, shared: *Shared) ?Read {
        const number = switch (s) {
            .texture => |x| return shared.api.graphics().read(.{ .handle = x, .seen = true }),
            .after => |x| x.number,
            .frame => |x| x,
        };
        const t = &shared.rendering.taken;
        const frame = (if (t.number == number) t.frame else null) orelse return null;
        return if (s == .after) frame.readAfter(s.after.pass, s.after.handle) else frame.read();
    }
};

/// As it was when it was asked for.
const Export = struct {
    as: W.ImageFile,

    /// Of `view`, else it's the asset's.
    read: ?Read,
    look: W.ImageEdit,
    level: u32,
    name: []const u8,

    fn drop(e: Export, a: std.mem.Allocator) void {
        if (e.read) |x| x.drop();
        a.free(e.name);
    }
};

/// The least and most of each channel.
const Ranges = [4][2]f32;

const Want = struct {
    number: u32 = 0,

    /// For one of several in it, from `Assets.open`.
    item: u64 = 0,

    layer: u32 = 0,

    /// How many times it's been asked for, 0 for not yet.
    turn: u32 = 0,
    level: u32 = 0,

    /// But for its level.
    look: W.ImageEdit = .{},

    fn isSame(w: Want, o: Want) bool {
        return w.number == o.number and w.item == o.item and w.layer == o.layer and w.turn == o.turn;
    }
};

pub fn init(shared: *Shared) Texture {
    return .{ .shared = shared, .group = shared.api.tasks().group() };
}

pub fn deinit(t: *Texture) void {
    // Waits for running reads
    t.group.drop();
    if (t.exporting) |x| x.drop(t.shared.a);
    t.dropViews();
    inline for (.{ &t.image, &t.level, &t.picture }) |x| x.drop();
    inline for (.{ &t.name, &t.problem, &t.told, &t.saved }) |text| text.deinit();
}

fn dropViews(t: *Texture) void {
    t.view.drop();
    t.view = .none;
    if (t.last) |x| x.view.drop();
    t.last = null;
}

pub fn show(t: *Texture, number: u32, item: u64, layer: u32, name: []const u8) void {
    t.ask(.{ .number = number, .item = item, .layer = layer }, name);
}

/// Shows `view`, which is its from here. `source` is the same one.
pub fn showView(t: *Texture, view: W.TextureView, source: Source, alpha: bool, is_flipped: bool, name: []const u8) void {
    t.lock.lockUncancelable(io);
    defer t.lock.unlock(io);
    t.name.set(t.shared.a, name) catch t.name.clear();
    if (t.is_seen and view.table != null) {
        if (t.last) |x| x.view.drop();
        t.last = .{ .view = t.view, .look = t.lookOf(), .since = units.nanos(t.shared.api) };
    } else t.view.drop();
    t.view = view;
    t.source = source;
    t.is_seen = false;
    t.is_ranged = false;
    t.wanted.level = 0;
    t.wanted.look = .{ .alpha = alpha, .isFlipped = is_flipped, .isClipped = t.shared.clips_textures };
    t.problem.clear();
    if (view.table == null) t.problem.set(t.shared.a, "There's no picture of it.") catch {};
}

/// Lets go of what `showView` was given.
pub fn forget(t: *Texture) void {
    t.lock.lockUncancelable(io);
    defer t.lock.unlock(io);
    t.dropViews();
    t.is_seen = false;
    t.problem.clear();
}

/// `wanted`'s, with its level.
fn lookOf(t: *const Texture) W.ImageEdit {
    var look = t.wanted.look;
    look.level = .from(t.wanted.level);
    return look;
}

fn ask(t: *Texture, what: Want, name: []const u8) void {
    t.lock.lockUncancelable(io);
    defer t.lock.unlock(io);
    t.name.set(t.shared.a, name) catch t.name.clear();
    const turn = t.wanted.turn +% 1;
    t.wanted = what;
    t.wanted.turn = turn;
    t.wanted.look.isFlipped = t.shared.flips_textures;
    t.wanted.look.isClipped = t.shared.clips_textures;
    t.start();
}

/// Under `lock`.
fn start(t: *Texture) void {
    if (t.isDone()) return;
    if (!t.working and t.group.table != null) t.working = t.group.start(.init(t, work));
}

/// Whether its task has nothing to do. A view only has exports. Under `lock`.
fn isDone(t: *const Texture) bool {
    return t.exporting == null and (t.view.table != null or t.wanted.turn == 0 or std.meta.eql(t.wanted, t.tried));
}

fn again(t: *Texture) void {
    t.lock.lockUncancelable(io);
    defer t.lock.unlock(io);
    t.wanted.turn +%= 1;
    t.start();
}

// In its task

fn work(t: *Texture) void {
    t.shared.api.tasks().blocking(.init(t, run));
}

fn run(t: *Texture) void {
    while (true) {
        const want, const as = next: {
            t.lock.lockUncancelable(io);
            defer t.lock.unlock(io);
            if (t.isDone()) {
                t.working = false;
                return;
            }
            const as = t.exporting;
            t.exporting = null;
            break :next .{ t.wanted, as };
        };
        if (as) |x| {
            defer t.shared.a.free(x.name);
            t.save(x) catch |err| t.fail(&t.told, err);
            continue;
        }
        const made = t.make(want);
        t.lock.lockUncancelable(io);
        t.tried = want;
        t.problem.clear();
        t.lock.unlock(io);
        made catch |err| {
            t.fail(&t.problem, err);
            // It's showing another one's
            if (!want.isSame(t.shown)) inline for (.{ &t.picture, &t.level, &t.image }) |x| t.put(x, .none);
        };
    }
}

fn fail(t: *Texture, to: *Text, err: anyerror) void {
    const why = t.shared.why(err);
    t.lock.lockUncancelable(io);
    defer t.lock.unlock(io);
    to.set(t.shared.a, why) catch {};
}

/// Only this task changes what there is, so it reads that with no lock.
fn make(t: *Texture, want: Want) !void {
    const fresh = t.image.table == null or !want.isSame(t.has);
    if (fresh) {
        t.put(&t.image, try rt.await(io, t.shared.api.assets().pictureAsync(want.number, want.item, want.layer)));
    }
    if (fresh or t.level.table == null or want.level != t.has.level or t.is_solid == want.look.alpha) {
        const one = try t.image.edited(.{ .level = .from(want.level) });
        defer one.drop();
        const ranges = rangesOf(one);
        const base = if (want.look.alpha) one else try one.edited(.{ .alpha = false });
        defer if (!want.look.alpha) base.drop();
        // Only once, as shading it again reuses the memory
        const level = try base.withLevels();
        t.is_solid = !want.look.alpha;
        t.put(&t.level, level);
        t.lock.lockUncancelable(io);
        defer t.lock.unlock(io);
        t.ranges = ranges;
        // All of it would be invisible
        if (fresh and ranges[3][1] == 0 and want.isSame(t.wanted)) t.wanted.look.alpha = false;
        t.has = .{ .number = want.number, .item = want.item, .layer = want.layer, .turn = want.turn, .level = want.level };
    }
    if (t.isStale(want)) return;
    const shaded = try t.level.edited(want.look);
    defer shaded.drop();
    if (t.isStale(want)) return;
    const picture = try shaded.picture();
    if (t.isStale(want)) return picture.drop();
    // Together, so the old one's never taken for it
    const old = old: {
        t.lock.lockUncancelable(io);
        defer t.lock.unlock(io);
        defer t.picture = picture;
        t.has.look = want.look;
        t.shown = want;
        break :old t.picture;
    };
    old.drop();
}

/// The options changed since it was made. Ignores exposure, as it's dragged.
fn isStale(t: *Texture, want: Want) bool {
    t.lock.lockUncancelable(io);
    defer t.lock.unlock(io);
    return isOutdated(want, t.wanted);
}

fn isOutdated(want: Want, now: Want) bool {
    var same = now;
    same.look.exposure = want.look.exposure;
    return !std.meta.eql(want, same);
}

fn put(t: *Texture, to: anytype, x: @TypeOf(to.*)) void {
    t.lock.lockUncancelable(io);
    const old = to.*;
    to.* = x;
    t.lock.unlock(io);
    old.drop();
}

fn rangesOf(image: W.Image) Ranges {
    const pixels = image.pixels();
    const info = image.info();
    // Skips its smaller levels
    const n = @as(usize, info.size.width) * info.size.height;
    return switch (info.format) {
        .r8g8b8a8_unorm => rangesIn([4]u8, @ptrCast(pixels[0 .. n * 4]), 255),
        .r32g32b32a32_sfloat => rangesIn([4]f32, @ptrCast(@alignCast(pixels[0 .. n * 16])), 1),
        else => rangesIn([4]f16, @ptrCast(@alignCast(pixels[0 .. n * 8])), 1),
    };
}

fn rangesIn(comptime P: type, pixels: []const P, whole: f32) Ranges {
    if (pixels.len == 0) return @splat(.{ 0, 0 });
    var least = pixels[0];
    var most = pixels[0];
    for (pixels) |p| for (p, &least, &most) |v, *l, *m| {
        l.* = @min(l.*, v);
        m.* = @max(m.*, v);
    };
    var out: Ranges = undefined;
    for (&out, least, most) |*o, l, m| o.* = .{ floatOf(l) / whole, floatOf(m) / whole };
    return out;
}

fn floatOf(v: anytype) f32 {
    return if (@TypeOf(v) == u8) @floatFromInt(v) else v;
}

/// A DDS gets everything unchanged. Other formats get the shown level with its channels, flip and exposure.
fn save(t: *Texture, x: Export) !void {
    const as = x.as;
    const whole = as == .dds;
    const read: W.Image = if (x.read) |r| try rt.awaitFor(io, r, read_within) else .none;
    defer read.drop();
    const from = if (x.read != null) read else if (whole) t.image else t.level;
    if (from.table == null) return;
    var look = x.look;
    look.exposure = 0;
    if (as != .png) look.isClipped = false;
    // An asset's `level` is only that one
    look.level = .from(if (x.read != null) x.level else 0);
    const image = if (whole) from else try from.edited(look);
    defer if (!whole) image.drop();
    const file = try image.encode(as);
    defer file.owner.drop();

    var arena: std.heap.ArenaAllocator = .init(t.shared.a);
    defer arena.deinit();
    const a = arena.allocator();
    const level = if (whole or x.level == 0) "" else try std.fmt.allocPrint(a, "_mip{d}", .{x.level});
    const path = try std.fmt.allocPrint(a, "Wraith/Textures/{s}{s}.{s}", .{ std.fs.path.stem(x.name), level, @tagName(as) });
    const files = t.shared.api.files();
    try files.write(.pictures, path, file.bytes.slice());
    const full = try a.dupe(u8, (try files.fullPath(.pictures, path)));
    t.lock.lockUncancelable(io);
    defer t.lock.unlock(io);
    try t.saved.set(t.shared.a, full);
    try t.told.set(t.shared.a, try std.fmt.allocPrint(a, "Saved as {s}", .{full}));
}

// Building

/// Its own tools go after the ones in `tools`.
pub fn build(t: *Texture, a: std.mem.Allocator, ui: Ui.View, tools: Ui.View) !void {
    t.lock.lockUncancelable(io);
    defer t.lock.unlock(io);
    const look = t.wanted.look;
    tools.with(.{ .key = .from("fit"), .size = .small, .on = t.zoom == 0, .tip = .from("All") }).button("Fit", .init(t, fit));
    tools.with(.{ .key = .from("one"), .size = .small, .on = t.zoom == 1, .tip = .from("Actual size") }).button("1:1", .init(t, oneToOne));
    for ([_][]const u8{ "R", "G", "B", "A" }, [_]bool{ look.red, look.green, look.blue, look.alpha }, 0..) |label, on, i|
        tools.with(.{ .key = .from(label), .size = .small, .on = on, .tip = .from(if (i == 3) "Alpha" else "Shows one channel in grey") }).button(label, try press(a, flipChannel, .{ t, i }));
    if (t.sizeOf()) |info| {
        const levels = try a.alloc(skry.String, info.levels);
        for (levels, 0..) |*to, i| to.* = .from(units.say(a, "Mip {d}: {d} x {d}", .{ i, side(info.size.width, i), side(info.size.height, i) }));
        tools.with(.{ .key = .from("level"), .width = 200 }).choice("", @as([]const skry.String, levels), @min(t.wanted.level, info.levels - 1), .init(t, setLevel));
        const menu = tools.with(.{ .key = .from("export"), .size = .small }).menu("Export");
        for ([_]W.ImageFile{ .png, .exr, .dds }, [_][]const u8{ "PNG", "EXR", "DDS" }, [_][]const u8{ "Current mip and channels in 8 bits, tone mapped if that's on", "Current mip and channels in full HDR", "The whole texture with every mip" }) |as, label, tip|
            menu.with(.{ .tip = .from(tip) }).command(label, &.{}, try press(a, exportAs, .{ t, as }));
    }

    const sheet = tools.with(.{ .key = .from("view"), .size = .small, .on = look.exposure != 0 or look.isFlipped or look.isStretched or look.isClipped or t.filter != .auto, .tip = .from("Display") }).popup("View", 320);
    sheet.with(.{ .tip = .from("Filtering. Auto is sharp zoomed in and smooth zoomed out") }).choice("Filter", &[_]skry.String{ .from("Auto"), .from("Nearest"), .from("Smooth") }, @backingInt(t.filter), .init(t, setFilter));
    const exposure = sheet.with(.{ .key = .from("exposure"), .spacing = 6 }).row();
    exposure.with(.{ .grow = 1, .tip = .from("Exposure in stops") }).slider("Exposure", look.exposure, .{ .min = -8, .max = 8, .step = 0.1 }, .init(t, setExposure));
    exposure.with(.{ .size = .small, .enabled = look.exposure != 0, .tip = .from("Reset") }).button("0", .init(t, resetExposure));
    sheet.with(.{ .tip = .from("The least is black and the most is white") }).toggle("Stretch brightness", look.isStretched, .init(t, setStretched));
    sheet.with(.{ .tip = .from("Dims HDR so its highlights fit. Off, all above 1 is white") }).toggle("Tone mapping", !look.isClipped, .init(t, setToneMapped));
    sheet.with(.{ .tip = .from("For games that store it inverted") }).toggle("Flip vertically", look.isFlipped, .init(t, setFlipped));
    if (t.view.table == null) sheet.with(.{ .tip = .from("Read it from the game again") }).button("Reload", .init(t, again));

    const problem = t.whyNot();
    if (problem.len > 0) {
        const row = ui.with(.{ .key = .from("problem"), .padding = 4 }).row();
        row.with(.{ .tone = .danger, .grow = 1 }).text(try a.dupe(u8, problem));
    }
    if (t.told.get().len > 0) {
        const row = ui.with(.{ .key = .from("told"), .padding = 4, .spacing = 8 }).row();
        row.with(.{ .tone = .soft, .grow = 1, .cut = true }).text(try a.dupe(u8, t.told.get()));
        if (t.saved.get().len > 0) row.with(.{ .size = .small }).button("Show", .init(t, showSaved));
        row.with(.{ .size = .small, .icon = .from("x"), .tone = .quiet }).button("", .init(t, hideTold));
    }
}

const Sizes = struct { size: @FieldType(W.ViewInfo, "size"), levels: u32 };

/// Of its first level. Null until there's one.
fn sizeOf(t: *const Texture) ?Sizes {
    if (t.view.table != null) {
        const info = t.view.info() orelse return null;
        return .{ .size = info.size, .levels = info.levels };
    }
    if (t.image.table == null) return null;
    const info = t.image.info();
    return .{ .size = info.size, .levels = info.levels };
}

fn whyNot(t: *const Texture) []const u8 {
    return if (t.view.table != null) t.view.problem() else t.problem.get();
}

fn side(of: u32, level: usize) u32 {
    return @max(std.math.shr(u32, of, level), 1);
}

/// Where it was drawn, and where on it was clicked, from 0 to 1.
pub const Drawn = struct { at: Vec2f, size: Vec2f, clicked: ?Vec2f };

/// Allocates in `a`, until it's drawn. Null if there's nothing to draw yet.
pub fn draw(t: *Texture, a: std.mem.Allocator, given: Ui.Draw, all: Vec2f) ?Drawn {
    t.lock.lockUncancelable(io);
    defer t.lock.unlock(io);
    const colors = given.colors();
    const room: Vec2f = .{ .x = all.x, .y = all.y - status_h };
    const style: Ui.TextStyle = .{ .font = .code, .size = 12, .color = colors.dim, .room = all.x - 16, .fit = .cut };
    const says: Vec2f = .{ .x = 8, .y = room.y + 4 };
    const busy = t.working;
    // A view's task only exports
    const doing: [2][]const u8 = if (t.view.table != null) .{ ", exporting...", "   Exporting..." } else .{ ", updating...", "   Updating..." };
    if (room.x < 8 or room.y < 8) return null;
    const d = given.within(.zero, room);
    const on: On = (if (t.view.table != null) t.viewed(d) else t.pictured()) orelse {
        // Its problem's above it
        if (t.whyNot().len == 0 and (busy or t.view.table != null)) Ghost.draw(t.shared, given, all, units.say(a, "Opening {s}", .{t.name.get()}));
        return null;
    };
    const look = on.look;
    const size: Vec2f = .{ .x = @floatFromInt(on.wide), .y = @floatFromInt(on.high) };
    var scale = if (t.zoom > 0) t.zoom else @max(@min(room.x / size.x, room.y / size.y), min_zoom);

    const area = d.area(1, .zero, room);
    if (area.held and !area.pressed) t.pan = t.pan.add(area.at.sub(t.was));
    t.was = area.at;
    var released: ?Vec2f = null;
    if (area.pressed) t.down = area.at;
    if (!area.held) if (t.down) |from| {
        t.down = null;
        // It moved the picture if not
        if (@abs(area.at.x - from.x) + @abs(area.at.y - from.y) < 4) released = area.at;
    };
    const middle = room.scale(0.5);
    if (area.over and area.wheel != 0) {
        const to = std.math.clamp(scale * std.math.pow(f32, 1.25, -area.wheel), min_zoom, max_zoom);
        t.pan = zoomed(t.pan, area.at.sub(middle), to / scale);
        t.zoom = to;
        scale = to;
    }
    const drawn = size.scale(scale);
    const from = middle.add(t.pan).sub(drawn.scale(0.5));

    d.rect(.zero, room, d.colors().well, 0, 0);
    const colours = @as(u32, @intFromBool(look.red)) + @intFromBool(look.green) + @intFromBool(look.blue);
    if (look.alpha and colours > 0 and on.isSeeThrough(t)) checks(a, d, from, drawn, room, scale);
    const sharp = switch (t.filter) {
        .auto => scale >= 1,
        .nearest => true,
        .smooth => false,
    };
    if (on.view) |x| x.draw(d, from, drawn, look, sharp) else d.picture(t.picture, from, drawn, 0xFFFFFFFF, sharp);

    const drawn_at: Drawn = .{ .at = from, .size = drawn, .clicked = if (released) |x| partOf(x, from, drawn) else null };

    const at = area.at.sub(from).scale(1 / scale);
    if (!area.over or at.x < 0 or at.y < 0 or at.x >= size.x or at.y >= size.y) {
        _ = given.text(says, units.say(a, "{d} x {d}, {d:.0}%{s}", .{ on.wide, on.high, scale * 100, if (busy) doing[0] else "" }), style);
        return drawn_at;
    }
    const x: u32 = @trunc(at.x);
    const down: u32 = @trunc(at.y);
    const y = if (look.isFlipped) on.high - 1 - down else down;
    const p = if (on.view) |v| read: {
        const p = v.pixel(x, y) orelse {
            _ = given.text(says, units.say(a, "{d}, {d}", .{ x, y }), style);
            return drawn_at;
        };
        break :read [4]f32{ p.x, p.y, p.z, p.w };
    } else pixelAt(t.level, t.level.info(), @as(usize, y) * on.wide + x);
    _ = given.text(says, units.say(a, "{d}, {d}   R {d:.3}  G {d:.3}  B {d:.3}  A {d:.3}{s}", .{ x, y, p[0], p[1], p[2], p[3], if (busy) doing[1] else "" }), style);
    return drawn_at;
}

/// What's drawn, and the size of its level.
const On = struct {
    /// Null for the asset's.
    view: ?W.TextureView,
    look: W.ImageEdit,
    wide: u32,
    high: u32,

    fn isSeeThrough(on: On, t: *const Texture) bool {
        const view = on.view orelse return t.ranges[3][0] < 1;
        return (view.range() orelse return false).least.w < 1;
    }
};

fn pictured(t: *const Texture) ?On {
    if (t.picture.table == null or t.level.table == null) return null;
    if (t.working and !t.wanted.isSame(t.shown)) return null;
    const size = t.level.info().size;
    return .{ .view = null, .look = t.has.look, .wide = size.width, .high = size.height };
}

/// The last one for a moment, so going through many doesn't flash. Null while there's neither.
fn viewed(t: *Texture, d: Ui.Draw) ?On {
    if (t.view.info()) |info| {
        if (!t.is_seen) {
            t.is_seen = true;
            t.wanted.look.isStretched = info.data;
            if (t.last) |x| x.view.drop();
            t.last = null;
        }
        if (!t.is_ranged) if (t.view.range()) |range| {
            t.is_ranged = true;
            // All of it would be invisible
            if (range.most.w == 0) t.wanted.look.alpha = false;
        };
        return onOf(t.view, info, t.lookOf());
    }
    // Drawing it is what asks for it
    t.view.draw(d, .zero, .{ .x = 1, .y = 1 }, t.lookOf(), true);
    const x = t.last orelse return null;
    if (units.nanos(t.shared.api) -| x.since > last_ns) {
        x.view.drop();
        t.last = null;
        return null;
    }
    return onOf(x.view, x.view.info() orelse return null, x.look);
}

fn onOf(view: W.TextureView, info: W.ViewInfo, look: W.ImageEdit) On {
    const level = @min(look.level.get() orelse 0, info.levels -| 1);
    return .{ .view = view, .look = look, .wide = side(info.size.width, level), .high = side(info.size.height, level) };
}

/// Where `x` is on what's drawn at `from`, from 0 to 1. Null if it's off it.
pub fn partOf(x: Vec2f, from: Vec2f, size: Vec2f) ?Vec2f {
    const at: Vec2f = .{ .x = (x.x - from.x) / size.x, .y = (x.y - from.y) / size.y };
    return if (at.x >= 0 and at.y >= 0 and at.x < 1 and at.y < 1) at else null;
}

/// The new center when zooming by `by`, keeping what's at `at` in place.
fn zoomed(pan: Vec2f, at: Vec2f, by: f32) Vec2f {
    return at.sub(at.sub(pan).scale(by));
}

fn pixelAt(image: W.Image, info: W.ImageInfo, i: usize) [4]f32 {
    const pixels = image.pixels();
    var out: [4]f32 = undefined;
    switch (info.format) {
        .r8g8b8a8_unorm => for (&out, pixels[i * 4 ..][0..4]) |*o, v| {
            o.* = @as(f32, @floatFromInt(v)) / 255;
        },
        .r32g32b32a32_sfloat => out = @bitCast(pixels[i * 16 ..][0..16].*),
        else => for (&out, @as([4]f16, @bitCast(pixels[i * 8 ..][0..8].*))) |*o, v| {
            o.* = v;
        },
    }
    return out;
}

/// The visible part of a checkerboard under it, with bigger squares if there'd be too many.
fn checks(a: std.mem.Allocator, d: Ui.Draw, from: Vec2f, size: Vec2f, room: Vec2f, scale: f32) void {
    const left = @max(from.x, 0);
    const top = @max(from.y, 0);
    const right = @min(from.x + size.x, room.x);
    const bottom = @min(from.y + size.y, room.y);
    if (right <= left or bottom <= top) return;
    d.rect(.{ .x = left, .y = top }, .{ .x = right - left, .y = bottom - top }, 0x4D4D4DFF, 0, 0);
    var s = checker * scale;
    while ((right - left) / s * ((bottom - top) / s) > most_checks) s *= 2;
    var corners: std.ArrayList(Ui.DrawVertex) = .empty;
    var indices: std.ArrayList(u32) = .empty;
    var row: i32 = @trunc((top - from.y) / s);
    while (from.y + @as(f32, @floatFromInt(row)) * s < bottom) : (row += 1) {
        var column: i32 = @trunc((left - from.x) / s);
        if (@mod(row + column, 2) == 0) column += 1;
        while (from.x + @as(f32, @floatFromInt(column)) * s < right) : (column += 2) {
            const x = from.x + @as(f32, @floatFromInt(column)) * s;
            const y = from.y + @as(f32, @floatFromInt(row)) * s;
            const x0 = @max(x, left);
            const y0 = @max(y, top);
            const x1 = @min(x + s, right);
            const y1 = @min(y + s, bottom);
            const first: u32 = @intCast(corners.items.len);
            for ([_]Vec2f{ .{ .x = x0, .y = y0 }, .{ .x = x1, .y = y0 }, .{ .x = x1, .y = y1 }, .{ .x = x0, .y = y1 } }) |at| corners.append(a, .{ .at = at, .color = 0x737373FF }) catch return;
            for ([_]u32{ 0, 1, 2, 0, 2, 3 }) |i| indices.append(a, first + i) catch return;
        }
    }
    d.mesh(@as([]const Ui.DrawVertex, corners.items), @as([]const u32, indices.items));
}

/// What it is, for the Inspector.
pub fn inspect(t: *Texture, a: std.mem.Allocator, f: Facts) void {
    t.lock.lockUncancelable(io);
    defer t.lock.unlock(io);
    const info = t.sizeOf() orelse return;
    const is = f.head("picture", "Picture");
    is.say("Size", .plain, units.say(a, "{d} x {d}", .{ info.size.width, info.size.height }));
    const is_view = t.view.table != null;
    const format: ?Gpu.Format = if (is_view) (if (t.view.info()) |x| x.format.get() else null) else t.image.info().format;
    if (format) |x| is.say("Format", .plain, formatName(a, x));
    is.say("Mips", .plain, units.count(a, info.levels));
    if (!is_view) is.say("In memory", .plain, units.size(a, t.image.pixels().len));
    if (format) |x| is.say("sRGB", .plain, if (isSrgb(x)) "yes" else "no");
    const ranges: Ranges = if (is_view) ranges: {
        const x = t.view.range() orelse return;
        break :ranges .{ .{ x.least.x, x.most.x }, .{ x.least.y, x.most.y }, .{ x.least.z, x.most.z }, .{ x.least.w, x.most.w } };
    } else if (t.level.table != null) t.ranges else return;
    is.say("See-through", .plain, if (ranges[3][0] < 1) "yes" else "no");
    const r = f.head("ranges", units.say(a, "What's in mip {d}", .{@min(if (is_view) t.wanted.level else t.has.level, info.levels -| 1)}));
    for ([_][]const u8{ "Red", "Green", "Blue", "Alpha" }, ranges) |label, range| r.say(label, .plain, if (range[0] == range[1]) units.say(a, "{d:.3}", .{range[0]}) else units.say(a, "{d:.3} to {d:.3}", .{ range[0], range[1] }));
}

fn isSrgb(format: Gpu.Format) bool {
    return std.mem.endsWith(u8, std.enums.tagName(Gpu.Format, format) orelse "", "_srgb");
}

/// Like `BC7 sRGB`.
fn formatName(a: std.mem.Allocator, format: Gpu.Format) []const u8 {
    const name = std.enums.tagName(Gpu.Format, format) orelse return units.say(a, "format {d}", .{@backingInt(format)});
    var out: std.ArrayList(u8) = .empty;
    var parts = std.mem.splitScalar(u8, name, '_');
    while (parts.next()) |part| {
        if (out.items.len > 0) out.append(a, ' ') catch return name;
        if (std.mem.eql(u8, part, "srgb")) {
            out.appendSlice(a, "sRGB") catch return name;
        } else for (part) |c| out.append(a, std.ascii.toUpper(c)) catch return name;
    }
    return out.items;
}

// Actions

fn fit(t: *Texture) void {
    t.zoom = 0;
    t.pan = .zero;
}

fn oneToOne(t: *Texture) void {
    t.zoom = 1;
    t.pan = .zero;
}

fn setFilter(t: *Texture, to: u32) void {
    t.filter = @fromBackingInt(@min(to, 2));
}

fn flipChannel(t: *Texture, i: usize) void {
    t.lock.lockUncancelable(io);
    defer t.lock.unlock(io);
    const look = &t.wanted.look;
    const all: [4]*bool = .{ &look.red, &look.green, &look.blue, &look.alpha };
    const on = all[i];
    on.* = !on.*;
    t.start();
}

fn setStretched(t: *Texture, on: bool) void {
    t.lock.lockUncancelable(io);
    defer t.lock.unlock(io);
    t.wanted.look.isStretched = on;
    t.start();
}

fn setToneMapped(t: *Texture, on: bool) void {
    t.lock.lockUncancelable(io);
    defer t.lock.unlock(io);
    t.wanted.look.isClipped = !on;
    // The next ones opened are the same
    t.shared.clips_textures = !on;
    t.start();
}

fn setFlipped(t: *Texture, on: bool) void {
    t.lock.lockUncancelable(io);
    defer t.lock.unlock(io);
    t.wanted.look.isFlipped = on;
    // The next ones opened are the same way up
    t.shared.flips_textures = on;
    t.start();
}

fn setExposure(t: *Texture, to: f64) void {
    t.lock.lockUncancelable(io);
    defer t.lock.unlock(io);
    t.wanted.look.exposure = @floatCast(to);
    t.start();
}

fn resetExposure(t: *Texture) void {
    t.setExposure(0);
}

fn setLevel(t: *Texture, to: u32) void {
    t.lock.lockUncancelable(io);
    defer t.lock.unlock(io);
    t.wanted.level = to;
    t.start();
}

fn exportAs(t: *Texture, as: W.ImageFile) void {
    t.lock.lockUncancelable(io);
    defer t.lock.unlock(io);
    t.told.clear();
    t.saved.clear();
    const read = if (t.view.table != null) t.source.read(t.shared) orelse {
        t.told.set(t.shared.a, "Its frame's gone.") catch {};
        return;
    } else null;
    const name = t.shared.a.dupe(u8, t.name.get()) catch {
        if (read) |x| x.drop();
        t.told.set(t.shared.a, "Out of memory.") catch {};
        return;
    };
    if (t.exporting) |x| x.drop(t.shared.a);
    t.exporting = if (read != null)
        .{ .as = as, .read = read, .look = t.wanted.look, .level = t.wanted.level, .name = name }
    else
        .{ .as = as, .read = null, .look = t.has.look, .level = t.has.level, .name = name };
    t.start();
}

fn showSaved(t: *Texture) void {
    disk.show(t.shared.api.files(), t.saved.get()) catch |err| std.log.err("can't show {s}: {s}", .{ t.saved.get(), t.shared.why(err) });
}

fn hideTold(t: *Texture) void {
    t.lock.lockUncancelable(io);
    defer t.lock.unlock(io);
    t.told.clear();
    t.saved.clear();
}

const testing = std.testing;

test "what's under the mouse stays there as it's zoomed" {
    const at: Vec2f = .{ .x = 30, .y = -10 };
    const pan: Vec2f = .{ .x = 5, .y = 5 };
    const to = zoomed(pan, at, 2);
    // From its middle, in its own pixels
    try testing.expectEqual(at.sub(pan).scale(2), at.sub(to));
}

test partOf {
    const size: Vec2f = .{ .x = 100, .y = 50 };
    try testing.expectEqual(Vec2f{ .x = 0.5, .y = 0.5 }, partOf(.{ .x = 60, .y = 30 }, .{ .x = 10, .y = 5 }, size).?);
    try testing.expectEqual(null, partOf(.{ .x = 9, .y = 30 }, .{ .x = 10, .y = 5 }, size));
}

test "the least and most of each channel" {
    const pixels = [_][4]u8{ .{ 0, 51, 255, 255 }, .{ 255, 51, 0, 255 } };
    try testing.expectEqual(Ranges{ .{ 0, 1 }, .{ 0.2, 0.2 }, .{ 0, 1 }, .{ 1, 1 } }, rangesIn([4]u8, &pixels, 255));
}

test isOutdated {
    const want: Want = .{ .number = 1, .turn = 1 };
    var now = want;
    now.look.exposure = 2;
    try testing.expect(!isOutdated(want, now));
    now.look.green = false;
    try testing.expect(isOutdated(want, now));
    now = want;
    now.level = 1;
    try testing.expect(isOutdated(want, now));
}

test formatName {
    var arena: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena.deinit();
    for ([_]Gpu.Format{ .bc7_srgb, .r16g16b16a16_sfloat, .bc1_rgba_unorm, @fromBackingInt(250) }, [_][]const u8{ "BC7 sRGB", "R16G16B16A16 SFLOAT", "BC1 RGBA UNORM", "format 250" }) |format, name| try testing.expectEqualStrings(name, formatName(arena.allocator(), format));
}
