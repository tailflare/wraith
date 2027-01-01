//! `Wraith.Images`: plugins' images and captured frames, through `lib_images`.

const std = @import("std");
const images = @import("lib_images");
const gpu = @import("lib_gpu");
const host_gpu = @import("host_gpu");
const math = @import("lib_math");
const os = @import("lib_os");
const usage = @import("lib_usage");
const atomic = @import("lib_atomic");
const wraith = @import("wraith");
const rt = @import("skry_rt_zig");
const jobs = @import("../jobs.zig");
const Graphics = @import("Graphics.zig");
const Matches = @import("Matches.zig");
const Reads = @import("Reads.zig");
const TextureView = @import("TextureView.zig");
const Phases = @import("Phases.zig");
const PictureCache = @import("PictureCache.zig");
const Things = @import("../Things.zig");
const Textures = host_gpu.Textures;
const Replaced = host_gpu.Replaced;
const W = wraith.Wraith;
const Skry = wraith.Skry;
const Ui = @import("wraith_ui").Wraith.Ui;
const skry = wraith.skry;

const Allocator = std.mem.Allocator;
const Error = W.ImageError.Error;

pub const gpa = usage.heap.named("images");

pub const Made = skry.Result(W.ImageError, W.Image);

/// Shared by an image and its views.
const Pixels = struct {
    refs: atomic.RefCount(u32) = .init(1),

    /// In `gpa`.
    bytes: []const u8,

    fn release(p: *Pixels) void {
        if (!p.refs.release()) return;
        gpa.free(p.bytes);
        gpa.destroy(p);
    }

    fn dropped(ctx: *anyopaque) void {
        @as(*Pixels, @ptrCast(@alignCast(ctx))).release();
    }
};

