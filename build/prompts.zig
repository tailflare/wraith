//! Makes one icon font of SVGs, and a list of their names in the order of their letters, which start at `first`.

const std = @import("std");

/// Past Lucide's icons, and before the brands'.
const first = 0xF200;

/// Units across each SVG's 64.
const em = 1024;
const scale = em / 64;

/// Left empty on both sides of each.
const side = 2 * scale;

const Point = struct { x: i16, y: i16, on: bool };
const Contour = []const Point;

pub fn main(init: std.process.Init) !void {
    const a = init.arena.allocator();
    const args = try init.minimal.args.toSlice(a);
    const cwd = std.Io.Dir.cwd();
    const paths = try a.dupe([]const u8, @ptrCast(args[3..]));
    std.mem.sort([]const u8, paths, {}, struct {
        fn less(_: void, x: []const u8, y: []const u8) bool {
            return std.mem.lessThan(u8, std.fs.path.stem(x), std.fs.path.stem(y));
        }
    }.less);

    var names: std.Io.Writer.Allocating = .init(a);
    try names.writer.print("//! Generated from `lib/ui/draw/prompts`.\n\npub const ttf = @embedFile(\"{s}\");\n\npub const first = 0x{x};\n\npub const names = [_][]const u8{{\n", .{ std.fs.path.basename(args[1]), first });
    const glyphs = try a.alloc([]const Contour, paths.len);
    for (paths, glyphs) |path, *glyph| {
        const svg = try cwd.readFileAlloc(init.io, path, a, .unlimited);
        glyph.* = read(a, svg) catch |err| {
            std.log.err("{s}: {t}. Only paths of M, L, Q and Z on a 64 by 64 canvas work", .{ path, err });
            return err;
        };
        try names.writer.print("    \"{f}\",\n", .{std.zig.fmtString(std.fs.path.stem(path))});
    }
    try names.writer.writeAll("};\n");
    try cwd.writeFile(init.io, .{ .sub_path = args[1], .data = try font(a, glyphs) });
    try cwd.writeFile(init.io, .{ .sub_path = args[2], .data = names.written() });
}

/// An SVG's outlines, moved to the left edge.
fn read(a: std.mem.Allocator, svg: []const u8) ![]const Contour {
    if (std.mem.find(u8, svg, "width=\"64\" height=\"64\"") == null) return error.WrongSize;
    for ([_][]const u8{ "transform", "<circle", "<rect", "<ellipse", "<poly", "<line" }) |other| if (std.mem.find(u8, svg, other) != null) return error.NotOnlyPaths;
    var all: std.ArrayList(Contour) = .empty;
    var rest = svg;
    while (std.mem.find(u8, rest, " d=\"")) |at| {
        const from = rest[at + 4 ..];
        const end = std.mem.findScalar(u8, from, '"') orelse return error.Unclosed;
        try outlines(a, from[0..end], &all);
        rest = from[end..];
    }
    if (all.items.len == 0) return error.Empty;
    var left: i16 = std.math.maxInt(i16);
    for (all.items) |c| for (c) |p| {
        left = @min(left, p.x);
    };
    for (all.items) |c| for (@constCast(c)) |*p| {
        p.x += side - left;
    };
    return all.items;
}

fn outlines(a: std.mem.Allocator, path: []const u8, all: *std.ArrayList(Contour)) !void {
    var parts: Parts = .{ .text = path };
    var now: std.ArrayList(Point) = .empty;
    var how: u8 = 0;
    while (parts.more()) {
        if (parts.letter()) |l| how = l;
        switch (how) {
            'M' => {
                try close(a, &now, all);
                try add(a, &now, try parts.point(true));
                how = 'L';
            },
            'L' => try add(a, &now, try parts.point(true)),
            'Q' => {
                try add(a, &now, try parts.point(false));
                try add(a, &now, try parts.point(true));
            },
            'Z', 'z' => {},
            else => return error.UnknownCommand,
        }
    }
    try close(a, &now, all);
}

fn add(a: std.mem.Allocator, to: *std.ArrayList(Point), p: Point) !void {
    const last = to.getLastOrNull();
    if (last == null or !std.meta.eql(last.?, p)) try to.append(a, p);
}

fn close(a: std.mem.Allocator, now: *std.ArrayList(Point), all: *std.ArrayList(Contour)) !void {
    if (now.items.len > 1 and std.meta.eql(now.items[0], now.getLast())) _ = now.pop();
    if (now.items.len > 2) try all.append(a, try now.toOwnedSlice(a)) else now.clearRetainingCapacity();
}

const Parts = struct {
    text: []const u8,
    at: usize = 0,

    fn more(p: *Parts) bool {
        while (p.at < p.text.len and (p.text[p.at] == ' ' or p.text[p.at] == ',' or p.text[p.at] == '\n')) p.at += 1;
        return p.at < p.text.len;
    }

    fn letter(p: *Parts) ?u8 {
        if (!std.ascii.isAlphabetic(p.text[p.at])) return null;
        defer p.at += 1;
        return p.text[p.at];
    }

    fn point(p: *Parts, on: bool) !Point {
        const x = try p.number();
        const y = try p.number();
        return .{ .x = @trunc(@round(x * scale)), .y = @trunc(@round(em - y * scale)), .on = on };
    }

    fn number(p: *Parts) !f32 {
        if (!p.more()) return error.TooShort;
        const from = p.at;
        if (p.text[p.at] == '-') p.at += 1;
        while (p.at < p.text.len and (std.ascii.isDigit(p.text[p.at]) or p.text[p.at] == '.')) p.at += 1;
        return std.fmt.parseFloat(f32, p.text[from..p.at]);
    }
};

