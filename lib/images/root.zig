//! Images in memory: reading, writing, converting formats and tone mapping HDR. Everything goes through 32-bit float RGBA.

const std = @import("std");
const texzel = @import("texzel");
const math = @import("lib_math");

const core = texzel.core;
const Allocator = std.mem.Allocator;

pub const Format = core.Format;

/// What files are written as.
pub const Kind = texzel.container.Kind;

pub const Error = error{
    /// Not a picture, or one cut short.
    Unreadable,

    /// The format or file isn't supported.
    Unsupported,

    OutOfMemory,

    /// `io`'s task is.
    Canceled,
};

/// What its values mean.
pub const Space = enum {
    srgb,

    /// Linear, 1 being 80 nits.
    scrgb,

    /// BT.2020 with PQ.
    hdr10,
};

const Float = texzel.pixel_formats.RGBA32F;
const Raw = core.RawImageData(Float);
const integers = @import("integers.zig");

pub const Image = struct {
    width: u32,
    height: u32,
    format: Format,

    /// Each half the last.
    levels: u32 = 1,

    space: Space = .srgb,

    /// Where SDR white is, in nits, for HDR.
    white: f32 = 200,

    /// Brightness left unchanged when tone mapping, with white as 1. At 0, everything is dimmed to make room for highlights.
    knee: f32 = 0,

    /// The biggest level first, from its top left with no gaps.
    pixels: []const u8,

    /// Six square ones one after another, each with its levels: +X, -X, +Y, -Y, +Z and -Z.
    cube: bool = false,

    /// Its last row is first. `edited` and files but DDS and KTX2 turn it over.
    flipped: bool = false,

    fn shape(i: *const Image) core.Shape {
        return .{ .format = i.format, .width = i.width, .height = i.height, .levels = i.levels, .cube = i.cube };
    }

    /// One of a cube's. Any other only has the first, itself.
    pub fn side(i: *const Image, n: usize) Image {
        if (!i.cube) return i.*;
        const size = i.shape().itemSize();
        var out = i.*;
        out.cube = false;
        out.pixels = i.pixels[size * n ..][0..size];
        return out;
    }

    fn sides(i: *const Image) usize {
        return if (i.cube) 6 else 1;
    }

    /// Fails if `pixels` is the wrong length for its size and format.
    pub fn check(i: *const Image) error{Unreadable}!void {
        const s = i.shape();
        // Counting never needs more than this
        if (i.levels > core.texture.max_levels) return error.Unreadable;
        s.check() catch return error.Unreadable;
        if (s.dataSize() != i.pixels.len) return error.Unreadable;
    }

    fn level(i: *const Image, l: u32) []const u8 {
        return (core.Texture.view(i.shape(), .item_major, i.pixels) catch unreachable).surface(0, l) catch unreachable;
    }

    fn whitest(i: *const Image) f32 {
        return if (std.math.isFinite(i.white) and i.white > 0) i.white else 200;
    }

    /// One of a single channel is grey. Integers are as they are.
    fn float(i: *const Image, a: Allocator, io: ?std.Io, l: u32) Error!*Raw {
        return i.rows(a, io, l, 0, i.shape().levelDimensions(l).height);
    }

    /// As `float`, `count` rows from `first`, which is on a block's edge.
    fn rows(i: *const Image, a: Allocator, io: ?std.Io, l: u32, first: u32, count: u32) Error!*Raw {
        const block = i.format.block() orelse return error.Unsupported;
        const size: core.Dimensions = .{ .width = i.shape().levelDimensions(l).width, .height = count };
        const from = i.level(l)[first / block.height * i.format.pitch(size).row ..];
        if (i.isInteger()) return integers.decode(a, i.format, size, from);
        const raw = texzel.decodeSurface(a, Float, i.format, size, from, .{ .io = io }) catch |err| return switch (err) {
            error.OutOfMemory => error.OutOfMemory,
            error.Canceled => error.Canceled,
            else => error.Unsupported,
        };
        if (i.isSingle()) for (raw.data) |*p| {
            p.g = p.r;
            p.b = p.r;
        };
        return raw;
    }

    /// Level `l`'s rows, a few at a time, as all as floats could be hundreds of MB. Each is on an edge of `to`'s blocks too.
    fn bands(i: *const Image, l: u32, to: Format) Bands {
        const size = i.shape().levelDimensions(l);
        const from_block = if (i.format.block()) |b| b.height else 1;
        const to_block = if (to.block()) |b| b.height else 1;
        const edge = @as(u32, from_block) * to_block;
        return .{ .height = size.height, .step = @max(band_pixels / @max(size.width, 1) / edge, 1) * edge };
    }

    fn isInteger(i: *const Image) bool {
        const info = i.format.info() orelse return false;
        return info.numeric == .uint or info.numeric == .sint;
    }

    fn isSingle(i: *const Image) bool {
        const info = i.format.info() orelse return false;
        return switch (info.layout) {
            .unpacked => |u| std.mem.eql(u8, u.channels, "r"),
            else => i.format == .bc4_unorm or i.format == .bc4_snorm,
        };
    }

    /// Its colours could be brighter than white.
    fn isHdr(i: *const Image) bool {
        return i.space != .srgb;
    }
};

const band_pixels = 1 << 18;

const Bands = struct {
    height: u32,
    step: u32,
    at: u32 = 0,

    const Band = struct { first: u32, count: u32 };

    fn next(b: *Bands) ?Band {
        if (b.at >= b.height) return null;
        defer b.at += b.step;
        return .{ .first = b.at, .count = @min(b.step, b.height - b.at) };
    }
};

/// Decodes the first picture or cube in `file`, keeping its format. Pixels are allocated with `a`. Floats are linear.
pub fn decode(a: Allocator, file: []const u8) Error!Image {
    var t = texzel.readTexture(a, file, .{}) catch |err| return switch (err) {
        error.OutOfMemory => error.OutOfMemory,
        error.UnsupportedFormat => error.Unsupported,
        else => error.Unreadable,
    };
    defer t.deinit();
    const s = t.shape;
    if (s.depth != 1) return error.Unsupported;
    var out: Image = .{ .width = s.width, .height = s.height, .format = s.format, .levels = s.levels, .cube = s.cube, .pixels = undefined };
    // White is 1, like anything linear
    if (texzel.Transfer.of(s.format) == .linear) {
        out.space = .scrgb;
        out.white = 80;
    }
    const pixels = try a.alloc(u8, out.shape().dataSize());
    errdefer a.free(pixels);
    var at: usize = 0;
    for (0..out.sides()) |n| for (0..s.levels) |l| {
        const from = t.surface(n, @intCast(l)) catch return error.Unreadable;
        @memcpy(pixels[at..][0..from.len], from);
        at += from.len;
    };
    out.pixels = pixels;
    return out;
}