pub const Image = struct {
    thing: Things.Thing,
    what: W.ImageInfo,
    held: *Pixels,

    /// In `held`.
    bytes: []const u8,

    /// Owns `bytes`, from `gpa`, even if it fails.
    pub fn create(things: *Things, what: W.ImageInfo, bytes: []const u8) error{ OutOfMemory, Closing }!W.Image {
        const held = gpa.create(Pixels) catch |err| {
            gpa.free(bytes);
            return err;
        };
        held.* = .{ .bytes = bytes };
        return createOf(things, what, held, bytes);
    }

    /// Owns `held`, even if it fails.
    fn createOf(things: *Things, what: W.ImageInfo, held: *Pixels, bytes: []const u8) error{ OutOfMemory, Closing }!W.Image {
        errdefer held.release();
        const i = try gpa.create(Image);
        errdefer gpa.destroy(i);
        i.* = .{ .thing = .{ .things = things, .end = end, .destroy = destroy }, .what = what, .held = held, .bytes = bytes };
        try things.add(&i.thing);
        return .from(i);
    }

    /// Pixels stay until the plugin's code is gone, which may use them.
    fn end(_: *Things.Thing) void {}

    fn destroy(t: *Things.Thing) void {
        const i = t.as(Image);
        i.held.release();
        gpa.destroy(i);
    }

    // `Wraith.Image`

    pub fn drop(i: *Image) void {
        i.thing.drop();
    }

    pub fn info(i: *Image) W.ImageInfo {
        return i.what;
    }

    pub fn pixels(i: *Image) skry.ConstSlice(u8) {
        return .from(i.bytes);
    }

    pub fn convert(i: *Image, to: gpu.Format) Error!W.Image {
        return jobs.wait(i.thing.things.tasks, Error, i.convertAsync(to));
    }

    pub fn convertAsync(i: *Image, to: gpu.Format) Skry.Promise(Made) {
        return jobs.start(i.thing.things.tasks, Made, &i.thing, .{ i, to }, struct {
            fn run(x: *Image, as: gpu.Format, _: Allocator) Made {
                const things = x.thing.things;
                const image = known(x.what, x.bytes) catch |err| return .from(explained(things, err));
                if (as.info() == null) return .from(explained(things, error.Unsupported));
                return made(things, images.convert(gpa, things.tasks.fibers.io(), image, as));
            }
        }.run);
    }

    pub fn withLevels(i: *Image) Error!W.Image {
        return jobs.wait(i.thing.things.tasks, Error, i.withLevelsAsync());
    }

    pub fn withLevelsAsync(i: *Image) Skry.Promise(Made) {
        return jobs.start(i.thing.things.tasks, Made, &i.thing, .{i}, struct {
            fn run(x: *Image, _: Allocator) Made {
                const things = x.thing.things;
                const image = known(x.what, x.bytes) catch |err| return .from(explained(things, err));
                return made(things, images.withLevels(gpa, things.tasks.fibers.io(), image));
            }
        }.run);
    }

    pub fn edited(i: *Image, edit: W.ImageEdit) Error!W.Image {
        return jobs.wait(i.thing.things.tasks, Error, i.editedAsync(edit));
    }

    pub fn editedAsync(i: *Image, edit: W.ImageEdit) Skry.Promise(Made) {
        return jobs.start(i.thing.things.tasks, Made, &i.thing, .{ i, edit }, struct {
            fn run(x: *Image, e: W.ImageEdit, _: Allocator) Made {
                const things = x.thing.things;
                const image = known(x.what, x.bytes) catch |err| return .from(explained(things, err));
                return made(things, images.edited(gpa, things.tasks.fibers.io(), image, .{
                    .level = e.level.get(),
                    .channels = .{ e.red, e.green, e.blue, e.alpha },
                    .exposure = std.math.clamp(if (std.math.isNan(e.exposure)) 0 else e.exposure, -64, 64),
                    .flip = e.isFlipped,
                    .stretch = e.isStretched,
                    .clip = e.isClipped,
                }));
            }
        }.run);
    }

    pub fn resized(i: *Image, size: math.Size) Error!W.Image {
        return jobs.wait(i.thing.things.tasks, Error, i.resizedAsync(size));
    }

    pub fn resizedAsync(i: *Image, size: math.Size) Skry.Promise(Made) {
        return jobs.start(i.thing.things.tasks, Made, &i.thing, .{ i, size }, struct {
            fn run(x: *Image, to: math.Size, _: Allocator) Made {
                const things = x.thing.things;
                const image = known(x.what, x.bytes) catch |err| return .from(explained(things, err));
                return made(things, images.resized(gpa, things.tasks.fibers.io(), image, to.width, to.height));
            }
        }.run);
    }

    pub fn cropped(i: *Image, rect: math.Rect) Error!W.Image {
        return jobs.wait(i.thing.things.tasks, Error, i.croppedAsync(rect));
    }

    pub fn croppedAsync(i: *Image, rect: math.Rect) Skry.Promise(Made) {
        return jobs.start(i.thing.things.tasks, Made, &i.thing, .{ i, rect }, struct {
            fn run(x: *Image, part: math.Rect, _: Allocator) Made {
                const things = x.thing.things;
                const image = known(x.what, x.bytes) catch |err| return .from(explained(things, err));
                return made(things, images.cropped(gpa, things.tasks.fibers.io(), image, part));
            }
        }.run);
    }

    pub fn picture(i: *Image) Error!Ui.Picture {
        return jobs.wait(i.thing.things.tasks, Error, i.pictureAsync());
    }

    pub fn pictureAsync(i: *Image) Skry.Promise(Pictured) {
        return jobs.start(i.thing.things.tasks, Pictured, &i.thing, .{i}, struct {
            fn run(x: *Image, _: Allocator) Pictured {
                return .from(Picture.of(x) catch |err| return .from(explained(x.thing.things, err)));
            }
        }.run);
    }

    const File = skry.Result(W.ImageError, Skry.Blob);

    pub fn encode(i: *Image, as: W.ImageFile) Error!Skry.Blob {
        return jobs.wait(i.thing.things.tasks, Error, i.encodeAsync(as));
    }

    pub fn encodeAsync(i: *Image, as: W.ImageFile) Skry.Promise(File) {
        return jobs.start(i.thing.things.tasks, File, &i.thing, .{ i, as }, struct {
            fn run(x: *Image, kind: W.ImageFile, _: Allocator) File {
                return .from(x.fileOf(kind) catch |err| return .from(explained(x.thing.things, err)));
            }
        }.run);
    }

    pub fn side(i: *Image, index: u32) Made {
        const things = i.thing.things;
        if (index >= @as(u32, if (i.what.isCube) 6 else 1)) return .from(rt.explain(things.tasks.runtime, error.Unsupported, "it has no side {d}", .{index}));
        const one = (known(i.what, i.bytes) catch |err| return .from(explained(things, err))).side(index);
        i.held.refs.retain();
        return .from(createOf(things, infoFrom(one), i.held, one.pixels) catch |err| return .from(explained(things, err)));
    }

    pub fn view(i: *Image) Error!W.TextureView {
        return jobs.wait(i.thing.things.tasks, Error, i.viewAsync());
    }

    pub fn viewAsync(i: *Image) Skry.Promise(Viewed) {
        return jobs.start(i.thing.things.tasks, Viewed, &i.thing, .{i}, struct {
            fn run(x: *Image, _: Allocator) Viewed {
                return .from(viewed(x) catch |err| return .from(explained(x.thing.things, err)));
            }
        }.run);
    }

    fn fileOf(i: *Image, as: W.ImageFile) images.Error!Skry.Blob {
        const tasks = i.thing.things.tasks;
        const kind: images.Kind = switch (as) {
            .png => .png,
            .bmp => .bmp,
            .tga => .tga,
            .exr => .exr,
            .dds => .dds,
            .ktx2 => .ktx2,
            _ => return error.Unsupported,
        };
        const file = try images.encode(gpa, tasks.fibers.io(), try known(i.what, i.bytes), kind);
        defer gpa.free(file);
        const blob = tasks.runtime.blob(file.len);
        if (blob.owner.table == null) return error.OutOfMemory;
        @memcpy(@constCast(blob.bytes.slice()), file);
        return blob;
    }
};