const Bounds = struct {
    left: i16 = std.math.maxInt(i16),
    bottom: i16 = std.math.maxInt(i16),
    right: i16 = std.math.minInt(i16),
    top: i16 = std.math.minInt(i16),

    fn add(b: *Bounds, glyph: []const Contour) void {
        for (glyph) |c| for (c) |p| {
            b.* = .{ .left = @min(b.left, p.x), .bottom = @min(b.bottom, p.y), .right = @max(b.right, p.x), .top = @max(b.top, p.y) };
        };
    }
};

/// A TrueType font with only the tables ImGui reads.
fn font(a: std.mem.Allocator, glyphs: []const []const Contour) ![]const u8 {
    const count: u16 = @intCast(glyphs.len + 1);
    var glyf: Bytes = .init(a);
    var loca: Bytes = .init(a);
    var hmtx: Bytes = .init(a);
    var all: Bounds = .{};
    // The first is what a missing letter gets, which is empty
    try loca.put(.{ @as(u32, 0), @as(u32, 0) });
    try hmtx.put(.{ @as(u16, em), @as(i16, 0) });
    for (glyphs) |glyph| {
        var b: Bounds = .{};
        b.add(glyph);
        all.add(glyph);
        try outline(&glyf, glyph, b);
        try loca.put(.{glyf.size()});
        try hmtx.put(.{ @as(u16, @intCast(b.right + side)), b.left });
    }

    var head: Bytes = .init(a);
    // Its magic number, no flags, no dates, regular, 8 pixels at least, and `loca` in whole bytes
    try head.put(.{ @as(u32, 0x10000), @as(u32, 0x10000), @as(u32, 0), @as(u32, 0x5F0F3CF5), @as(u16, 0), @as(u16, em), @as(u64, 0), @as(u64, 0) });
    try head.put(.{ all.left, all.bottom, all.right, all.top, @as(u16, 0), @as(u16, 8), @as(i16, 2), @as(i16, 1), @as(i16, 0) });
    var hhea: Bytes = .init(a);
    try hhea.put(.{ @as(u32, 0x10000), @as(i16, em), @as(i16, 0), @as(i16, 0), @as(u16, em) });
    for (0..11) |_| try hhea.put(.{@as(u16, 0)});
    try hhea.put(.{count});
    var maxp: Bytes = .init(a);
    try maxp.put(.{ @as(u32, 0x5000), count });

    // One run of letters from `first`, then the one that ends the list
    var cmap: Bytes = .init(a);
    try cmap.put(.{ @as(u16, 0), @as(u16, 1), @as(u16, 3), @as(u16, 1), @as(u32, 12) });
    try cmap.put(.{ @as(u16, 4), @as(u16, 32), @as(u16, 0), @as(u16, 4), @as(u16, 4), @as(u16, 1), @as(u16, 0) });
    try cmap.put(.{ @as(u16, @intCast(first + glyphs.len - 1)), @as(u16, 0xFFFF), @as(u16, 0), @as(u16, first), @as(u16, 0xFFFF) });
    try cmap.put(.{ @as(u16, 0x10000 + 1 - first), @as(u16, 1), @as(u16, 0), @as(u16, 0) });

    const Table = struct { tag: *const [4]u8, bytes: []const u8 };
    const tables = [_]Table{
        .{ .tag = "cmap", .bytes = cmap.written() },
        .{ .tag = "glyf", .bytes = glyf.written() },
        .{ .tag = "head", .bytes = head.written() },
        .{ .tag = "hhea", .bytes = hhea.written() },
        .{ .tag = "hmtx", .bytes = hmtx.written() },
        .{ .tag = "loca", .bytes = loca.written() },
        .{ .tag = "maxp", .bytes = maxp.written() },
    };
    var out: Bytes = .init(a);
    try out.put(.{ @as(u32, 0x10000), @as(u16, tables.len), @as(u16, 64), @as(u16, 2), @as(u16, tables.len * 16 - 64) });
    var at: u32 = 12 + 16 * tables.len;
    for (tables) |t| {
        try out.to.writer.writeAll(t.tag);
        try out.put(.{ @as(u32, 0), at, @as(u32, @intCast(t.bytes.len)) });
        at = std.mem.alignForward(u32, at + @as(u32, @intCast(t.bytes.len)), 4);
    }
    for (tables) |t| {
        try out.to.writer.writeAll(t.bytes);
        try out.pad();
    }
    return out.written();
}

fn outline(out: *Bytes, glyph: []const Contour, b: Bounds) !void {
    try out.put(.{ @as(i16, @intCast(glyph.len)), b.left, b.bottom, b.right, b.top });
    var last: usize = 0;
    for (glyph) |c| {
        last += c.len;
        try out.put(.{@as(u16, @intCast(last - 1))});
    }
    try out.put(.{@as(u16, 0)});
    for (glyph) |c| for (c) |p| try out.put(.{@as(u8, @intFromBool(p.on))});
    inline for (.{ "x", "y" }) |along| {
        var was: i16 = 0;
        for (glyph) |c| for (c) |p| {
            const now = @field(p, along);
            try out.put(.{now - was});
            was = now;
        };
    }
    try out.pad();
}

/// Numbers, big end first.
const Bytes = struct {
    to: std.Io.Writer.Allocating,

    fn init(a: std.mem.Allocator) Bytes {
        return .{ .to = .init(a) };
    }

    fn put(b: *Bytes, values: anytype) !void {
        inline for (values) |v| try b.to.writer.writeInt(@TypeOf(v), v, .big);
    }

    fn pad(b: *Bytes) !void {
        while (b.written().len % 4 != 0) try b.to.writer.writeByte(0);
    }

    fn written(b: *Bytes) []const u8 {
        return b.to.written();
    }

    fn size(b: *Bytes) u32 {
        return @intCast(b.written().len);
    }
};