/// `what` with each of a cube's sides.
fn bySide(a: Allocator, io: ?std.Io, image: Image, comptime what: anytype, args: anytype) Error!Image {
    var bytes: std.ArrayList(u8) = .empty;
    errdefer bytes.deinit(a);
    var out: Image = undefined;
    for (0..6) |n| {
        out = try @call(.auto, what, .{ a, io, image.side(n) } ++ args);
        defer a.free(out.pixels);
        if (n == 0) try bytes.ensureTotalCapacityPrecise(a, out.pixels.len * 6);
        bytes.appendSliceAssumeCapacity(out.pixels);
    }
    if (out.width != out.height) return error.Unsupported;
    out.cube = true;
    out.pixels = try bytes.toOwnedSlice(a);
    return out;
}

/// Encodes it as a file, allocated with `a`. DDS and KTX2 keep everything. The rest get the first level, of a cube's first side, in SDR except EXR. No JPEG.
pub fn encode(a: Allocator, io: ?std.Io, image: Image, kind: Kind) Error![]u8 {
    try image.check();
    switch (kind) {
        .jpeg => return error.Unsupported,
        .dds, .ktx2 => {
            const t = core.Texture.view(image.shape(), .item_major, image.pixels) catch return error.Unreadable;
            return texzel.writeTexture(a, t, kind, .{}) catch |err| if (err == error.OutOfMemory) error.OutOfMemory else error.Unsupported;
        },
        inline .png, .bmp, .tga, .exr => |k| {
            const raw = try image.float(a, io, 0);
            defer raw.deinit();
            if (image.flipped) turnOver(raw);
            if (image.space == .hdr10) toScrgb(raw.data);
            const linear = k == .exr;
            if (!linear and image.isHdr()) toneMap(raw.data, image.whitest(), peakOf(raw.data, image.whitest()), image.knee);
            if (linear and !image.isHdr()) texzel.retransfer(raw.data, .srgb, .linear);
            const written = switch (k) {
                .exr => texzel.writeFile(a, .exr, Float, raw, .{ .alpha = hasAlpha(raw.data) }),
                inline else => |other| texzel.writeFile(a, @field(texzel.FileFormat, @tagName(other)), Float, raw, .{}),
            };
            return written catch |err| if (err == error.OutOfMemory) error.OutOfMemory else error.Unsupported;
        },
    }
}

fn hasAlpha(pixels: []const Float) bool {
    for (pixels) |p| if (p.a != 1) return true;
    return false;
}

/// Converts it to `format`, allocated with `a`. Tone maps HDR if needed. HDR10 becomes scRGB floats. All levels use the first one's peak so they match.
pub fn convert(a: Allocator, io: ?std.Io, image: Image, format: Format) Error!Image {
    try image.check();
    var out = image;
    // They could be anything, so white means nothing
    if (image.format != format and image.isInteger()) return error.Unsupported;
    if (image.format == format) {
        out.pixels = try a.dupe(u8, image.pixels);
        return out;
    }
    const floats = texzel.Transfer.of(format) == .linear;
    out.format = format;
    out.space = switch (image.space) {
        .srgb => .srgb,
        .scrgb => if (floats) .scrgb else .srgb,
        .hdr10 => if (floats) .scrgb else if (format == .a2b10g10r10_unorm or format == .a2r10g10b10_unorm) .hdr10 else .srgb,
    };
    const maps = image.isHdr() and out.space == .srgb;
    var bytes: std.ArrayList(u8) = .empty;
    errdefer bytes.deinit(a);
    out.shape().check() catch return error.Unsupported;
    try bytes.ensureTotalCapacityPrecise(a, out.shape().dataSize());
    var peak: f32 = 1;
    if (maps) for (0..image.sides()) |n| {
        const one = image.side(n);
        var bands = one.bands(0, format);
        while (bands.next()) |b| {
            const raw = try one.rows(a, io, 0, b.first, b.count);
            defer raw.deinit();
            if (image.space == .hdr10) toScrgb(raw.data);
            peak = @max(peak, peakOf(raw.data, image.whitest()));
        }
    };
    for (0..image.sides()) |n| for (0..image.levels) |l| {
        const one = image.side(n);
        var bands = one.bands(@intCast(l), format);
        while (bands.next()) |b| {
            const raw = try one.rows(a, io, @intCast(l), b.first, b.count);
            defer raw.deinit();
            if (image.space == .hdr10 and out.space != .hdr10) toScrgb(raw.data);
            if (maps) toneMap(raw.data, image.whitest(), peak, image.knee);
            try append(a, io, &bytes, raw, format);
        }
    };
    out.pixels = try bytes.toOwnedSlice(a);
    return out;
}

/// A copy with mipmaps made from the first level, allocated with `a`. Averages in linear light, weighted by alpha so edges don't darken.
pub fn withLevels(a: Allocator, io: ?std.Io, image: Image) Error!Image {
    try image.check();
    if (image.cube) return bySide(a, io, image, withLevels, .{});
    var out = image;
    out.levels = core.mips.count(.{ .width = image.width, .height = image.height });
    var bytes: std.ArrayList(u8) = .empty;
    errdefer bytes.deinit(a);
    try bytes.ensureTotalCapacityPrecise(a, out.shape().itemSize());
    // Keep the first as it was, as compressing it again loses quality
    bytes.appendSliceAssumeCapacity(image.level(0));
    if (out.levels > 1) {
        const options: core.mips.Options = .{ .srgb = !image.isHdr() };
        const second = try halved(a, io, image, options);
        defer second.deinit();
        const chain = core.mips.generate(a, Float, second, options) catch |err| return if (err == error.OutOfMemory) error.OutOfMemory else error.Unsupported;
        defer chain.deinit();
        try core.mips.bleedFloat(a, second, .{});
        try append(a, io, &bytes, second, image.format);
        for (chain.levels) |l| try append(a, io, &bytes, l, image.format);
    }
    out.pixels = try bytes.toOwnedSlice(a);
    return out;
}

