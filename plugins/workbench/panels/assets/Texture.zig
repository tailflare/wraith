//! Shows an asset's picture or one of the game's textures: channels, levels, layers, zoom, pan and the pixel under the mouse. A cube's shown in 3D too.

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

/// The asset's to show, and what was last tried. Null for one of the game's.
asked: ?File = null,
tried: ?File = null,
working: bool = false,

/// The export whose place is being picked.
asking: ?Export = null,

/// Exports waiting for their turn.
exports: std.ArrayList(Export) = .empty,

/// The asset's, and what it's of. Only its task changes them.
image: W.Image = .none,
has: ?File = null,

view: W.TextureView = .none,

/// What an export of one of the game's reads.
source: Source = undefined,

/// How it's shown, without the level.
look: W.ImageEdit = .{},
level: u32 = 0,

/// `view` has been there, and its range has.
is_seen: bool = false,
is_ranged: bool = false,

/// How it's looked at hasn't been chosen for it yet.
is_new: bool = false,

/// What `view` is part of, if that has more, and which part.
parts: Parts = .{},
layer: u32 = 0,
mode: Mode = .one,

/// How a whole cube was last shown.
whole: Mode = .inside,

/// Where a cube's looked at, in radians.
yaw: f32 = 0,
pitch: f32 = 0,
field: f32 = usual_field,

/// Shown until `view` is there.
last: ?struct { view: W.TextureView, look: W.ImageEdit, since: u64 } = null,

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

/// Which way is up in the game's world, for its cubes.
up: W.Axis = .y,

const Filter = enum(u32) { auto, nearest, smooth };

const usual_field = std.math.degreesToRadians(90.0);
const least_field = std.math.degreesToRadians(5.0);
const most_field = std.math.degreesToRadians(150.0);

const Parts = struct {
    handle: u64 = 0,
    is: enum { none, layers, slices, sides } = .none,
    count: u32 = 1,

    fn of(t: *const W.SeenTexture) Parts {
        const is_cube = t.shape == .cube or (t.shape == .flat and t.layers > 1 and t.layers % 6 == 0 and t.size.width == t.size.height);
        if (is_cube) return .{ .handle = t.handle, .is = .sides, .count = @max(t.layers, 6) };
        if (t.shape == .volume and t.depth > 1) return .{ .handle = t.handle, .is = .slices, .count = t.depth };
        return .{ .handle = t.handle, .is = if (t.layers > 1) .layers else .none, .count = @max(t.layers, 1) };
    }
};

/// How a cube's shown. What isn't one only has `one`.
const Mode = enum { inside, ball, unfolded, one };

const side_names = [_][]const u8{ "+X", "-X", "+Y", "-Y", "+Z", "-Z" };

const Read = @TypeOf(@as(W.Graphics, undefined).capture(false));

