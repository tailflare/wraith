//! `Wraith.Images`: plugins' images and captured frames, through `lib_images`.

const std = @import("std");
const gpu = @import("lib_gpu");
const images = @import("lib_images");
const math = @import("lib_math");
const usage = @import("lib_usage");
const wraith = @import("wraith");
const rt = @import("skry_rt_zig");
const jobs = @import("../jobs.zig");
const Graphics = @import("Graphics.zig");
const Phases = @import("Phases.zig");
const Things = @import("../Things.zig");
const W = wraith.Wraith;
const Skry = wraith.Skry;
const Ui = @import("wraith_ui").Wraith.Ui;
const skry = wraith.skry;

const Allocator = std.mem.Allocator;
const Error = W.ImageError.Error;
const gpa = usage.heap.named("images");

pub const Made = skry.Result(W.ImageError, W.Image);

const Image = struct {
    thing: Things.Thing,
    what: W.ImageInfo,

    /// `gpa`'s.
    bytes: []const u8,

    /// `bytes`, which are `gpa`'s, are its own from here, and gone if it fails.
    fn create(things: *Things, what: W.ImageInfo, bytes: []const u8) error{ OutOfMemory, Closing }!W.Image {
        errdefer gpa.free(bytes);
        const i = try gpa.create(Image);
        errdefer gpa.destroy(i);
        i.* = .{ .thing = .{ .things = things, .end = end, .destroy = destroy }, .what = what, .bytes = bytes };
        try things.add(&i.thing);
        return .from(i);
    }

    /// Keeps its pixels until none of its plugin's code runs, as they may be in use.
    fn end(_: *Things.Thing) void {}

    fn destroy(t: *Things.Thing) void {
        const i = t.as(Image);
        gpa.free(i.bytes);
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

/// A picture a plugin draws. The screen may use it for longer.
const Picture = struct {
    thing: Things.Thing,
    image: *gpu.Image,

    fn of(from: *Image) !Ui.Picture {
        const things = from.thing.things;
        const io = things.tasks.fibers.io();
        const is = try known(from.what, from.bytes);
        const flat = if (is.format == .r8g8b8a8_unorm) is else try images.convert(gpa, io, is, .r8g8b8a8_unorm);
        defer if (flat.pixels.ptr != is.pixels.ptr) gpa.free(flat.pixels);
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

/// Moves an image from another plugin to `to`. That plugin must not be able to unload meanwhile.
pub fn handOver(given: W.Image, to: *Things) error{ OutOfMemory, Closing, NotOurs }!W.Image {
    defer given.drop();
    if (given.table != &W.Image.Impl(Image).table) return error.NotOurs;
    const i: *Image = @ptrCast(@alignCast(given.self));
    const bytes = i.bytes;
    i.bytes = &.{};
    return Image.create(to, i.what, bytes);
}

/// A plugin's `Things`, as its `Wraith.Images`.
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
};

/// The picture in `file`, as the plugin's.
pub fn decoded(things: *Things, file: []const u8, to: ?gpu.Format) Made {
    if (to) |f| if (f.info() == null) return .from(explained(things, error.Unsupported));
    const image = images.decode(gpa, file) catch |err| return .from(explained(things, err));
    const want = to orelse image.format;
    if (want == image.format) return made(things, image);
    defer gpa.free(image.pixels);
    return made(things, images.convert(gpa, things.tasks.fibers.io(), image, want));
}

/// `pixels` as `lib_images` has them, once they're as many as `what` takes.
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
        .pixels = pixels,
    };
    try image.check();
    return image;
}

/// What `lib_images` gave, as the plugin's.
fn made(things: *Things, given: images.Error!images.Image) Made {
    const image = given catch |err| return .from(explained(things, err));
    const what: W.ImageInfo = .{
        .size = .{ .width = image.width, .height = image.height },
        .format = image.format,
        .levels = image.levels,
        .colorSpace = switch (image.space) {
            .srgb => .srgb,
            .scrgb => .scrgb,
            .hdr10 => .hdr10,
        },
        .sdrWhite = image.white,
    };
    return .from(Image.create(things, what, image.pixels) catch |err| return .from(explained(things, err)));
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

/// The game's next frame, read back on its render thread by a task of the plugin's.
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
    const given = readBack(g, frame);
    // The rest isn't the game's to wait for
    Phases.hop(fibers, null) catch {};
    const c = given catch |err| return switch (err) {
        error.NoFrames => rt.explain(r, error.NoFrames, "the game isn't drawing", .{}),
        error.Unsupported => rt.explain(r, error.Unsupported, "can't read the game's frames", .{}),
        error.DeviceLost => rt.explain(r, error.Failed, "the game's graphics device is lost", .{}),
        error.OutOfMemory => rt.explain(r, error.Failed, "out of memory", .{}),
        error.Failed => rt.explain(r, error.Failed, "reading the frame failed", .{}),
    };
    const what: W.ImageInfo = .{
        .size = .{ .width = c.width, .height = c.height },
        .format = c.format,
        .colorSpace = frame.?.colorSpace,
        .sdrWhite = frame.?.sdrWhite,
    };
    return Image.create(things, what, c.pixels) catch |err| rt.explain(r, error.Failed, "{t}", .{err});
}

/// In a draw phase.
fn readBack(g: *Graphics, frame: ?W.Frame) (gpu.CaptureError || error{NoFrames})!gpu.Captured {
    const f = frame orelse return error.NoFrames;
    const device = f.device.get() orelse return error.NoFrames;
    return gpu.capture(gpa, device, .{ f.size.width, f.size.height }, .{ .ctx = g, .pass = passOn });
}

/// One of the game's textures, read back on its render thread by a task of the plugin's.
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
    const phase = g.phases.find("Wraith.DrawUi");
    if (phase != .phase) return rt.explain(r, error.NoFrames, "no phases to read in", .{});
    g.phases.enter(fibers, phase.phase, phase.phase.moment(.before).?) catch |err| return switch (err) {
        error.NoFrames => rt.explain(r, error.NoFrames, "the game hasn't drawn a frame yet", .{}),
        else => rt.explain(r, error.Failed, "{t}", .{err}),
    };
    var why: gpu.Unsupported = .api;
    const given = readOn(g, g.currentFrame(), texture, &why);
    // The rest isn't the game's to wait for
    Phases.hop(fibers, null) catch {};
    const c = given catch |err| return switch (err) {
        error.NoFrames => rt.explain(r, error.NoFrames, "the game isn't drawing", .{}),
        error.Freed => rt.explain(r, error.Failed, "the game has freed it", .{}),
        error.Unsupported => rt.explain(r, error.Unsupported, "can't read this texture, as {f}", .{why}),
        error.DeviceLost => rt.explain(r, error.Failed, "the game's graphics device is lost", .{}),
        error.OutOfMemory => rt.explain(r, error.Failed, "out of memory", .{}),
        error.Failed => rt.explain(r, error.Failed, "reading the texture failed", .{}),
    };
    const what: W.ImageInfo = .{
        .size = .{ .width = c.width, .height = c.height },
        .format = c.format,
        .levels = c.levels,
        .colorSpace = switch (c.format) {
            .r16g16b16a16_sfloat, .r32g32b32a32_sfloat, .bc6h_ufloat => .scrgb,
            else => .srgb,
        },
    };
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
    };
    return Image.create(things, made_what, part.pixels) catch |err| rt.explain(r, error.Failed, "{t}", .{err});
}