/// The first level at half its size, as `core.mips` makes one, without all of it as floats.
fn halved(a: Allocator, io: ?std.Io, image: Image, options: core.mips.Options) Error!*Raw {
    const size = core.mips.dimensionsOf(.{ .width = image.width, .height = image.height }, 1);
    const out = try Raw.init(a, size);
    errdefer out.deinit();
    @memset(out.data, .{ .r = 0, .g = 0, .b = 0, .a = 0 });
    var bands = image.bands(0, image.format);
    while (bands.next()) |b| {
        const raw = try image.rows(a, io, 0, b.first, b.count);
        defer raw.deinit();
        for (raw.data) |*p| p.* = core.mips.toWorking(p.*, options);
        for (0..b.count) |r| {
            const row = raw.data[r * image.width ..][0..image.width];
            for (sharesOf(b.first + @as(u32, @intCast(r)), image.height, size.height)) |y| {
                if (y.by == 0) continue;
                const to = out.data[@as(usize, y.to) * size.width ..][0..size.width];
                for (row, 0..) |p, x| for (sharesOf(@intCast(x), image.width, size.width)) |s| {
                    if (s.by == 0) continue;
                    const by = s.by * y.by;
                    const o = &to[s.to];
                    o.* = .{ .r = o.r + p.r * by, .g = o.g + p.g * by, .b = o.b + p.b * by, .a = o.a + p.a * by };
                };
            }
        }
    }
    for (out.data) |*p| p.* = core.mips.fromWorking(p.*, options);
    return out;
}

/// How much of a texel is in each it's averaged into, at most two.
const Share = struct { to: u32 = 0, by: f32 = 0 };

fn sharesOf(i: u32, from: u32, to: u32) [2]Share {
    // In parts of a texel, `to` to each and `from` to one that's made
    const start = @as(u64, i) * to;
    const end = start + to;
    const first = start / from;
    const edge = @min((first + 1) * from, end);
    const whole: f32 = @floatFromInt(from);
    return .{
        .{ .to = @intCast(first), .by = @as(f32, @floatFromInt(edge - start)) / whole },
        .{ .to = @intCast(@min(first + 1, to - 1)), .by = @as(f32, @floatFromInt(end - edge)) / whole },
    };
}

/// At another size and in the same format, allocated with `a`. The smaller levels are made again, if it has any.
pub fn resized(a: Allocator, io: ?std.Io, image: Image, width: u32, height: u32) Error!Image {
    try image.check();
    if (image.cube) return bySide(a, io, image, resized, .{ width, height });
    var out = image;
    out.width = width;
    out.height = height;
    out.levels = 1;
    if (width == 0 or height == 0) return error.Unsupported;
    out.shape().check() catch return error.Unsupported;
    // PQ can't be averaged
    if (image.space == .hdr10) return error.Unsupported;
    const linear = image.isHdr() or texzel.Transfer.of(image.format) == .linear;
    const is_smaller = width <= image.width / 2 and height <= image.height / 2;
    const raw = if (is_smaller) try halved(a, io, image, .{ .srgb = !linear }) else try image.float(a, io, 0);
    defer raw.deinit();
    const to = try core.resize(a, Float, raw, out.shape().levelDimensions(0), .{ .srgb = !linear });
    defer to.deinit();
    var bytes: std.ArrayList(u8) = .empty;
    errdefer bytes.deinit(a);
    try append(a, io, &bytes, to, image.format);
    out.pixels = try bytes.toOwnedSlice(a);
    if (image.levels == 1) return out;
    defer a.free(out.pixels);
    return withLevels(a, io, out);
}

/// How `edited` differs from the original.
pub const Edit = struct {
    /// Only this level, or the last if there aren't as many. Null for all of them.
    level: ?u32 = null,

    /// Red, green, blue and alpha. One alone is grey, and without alpha it's solid.
    channels: [4]bool = @splat(true),

    /// In stops.
    exposure: f32 = 0,

    flip: bool = false,

    /// From the least of the first level to its most, as black to white.
    stretch: bool = false,

    /// HDR as SDR, with 1 as white and what's brighter cut off.
    clip: bool = false,
};

/// Applies `edit`, in `a`. Gives 8 bits a channel, half floats for HDR and floats, or whole ones for integers unless it's stretched or clipped.
pub fn edited(a: Allocator, io: ?std.Io, image: Image, given: Edit) Error!Image {
    try image.check();
    var edit = given;
    edit.flip = given.flip != image.flipped;
    const first = if (edit.level) |l| @min(l, image.levels - 1) else 0;
    const levels = if (edit.level == null) image.levels else 1;
    const size = image.shape().levelDimensions(first);
    const floats = image.isHdr() or texzel.Transfer.of(image.format) == .linear;
    const is_linear = image.isHdr() and !edit.stretch;
    const clips = is_linear and edit.clip;
    const format: Format = if (edit.stretch or clips) .r8g8b8a8_unorm else if (image.isInteger()) .r32g32b32a32_sfloat else if (floats) .r16g16b16a16_sfloat else .r8g8b8a8_unorm;
    var range: [2]f32 = .{ std.math.inf(f32), -std.math.inf(f32) };
    if (edit.stretch) for (0..image.sides()) |n| {
        const one = image.side(n);
        var bands = one.bands(first, format);
        while (bands.next()) |b| {
            const raw = try one.rows(a, io, first, b.first, b.count);
            defer raw.deinit();
            if (image.space == .hdr10) toScrgb(raw.data);
            const its = rangeOf(raw.data);
            range = .{ @min(range[0], its[0]), @max(range[1], its[1]) };
        }
    };
    var total: usize = 0;
    for (first..first + levels) |l| total += format.imageSize(image.shape().levelDimensions(@intCast(l)));
    var bytes: std.ArrayList(u8) = .empty;
    errdefer bytes.deinit(a);
    try bytes.ensureTotalCapacityPrecise(a, total * image.sides());
    for (0..image.sides()) |n| for (first..first + levels) |i| {
        const one = image.side(n);
        const l: u32 = @intCast(i);
        if (image.format == .r8g8b8a8_unorm and !edit.stretch) {
            // Pictures being viewed are in this format, and shaded over and over
            const from = one.level(l);
            shade(@ptrCast(from), @ptrCast(try bytes.addManyAsSlice(a, from.len)), image.shape().levelDimensions(l).width, edit);
            continue;
        }
        const its = image.shape().levelDimensions(l);
        const row = format.pitch(its).row;
        const to = bytes.addManyAsSliceAssumeCapacity(row * its.height);
        var bands = one.bands(l, format);
        while (bands.next()) |b| {
            const raw = try one.rows(a, io, l, b.first, b.count);
            defer raw.deinit();
            if (image.space == .hdr10) toScrgb(raw.data);
            if (edit.stretch) stretch(raw.data, range);
            editFloats(raw, edit, is_linear);
            if (clips) clip(raw.data);
            const at = if (edit.flip) its.height - b.first - b.count else b.first;
            try encodeInto(io, raw, format, to[at * row ..][0 .. b.count * row]);
        }
    };
    return .{ .cube = image.cube, .width = size.width, .height = size.height, .format = format, .levels = levels, .space = if (is_linear and !clips) .scrgb else .srgb, .white = image.white, .pixels = try bytes.toOwnedSlice(a) };
}

