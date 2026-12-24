//! Shows an asset's picture: channels, levels, zoom, pan and the pixel under the mouse. Loads in a task and shows the old one until then.

const std = @import("std");
const lib_view = @import("lib_view");
const rt = @import("skry_rt_zig");
const disk = @import("../../disk.zig");
const units = @import("../../units.zig");
const Facts = @import("../../places/Facts.zig");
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
exporting: ?W.ImageFile = null,

/// The asset's images: the original level with smaller ones made from it, and the displayed ones. `has` says which exist.
image: W.Image = .none,
level: W.Image = .none,
picture: Ui.Picture = .none,
has: Want = .{},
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
filter: Filter = .auto,

const Filter = enum(u32) { auto, nearest, smooth };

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

    /// A texture's handle, from `Graphics.textures`, instead of an asset.
    seen: u64 = 0,

    /// But for its level.
    look: W.ImageEdit = .{},

    fn isSame(w: Want, o: Want) bool {
        return w.number == o.number and w.item == o.item and w.layer == o.layer and w.turn == o.turn and w.seen == o.seen;
    }
};

pub fn init(shared: *Shared) Texture {
    return .{ .shared = shared, .group = shared.api.tasks().group() };
}

pub fn deinit(t: *Texture) void {
    // Waits for running reads
    t.group.drop();
    t.clear();
    inline for (.{ &t.name, &t.problem, &t.told, &t.saved }) |text| text.deinit();
}

fn clear(t: *Texture) void {
    inline for (.{ &t.image, &t.level, &t.picture }) |x| {
        x.drop();
        x.* = .none;
    }
}

pub fn show(t: *Texture, number: u32, item: u64, layer: u32, name: []const u8) void {
    t.ask(.{ .number = number, .item = item, .layer = layer }, name);
}

/// Shows one of the game's textures as it is now.
pub fn showSeen(t: *Texture, handle: u64, name: []const u8) void {
    t.ask(.{ .seen = handle }, name);
}

fn ask(t: *Texture, what: Want, name: []const u8) void {
    t.lock.lockUncancelable(io);
    defer t.lock.unlock(io);
    t.name.set(t.shared.a, name) catch t.name.clear();
    const turn = t.wanted.turn +% 1;
    t.wanted = what;
    t.wanted.turn = turn;
    t.wanted.look = .{ .isFlipped = t.shared.flips_textures };
    t.start();
}