const Pictured = skry.Result(W.ImageError, Ui.Picture);

/// A plugin's picture. The screen may use it for longer.
const Picture = struct {
    thing: Things.Thing,
    image: *gpu.Image,

    fn of(from: *Image) !Ui.Picture {
        const things = from.thing.things;
        const io = things.tasks.fibers.io();
        const is = (try known(from.what, from.bytes)).side(0);
        const upright = if (is.flipped) try images.edited(gpa, io, is, .{}) else is;
        defer if (upright.pixels.ptr != is.pixels.ptr) gpa.free(upright.pixels);
        const flat = if (upright.format == .r8g8b8a8_unorm) upright else try images.convert(gpa, io, upright, .r8g8b8a8_unorm);
        defer if (flat.pixels.ptr != upright.pixels.ptr) gpa.free(flat.pixels);
        const all = if (flat.levels > 1) flat else try images.withLevels(gpa, io, flat);
        defer if (all.pixels.ptr != flat.pixels.ptr) gpa.free(all.pixels);
        const image = try gpu.Image.fromPixels(gpa, all.width, all.height, all.levels, all.pixels);
        errdefer image.release();
        const p = try gpa.create(Picture);
        errdefer gpa.destroy(p);
        p.* = .{ .thing = .{ .things = things, .end = Image.end, .destroy = destroy }, .image = image };
        image.dropped = .{ .ctx = p, .func = dropped };
        try things.add(&p.thing);
        return .from(image);
    }

    fn dropped(ctx: *anyopaque) void {
        const p: *Picture = @ptrCast(@alignCast(ctx));
        p.thing.drop();
    }

    fn destroy(t: *Things.Thing) void {
        const p = t.as(Picture);
        p.image.release();
        gpa.destroy(p);
    }
};

/// Gives `to` another plugin's image. That plugin can't unload meanwhile.
pub fn handOver(given: W.Image, to: *Things) error{ OutOfMemory, Closing, NotOurs }!W.Image {
    defer given.drop();
    if (given.table != &W.Image.Impl(Image).table) return error.NotOurs;
    const i: *Image = @ptrCast(@alignCast(given.self));
    i.held.refs.retain();
    return Image.createOf(to, i.what, i.held, i.bytes);
}

const Viewed = skry.Result(W.ImageError, W.TextureView);

fn viewed(i: *Image) !W.TextureView {
    const things = i.thing.things;
    var it = try known(i.what, i.bytes);
    i.held.refs.retain();
    var held = i.held;
    defer held.release();
    if (!gpu.Views.canShow(it.format)) {
        // Direct3D lacks this format
        it = try images.edited(gpa, things.tasks.fibers.io(), it, .{});
        held.release();
        held = gpa.create(Pixels) catch |err| {
            gpa.free(it.pixels);
            i.held.refs.retain();
            held = i.held;
            return err;
        };
        held.* = .{ .bytes = it.pixels };
    }
    const views = try things.display.graphics.viewsOf();
    var all: [6]*gpu.Views.View = undefined;
    const count: usize = if (it.cube) 6 else 1;
    for (all[0..count], 0..) |*to, n| {
        errdefer for (all[0..n]) |x| x.release();
        to.* = try views.image(pixelsOf(it.side(n), held, i.what.format));
        held.refs.retain();
    }
    return TextureView.createWith(things, all[0..count]);
}

fn pixelsOf(it: images.Image, held: *Pixels, was: gpu.Format) gpu.Views.Pixels {
    return .{
        .size = .{ it.width, it.height },
        .levels = it.levels,
        .bytes = it.pixels,
        .format = it.format,
        .was = was,
        .is_up = it.flipped,
        .frame = .{ .white = it.white, .output = switch (it.space) {
            .scrgb => .scRgb,
            .hdr10 => .hdr10,
            .srgb => .srgb,
        } },
        .held = .{ .ctx = held, .func = Pixels.dropped },
    };
}