/// What an export reads of the game's.
pub const Source = union(enum) {
    texture: struct { handle: u64, layer: u32 = 0 },

    /// All six sides, from its layer `first`.
    cube: struct { handle: u64, first: u32 },

    /// Of the frame that's stopped on, by its number.
    after: struct { number: u32, pass: u32, handle: u64 },
    frame: u32,

    /// Null once its frame's gone.
    fn read(s: Source, shared: *Shared) ?Read {
        const number = switch (s) {
            .texture => |x| {
                return shared.api.graphics().read(.{ .handle = x.handle, .layer = x.layer, .seen = true });
            },
            .cube => |x| {
                return shared.api.graphics().read(.{ .handle = x.handle, .layer = x.first, .cube = true, .seen = true });
            },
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

    /// The asset's. Null for one of the game's.
    of: ?File,

    /// One of the game's.
    read: ?Read,

    /// Only this one of a cube's sides.
    side: ?u32,

    look: W.ImageEdit,
    level: u32,

    /// Only a file's name until its place is picked.
    path: []const u8,

    fn drop(e: Export, a: std.mem.Allocator) void {
        if (e.read) |x| x.drop();
        a.free(e.path);
    }
};

const File = struct {
    number: u32,

    /// For one of several in it, from `Assets.open`.
    item: u64,

    /// Which picture.
    layer: u32,

    /// The only one of a cube's sides that's shown.
    side: ?u32 = null,

    /// How many times it's been read again.
    turn: u32 = 0,

    /// Whether they have the same image.
    fn isSame(f: File, o: File) bool {
        return f.number == o.number and f.item == o.item and f.layer == o.layer and f.turn == o.turn;
    }
};

pub fn init(shared: *Shared) Texture {
    return .{ .shared = shared, .group = shared.api.tasks().group() };
}

pub fn deinit(t: *Texture) void {
    // Waits for running reads
    t.group.drop();
    if (t.asking) |x| x.drop(t.shared.a);
    for (t.exports.items) |x| x.drop(t.shared.a);
    t.exports.deinit(t.shared.a);
    t.dropViews();
    t.image.drop();
    inline for (.{ &t.name, &t.problem, &t.told, &t.saved }) |text| text.deinit();
}

fn dropViews(t: *Texture) void {
    t.view.drop();
    t.view = .none;
    if (t.last) |x| x.view.drop();
    t.last = null;
}

/// Shows an asset's picture. A cube's in 3D at first.
pub fn show(t: *Texture, number: u32, item: u64, layer: u32, name: []const u8) void {
    t.lock.lockUncancelable(io);
    defer t.lock.unlock(io);
    t.parts = .{};
    t.layer = 0;
    t.asked = .{ .number = number, .item = item, .layer = layer, .turn = if (t.asked) |x| x.turn +% 1 else 0 };
    t.retire(t.mode);
    t.whole = .inside;
    t.lookAnew(true, t.shared.flips_textures, name);
    t.start();
}

/// Shows `view`, which is its from here. `source` is the same one.
pub fn showView(t: *Texture, view: W.TextureView, source: Source, alpha: bool, is_flipped: bool, name: []const u8) void {
    t.lock.lockUncancelable(io);
    defer t.lock.unlock(io);
    t.parts = .{};
    t.begin(view, source, .one, alpha, is_flipped, name);
}

/// Shows one of the game's as it is now. A cube's in 3D at first.
pub fn showTexture(t: *Texture, what: *const W.SeenTexture, alpha: bool, is_flipped: bool, name: []const u8) void {
    t.lock.lockUncancelable(io);
    defer t.lock.unlock(io);
    t.parts = .of(what);
    t.layer = 0;
    // D3D12 doesn't say which are
    const mode: Mode = if (what.shape == .cube) .inside else .one;
    const view, const source = t.opened(mode);
    t.begin(view, source, mode, alpha and mode == .one, is_flipped, name);
}

/// Under `lock`.
fn begin(t: *Texture, view: W.TextureView, source: Source, mode: Mode, alpha: bool, is_flipped: bool, name: []const u8) void {
    t.source = source;
    t.swap(view, mode);
    t.lookAnew(alpha, is_flipped, name);
}

/// Under `lock`.
fn lookAnew(t: *Texture, alpha: bool, is_flipped: bool, name: []const u8) void {
    t.name.set(t.shared.a, name) catch t.name.clear();
    t.is_new = true;
    t.up = t.worldUp();
    t.level = 0;
    t.look = .{ .alpha = alpha, .isFlipped = is_flipped, .isClipped = t.shared.clips_textures };
}

fn worldUp(t: *const Texture) W.Axis {
    const scene = t.shared.api.scene();
    const v = scene.view();
    if (v.table == null) return .y;
    defer v.drop();
    return (scene.components(W.World).read(v, W.game_entity) orelse return .y).up;
}

/// Puts `view` in place of the one there is, which stays till it's there. Under `lock`.
fn swap(t: *Texture, view: W.TextureView, mode: Mode) void {
    t.retire(mode);
    t.view = view;
    if (view.table == null) t.problem.set(t.shared.a, "There's no picture of it.") catch {};
}

/// Has the one there is stay for a moment, while there's none to show as `mode`. Under `lock`.
fn retire(t: *Texture, mode: Mode) void {
    if (t.is_seen) {
        if (t.last) |x| x.view.drop();
        t.last = .{ .view = t.view, .look = t.lookOf(), .since = units.nanos(t.shared.api) };
    } else t.view.drop();
    t.view = .none;
    // They aren't drawn alike
    if ((mode == .one) != (t.mode == .one)) if (t.last) |x| {
        x.view.drop();
        t.last = null;
    };
    t.mode = mode;
    t.is_seen = false;
    t.is_ranged = false;
    t.problem.clear();
}

/// The first side of the cube `layer`'s in, of several in one texture.
fn firstOf(layer: u32) u32 {
    return layer - layer % 6;
}

fn opened(t: *const Texture, mode: Mode) struct { W.TextureView, Source } {
    const handle = t.parts.handle;
    const graphics = t.shared.api.graphics();
    const first = firstOf(t.layer);
    if (mode != .one) return .{ graphics.view(handle, .{ .layer = first, .cube = true }), .{ .cube = .{ .handle = handle, .first = first } } };
    return .{ graphics.view(handle, .{ .layer = t.layer }), .{ .texture = .{ .handle = handle, .layer = t.layer } } };
}

/// Shows another part of the same texture, or a cube another way.
fn turnTo(t: *Texture, mode: Mode, layer: u32) void {
    t.lock.lockUncancelable(io);
    defer t.lock.unlock(io);
    const is_whole = mode != .one;
    if (is_whole) t.whole = mode;
    if (t.asked) |*x| {
        t.layer = layer;
        x.side = if (is_whole) null else layer;
        if (is_whole and t.mode != .one) t.mode = mode;
        return t.start();
    }
    const is_same = is_whole == (t.mode != .one) and (if (is_whole) firstOf(layer) == firstOf(t.layer) else layer == t.layer);
    t.layer = layer;
    if (is_same) {
        t.mode = mode;
        return;
    }
    const view, t.source = t.opened(mode);
    t.swap(view, mode);
}

/// Lets go of what `showView` was given.
pub fn forget(t: *Texture) void {
    t.lock.lockUncancelable(io);
    defer t.lock.unlock(io);
    t.dropViews();
    t.is_seen = false;
    t.problem.clear();
}

/// `look`, with its level.
fn lookOf(t: *const Texture) W.ImageEdit {
    var look = t.look;
    look.level = .from(t.level);
    return look;
}

/// Under `lock`.
fn start(t: *Texture) void {
    if (t.isDone()) return;
    if (!t.working and t.group.table != null) t.working = t.group.start(.init(t, work));
}

/// Whether its task has nothing to do. Under `lock`.
fn isDone(t: *const Texture) bool {
    return t.exports.items.len == 0 and !t.isAsked();
}

/// Whether what's asked for hasn't been tried.
fn isAsked(t: *const Texture) bool {
    return t.asked != null and !std.meta.eql(t.asked, t.tried);
}

fn again(t: *Texture) void {
    t.lock.lockUncancelable(io);
    defer t.lock.unlock(io);
    if (t.asked) |*x| x.turn +%= 1;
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
            const as = if (t.exports.items.len > 0) t.exports.orderedRemove(0) else null;
            break :next .{ t.asked, as };
        };
        if (as) |x| {
            defer t.shared.a.free(x.path);
            t.save(x) catch |err| t.fail(&t.told, err);
            continue;
        }
        const made = t.make(want.?);
        t.lock.lockUncancelable(io);
        t.tried = want;
        t.lock.unlock(io);
        made catch |err| t.fail(&t.problem, err);
    }
}