/// Under `lock`.
fn start(t: *Texture) void {
    if (!t.working and t.group.table != null) t.working = t.group.start(.init(t, work));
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
            const as = t.exporting;
            t.exporting = null;
            if (as == null and std.meta.eql(t.wanted, t.tried)) {
                t.working = false;
                return;
            }
            break :next .{ t.wanted, as };
        };
        if (as) |kind| {
            t.save(kind) catch |err| t.fail(&t.told, err);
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
            if (!want.isSame(t.has)) inline for (.{ &t.picture, &t.level, &t.image }) |x| t.put(x, .none);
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
        const image = if (want.seen != 0)
            try rt.awaitFor(io, t.shared.api.graphics().read(.{ .handle = want.seen, .seen = true }), read_within)
        else
            try rt.await(io, t.shared.api.assets().pictureAsync(want.number, want.item, want.layer));
        t.put(&t.image, image);
    }
    if (fresh or t.level.table == null or want.level != t.has.level) {
        const one = try t.image.edited(.{ .level = .from(want.level) });
        defer one.drop();
        // Only once, as shading it again reuses the memory
        const level = try one.withLevels();
        const ranges = rangesOf(level);
        t.put(&t.level, level);
        t.lock.lockUncancelable(io);
        defer t.lock.unlock(io);
        t.ranges = ranges;
        t.has = .{ .number = want.number, .item = want.item, .layer = want.layer, .turn = want.turn, .level = want.level, .seen = want.seen };
    }
    if (t.isStale(want)) return;
    const shaded = try t.level.edited(want.look);
    defer shaded.drop();
    if (t.isStale(want)) return;
    const picture = try shaded.picture();
    if (t.isStale(want)) return picture.drop();
    t.put(&t.picture, picture);
    t.lock.lockUncancelable(io);
    defer t.lock.unlock(io);
    t.has.look = want.look;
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
    return if (info.format == .r8g8b8a8_unorm) rangesIn([4]u8, @ptrCast(pixels[0 .. n * 4]), 255) else rangesIn([4]f16, @ptrCast(@alignCast(pixels[0 .. n * 8])), 1);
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
fn save(t: *Texture, as: W.ImageFile) !void {
    const whole = as == .dds;
    const from = if (whole) t.image else t.level;
    if (from.table == null) return;
    var look = t.has.look;
    look.exposure = 0;
    look.level = .from(0);
    const image = if (whole) from else try from.edited(look);
    defer if (!whole) image.drop();
    const file = try image.encode(as);
    defer file.owner.drop();

    var arena: std.heap.ArenaAllocator = .init(t.shared.a);
    defer arena.deinit();
    const a = arena.allocator();
    const level = if (whole or t.has.level == 0) "" else try std.fmt.allocPrint(a, "_mip{d}", .{t.has.level});
    const name = name: {
        t.lock.lockUncancelable(io);
        defer t.lock.unlock(io);
        break :name try a.dupe(u8, std.fs.path.stem(t.name.get()));
    };
    const path = try std.fmt.allocPrint(a, "Wraith/Textures/{s}{s}.{s}", .{ name, level, @tagName(as) });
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
    if (t.image.table != null) {
        const info = t.image.info();
        const levels = try a.alloc(skry.String, info.levels);
        for (levels, 0..) |*to, i| to.* = .from(units.say(a, "Mip {d}: {d} x {d}", .{ i, side(info.size.width, i), side(info.size.height, i) }));
        tools.with(.{ .key = .from("level"), .width = 200 }).choice("", @as([]const skry.String, levels), @min(t.wanted.level, info.levels - 1), .init(t, setLevel));
        const menu = tools.with(.{ .key = .from("export"), .size = .small }).menu("Export");
        for ([_]W.ImageFile{ .png, .exr, .dds }, [_][]const u8{ "PNG", "EXR", "DDS" }, [_][]const u8{ "Current mip and channels in 8 bits. HDR is tone mapped", "Current mip and channels in full HDR", "The whole texture with every mip" }) |as, label, tip|
            menu.with(.{ .tip = .from(tip) }).command(label, &.{}, try press(a, exportAs, .{ t, as }));
    }

    const sheet = tools.with(.{ .key = .from("view"), .size = .small, .on = look.exposure != 0 or look.isFlipped or t.filter != .auto, .tip = .from("Display") }).popup("View", 320);
    sheet.with(.{ .tip = .from("Filtering. Auto is sharp zoomed in and smooth zoomed out") }).choice("Filter", &[_]skry.String{ .from("Auto"), .from("Nearest"), .from("Smooth") }, @backingInt(t.filter), .init(t, setFilter));
    const exposure = sheet.with(.{ .key = .from("exposure"), .spacing = 6 }).row();
    exposure.with(.{ .grow = 1, .tip = .from("Exposure in stops") }).slider("Exposure", look.exposure, .{ .min = -8, .max = 8, .step = 0.1 }, .init(t, setExposure));
    exposure.with(.{ .size = .small, .enabled = look.exposure != 0, .tip = .from("Reset") }).button("0", .init(t, resetExposure));
    sheet.with(.{ .tip = .from("For games that store it inverted") }).toggle("Flip vertically", look.isFlipped, .init(t, setFlipped));
    sheet.with(.{ .tip = .from("Read it from the game again") }).button("Reload", .init(t, again));

    if (t.problem.get().len > 0) {
        const row = ui.with(.{ .key = .from("problem"), .padding = 4 }).row();
        row.with(.{ .tone = .danger, .grow = 1 }).text(try a.dupe(u8, t.problem.get()));
    }
    if (t.told.get().len > 0) {
        const row = ui.with(.{ .key = .from("told"), .padding = 4, .spacing = 8 }).row();
        row.with(.{ .tone = .soft, .grow = 1, .cut = true }).text(try a.dupe(u8, t.told.get()));
        if (t.saved.get().len > 0) row.with(.{ .size = .small }).button("Show", .init(t, showSaved));
        row.with(.{ .size = .small, .icon = .from("x"), .tone = .quiet }).button("", .init(t, hideTold));
    }
}

fn side(of: u32, level: usize) u32 {
    return @max(std.math.shr(u32, of, level), 1);
}