/// A plugin's `Things`, for its `Wraith.Images`.
pub const Api = opaque {
    pub fn decode(x: *Api, file: []const u8, to: ?gpu.Format) Error!W.Image {
        return jobs.wait(@as(*Things, @ptrCast(@alignCast(x))).tasks, Error, x.decodeAsync(file, to));
    }

    pub fn decodeAsync(x: *Api, file: []const u8, to: ?gpu.Format) Skry.Promise(Made) {
        const things: *Things = @ptrCast(@alignCast(x));
        return jobs.start(things.tasks, Made, null, .{ things, file, to }, struct {
            fn run(t: *Things, bytes: []const u8, as: ?gpu.Format, _: Allocator) Made {
                return decoded(t, bytes, as);
            }
        }.run);
    }

    pub fn make(x: *Api, what: W.ImageInfo, pixels: []const u8) Made {
        const things: *Things = @ptrCast(@alignCast(x));
        var image = known(what, pixels) catch |err| return .from(explained(things, err));
        image.pixels = gpa.dupe(u8, image.pixels) catch |err| return .from(explained(things, err));
        return made(things, image);
    }

    pub fn gameIcon(x: *Api, size: u32) Error!W.Image {
        return jobs.wait(@as(*Things, @ptrCast(@alignCast(x))).tasks, Error, x.gameIconAsync(size));
    }

    pub fn gameIconAsync(x: *Api, size: u32) Skry.Promise(Made) {
        const things: *Things = @ptrCast(@alignCast(x));
        return jobs.start(things.tasks, Made, null, .{ things, size }, struct {
            fn run(t: *Things, side: u32, a: Allocator) Made {
                return iconOf(t, a, side) catch |err| .from(explained(t, err));
            }
        }.run);
    }

    pub fn pictureCache(x: *Api, load: PictureCache.Load) W.PictureCache {
        return PictureCache.create(@ptrCast(@alignCast(x)), load) catch {
            load.drop();
            return .none;
        };
    }
};

fn iconOf(things: *Things, a: Allocator, side: u32) !Made {
    const path = try os.module.pathOf(a, 0) orelse return error.NoPath;
    defer a.free(path);
    const pixels = try os.icon.read(gpa, path, side) orelse return .from(rt.explain(things.tasks.runtime, error.Failed, "the game's exe has no icon", .{}));
    return .from(try Image.create(things, .{ .size = .{ .width = side, .height = side }, .format = .r8g8b8a8_unorm }, pixels));
}

pub fn decoded(things: *Things, file: []const u8, to: ?gpu.Format) Made {
    if (to) |f| if (f.info() == null) return .from(explained(things, error.Unsupported));
    const image = images.decode(gpa, file) catch |err| return .from(explained(things, err));
    const want = to orelse image.format;
    if (want == image.format) return made(things, image);
    defer gpa.free(image.pixels);
    return made(things, images.convert(gpa, things.tasks.fibers.io(), image, want));
}

/// Fails unless `pixels` is exactly what `what` needs.
pub fn known(what: W.ImageInfo, pixels: []const u8) images.Error!images.Image {
    const image: images.Image = .{
        .width = what.size.width,
        .height = what.size.height,
        .format = if (what.format.info() != null) what.format else return error.Unsupported,
        .levels = what.levels,
        .space = switch (what.colorSpace) {
            .scrgb => .scrgb,
            .hdr10 => .hdr10,
            else => .srgb,
        },
        .white = what.sdrWhite,
        .cube = what.isCube,
        .flipped = what.isFlipped,
        .pixels = pixels,
    };
    try image.check();
    return image;
}

fn made(things: *Things, given: images.Error!images.Image) Made {
    const image = given catch |err| return .from(explained(things, err));
    return .from(Image.create(things, infoFrom(image), image.pixels) catch |err| return .from(explained(things, err)));
}

fn infoFrom(image: images.Image) W.ImageInfo {
    return .{
        .size = .{ .width = image.width, .height = image.height },
        .format = image.format,
        .levels = image.levels,
        .colorSpace = switch (image.space) {
            .srgb => .srgb,
            .scrgb => .scrgb,
            .hdr10 => .hdr10,
        },
        .sdrWhite = image.white,
        .isCube = image.cube,
        .isFlipped = image.flipped,
    };
}

fn explained(things: *Things, err: anyerror) Error {
    const r = things.tasks.runtime;
    return switch (err) {
        error.Unreadable => rt.explain(r, error.Unreadable, "not a valid picture, or it's cut short", .{}),
        error.Unsupported => rt.explain(r, error.Unsupported, "unsupported format", .{}),
        error.OutOfMemory => rt.explain(r, error.Failed, "out of memory", .{}),
        error.Closing, error.Canceled => rt.explain(r, error.Failed, "the plugin's unloading", .{}),
        else => rt.explain(r, error.Failed, "{t}", .{err}),
    };
}

// The game's frames

pub const Captured = skry.Result(W.CaptureError, W.Image);

/// The next frame, read on its render thread from a task of the plugin.
pub fn capture(things: *Things, with_overlay: bool) Skry.Promise(Captured) {
    return jobs.later(things.tasks, Captured, null, .{ things, with_overlay }, struct {
        fn work(of: *Things, overlaid: bool, _: std.mem.Allocator) Captured {
            return .from(captured(of, overlaid));
        }
    }.work);
}