fn fail(t: *Texture, to: *Text, err: anyerror) void {
    const why = t.shared.why(err);
    t.lock.lockUncancelable(io);
    defer t.lock.unlock(io);
    to.set(t.shared.a, why) catch {};
}

/// Only this task changes what there is, so it reads that with no lock.
fn make(t: *Texture, want: File) !void {
    var is_fresh = false;
    if (t.has == null or !t.has.?.isSame(want)) {
        const read = try rt.await(io, t.shared.api.assets().pictureAsync(want.number, want.item, want.layer));
        t.lock.lockUncancelable(io);
        const old = t.image;
        t.image = read;
        t.has = want;
        t.lock.unlock(io);
        old.drop();
        is_fresh = true;
    }
    const is_cube = t.image.info().isCube;
    const one = if (want.side) |i| try t.image.side(i) else W.Image.none;
    defer one.drop();
    const view = try (if (want.side != null) one else t.image).view();
    t.lock.lockUncancelable(io);
    defer t.lock.unlock(io);
    // Another's been asked for since
    if (!std.meta.eql(t.asked, want)) return view.drop();
    if (is_fresh) {
        t.parts = if (is_cube) .{ .is = .sides, .count = 6 } else .{};
        if (is_cube and t.is_new) t.look.alpha = false;
    }
    t.swap(view, if (is_cube and want.side == null) t.whole else .one);
}

const side_ends = [_][]const u8{ "_px", "_nx", "_py", "_ny", "_pz", "_nz" };

fn save(t: *Texture, x: Export) !void {
    const read = x.read orelse {
        const of = x.of.?;
        const is_open = t.has != null and t.has.?.isSame(of);
        const fresh = if (is_open) W.Image.none else try rt.await(io, t.shared.api.assets().pictureAsync(of.number, of.item, of.layer));
        defer fresh.drop();
        const image = if (is_open) t.image else fresh;
        const i = x.side orelse return t.saveAll(&x, image);
        const one = try image.side(i);
        defer one.drop();
        return t.saveOne(&x, one, x.path);
    };
    const image = try rt.awaitFor(io, read, read_within);
    defer image.drop();
    try t.saveAll(&x, image);
}