/// The least and most of its colours, but for those that aren't numbers.
fn rangeOf(pixels: []const Float) [2]f32 {
    var out: [2]f32 = .{ std.math.inf(f32), -std.math.inf(f32) };
    for (pixels) |p| for ([_]f32{ p.r, p.g, p.b }) |v| if (std.math.isFinite(v)) {
        out = .{ @min(out[0], v), @max(out[1], v) };
    };
    return out;
}

fn stretch(pixels: []Float, range: [2]f32) void {
    const least, const most = range;
    if (most <= least) return;
    for (pixels) |*p| for ([_]*f32{ &p.r, &p.g, &p.b }) |v| {
        v.* = if (std.math.isNan(v.*)) 0 else std.math.clamp((v.* - least) / (most - least), 0, 1);
    };
}

/// The first level's `rect`, clamped to the image, allocated with `a`. Keeps the format when it's on block edges, else as `edited` gives it.
pub fn cropped(a: Allocator, io: ?std.Io, image: Image, rect: math.Rect) Error!Image {
    try image.check();
    if (image.cube) return bySide(a, io, image, cropped, .{rect});
    const x = @min(@as(u32, @intCast(@max(rect.x, 0))), image.width);
    const y = @min(@as(u32, @intCast(@max(rect.y, 0))), image.height);
    const width = @min(rect.width, image.width - x);
    const height = @min(rect.height, image.height - y);
    if (width == 0 or height == 0) return error.Unsupported;
    var out = image;
    out.width = width;
    out.height = height;
    out.levels = 1;
    const region: texzel.core.region.Region = .{ .x = x, .y = y, .width = width, .height = height };
    const dims: texzel.core.Dimensions = .{ .width = image.width, .height = image.height };
    if (texzel.core.region.fitsBlocks(image.format, dims, region)) {
        const pixels = try a.alloc(u8, texzel.core.region.size(image.format, region));
        errdefer a.free(pixels);
        texzel.core.region.copy(image.format, dims, image.level(0), region, pixels) catch return error.Unsupported;
        out.pixels = pixels;
        return out;
    }
    const block: u32 = if (image.format.block()) |b| b.height else 1;
    const top = y / block * block;
    const raw = try image.rows(a, io, 0, top, y + height - top);
    defer raw.deinit();
    if (image.space == .hdr10) toScrgb(raw.data);
    const floats = image.isHdr() or texzel.Transfer.of(image.format) == .linear;
    out.format = if (floats) .r16g16b16a16_sfloat else .r8g8b8a8_unorm;
    out.space = if (image.isHdr()) .scrgb else .srgb;
    const part = try Raw.init(a, .{ .width = width, .height = height, .depth = 1 });
    defer part.deinit();
    for (0..height) |r| @memcpy(part.data[r * width ..][0..width], raw.data[(y - top + r) * image.width + x ..][0..width]);
    var bytes: std.ArrayList(u8) = .empty;
    errdefer bytes.deinit(a);
    try append(a, io, &bytes, part, out.format);
    out.pixels = try bytes.toOwnedSlice(a);
    return out;
}

/// The channel that's on, or null unless it's the only one.
fn alone(channels: [4]bool) ?usize {
    var on: usize = 0;
    for (channels) |one| on += @intFromBool(one);
    return if (on == 1) std.mem.findScalar(bool, &channels, true) else null;
}

/// `editFloats` directly on sRGB bytes.
fn shade(from: []const [4]u8, to: [][4]u8, width: usize, edit: Edit) void {
    var bright: [256]u8 = undefined;
    const by = std.math.exp2(edit.exposure);
    for (&bright, 0..) |*b, i| {
        const v = @as(f32, @floatFromInt(i)) / 255;
        b.* = if (edit.exposure == 0) @intCast(i) else @round(std.math.clamp(core.conversion.linearToSrgb(core.conversion.srgbToLinear(v) * by), 0, 1) * 255);
    }
    const only = alone(edit.channels);
    const height = from.len / width;
    for (0..height) |y| {
        const row = from[(if (edit.flip) height - 1 - y else y) * width ..][0..width];
        const out = to[y * width ..][0..width];
        if (only) |c| {
            for (row, out) |p, *o| {
                const v = if (c == 3) p[3] else bright[p[c]];
                o.* = .{ v, v, v, 255 };
            }
        } else for (row, out) |p, *o| o.* = .{
            if (edit.channels[0]) bright[p[0]] else 0,
            if (edit.channels[1]) bright[p[1]] else 0,
            if (edit.channels[2]) bright[p[2]] else 0,
            if (edit.channels[3]) p[3] else 255,
        };
    }
}

fn editFloats(raw: *Raw, edit: Edit, is_linear: bool) void {
    if (edit.exposure != 0) {
        // The light is doubled, not the sRGB value
        if (!is_linear) texzel.retransfer(raw.data, .srgb, .linear);
        const by = std.math.exp2(edit.exposure);
        for (raw.data) |*p| {
            p.r *= by;
            p.g *= by;
            p.b *= by;
        }
        if (!is_linear) texzel.retransfer(raw.data, .linear, .srgb);
    }
    const only = alone(edit.channels);
    if (!std.mem.allEqual(bool, &edit.channels, true)) for (raw.data) |*p| {
        const was = [4]f32{ p.r, p.g, p.b, p.a };
        p.* = if (only) |c| .{ .r = was[c], .g = was[c], .b = was[c], .a = 1 } else .{
            .r = if (edit.channels[0]) was[0] else 0,
            .g = if (edit.channels[1]) was[1] else 0,
            .b = if (edit.channels[2]) was[2] else 0,
            .a = if (edit.channels[3]) was[3] else 1,
        };
    };
    if (edit.flip) turnOver(raw);
}