fn captured(things: *Things, with_overlay: bool) W.CaptureError.Error!W.Image {
    const g = &things.display.graphics;
    const r = things.tasks.runtime;
    const fibers = things.tasks.fibers;
    const phase = g.phases.find("Wraith.DrawUi");
    if (phase != .phase) return rt.explain(r, error.NoFrames, "no phases to capture in", .{});
    g.phases.enter(fibers, phase.phase, phase.phase.moment(if (with_overlay) .after else .before).?) catch |err| return switch (err) {
        error.NoFrames => rt.explain(r, error.NoFrames, "the game hasn't drawn a frame yet", .{}),
        else => rt.explain(r, error.Failed, "{t}", .{err}),
    };
    const frame = g.currentFrame();
    const c = frameRead(g) catch |err| return switch (err) {
        error.NoFrames => rt.explain(r, error.NoFrames, "the game isn't drawing", .{}),
        error.Unsupported => rt.explain(r, error.Unsupported, "can't read frames in the game's format", .{}),
        error.DeviceLost => rt.explain(r, error.Failed, "the game's graphics device is lost", .{}),
        error.OutOfMemory => rt.explain(r, error.Failed, "out of memory", .{}),
        error.Failed, error.Unknown => rt.explain(r, error.Failed, "reading the frame failed", .{}),
    };
    const what: W.ImageInfo = .{
        .size = .{ .width = c.width, .height = c.height },
        .format = c.format,
        .colorSpace = frame.?.colorSpace,
        .sdrWhite = frame.?.sdrWhite,
    };
    return Image.create(things, what, c.pixels) catch |err| rt.explain(r, error.Failed, "{t}", .{err});
}

/// In a draw phase, which it leaves.
fn frameRead(g: *Graphics) Reads.Error!gpu.Read {
    var why: Reads.Unsupported = .not_2d;
    const started = Reads.startFrame(g, &why);
    // The game needn't wait for the rest
    Phases.hop(g.fibers, null) catch {};
    const shared = try started;
    defer shared.release();
    const x = try Reads.readShared(g, shared, gpa);
    errdefer gpa.free(x.pixels);
    try makeOpaque(x.format, x.pixels);
    return x;
}

/// A frame's alpha is undefined.
fn makeOpaque(format: gpu.Format, pixels: []u8) error{Unsupported}!void {
    switch (format) {
        .r16g16b16a16_sfloat => for (std.mem.bytesAsSlice([4]f16, pixels)) |*p| {
            p[3] = 1;
        },
        .r32g32b32a32_sfloat => for (std.mem.bytesAsSlice([4]f32, pixels)) |*p| {
            p[3] = 1;
        },
        .a2b10g10r10_unorm, .a2r10g10b10_unorm => for (std.mem.bytesAsSlice([4]u8, pixels)) |*p| {
            p[3] |= 0xC0;
        },
        .r8g8b8a8_unorm, .r8g8b8a8_srgb, .b8g8r8a8_unorm, .b8g8r8a8_srgb => for (std.mem.bytesAsSlice([4]u8, pixels)) |*p| {
            p[3] = 0xFF;
        },
        else => return error.Unsupported,
    }
}

/// On the game's render thread, from a task of the plugin.
pub fn read(things: *Things, texture: W.GameTexture) Skry.Promise(Captured) {
    return jobs.later(things.tasks, Captured, null, .{ things, texture }, struct {
        fn work(of: *Things, one: W.GameTexture, _: std.mem.Allocator) Captured {
            return .from(readTexture(of, one));
        }
    }.work);
}

fn readTexture(things: *Things, texture: W.GameTexture) W.CaptureError.Error!W.Image {
    const g = &things.display.graphics;
    const r = things.tasks.runtime;
    const fibers = things.tasks.fibers;
    try enterFrame(things);
    var why: Reads.Unsupported = .not_2d;
    const started = Reads.start(g, texture.handle, .{ .largest = texture.largest, .layer = texture.layer, .is_cube = texture.cube }, if (texture.seen) null else texture, &why);
    // The game needn't wait for the rest
    Phases.hop(fibers, null) catch {};
    const reading = started catch |err| return unread(r, err, why);
    const c = Reads.finish(g, reading, gpa) catch |err| return unread(r, err, why);
    var what = infoOf(&c);
    what.isFlipped = isFlipped(g, &texture);
    const region = texture.region.get() orelse return Image.create(things, what, c.pixels) catch |err| rt.explain(r, error.Failed, "{t}", .{err});
    defer gpa.free(c.pixels);
    const whole = known(what, c.pixels) catch |err| return rt.explain(r, error.Unsupported, "can't crop this texture, as it's {t}, {d} by {d} with {d} levels: {t}", .{ c.format, c.width, c.height, c.levels, err });
    const part = images.cropped(gpa, things.tasks.fibers.io(), whole, region) catch |err| return switch (err) {
        error.Unsupported => rt.explain(r, error.Unsupported, "the region is outside the texture, or its format can't be cropped", .{}),
        else => rt.explain(r, error.Failed, "cropping it failed: {t}", .{err}),
    };
    const made_what: W.ImageInfo = .{
        .size = .{ .width = part.width, .height = part.height },
        .format = part.format,
        .levels = 1,
        .colorSpace = what.colorSpace,
        .sdrWhite = what.sdrWhite,
        .isCube = part.cube,
        .isFlipped = part.flipped,
    };
    return Image.create(things, made_what, part.pixels) catch |err| rt.explain(r, error.Failed, "{t}", .{err});
}