/// A cube's one DDS, and a file for each side of anything else.
fn saveAll(t: *Texture, x: *const Export, image: W.Image) !void {
    if (x.as == .dds or !image.info().isCube) return t.saveOne(x, image, x.path);
    var arena: std.heap.ArenaAllocator = .init(t.shared.a);
    defer arena.deinit();
    const a = arena.allocator();
    const extension = std.fs.path.extension(x.path);
    const stem = x.path[0 .. x.path.len - extension.len];
    const is_first = std.mem.endsWith(u8, stem, side_ends[0]);
    const start_of = if (is_first) stem[0 .. stem.len - side_ends[0].len] else stem;
    var paths: [side_ends.len][]const u8 = undefined;
    for (&paths, side_ends) |*to, end| to.* = try std.mem.concat(a, u8, &.{ start_of, end, extension });
    // The player was only asked about the picked one
    if (!is_first or !try t.isThere(x.path)) for (paths) |path| if (try t.isThere(path)) {
        t.lock.lockUncancelable(io);
        defer t.lock.unlock(io);
        return t.told.set(t.shared.a, try std.fmt.allocPrint(a, "Nothing was saved. {s} already exists.", .{path}));
    };
    for (paths, 0..) |path, i| {
        const one = try image.side(@intCast(i));
        defer one.drop();
        try t.saveOne(x, one, path);
    }
}

fn isThere(t: *Texture, path: []const u8) !bool {
    return disk.exists(t.shared.api.files(), path);
}

/// A DDS gets everything unchanged. Other formats get the shown level with its channels, flip and exposure.
fn saveOne(t: *Texture, x: *const Export, from: W.Image, path: []const u8) !void {
    const as = x.as;
    const whole = as == .dds;
    var look = x.look;
    look.exposure = 0;
    if (as != .png) look.isClipped = false;
    look.level = .from(x.level);
    const image = if (whole) from else try from.edited(look);
    defer if (!whole) image.drop();
    const file = try image.encode(as);
    defer file.owner.drop();

    var arena: std.heap.ArenaAllocator = .init(t.shared.a);
    defer arena.deinit();
    const a = arena.allocator();
    try disk.write(t.shared.api.files(), path, file.bytes.slice());
    t.lock.lockUncancelable(io);
    defer t.lock.unlock(io);
    try t.saved.set(t.shared.a, path);
    try t.told.set(t.shared.a, try std.fmt.allocPrint(a, "Saved as {s}", .{path}));
}

// Building