/// Allocates in `a`, until it's drawn.
pub fn draw(t: *Texture, a: std.mem.Allocator, given: Ui.Draw, all: Vec2f) void {
    t.lock.lockUncancelable(io);
    defer t.lock.unlock(io);
    const colors = given.colors();
    const room: Vec2f = .{ .x = all.x, .y = all.y - status_h };
    const style: Ui.TextStyle = .{ .font = .code, .size = 12, .color = colors.dim, .room = all.x - 16, .fit = .cut };
    const says: Vec2f = .{ .x = 8, .y = room.y + 4 };
    const busy = t.working;
    if (t.picture.table == null or t.level.table == null or room.x < 8 or room.y < 8) {
        _ = given.text(says, if (busy) "Opening..." else "", style);
        return;
    }
    const d = given.within(.zero, room);
    const info = t.level.info();
    const size: Vec2f = .{ .x = @floatFromInt(info.size.width), .y = @floatFromInt(info.size.height) };
    var scale = if (t.zoom > 0) t.zoom else @max(@min(room.x / size.x, room.y / size.y), min_zoom);

    const area = d.area(1, .zero, room);
    if (area.held and !area.pressed) t.pan = t.pan.add(area.at.sub(t.was));
    t.was = area.at;
    const middle = room.scale(0.5);
    if (area.over and area.wheel != 0) {
        const to = std.math.clamp(scale * std.math.pow(f32, 1.25, -area.wheel), min_zoom, max_zoom);
        t.pan = zoomed(t.pan, area.at.sub(middle), to / scale);
        t.zoom = to;
        scale = to;
    }
    const drawn = size.scale(scale);
    const from = middle.add(t.pan).sub(drawn.scale(0.5));

    d.rect(.zero, room, 0x202020FF, 0, 0);
    const look = t.has.look;
    const colours = @as(u32, @intFromBool(look.red)) + @intFromBool(look.green) + @intFromBool(look.blue);
    if (look.alpha and colours > 0 and t.ranges[3][0] < 1) checks(a, d, from, drawn, room, scale);
    const sharp = switch (t.filter) {
        .auto => scale >= 1,
        .nearest => true,
        .smooth => false,
    };
    d.picture(t.picture, from, drawn, 0xFFFFFFFF, sharp);

    const at = area.at.sub(from).scale(1 / scale);
    if (!area.over or at.x < 0 or at.y < 0 or at.x >= size.x or at.y >= size.y) {
        _ = given.text(says, units.say(a, "{d} x {d}, {d:.0}%{s}", .{ info.size.width, info.size.height, scale * 100, if (busy) ", updating..." else "" }), style);
        return;
    }
    const x: u32 = @trunc(at.x);
    const down: u32 = @trunc(at.y);
    const y = if (look.isFlipped) info.size.height - 1 - down else down;
    const p = pixelAt(t.level, info, @as(usize, y) * info.size.width + x);
    _ = given.text(says, units.say(a, "{d}, {d}   R {d:.3}  G {d:.3}  B {d:.3}  A {d:.3}{s}", .{ x, y, p[0], p[1], p[2], p[3], if (busy) "   Updating..." else "" }), style);
}

/// The new center when zooming by `by`, keeping what's at `at` in place.
fn zoomed(pan: Vec2f, at: Vec2f, by: f32) Vec2f {
    return at.sub(at.sub(pan).scale(by));
}

fn pixelAt(image: W.Image, info: W.ImageInfo, i: usize) [4]f32 {
    const pixels = image.pixels();
    var out: [4]f32 = undefined;
    if (info.format == .r8g8b8a8_unorm) {
        for (&out, pixels[i * 4 ..][0..4]) |*o, v| o.* = @as(f32, @floatFromInt(v)) / 255;
    } else for (&out, @as([4]f16, @bitCast(pixels[i * 8 ..][0..8].*))) |*o, v| o.* = v;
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
    if (t.image.table == null) return;
    const info = t.image.info();
    const is = f.head("picture", "Picture");
    is.say("Size", .plain, units.say(a, "{d} x {d}", .{ info.size.width, info.size.height }));
    is.say("Format", .plain, formatName(a, info.format));
    is.say("Mips", .plain, units.count(a, info.levels));
    is.say("In memory", .plain, units.size(a, t.image.pixels().len));
    is.say("sRGB", .plain, if (isSrgb(info.format)) "yes" else "no");
    if (t.level.table == null) return;
    is.say("See-through", .plain, if (t.ranges[3][0] < 1) "yes" else "no");
    const r = f.head("ranges", units.say(a, "What's in mip {d}", .{@min(t.has.level, info.levels - 1)}));
    for ([_][]const u8{ "Red", "Green", "Blue", "Alpha" }, t.ranges) |label, range| r.say(label, .plain, if (range[0] == range[1]) units.say(a, "{d:.3}", .{range[0]}) else units.say(a, "{d:.3} to {d:.3}", .{ range[0], range[1] }));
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
    t.exporting = as;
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