fn turnOver(raw: *Raw) void {
    const width = raw.dimensions.width;
    const height = raw.dimensions.height;
    for (0..height / 2) |y| for (raw.data[y * width ..][0..width], raw.data[(height - 1 - y) * width ..][0..width]) |*x, *z| std.mem.swap(Float, x, z);
}

fn append(a: Allocator, io: ?std.Io, bytes: *std.ArrayList(u8), raw: *const Raw, format: Format) Error!void {
    return encodeInto(io, raw, format, try bytes.addManyAsSlice(a, format.imageSize(raw.dimensions)));
}

fn encodeInto(io: ?std.Io, raw: *const Raw, format: Format, to: []u8) Error!void {
    texzel.encodeSurfaceInto(format, Float, raw.dimensions, raw.data, to, .{ .io = io }) catch |err| return switch (err) {
        error.Canceled => error.Canceled,
        else => error.Unsupported,
    };
}

// HDR

fn toScrgb(pixels: []Float) void {
    for (pixels) |*p| {
        const r = pqNits(p.r) / 80;
        const g = pqNits(p.g) / 80;
        const b = pqNits(p.b) / 80;
        p.r = 1.660491 * r - 0.587641 * g - 0.072850 * b;
        p.g = -0.124550 * r + 1.132900 * g - 0.008349 * b;
        p.b = -0.018151 * r - 0.100579 * g + 1.118730 * b;
    }
}

/// ST 2084's curve, back to nits.
fn pqNits(c: f32) f32 {
    const e = std.math.pow(f32, std.math.clamp(c, 0, 1), 1.0 / 78.84375);
    return 10000 * std.math.pow(f32, @max(e - 0.8359375, 0) / (18.8515625 - 18.6875 * e), 1.0 / 0.1593017578125);
}

/// Converts linear to sRGB, with 1 as white.
fn clip(pixels: []Float) void {
    for (pixels) |*p| inline for (.{ "r", "g", "b" }) |name| {
        const v = @field(p, name);
        @field(p, name) = core.conversion.linearToSrgb(if (std.math.isNan(v)) 0 else std.math.clamp(v, 0, 1));
    };
}

/// The brightest of any colour, `white` nits being 1, and no less than that.
fn peakOf(pixels: []const Float, white: f32) f32 {
    var peak: f32 = 1;
    for (pixels) |p| {
        const brightest = @max(p.r, p.g, p.b) * 80 / white;
        if (std.math.isFinite(brightest)) peak = @max(peak, brightest);
    }
    return peak;
}

/// Converts scRGB to sRGB, with `white` nits as 1 and highlights rolled off up to `peak`. Uses the same curve for all channels to keep the hue. Changes nothing if nothing is brighter than white.
fn toneMap(pixels: []Float, white: f32, peak: f32, knee: f32) void {
    const scale = 80 / white;
    const room = 1 - knee;
    const most = (peak - knee) / room;
    for (pixels) |*p| {
        const brightest = @max(0, p.r, p.g, p.b) * scale;
        const over = (brightest - knee) / room;
        const by = if (over > 0) scale * (knee + room * over * (1 + over / most / most) / (1 + over)) / brightest else scale;
        inline for (.{ "r", "g", "b" }) |name| {
            const v = @field(p, name) * by;
            @field(p, name) = core.conversion.linearToSrgb(if (std.math.isFinite(v)) v else 0);
        }
    }
}

