const std = @import("std");
const Ui = @import("wraith_ui").Wraith.Ui;
const paint = @import("paint.zig");
const Color = paint.Color;

const Theme = @This();

name: []const u8,
shade: Shade,
colors: Colors,

/// By `highlight.Kind`.
code: Code,

/// By `Lines.Level`.
log: Log,

/// Colours along panels' tops, by name.
neon: [3][]const u8,

/// From 0 to 1.
glow: f32,

/// From 0 to 1.
shadow: f32,

/// How much of bottom right corners is cut off.
cuts: Cuts,

/// Of the background, so pictures can stand out.
pub const Shade = enum { dark, light };

pub const Cuts = struct { card: f32, panel: f32, dialog: f32 };

/// As plugins get them, packed like `paint`'s.
pub const Colors = Ui.Colors;

fn find(colors: *const Colors, name: []const u8) ?Color {
    inline for (@typeInfo(Colors).@"struct".field_names) |n| if (std.mem.eql(u8, n, name)) return @field(colors, n);
    return null;
}

pub const Code = struct {
    plain: Color,
    comment: Color,
    string: Color,
    escape: Color,
    number: Color,
    constant: Color,
    keyword: Color,
    operator: Color,
    type: Color,
    function: Color,
    attribute: Color,
    punctuation: Color,
};

pub const Log = struct {
    err: Color,
    warn: Color,
    info: Color,
    debug: Color,
    trace: Color,
};

/// With colours as text, like `#ff8000`.
fn Read(T: type) type {
    return struct {
        colors: T,

        pub fn jsonParse(a: std.mem.Allocator, source: anytype, options: std.json.ParseOptions) !@This() {
            const names = @typeInfo(T).@"struct".field_names;
            const text = try std.json.innerParse(@Struct(.auto, null, names, &@splat([]const u8), &@splat(.{})), a, source, options);
            var out: T = undefined;
            inline for (names) |name| @field(out, name) = paint.parse(@field(text, name)) orelse return error.InvalidCharacter;
            return .{ .colors = out };
        }
    };
}

const File = struct {
    name: []const u8,
    shade: Shade,
    colors: Read(Colors),
    code: Read(Code),
    log: Read(Log),
    neon: [3][]const u8,
    glow: f32,
    shadow: f32,
    cuts: Cuts,
};

/// Its text must outlive it.
pub fn parse(arena: std.mem.Allocator, json: []const u8) !Theme {
    const f = try std.json.parseFromSliceLeaky(File, arena, json, .{});
    const colors = f.colors.colors;
    for (f.neon) |name| if (find(&colors, name) == null) return error.NoSuchColor;
    return .{ .name = f.name, .shade = f.shade, .colors = colors, .code = f.code.colors, .log = f.log.colors, .neon = f.neon, .glow = f.glow, .shadow = f.shadow, .cuts = f.cuts };
}

pub fn neonStops(t: *const Theme) [3]paint.Stop {
    var out: [3]paint.Stop = undefined;
    for (&out, t.neon, 0..) |*s, name, i| s.* = .{ .at = @as(f32, @floatFromInt(i)) / 2, .color = find(&t.colors, name).? };
    return out;
}