fn isFlipped(g: *Graphics, texture: *const W.GameTexture) bool {
    if (g.textures()) |seen| if (seen.describe(texture.handle)) |x| return seen.isFlipped(&x[0]);
    return Textures.flipped.load(.monotonic) and !texture.cube and !texture.target;
}

pub fn infoOf(c: *const gpu.Read) W.ImageInfo {
    return .{
        .size = .{ .width = c.width, .height = c.height },
        .format = c.format,
        .levels = c.levels,
        .colorSpace = switch (c.format) {
            .r16g16b16a16_sfloat, .r32g32b32a32_sfloat, .bc6h_ufloat => .scrgb,
            else => .srgb,
        },
        .isCube = c.is_cube,
        .isFlipped = c.is_up,
    };
}

/// Waits for the render thread, before we draw anything.
pub fn enterFrame(things: *Things) W.CaptureError.Error!void {
    const g = &things.display.graphics;
    const r = things.tasks.runtime;
    const phase = g.phases.find("Wraith.DrawUi");
    if (phase != .phase) return rt.explain(r, error.NoFrames, "no phases to read in", .{});
    g.phases.enter(things.tasks.fibers, phase.phase, phase.phase.moment(.before).?) catch |err| return switch (err) {
        error.NoFrames => rt.explain(r, error.NoFrames, "the game hasn't drawn a frame yet", .{}),
        else => rt.explain(r, error.Failed, "{t}", .{err}),
    };
}

const ReadError = Reads.Error || error{Freed};

pub fn unread(r: rt.Runtime, err: ReadError, why: Reads.Unsupported) W.CaptureError.Error {
    return switch (err) {
        error.NoFrames => rt.explain(r, error.NoFrames, "the game isn't drawing", .{}),
        error.Freed => rt.explain(r, error.Failed, "the game has freed it", .{}),
        error.Unknown => rt.explain(r, error.Failed, "the game has freed it, or it wasn't recorded as it was made", .{}),
        error.Unsupported => rt.explain(r, error.Unsupported, "can't read this texture, as {f}", .{why}),
        error.DeviceLost => rt.explain(r, error.Failed, "the game's graphics device is lost", .{}),
        error.OutOfMemory => rt.explain(r, error.Failed, "out of memory", .{}),
        error.Failed => rt.explain(r, error.Failed, "reading the texture failed", .{}),
    };
}

pub const Identified = skry.Result(W.CaptureError, W.TextureId);

pub fn identify(things: *Things, handle: u64) Skry.Promise(Identified) {
    return jobs.later(things.tasks, Identified, null, .{ things, handle }, struct {
        fn work(of: *Things, texture: u64, _: Allocator) Identified {
            return .from(identifyOn(of, texture));
        }
    }.work);
}

fn identifyOn(things: *Things, handle: u64) W.CaptureError.Error!W.TextureId {
    const g = &things.display.graphics;
    try enterFrame(things);
    var why: Reads.Unsupported = .not_2d;
    const started = Matches.start(g, handle, &why);
    Phases.hop(things.tasks.fibers, null) catch {};
    const one = started catch |err| return unread(things.tasks.runtime, err, why);
    return one.finish(g) catch |err| unread(things.tasks.runtime, err, why);
}

pub const Replacing = skry.Result(W.CaptureError, Skry.Owned);

/// Shows `image` instead, until the result is dropped.
pub fn replaceAll(things: *Things, id: W.TextureId, image: W.Image) Skry.Promise(Replacing) {
    const i = imageOf(image);
    return jobs.start(things.tasks, Replacing, if (i) |x| &x.thing else null, .{ things, id, i }, struct {
        fn run(of: *Things, to: W.TextureId, one: ?*Image, _: Allocator) Replacing {
            return .from(replacedAll(of, to, one));
        }
    }.run);
}

fn replacedAll(things: *Things, id: W.TextureId, image: ?*Image) W.CaptureError.Error!Skry.Owned {
    const seen, const api = try drawn(things);
    const source = try sourceOf(things, seen, api, image, Textures.flipped.load(.monotonic));
    defer source.release();
    return Matches.Want.create(things, seen, id, source) catch |err| unadded(things.tasks.runtime, err);
}

fn imageOf(image: W.Image) ?*Image {
    return if (image.table == &W.Image.Impl(Image).table) @ptrCast(@alignCast(image.self)) else null;
}