const tests = struct {
    test "a depth is stretched, and integers are read" {
        const a = std.testing.allocator;
        const depths = [4]f32{ 0.001, 0.003, 0.002, std.math.nan(f32) };
        const depth: Image = .{ .width = 2, .height = 2, .format = .r32_sfloat, .pixels = std.mem.sliceAsBytes(&depths) };
        const grey = try edited(a, null, depth, .{ .stretch = true });
        defer a.free(grey.pixels);
        try std.testing.expectEqualSlices(u8, &.{ 0, 0, 0, 255, 255, 255, 255, 255, 128, 128, 128, 255, 0, 0, 0, 255 }, grey.pixels);

        const numbers = [2]u32{ 0, 70000 };
        const is: Image = .{ .width = 2, .height = 1, .format = .r32_uint, .pixels = std.mem.sliceAsBytes(&numbers) };
        const plain = try edited(a, null, is, .{});
        defer a.free(plain.pixels);
        try std.testing.expectEqual(.r32g32b32a32_sfloat, plain.format);
        try std.testing.expectEqualSlices(u8, std.mem.sliceAsBytes(&[8]f32{ 0, 0, 0, 1, 70000, 70000, 70000, 1 }), plain.pixels);
        // The same once it's been through that
        for ([_]Image{ is, plain }) |from| {
            const white = try edited(a, null, from, .{ .stretch = true });
            defer a.free(white.pixels);
            try std.testing.expectEqualSlices(u8, &.{ 0, 0, 0, 255, 255, 255, 255, 255 }, white.pixels);
        }
        try std.testing.expectError(error.Unsupported, convert(a, null, is, .r8g8b8a8_unorm));

        const two = [2]i8{ -3, 5 };
        const signed = try edited(a, null, .{ .width = 1, .height = 1, .format = .r8g8_sint, .pixels = @ptrCast(&two) }, .{});
        defer a.free(signed.pixels);
        try std.testing.expectEqualSlices(u8, std.mem.sliceAsBytes(&[4]f32{ -3, 5, 0, 1 }), signed.pixels);
    }

    const testing = std.testing;

    test "what's darker than the knee stays as HDR's tone mapped, and all of it with nothing brighter than white" {
        const a = testing.allocator;
        const half = 188.0 / 255.0;
        for ([_]f32{ 1, 4 }, [_]f32{ 1, 0.96 }) |brightest, white| {
            const pixels = [_][4]f32{ @splat(core.conversion.srgbToLinear(@as(f32, half))), @splat(1), @splat(brightest) };
            const flat = try convert(a, null, .{ .width = 3, .height = 1, .format = .r32g32b32a32_sfloat, .space = .scrgb, .white = 80, .knee = 0.8, .pixels = std.mem.asBytes(&pixels) }, .r8g8b8a8_unorm);
            defer a.free(flat.pixels);
            try testing.expectEqual(188, flat.pixels[0]);
            try testing.expectApproxEqAbs(white * 255, @as(f32, @floatFromInt(flat.pixels[4])), 5);
            try testing.expectEqual(255, flat.pixels[8]);
        }
    }

    test "levels are made down to one pixel, and are there through conversion and a DDS" {
        const a = testing.allocator;
        var texels: [4 * 2 * 4]u8 = undefined;
        for (&texels, 0..) |*b, i| b.* = @intCast((i * 7) % 256);
        const image: Image = .{ .width = 4, .height = 2, .format = .r8g8b8a8_unorm, .pixels = &texels };
        const all = try withLevels(a, null, image);
        defer a.free(all.pixels);
        try testing.expectEqual(3, all.levels);
        try testing.expectEqual((8 + 2 + 1) * 4, all.pixels.len);
        try testing.expectEqualSlices(u8, &texels, all.level(0));

        const floats = try convert(a, null, all, .r32g32b32a32_sfloat);
        defer a.free(floats.pixels);
        try testing.expectEqual(3, floats.levels);
        try testing.expectEqual((8 + 2 + 1) * 16, floats.pixels.len);

        const file = try encode(a, null, all, .dds);
        defer a.free(file);
        const back = try decode(a, file);
        defer a.free(back.pixels);
        try testing.expectEqual(3, back.levels);
        try testing.expectEqualSlices(u8, all.pixels, back.pixels);
    }

    test "one with its last row first is turned over once, and stays as it is in a DDS" {
        const a = testing.allocator;
        const texels = [4][4]u8{ .{ 1, 0, 0, 255 }, .{ 2, 0, 0, 255 }, .{ 3, 0, 0, 255 }, .{ 4, 0, 0, 255 } };
        const image: Image = .{ .width = 1, .height = 4, .format = .r8g8b8a8_unorm, .flipped = true, .pixels = @ptrCast(&texels) };
        const turned = try edited(a, null, image, .{});
        defer a.free(turned.pixels);
        try testing.expect(!turned.flipped and turned.pixels[0] == 4 and turned.pixels[12] == 1);
        const as_is = try edited(a, null, image, .{ .flip = true });
        defer a.free(as_is.pixels);
        try testing.expectEqualSlices(u8, image.pixels, as_is.pixels);
        const part = try cropped(a, null, image, .{ .x = 0, .y = 1, .width = 1, .height = 2 });
        defer a.free(part.pixels);
        try testing.expect(part.flipped and part.pixels[0] == 2);
        for ([_]Kind{ .png, .dds }, [_]u8{ 4, 1 }) |kind, first| {
            const file = try encode(a, null, image, kind);
            defer a.free(file);
            const back = try decode(a, file);
            defer a.free(back.pixels);
            try testing.expectEqual(first, back.pixels[0]);
        }
    }

    test "a cube's sides are each changed, and a DDS has them all" {
        const a = testing.allocator;
        var texels: [6 * 4 * 4 * 4]u8 = undefined;
        for (&texels, 0..) |*b, i| b.* = @intCast(i / (4 * 4 * 4) * 40);
        const image: Image = .{ .width = 4, .height = 4, .format = .r8g8b8a8_unorm, .cube = true, .pixels = &texels };
        const all = try withLevels(a, null, image);
        defer a.free(all.pixels);
        try testing.expectEqual(6 * (16 + 4 + 1) * 4, all.pixels.len);
        const file = try encode(a, null, all, .dds);
        defer a.free(file);
        const back = try decode(a, file);
        defer a.free(back.pixels);
        try testing.expect(back.cube);
        try testing.expectEqualSlices(u8, all.pixels, back.pixels);
        const floats = try convert(a, null, back, .r32g32b32a32_sfloat);
        defer a.free(floats.pixels);
        const small = try resized(a, null, floats, 2, 2);
        defer a.free(small.pixels);
        // Stretched alike
        const white = try edited(a, null, small, .{ .level = 1, .stretch = true });
        defer a.free(white.pixels);
        try testing.expectEqual(6 * 4, white.pixels.len);
        for (0..6) |n| try testing.expectApproxEqAbs(@as(f32, @floatFromInt(n * 51)), @as(f32, @floatFromInt(white.side(n).pixels[0])), 1);
        const part = try cropped(a, null, image, .{ .x = 1, .y = 1, .width = 2, .height = 2 });
        defer a.free(part.pixels);
        try testing.expectEqual(200, part.side(5).pixels[0]);
        try testing.expectError(error.Unsupported, cropped(a, null, image, .{ .x = 0, .y = 0, .width = 2, .height = 1 }));
        try testing.expectError(error.Unreadable, withLevels(a, null, .{ .width = 4, .height = 4, .format = .r8g8b8a8_unorm, .cube = true, .pixels = texels[0..64] }));
    }

    test "one of many bands is as it is in one, with odd sizes and blocks too" {
        const a = testing.allocator;
        const width = 513;
        const height = 1031;
        const texels = try a.alloc([4]u8, width * height);
        defer a.free(texels);
        for (texels, 0..) |*t, i| t.* = .{ @truncate(i * 7), @truncate(i / width), @truncate(i / 3), if (i % 5 == 0) 0 else @truncate((i / 11) | 1) };
        const image: Image = .{ .width = width, .height = height, .format = .r8g8b8a8_unorm, .pixels = std.mem.sliceAsBytes(texels) };
        var bands = image.bands(0, .bc1_rgba_unorm);
        try testing.expect(bands.next().?.count < height);

        // Its levels are texzel's of the whole
        const whole = try image.float(a, null, 0);
        defer whole.deinit();
        const chain = try core.mips.generate(a, Float, whole, .{ .srgb = true });
        defer chain.deinit();
        const all = try withLevels(a, null, image);
        defer a.free(all.pixels);
        try testing.expectEqual(chain.levels.len + 1, all.levels);
        for (chain.levels, 1..) |want, l| {
            const got: []const [4]u8 = @ptrCast(all.level(@intCast(l)));
            for (want.data, got) |w, g| for ([4]f32{ w.r, w.g, w.b, w.a }, g) |x, y| try testing.expectApproxEqAbs(x * 255, @as(f32, @floatFromInt(y)), 1.01);
        }

        const other = try convert(a, null, image, .b8g8r8a8_unorm);
        defer a.free(other.pixels);
        const up = try edited(a, null, image, .{ .flip = true });
        defer a.free(up.pixels);
        const other_up = try edited(a, null, other, .{ .flip = true });
        defer a.free(other_up.pixels);
        try testing.expectEqualSlices(u8, up.pixels, other_up.pixels);

        const blocks = try convert(a, null, image, .bc1_rgba_unorm);
        defer a.free(blocks.pixels);
        try testing.expectEqual(blocks.shape().itemSize(), blocks.pixels.len);
        const part = try cropped(a, null, blocks, .{ .x = 5, .y = 701, .width = 9, .height = 6 });
        defer a.free(part.pixels);
        const plain = try convert(a, null, blocks, .r8g8b8a8_unorm);
        defer a.free(plain.pixels);
        for (0..6) |y| try testing.expectEqualSlices(u8, plain.pixels[((701 + y) * width + 5) * 4 ..][0 .. 9 * 4], part.pixels[y * 9 * 4 ..][0 .. 9 * 4]);
    }

    test "nothing takes a big one as floats whole" {
        var counted: Biggest = .{};
        const a = counted.allocator();
        const side = 2048;
        const pixels = try testing.allocator.alloc(u8, side * side * 4);
        defer testing.allocator.free(pixels);
        @memset(pixels, 90);
        const image: Image = .{ .width = side, .height = side, .format = .b8g8r8a8_unorm, .pixels = pixels };
        const plain = try edited(a, null, image, .{ .channels = .{ true, true, true, false } });
        defer a.free(plain.pixels);
        const all = try withLevels(a, null, plain);
        defer a.free(all.pixels);
        const small = try resized(a, null, plain, 64, 64);
        defer a.free(small.pixels);
        // As floats it'd be four times as many
        try testing.expect(counted.most <= all.pixels.len);
    }

    /// Its biggest allocation.
    const Biggest = struct {
        most: usize = 0,

        const child = testing.allocator;

        fn allocator(b: *Biggest) Allocator {
            return .{ .ptr = b, .vtable = &.{ .alloc = alloc, .resize = resize, .remap = remap, .free = free } };
        }

        fn note(ctx: *anyopaque, len: usize) void {
            const b: *Biggest = @ptrCast(@alignCast(ctx));
            b.most = @max(b.most, len);
        }

        fn alloc(ctx: *anyopaque, len: usize, alignment: std.mem.Alignment, ret: usize) ?[*]u8 {
            note(ctx, len);
            return child.rawAlloc(len, alignment, ret);
        }

        fn resize(ctx: *anyopaque, memory: []u8, alignment: std.mem.Alignment, len: usize, ret: usize) bool {
            note(ctx, len);
            return child.rawResize(memory, alignment, len, ret);
        }

        fn remap(ctx: *anyopaque, memory: []u8, alignment: std.mem.Alignment, len: usize, ret: usize) ?[*]u8 {
            note(ctx, len);
            return child.rawRemap(memory, alignment, len, ret);
        }

        fn free(_: *anyopaque, memory: []u8, alignment: std.mem.Alignment, ret: usize) void {
            child.rawFree(memory, alignment, ret);
        }
    };

    test "a clear one keeps its colors in its levels, once it's made solid" {
        const a = std.testing.allocator;
        const pixels: [4][4]u8 = @splat(.{ 200, 100, 50, 0 });
        const clear: Image = .{ .width = 2, .height = 2, .format = .r8g8b8a8_unorm, .pixels = std.mem.sliceAsBytes(&pixels) };
        const solid = try edited(a, null, clear, .{ .channels = .{ true, true, true, false } });
        defer a.free(solid.pixels);
        const all = try withLevels(a, null, solid);
        defer a.free(all.pixels);
        for ([_]u8{ 200, 100, 50, 255 }, all.level(1)) |want, got| try std.testing.expectApproxEqAbs(@as(f32, @floatFromInt(want)), @as(f32, @floatFromInt(got)), 1);
    }

    test "another size, with its levels" {
        const a = testing.allocator;
        const texels: [64][4]u8 = @splat(.{ 200, 40, 90, 255 });
        const image: Image = .{ .width = 8, .height = 8, .format = .r8g8b8a8_unorm, .pixels = std.mem.asBytes(&texels) };
        const wide = try resized(a, null, image, 12, 4);
        defer a.free(wide.pixels);
        try testing.expectEqual(1, wide.levels);
        try testing.expectEqualSlices(u8, std.mem.asBytes(texels[0..48]), wide.pixels);

        const all = try withLevels(a, null, image);
        defer a.free(all.pixels);
        const small = try resized(a, null, all, 4, 4);
        defer a.free(small.pixels);
        try testing.expectEqual(3, small.levels);
        try testing.expectEqualSlices(u8, std.mem.asBytes(texels[0 .. 16 + 4 + 1]), small.pixels);

        const blocks = try convert(a, null, image, .bc7_unorm);
        defer a.free(blocks.pixels);
        const bigger = try resized(a, null, blocks, 16, 16);
        defer a.free(bigger.pixels);
        try testing.expectEqual(16 * 16, bigger.pixels.len);
        try testing.expectError(error.Unsupported, resized(a, null, image, 0, 4));
    }

    test "one level, upside down, brighter, and by channel" {
        const a = testing.allocator;
        const pixels = [_][4]u8{ .{ 10, 20, 30, 40 }, .{ 188, 0, 0, 255 }, .{ 99, 98, 97, 96 } };
        const image: Image = .{ .width = 1, .height = 2, .format = .r8g8b8a8_unorm, .levels = 2, .pixels = std.mem.asBytes(&pixels) };
        const Case = struct { Edit, []const [4]u8 };
        for ([_]Case{
            .{ .{}, &pixels },
            .{ .{ .level = 0 }, pixels[0..2] },
            .{ .{ .level = 7 }, pixels[2..] },
            .{ .{ .flip = true, .level = 0 }, &.{ pixels[1], pixels[0] } },
            .{ .{ .channels = .{ true, false, true, false }, .level = 0 }, &.{ .{ 10, 0, 30, 255 }, .{ 188, 0, 0, 255 } } },
            .{ .{ .channels = .{ false, false, false, true }, .level = 0 }, &.{ .{ 40, 40, 40, 255 }, .{ 255, 255, 255, 255 } } },
            // Half of white's light is 188
            .{ .{ .level = 0, .exposure = 1, .channels = .{ true, false, false, true } }, &.{ .{ 18, 0, 0, 40 }, .{ 255, 0, 0, 255 } } },
        }) |case| {
            // As bytes, then through floats
            const other = try convert(a, null, image, .b8g8r8a8_unorm);
            defer a.free(other.pixels);
            for ([_]Image{ image, other }) |from| {
                const is = try edited(a, null, from, case[0]);
                defer a.free(is.pixels);
                try testing.expectEqual(case[1].len * 4, is.pixels.len);
                for (std.mem.sliceAsBytes(case[1]), is.pixels) |want, got| try testing.expectApproxEqAbs(@as(f32, @floatFromInt(want)), @as(f32, @floatFromInt(got)), 1);
            }
        }
        const bright = [_][4]f16{.{ 4, 1, 0.5, 1 }};
        const hdr: Image = .{ .width = 1, .height = 1, .format = .r16g16b16a16_sfloat, .space = .scrgb, .pixels = std.mem.asBytes(&bright) };
        const is = try edited(a, null, hdr, .{ .exposure = -1 });
        defer a.free(is.pixels);
        try testing.expectEqual([4]f16{ 2, 0.5, 0.25, 1 }, @as([4]f16, @bitCast(is.pixels[0..8].*)));
        const clipped = try edited(a, null, hdr, .{ .exposure = -1, .clip = true });
        defer a.free(clipped.pixels);
        try testing.expectEqual(.srgb, clipped.space);
        try testing.expectEqualSlices(u8, &.{ 255, 188, 137, 255 }, clipped.pixels);
    }

    test "a crop keeps its format on block edges, and is decoded off them" {
        const a = testing.allocator;
        var texels: [4 * 3]u32 = undefined;
        for (&texels, 0..) |*t, i| t.* = @intCast(i);
        const image: Image = .{ .width = 4, .height = 3, .format = .r8g8b8a8_unorm, .levels = 1, .pixels = std.mem.sliceAsBytes(&texels) };
        const part = try cropped(a, null, image, .{ .x = 1, .y = 1, .width = 9, .height = 1 });
        defer a.free(part.pixels);
        try testing.expectEqual(3, part.width);
        try testing.expectEqualSlices(u8, std.mem.sliceAsBytes(texels[5..8]), part.pixels);
        try testing.expectError(error.Unsupported, cropped(a, null, image, .{ .x = 4, .y = 0, .width = 1, .height = 1 }));

        // Two by one blocks of BC1, the second all one colour
        var blocks: [16]u8 = @splat(0);
        blocks[8..12].* = .{ 0xff, 0xff, 0xff, 0xff };
        const bc: Image = .{ .width = 8, .height = 4, .format = .bc1_rgba_unorm, .pixels = &blocks };
        const aligned = try cropped(a, null, bc, .{ .x = 4, .y = 0, .width = 4, .height = 4 });
        defer a.free(aligned.pixels);
        try testing.expectEqual(.bc1_rgba_unorm, aligned.format);
        try testing.expectEqualSlices(u8, blocks[8..], aligned.pixels);
        const off = try cropped(a, null, bc, .{ .x = 5, .y = 1, .width = 2, .height = 2 });
        defer a.free(off.pixels);
        try testing.expectEqual(.r8g8b8a8_unorm, off.format);
        try testing.expectEqual(2 * 2 * 4, off.pixels.len);
        try testing.expectEqual(255, off.pixels[0]);
    }

    test "pixels that aren't as many as its size says are refused" {
        const zeros: [20]u8 = @splat(0);
        var image: Image = .{ .width = 2, .height = 2, .format = .r8g8b8a8_unorm, .pixels = &zeros };
        try testing.expectError(error.Unreadable, image.check());
        image.levels = 3;
        try testing.expectError(error.Unreadable, image.check());
        image.levels = 2;
        try image.check();
        try testing.expectError(error.Unreadable, decode(testing.allocator, "BM nothing"));
        try testing.expectError(error.Unsupported, decode(testing.allocator, "GIF89a"));
    }

    test "HDR is rolled off below white in SDR, and is as it was in an EXR" {
        const a = testing.allocator;
        // SDR white at 160 nits, then four times that, then half of it
        const pixels = [_][4]f16{ .{ 2, 2, 2, 1 }, .{ 8, 8, 8, 1 }, .{ 1, 0, 0, 1 } };
        const image: Image = .{ .width = 3, .height = 1, .format = .r16g16b16a16_sfloat, .space = .scrgb, .white = 160, .pixels = std.mem.asBytes(&pixels) };
        const sdr = try convert(a, null, image, .r8g8b8a8_unorm);
        defer a.free(sdr.pixels);
        try testing.expectEqual(.srgb, sdr.space);
        const p = std.mem.bytesAsSlice([4]u8, sdr.pixels);
        try testing.expectEqual(255, p[1][0]);
        try testing.expect(p[0][0] > 180 and p[0][0] < 255);
        try testing.expectEqual(0, p[2][1]);

        const file = try encode(a, null, image, .exr);
        defer a.free(file);
        const back = try decode(a, file);
        defer a.free(back.pixels);
        try testing.expectEqual(.scrgb, back.space);
        const floats = std.mem.bytesAsSlice([4]f32, back.pixels);
        try testing.expectEqual([4]f32{ 8, 8, 8, 1 }, floats[1]);

        // 203 nits
        const ten = [_]u32{594 | (594 << 10) | (594 << 20) | (3 << 30)};
        const hdr10: Image = .{ .width = 1, .height = 1, .format = .a2b10g10r10_unorm, .space = .hdr10, .pixels = std.mem.asBytes(&ten) };
        const scrgb = try convert(a, null, hdr10, .r32g32b32a32_sfloat);
        defer a.free(scrgb.pixels);
        try testing.expectEqual(.scrgb, scrgb.space);
        for (std.mem.bytesAsSlice(f32, scrgb.pixels)[0..3]) |v| try testing.expectApproxEqAbs(203.0 / 80.0, v, 0.02);
    }
};

test {
    _ = tests;
}