/// Its own tools go after the ones in `tools`.
pub fn build(t: *Texture, a: std.mem.Allocator, ui: Ui.View, tools: Ui.View) !void {
    t.lock.lockUncancelable(io);
    defer t.lock.unlock(io);
    const look = t.look;
    try t.buildParts(a, tools);
    if (t.isAround()) {
        tools.with(.{ .key = .from("ahead"), .size = .small, .on = t.yaw == 0 and t.pitch == 0 and t.field == usual_field, .tip = .from("Looks straight ahead") }).button("Reset", .init(t, lookAhead));
    } else {
        tools.with(.{ .key = .from("fit"), .size = .small, .on = t.zoom == 0, .tip = .from("All") }).button("Fit", .init(t, fit));
        tools.with(.{ .key = .from("one"), .size = .small, .on = t.zoom == 1, .tip = .from("Actual size") }).button("1:1", .init(t, oneToOne));
    }
    for ([_][]const u8{ "R", "G", "B", "A" }, [_]bool{ look.red, look.green, look.blue, look.alpha }, 0..) |label, on, i|
        tools.with(.{ .key = .from(label), .size = .small, .on = on, .tip = .from(if (i == 3) "Alpha" else "Shows one channel in grey") }).button(label, try press(a, flipChannel, .{ t, i }));
    if (t.sizeOf()) |info| {
        const levels = try a.alloc(skry.String, info.levels);
        for (levels, 0..) |*to, i| to.* = .from(units.say(a, "Mip {d}: {d} x {d}", .{ i, side(info.size.width, i), side(info.size.height, i) }));
        tools.with(.{ .key = .from("level"), .width = 200 }).choice("", @as([]const skry.String, levels), @min(t.level, info.levels - 1), .init(t, setLevel));
        const menu = tools.with(.{ .key = .from("export"), .size = .small }).menu("Export");
        for ([_]W.ImageFile{ .png, .exr, .dds }, [_][]const u8{ "PNG...", "EXR...", "DDS..." }, [_][]const u8{ "Current mip and channels in 8 bits, tone mapped if that's on", "Current mip and channels in full HDR", "The whole texture with every mip" }) |as, label, tip|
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
    if (t.isAround()) {
        const least = std.math.radiansToDegrees(@as(f64, least_field));
        sheet.slider("Field of view", degrees(t.field), .{ .min = least, .max = std.math.radiansToDegrees(@as(f64, most_field)), .step = 1, .unit = .from("°") }, .init(t, setField));
        sheet.slider("Turn", degrees(t.yaw), .{ .min = -180, .max = 180, .step = 1, .unit = .from("°") }, .init(t, setYaw));
        sheet.slider("Tilt", degrees(t.pitch), .{ .min = -90, .max = 90, .step = 1, .unit = .from("°") }, .init(t, setPitch));
    }
    if (t.asked != null) sheet.with(.{ .tip = .from("Read it from the game again") }).button("Reload", .init(t, again));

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

/// What shows a cube one way or another, or picks a layer.
fn buildParts(t: *Texture, a: std.mem.Allocator, tools: Ui.View) !void {
    switch (t.parts.is) {
        .none => {},
        .sides => {
            const is_around = t.isAround();
            if (t.parts.count > 6) tools.with(.{ .key = .from("cube"), .width = 220 }).slider("Cube", @floatFromInt(t.layer / 6), .{ .max = @floatFromInt(t.parts.count / 6 - 1), .step = 1 }, .init(t, setCube));
            tools.with(.{ .key = .from("3d"), .size = .small, .on = is_around, .tip = .from("Drag to turn, scroll to zoom") }).button("3D", try press(a, turnTo, .{ t, .inside, t.layer }));
            tools.with(.{ .key = .from("2d"), .size = .small, .on = !is_around }).button("2D", try press(a, turnTo, .{ t, .unfolded, t.layer }));
            if (is_around) {
                const other: Mode = if (t.mode == .ball) .inside else .ball;
                return tools.with(.{ .key = .from("ball"), .size = .small, .on = t.mode == .ball, .tip = .from("Mirrored in a ball") }).button("Ball", try press(a, turnTo, .{ t, other, t.layer }));
            }
            var names: [side_names.len + 1]skry.String = undefined;
            names[0] = .from("All sides");
            for (names[1..], side_names) |*to, name| to.* = .from(name);
            tools.with(.{ .key = .from("side"), .width = 125 }).choice("", &names, if (t.mode == .one) t.layer % 6 + 1 else 0, .init(t, setSide));
        },
        .layers, .slices => tools.with(.{ .key = .from("layer"), .width = 220 }).slider(if (t.parts.is == .slices) "Slice" else "Layer", @floatFromInt(t.layer), .{ .max = @floatFromInt(t.parts.count - 1), .step = 1 }, .init(t, setLayer)),
    }
}

/// Whether it's a cube in 3D.
fn isAround(t: *const Texture) bool {
    return t.view.table != null and (t.mode == .inside or t.mode == .ball);
}

fn degrees(of: f32) f64 {
    return @round(std.math.radiansToDegrees(@as(f64, of)) * 10) / 10;
}

const Sizes = struct { size: @FieldType(W.ViewInfo, "size"), levels: u32 };

/// Of its first level. Null until there's one.
fn sizeOf(t: *const Texture) ?Sizes {
    if (t.view.table == null) return null;
    const info = t.view.info() orelse return null;
    return .{ .size = info.size, .levels = info.levels };
}

fn whyNot(t: *const Texture) []const u8 {
    if (t.problem.get().len > 0 or t.view.table == null) return t.problem.get();
    return t.view.problem();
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
    const doing: [2][]const u8 = if (t.isAsked()) .{ ", updating...", "   Updating..." } else .{ ", exporting...", "   Exporting..." };
    if (room.x < 8 or room.y < 8) return null;
    const d = given.within(.zero, room);
    const on: On = t.viewed(d) orelse {
        // Its problem's above it
        if (t.whyNot().len == 0 and (busy or t.view.table != null)) Ghost.draw(given, all, units.say(a, "Opening {s}", .{t.name.get()}));
        return null;
    };
    const look = on.look;
    if (t.isAround()) {
        t.drawAround(a, given, d, room, &on, says, style);
        return null;
    }
    const is_cross = t.mode == .unfolded;
    const size: Vec2f = .{ .x = @floatFromInt(if (is_cross) on.wide * 4 else on.wide), .y = @floatFromInt(if (is_cross) on.high * 3 else on.high) };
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

    const colours = @as(u32, @intFromBool(look.red)) + @intFromBool(look.green) + @intFromBool(look.blue);
    if (look.alpha and colours > 0 and on.isSeeThrough()) checks(a, d, from, drawn, room, scale);
    const sharp = switch (t.filter) {
        .auto => scale >= 1,
        .nearest => true,
        .smooth => false,
    };
    const how: W.CubeLook = .{ .shape = .unfolded, .up = t.up, .from = from, .whole = drawn };
    if (is_cross) on.view.drawCube(d, .zero, room, look, how, sharp) else on.view.draw(d, from, drawn, look, sharp);

    const drawn_at: Drawn = .{ .at = from, .size = drawn, .clicked = if (released) |x| partOf(x, from, drawn) else null };

    if (is_cross) {
        t.sayPixel(a, given, &on, if (area.over) area.at else null, room, how, units.say(a, "{d} x {d} cube, {d:.0}%{s}", .{ on.wide, on.high, scale * 100, if (busy) doing[0] else "" }), says, style);
        return drawn_at;
    }
    const at = area.at.sub(from).scale(1 / scale);
    if (!area.over or at.x < 0 or at.y < 0 or at.x >= size.x or at.y >= size.y) {
        _ = given.text(says, units.say(a, "{d} x {d}, {d:.0}%{s}", .{ on.wide, on.high, scale * 100, if (busy) doing[0] else "" }), style);
        return drawn_at;
    }
    const x: u32 = @trunc(at.x);
    const down: u32 = @trunc(at.y);
    const y = if (look.isFlipped) on.high - 1 - down else down;
    const p = on.view.pixel(x, y) orelse {
        _ = given.text(says, units.say(a, "{d}, {d}", .{ x, y }), style);
        return drawn_at;
    };
    _ = given.text(says, units.say(a, "{d}, {d}   R {d:.3}  G {d:.3}  B {d:.3}  A {d:.3}{s}", .{ x, y, p.x, p.y, p.z, p.w, if (busy) doing[1] else "" }), style);
    return drawn_at;
}

/// A cube in 3D. Dragging turns it, the wheel zooms.
fn drawAround(t: *Texture, a: std.mem.Allocator, given: Ui.Draw, d: Ui.Draw, room: Vec2f, on: *const On, says: Vec2f, style: Ui.TextStyle) void {
    const area = d.area(1, .zero, room);
    const is_ball = t.mode == .ball;
    const near = @tan(usual_field / 2.0) / @tan(t.field / 2);
    const ball = @min(room.x, room.y) * 0.9 * near;
    if (area.held and !area.pressed) {
        const by = area.at.sub(t.was);
        // What's under the mouse stays there, near the middle
        const each = if (is_ball) 4 / ball else -2 * @tan(t.field / 2) / room.y;
        t.yaw = std.math.wrap(t.yaw + by.x * each, std.math.pi);
        t.pitch = std.math.clamp(t.pitch - by.y * each, -std.math.pi / 2.0, std.math.pi / 2.0);
    }
    t.was = area.at;
    t.down = null;
    if (area.over and area.wheel != 0) t.field = std.math.clamp(2 * std.math.atan(@tan(t.field / 2) * std.math.pow(f32, 1.15, area.wheel)), least_field, most_field);
    var how: W.CubeLook = .{ .shape = if (is_ball) .ball else .inside, .yaw = t.yaw, .pitch = t.pitch, .up = t.up, .fieldOfView = t.field };
    if (is_ball) {
        how.whole = .{ .x = ball, .y = ball };
        how.from = room.sub(how.whole).scale(0.5);
    } else if (on.look.alpha and on.isSeeThrough()) checks(a, d, .zero, room, room, 1);
    on.view.drawCube(d, .zero, room, on.look, how, t.filter == .nearest);
    t.sayPixel(a, given, on, if (area.over) area.at else null, room, how, if (is_ball) units.say(a, "{d} x {d} cube", .{ on.wide, on.high }) else units.say(a, "{d} x {d} cube, {d:.0}° field of view", .{ on.wide, on.high, degrees(t.field) }), says, style);
}

/// The pixel of a cube at `at`, or `otherwise`.
fn sayPixel(_: *const Texture, a: std.mem.Allocator, given: Ui.Draw, on: *const On, at: ?Vec2f, room: Vec2f, how: W.CubeLook, otherwise: []const u8, says: Vec2f, style: Ui.TextStyle) void {
    const said = said: {
        const p = on.view.cubePixel(at orelse break :said otherwise, room, on.look, how) orelse break :said otherwise;
        const c = p.value.get() orelse break :said units.say(a, "{s} {d}, {d}", .{ side_names[p.side], p.x, p.y });
        break :said units.say(a, "{s} {d}, {d}   R {d:.3}  G {d:.3}  B {d:.3}  A {d:.3}", .{ side_names[p.side], p.x, p.y, c.x, c.y, c.z, c.w });
    };
    _ = given.text(says, said, style);
}

/// What's drawn, and the size of its level.
const On = struct {
    view: W.TextureView,
    look: W.ImageEdit,
    wide: u32,
    high: u32,

    fn isSeeThrough(on: On) bool {
        return (on.view.range() orelse return false).least.w < 1;
    }
};

/// The last one for a moment, so going through many doesn't flash. Null while there's neither.
fn viewed(t: *Texture, d: Ui.Draw) ?On {
    const is_there = t.view.table != null;
    if (if (is_there) t.view.info() else null) |info| {
        if (!t.is_seen) {
            t.is_seen = true;
            if (t.is_new) t.look.isStretched = info.data;
            if (t.last) |x| x.view.drop();
            t.last = null;
        }
        if (!t.is_ranged) if (t.view.range()) |range| {
            t.is_ranged = true;
            // All of it would be invisible
            if (t.is_new and range.most.w == 0) t.look.alpha = false;
            t.is_new = false;
        };
        return onOf(t.view, info, t.lookOf());
    }
    // Drawing it is what asks for it
    const dot: Vec2f = .{ .x = 1, .y = 1 };
    if (is_there) if (t.mode == .one) t.view.draw(d, .zero, dot, t.lookOf(), true) else t.view.drawCube(d, .zero, dot, t.lookOf(), .{}, true);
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
    const format: ?Gpu.Format = if (t.view.info()) |x| x.format.get() else null;
    if (format) |f_| is.say("Format", .plain, formatName(a, f_));
    is.say("Mips", .plain, units.count(a, info.levels));
    if (t.has != null) {
        is.say("In memory", .plain, units.size(a, t.image.pixels().len));
    }
    if (format) |f_| is.say("sRGB", .plain, if (isSrgb(f_)) "yes" else "no");
    const x = t.view.range() orelse return;
    const ranges = [4][2]f32{ .{ x.least.x, x.most.x }, .{ x.least.y, x.most.y }, .{ x.least.z, x.most.z }, .{ x.least.w, x.most.w } };
    is.say("See-through", .plain, if (ranges[3][0] < 1) "yes" else "no");
    const r = f.head("ranges", units.say(a, "What's in mip {d}", .{@min(t.level, info.levels -| 1)}));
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

fn lookAhead(t: *Texture) void {
    t.yaw = 0;
    t.pitch = 0;
    t.field = usual_field;
}

fn setYaw(t: *Texture, to: f64) void {
    t.yaw = @floatCast(std.math.degreesToRadians(to));
}

fn setPitch(t: *Texture, to: f64) void {
    t.pitch = @floatCast(std.math.degreesToRadians(to));
}

fn setField(t: *Texture, to: f64) void {
    t.field = std.math.clamp(@as(f32, @floatCast(std.math.degreesToRadians(to))), least_field, most_field);
}

/// 0 is all of them.
fn setSide(t: *Texture, to: u32) void {
    t.turnTo(if (to == 0) .unfolded else .one, firstOf(t.layer) + (to -| 1));
}

fn setCube(t: *Texture, to: f64) void {
    const last: f64 = @floatFromInt(t.parts.count / 6 - 1);
    t.turnTo(t.mode, @as(u32, @trunc(@round(std.math.clamp(to, 0, last)))) * 6 + t.layer % 6);
}

fn setLayer(t: *Texture, to: f64) void {
    const last: f64 = @floatFromInt(t.parts.count - 1);
    t.turnTo(.one, @trunc(@round(std.math.clamp(to, 0, last))));
}

fn setFilter(t: *Texture, to: u32) void {
    t.filter = @fromBackingInt(@min(to, 2));
}

fn flipChannel(t: *Texture, i: usize) void {
    t.lock.lockUncancelable(io);
    defer t.lock.unlock(io);
    const look = &t.look;
    const all: [4]*bool = .{ &look.red, &look.green, &look.blue, &look.alpha };
    const on = all[i];
    on.* = !on.*;
}

fn setStretched(t: *Texture, on: bool) void {
    t.lock.lockUncancelable(io);
    defer t.lock.unlock(io);
    t.look.isStretched = on;
}

fn setToneMapped(t: *Texture, on: bool) void {
    t.lock.lockUncancelable(io);
    defer t.lock.unlock(io);
    t.look.isClipped = !on;
    // The next ones opened are the same
    t.shared.clips_textures = !on;
}

fn setFlipped(t: *Texture, on: bool) void {
    t.lock.lockUncancelable(io);
    defer t.lock.unlock(io);
    t.look.isFlipped = on;
    // The next ones opened are the same way up
    t.shared.flips_textures = on;
}

fn setExposure(t: *Texture, to: f64) void {
    t.lock.lockUncancelable(io);
    defer t.lock.unlock(io);
    t.look.exposure = @floatCast(to);
}

fn resetExposure(t: *Texture) void {
    t.setExposure(0);
}

fn setLevel(t: *Texture, to: u32) void {
    t.lock.lockUncancelable(io);
    defer t.lock.unlock(io);
    t.level = to;
}

fn exportAs(t: *Texture, as: W.ImageFile) void {
    t.lock.lockUncancelable(io);
    defer t.lock.unlock(io);
    if (t.asking != null or t.group.table == null) return;
    t.told.clear();
    t.saved.clear();
    const read = if (t.asked == null) t.source.read(t.shared) orelse {
        t.told.set(t.shared.a, "Its frame's gone.") catch {};
        return;
    } else null;
    const side_shown = if (t.mode == .one and t.parts.is == .sides) t.layer else null;
    const name = t.nameFor(as, side_shown) catch {
        if (read) |x| x.drop();
        t.told.set(t.shared.a, "Out of memory.") catch {};
        return;
    };
    const x: Export = .{ .as = as, .of = t.asked, .read = read, .side = side_shown, .look = t.look, .level = t.level, .path = name };
    if (t.group.start(.init(t, askWhere))) t.asking = x else x.drop(t.shared.a);
}

/// What it's called to start with.
fn nameFor(t: *const Texture, as: W.ImageFile, of_side: ?u32) ![]const u8 {
    const a = t.shared.a;
    const stem = std.fs.path.stem(t.name.get());
    const whole = as == .dds;
    const end = if (of_side) |i| side_ends[i] else if (!whole and t.parts.is == .sides) side_ends[0] else "";
    if (whole or t.level == 0) return std.fmt.allocPrint(a, "{s}{s}.{t}", .{ stem, end, as });
    return std.fmt.allocPrint(a, "{s}_mip{d}{s}.{t}", .{ stem, t.level, end, as });
}

/// In a task of its own.
fn askWhere(t: *Texture) void {
    var arena: std.heap.ArenaAllocator = .init(t.shared.a);
    defer arena.deinit();
    const x = x: {
        t.lock.lockUncancelable(io);
        defer t.lock.unlock(io);
        break :x t.asking.?;
    };
    const picked = t.place(arena.allocator(), &x);
    if (picked) |_| {} else |err| t.fail(&t.told, err);
    t.lock.lockUncancelable(io);
    defer t.lock.unlock(io);
    t.asking = null;
    // Null if it's cancelled
    const path = (picked catch null) orelse return x.drop(t.shared.a);
    t.shared.a.free(x.path);
    var to = x;
    to.path = path;
    t.exports.append(t.shared.a, to) catch {
        to.drop(t.shared.a);
        return t.told.set(t.shared.a, "Out of memory.") catch {};
    };
    t.start();
}

/// Asks the player.
fn place(t: *Texture, a: std.mem.Allocator, x: *const Export) !?[]const u8 {
    const path = try t.shared.api.files().pickPath(.{
        .what = .save,
        .title = .from("Export texture"),
        .kinds = .from(&[_]W.FileKind{.{ .name = .from("Pictures"), .extensions = .from(&[_]skry.String{.from(@tagName(x.as))}) }}),
        .start = .from(x.path),
        .tag = .from("texture export"),
        .folder = .from(try disk.screenshots(a, t.shared.api)),
    });
    return if (path.len > 0) try t.shared.a.dupe(u8, path) else null;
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

const tests = struct {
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

    test "what's a cube, and which parts others have" {
        const of = Parts.of;
        const square: @FieldType(W.SeenTexture, "size") = .{ .width = 8, .height = 8 };
        try testing.expectEqual(Parts{ .handle = 1, .is = .sides, .count = 6 }, of(&.{ .handle = 1, .shape = .cube, .size = square }));
        try testing.expectEqual(Parts{ .handle = 1, .is = .sides, .count = 12 }, of(&.{ .handle = 1, .shape = .flat, .size = square, .layers = 12 }));
        try testing.expectEqual(Parts{ .handle = 1, .is = .layers, .count = 6 }, of(&.{ .handle = 1, .shape = .flat, .size = .{ .width = 8, .height = 4 }, .layers = 6 }));
        try testing.expectEqual(Parts{ .handle = 1, .is = .slices, .count = 4 }, of(&.{ .handle = 1, .shape = .volume, .size = square, .depth = 4 }));
        try testing.expectEqual(Parts{ .handle = 1 }, of(&.{ .handle = 1, .shape = .flat, .size = square }));
    }

    test formatName {
        var arena: std.heap.ArenaAllocator = .init(testing.allocator);
        defer arena.deinit();
        for ([_]Gpu.Format{ .bc7_srgb, .r16g16b16a16_sfloat, .bc1_rgba_unorm, @fromBackingInt(250) }, [_][]const u8{ "BC7 sRGB", "R16G16B16A16 SFLOAT", "BC1 RGBA UNORM", "format 250" }) |format, name| try testing.expectEqualStrings(name, formatName(arena.allocator(), format));
    }
};

test {
    _ = tests;
}