fn drawn(things: *Things) W.CaptureError.Error!struct { *Textures, W.GraphicsApi } {
    const g = &things.display.graphics;
    if (g.textures()) |seen| if (g.currentApi()) |api| return .{ seen, api };
    return rt.explain(things.tasks.runtime, error.NoFrames, "the game hasn't drawn a frame yet", .{});
}

/// `image` with all levels, in a format `api` takes. Last row first if `is_flipped`.
fn sourceOf(things: *Things, seen: *Textures, api: W.GraphicsApi, image: ?*Image, is_flipped: bool) W.CaptureError.Error!*Replaced.Source {
    const r = things.tasks.runtime;
    const i = image orelse return rt.explain(r, error.Unsupported, "the image isn't one of Wraith's", .{});
    const given = known(i.what, i.bytes) catch |err| return rt.explain(r, error.Unsupported, "can't use this image: {t}", .{err});
    if (given.cube) return rt.explain(r, error.Unsupported, "a cube can't be shown in place of a texture", .{});
    const io = things.tasks.fibers.io();
    // `edited` turns it right way up
    const turned = if (given.flipped != is_flipped) images.edited(gpa, io, given, .{ .flip = is_flipped }) catch |err| return rt.explain(r, error.Failed, "turning the image over failed: {t}", .{err}) else given;
    defer if (turned.pixels.ptr != given.pixels.ptr) gpa.free(turned.pixels);
    const pixels = Replacement.fitted(seen.replaced.a, io, turned, api) catch |err| return rt.explain(r, error.Failed, "converting the image failed: {t}", .{err});
    return Replaced.Source.create(seen.replaced.a, pixels) catch rt.explain(r, error.Failed, "out of memory", .{});
}

fn unadded(r: rt.Runtime, err: error{ OutOfMemory, Closing, Freed }) W.CaptureError.Error {
    return switch (err) {
        // The game may free it meanwhile
        error.Freed => rt.explain(r, error.Failed, "the game has freed it", .{}),
        error.OutOfMemory => rt.explain(r, error.Failed, "out of memory", .{}),
        error.Closing => rt.explain(r, error.Failed, "the plugin's unloading", .{}),
    };
}

pub fn replace(things: *Things, handle: u64, image: W.Image) Skry.Promise(Replacing) {
    const i = imageOf(image);
    return jobs.start(things.tasks, Replacing, if (i) |x| &x.thing else null, .{ things, handle, i }, struct {
        fn run(of: *Things, to: u64, one: ?*Image, _: Allocator) Replacing {
            return .from(Replacement.create(of, to, one));
        }
    }.run);
}

const Replacement = struct {
    thing: Things.Thing,
    replaced: *Replaced,
    one: *Replaced.One,

    fn create(things: *Things, handle: u64, image: ?*Image) W.CaptureError.Error!Skry.Owned {
        const r = things.tasks.runtime;
        const seen, const api = try drawn(things);
        try check(r, seen, handle);
        const is_flipped = if (seen.describe(handle)) |x| seen.isFlipped(&x[0]) else false;
        const source = try sourceOf(things, seen, api, image, is_flipped);
        defer source.release();
        return add(things, seen, handle, source) catch |err| unadded(r, err);
    }

    fn check(r: rt.Runtime, seen: *Textures, handle: u64) W.CaptureError.Error!void {
        return switch (seen.canReplace(handle)) {
            .yes => {},
            .freed => rt.explain(r, error.Failed, "the game has freed it, or it isn't one of its textures", .{}),
            .not_flat => rt.explain(r, error.Unsupported, "only 2D textures can be replaced", .{}),
        };
    }

    fn add(things: *Things, seen: *Textures, handle: u64, source: *Replaced.Source) error{ OutOfMemory, Closing, Freed }!Skry.Owned {
        const one = try seen.replaced.add(handle, source);
        errdefer seen.replaced.remove(one);
        if (seen.canReplace(handle) != .yes) return error.Freed;
        const x = try gpa.create(Replacement);
        errdefer gpa.destroy(x);
        x.* = .{ .thing = .{ .things = things, .end = end, .destroy = destroy }, .replaced = &seen.replaced, .one = one };
        try things.add(&x.thing);
        return .from(x);
    }

    /// With all levels, in a format `api` takes. Allocated with `a`.
    fn fitted(a: Allocator, io: std.Io, given: images.Image, api: W.GraphicsApi) images.Error!gpu.Picture {
        var image = given;
        // The game's view decides on sRGB
        image.format = gpu.withSrgb(given.format, false);
        const flat = try images.convert(a, io, image, formatFor(image, api));
        const has_all = flat.levels > 1 or (flat.width == 1 and flat.height == 1);
        defer if (!has_all) a.free(flat.pixels);
        const all = if (has_all) flat else try images.withLevels(a, io, flat);
        return .{ .format = all.format, .width = all.width, .height = all.height, .levels = all.levels, .bytes = all.pixels };
    }

    fn formatFor(image: images.Image, api: W.GraphicsApi) gpu.Format {
        const is_deep = switch (image.format) {
            .r16g16b16a16_sfloat, .r32g32b32a32_sfloat, .bc6h_ufloat => true,
            else => image.space == .scrgb,
        };
        const plain: gpu.Format = switch (api) {
            .d3d8 => .b8g8r8a8_unorm,
            .d3d9 => if (is_deep) .r16g16b16a16_sfloat else .b8g8r8a8_unorm,
            else => if (is_deep) .r16g16b16a16_sfloat else .r8g8b8a8_unorm,
        };
        // Compressed images need levels of their own
        if (image.levels < 2 or image.width % 4 != 0 or image.height % 4 != 0) return plain;
        return switch (image.format) {
            .bc1_rgba_unorm, .bc2_unorm, .bc3_unorm => if (api == .opengl) plain else image.format,
            .bc4_unorm, .bc5_unorm => switch (api) {
                .d3d10, .d3d11, .d3d12, .vulkan => image.format,
                else => plain,
            },
            .bc6h_ufloat, .bc7_unorm => switch (api) {
                .d3d11, .d3d12, .vulkan => image.format,
                else => plain,
            },
            else => plain,
        };
    }

    fn end(t: *Things.Thing) void {
        const x = t.as(Replacement);
        x.replaced.remove(x.one);
    }

    fn destroy(t: *Things.Thing) void {
        gpa.destroy(t.as(Replacement));
    }

    // `Skry.Owned`

    pub fn drop(x: *Replacement) void {
        x.thing.drop();
    }
};