/// In a draw phase.
fn readOn(g: *Graphics, frame: ?W.Frame, texture: W.GameTexture, why: *gpu.Unsupported) (gpu.CaptureError || error{ NoFrames, Freed })!gpu.Read {
    const f = frame orelse return error.NoFrames;
    const device = f.device.get() orelse return error.NoFrames;
    const held = if (texture.seen) held: {
        const seen = g.resources() orelse return error.Freed;
        break :held seen.holdTexture(texture.handle) orelse return error.Freed;
    } else null;
    defer if (held) |h| h.drop();
    return gpu.read(gpa, device, .{
        .handle = texture.handle,
        .state = texture.state,
        .format = texture.format,
        .width = texture.size.width,
        .height = texture.size.height,
        .levels = texture.levels,
        .largest = texture.largest,
    }, .{ .ctx = g, .pass = passOn }, why);
}

/// `gpu.Chain`'s. `ctx` is the `Graphics`.
pub fn passOn(ctx: *anyopaque, signal: u64) ?[]const u64 {
    const g: *Graphics = @ptrCast(@alignCast(ctx));
    return (g.paths orelse return null).chainOn(signal);
}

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
    // Nobody drops this one
    _ = try flipped.picture();

    const given = try handOver(flipped, &h.plugins[1].things);
    defer given.drop();
    try testing.expectEqual(16, given.pixels().len);

    try testing.expectError(error.Unreadable, all.make(what, bytes[0..4]));
    try testing.expectError(error.Unsupported, all.decode("nothing", null));
    try testing.expectError(error.NoFrames, rt.await(io, capture(&h.plugins[0].things, true)));
    try testing.expectError(error.NoFrames, rt.await(io, read(&h.plugins[0].things, .{ .handle = 1 })));
}