const tests = struct {
    const testing = std.testing;
    const Harness = @import("../Harness.zig");

    test "pixels become an image, files of it and back, and one nobody drops goes with its plugin" {
        const io = testing.io;
        var h: Harness = undefined;
        try h.init(true);
        defer h.deinit();
        const all: W.Images = .from(@as(*Api, @ptrCast(&h.plugins[0].things)));

        const red = [4]u8{ 255, 0, 0, 255 };
        const pixels: [4][4]u8 = @splat(red);
        const bytes: []const u8 = @ptrCast(&pixels);
        const what: W.ImageInfo = .{ .size = .{ .width = 2, .height = 2 }, .format = .r8g8b8a8_unorm };
        const image = try all.make(what, bytes);
        defer image.drop();
        try testing.expectEqualSlices(u8, bytes, image.pixels());
        const swapped = try image.convert(.b8g8r8a8_unorm);
        try testing.expectEqual([4]u8{ 0, 0, 255, 255 }, swapped.pixels()[0..4].*);
        try testing.expectEqual(.b8g8r8a8_unorm, swapped.info().format);

        const file = try image.encode(.png);
        defer file.owner.drop();
        const back = try all.decode(file.bytes.slice(), .r8g8b8a8_unorm);
        defer back.drop();
        try testing.expectEqualSlices(u8, bytes, back.pixels());

        const flipped = try image.edited(.{ .red = false, .isFlipped = true });
        try testing.expectEqual([4]u8{ 0, 0, 0, 255 }, flipped.pixels()[0..4].*);
        const picture = try flipped.picture();
        try testing.expectEqual(2, picture.size().x);
        picture.drop();
        // Unloading drops it
        _ = try flipped.picture();

        var sides: [6][4]u8 = undefined;
        for (&sides, 0..) |*to, i| to.* = @splat(@intCast(i));
        const cube = try all.make(.{ .size = .{ .width = 1, .height = 1 }, .format = .r8g8b8a8_unorm, .isCube = true }, @ptrCast(&sides));
        const last = try cube.side(5);
        try testing.expectError(error.Unsupported, cube.side(6));
        const looks = [_]W.TextureView{ try flipped.view(), try cube.view(), try last.view() };
        cube.drop();
        try testing.expectEqual(5, last.pixels()[0]);
        try testing.expect(!last.info().isCube);
        last.drop();
        const given = try handOver(flipped, &h.plugins[1].things);
        defer given.drop();
        // Pixels outlive their plugin
        for (looks, [_]u32{ 2, 1, 1 }) |x, wide| {
            try testing.expectEqual(wide, x.info().?.size.width);
            try testing.expectEqualStrings("", x.problem());
            x.drop();
        }
        try testing.expectEqual(16, given.pixels().len);

        try testing.expectError(error.Unreadable, all.make(what, bytes[0..4]));
        try testing.expectError(error.Unsupported, all.decode("nothing", null));
        try testing.expectError(error.NoFrames, rt.await(io, capture(&h.plugins[0].things, true)));
        try testing.expectError(error.NoFrames, rt.await(io, read(&h.plugins[0].things, .{ .handle = 1 })));
    }
};

test {
    _ = tests;
}
