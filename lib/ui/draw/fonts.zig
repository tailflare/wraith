//! The fonts, each merged with Lucide's icons, brand logos and Windows' fonts for other scripts, mapped once for all.

const std = @import("std");
const c = @import("lib_imgui").c;
const os = @import("lib_os");
const Win32 = os.sys.Win32;
const Io = std.Io;

const lucide = @embedFile("fonts/Lucide.ttf");
const mono_ttf = @embedFile("fonts/JetBrainsMono-Regular.ttf");
const prompts = @import("prompts.zig").ttf;
const simple_icons = @embedFile("fonts/SimpleIcons.ttf");
const wraith = @embedFile("fonts/Wraith.ttf");

/// A font in the atlas.
pub const Face = struct {
    font: *c.ImFont,

    /// Its line's height for a size of 1, as CSS has sizes, which is what ImGui calls its size.
    line: f32,
};

/// The fonts, by use.
pub const Faces = struct {
    text: Face,
    strong: Face,
    mono: Face,

    /// Headings, tags and buttons.
    display: Face,
    heavy: Face,

    /// Only icons, each filling its line.
    icons: Face,

    /// Into the current context's atlas, which `system` must outlive.
    pub fn add(system: *const System) Faces {
        return .{
            .text = face(system, @embedFile("fonts/Rajdhani-600.ttf")),
            .strong = face(system, @embedFile("fonts/Rajdhani-700.ttf")),
            .mono = face(system, mono_ttf),
            .display = face(system, @embedFile("fonts/Orbitron-700.ttf")),
            .heavy = face(system, @embedFile("fonts/Orbitron-900.ttf")),
            .icons = iconFace(),
        };
    }

    fn iconFace() Face {
        const atlas = c.ImGui_GetIO().*.Fonts;
        var merged = config();
        const font = addTo(atlas, lucide, &merged);
        merged.MergeMode = true;
        _ = addTo(atlas, simple_icons, &merged);
        _ = addTo(atlas, wraith, &merged);
        _ = addTo(atlas, prompts, &merged);
        return .{ .font = font, .line = lineOf(lucide) };
    }

    fn face(system: *const System, ttf: []const u8) Face {
        const atlas = c.ImGui_GetIO().*.Fonts;
        var bundled = config();
        // Text fonts have glyphs where the icons are, and the first font with a glyph wins
        const private_use = struct {
            const ranges = [_]c.ImWchar{ 0xE000, 0xF8FF, 0 };
        };
        bundled.GlyphExcludeRanges = &private_use.ranges;
        const font = addTo(atlas, ttf, &bundled);
        var merged = config();
        merged.MergeMode = true;
        merged.GlyphOffset.y = base * 0.2;
        _ = addTo(atlas, lucide, &merged);
        _ = addTo(atlas, simple_icons, &merged);
        _ = addTo(atlas, wraith, &merged);
        system.mergeInto(atlas, base, config());
        // It has Cyrillic, Greek, arrows and bullets, for a system with no font for them
        merged.GlyphOffset.y = 0;
        merged.GlyphExcludeRanges = &private_use.ranges;
        _ = addTo(atlas, mono_ttf, &merged);
        return .{ .font = font, .line = lineOf(ttf) };
    }

    /// What offsets are relative to.
    const base = 16;

    fn addTo(atlas: *c.ImFontAtlas, ttf: []const u8, as: *const c.ImFontConfig) *c.ImFont {
        return c.ImFontAtlas_AddFontFromMemoryTTF(atlas, @constCast(ttf.ptr), @intCast(ttf.len), base, as, null);
    }
};

/// ImFontConfig's constructor, which C doesn't have, for data the atlas doesn't own.
fn config() c.ImFontConfig {
    var f = std.mem.zeroes(c.ImFontConfig);
    f.ExtraSizeScale = 1;
    f.GlyphMaxAdvanceX = std.math.floatMax(f32);
    f.RasterizerMultiply = 1;
    f.RasterizerDensity = 1;
    return f;
}

/// A font's line height over its em, from its `hhea` and `head`.
fn lineOf(ttf: []const u8) f32 {
    const head = table(ttf, "head").?;
    const hhea = table(ttf, "hhea").?;
    const em: f32 = @floatFromInt(std.mem.readInt(u16, head[18..20], .big));
    const up: f32 = @floatFromInt(std.mem.readInt(i16, hhea[4..6], .big));
    const down: f32 = @floatFromInt(std.mem.readInt(i16, hhea[6..8], .big));
    return (up - down) / em;
}

fn table(ttf: []const u8, tag: *const [4]u8) ?[]const u8 {
    for (0..std.mem.readInt(u16, ttf[4..6], .big)) |i| {
        const at = ttf[12 + i * 16 ..][0..16];
        if (std.mem.eql(u8, at[0..4], tag)) return ttf[std.mem.readInt(u32, at[8..12], .big)..];
    }
    return null;
}

/// `western` is Cyrillic, Greek and symbols.
pub const Script = enum { western, japanese, korean, chinese_simplified, chinese_traditional };

const scripts = std.enums.values(Script).len;

/// Newest first, as older Windows only has the later ones.
pub fn files(script: Script) []const []const u8 {
    return switch (script) {
        .western => &.{ "segoeui.ttf", "arial.ttf" },
        .japanese => &.{ "YuGothM.ttc", "meiryo.ttc", "msgothic.ttc" },
        .korean => &.{ "malgun.ttf", "gulim.ttc" },
        .chinese_simplified => &.{ "msyh.ttc", "simsun.ttc" },
        .chinese_traditional => &.{ "msjh.ttc", "mingliu.ttc" },
    };
}

/// The player's language first among scripts with Han characters, as shared ones use the first font that has them.
pub fn order() [scripts]Script {
    const first: Script = switch (Win32.Globalization.GetUserDefaultUILanguage()) {
        0x0412 => .korean,
        0x0804, 0x1004 => .chinese_simplified,
        0x0404, 0x0C04, 0x1404 => .chinese_traditional,
        else => .japanese,
    };
    var out: [scripts]Script = undefined;
    out[0..2].* = .{ .western, first };
    var n: usize = 2;
    for (std.enums.values(Script)) |s| if (s != first and s != .western) {
        out[n] = s;
        n += 1;
    };
    return out;
}

const Maps = [scripts]?Io.File.MemoryMap;

/// Every `System`'s, as they're 65 MB, and 32-bit games have only 2 GB of address space.
var mapped: struct { lock: os.sync.Mutex = .{}, users: usize = 0, maps: Maps = @splat(null) } = .{};

/// One font per script found, in `order`.
pub const System = struct {
    maps: Maps = @splat(null),

    pub fn open(io: Io) System {
        mapped.lock.lock();
        defer mapped.lock.unlock();
        if (mapped.users == 0) mapped.maps = mapAll(io);
        mapped.users += 1;
        return .{ .maps = mapped.maps };
    }

    fn mapAll(io: Io) Maps {
        var maps: Maps = @splat(null);
        var dir_buf: [600]u8 = undefined;
        const dir = fontsDir(&dir_buf) orelse return maps;
        for (order(), &maps) |script, *slot| {
            for (files(script)) |name| {
                var path_buf: [700]u8 = undefined;
                const path = std.fmt.bufPrint(&path_buf, "{s}\\{s}", .{ dir, name }) catch continue;
                slot.* = map(io, path) catch continue;
                break;
            }
        }
        return maps;
    }

    /// After the atlas that points into them is gone.
    pub fn close(s: *System, io: Io) void {
        s.* = undefined;
        mapped.lock.lock();
        defer mapped.lock.unlock();
        mapped.users -= 1;
        if (mapped.users != 0) return;
        for (&mapped.maps) |*m| if (m.*) |*mm| {
            const file = mm.file;
            mm.destroy(io);
            file.close(io);
            m.* = null;
        };
    }

    /// Merges into the last added font, after the others, as the first with a glyph wins. The atlas doesn't own the data, so set that in `as`.
    pub fn mergeInto(s: *const System, atlas: *c.ImFontAtlas, size: f32, as: c.ImFontConfig) void {
        for (s.maps) |m| if (m) |mm| {
            var merged = as;
            merged.MergeMode = true;
            _ = c.ImFontAtlas_AddFontFromMemoryTTF(atlas, mm.memory.ptr, @intCast(mm.memory.len), size, &merged, null);
        };
    }

    /// Each one mapped, in order.
    pub fn data(s: *const System, out: *[scripts][]const u8) [][]const u8 {
        var n: usize = 0;
        for (s.maps) |m| if (m) |mm| {
            out[n] = mm.memory;
            n += 1;
        };
        return out[0..n];
    }
};

fn map(io: Io, path: []const u8) !Io.File.MemoryMap {
    const file = try Io.Dir.cwd().openFile(io, path, .{});
    // The mapping stays open by itself
    errdefer file.close(io);
    const len = (try file.stat(io)).size;
    return file.createMemoryMap(io, .{ .len = @intCast(len), .protection = .{ .read = true }, .populate = false });
}

fn fontsDir(buf: []u8) ?[]const u8 {
    var wide: [260]u16 = undefined;
    const len = Win32.System.SystemInformation.GetWindowsDirectoryW(&wide[0], wide.len);
    if (len == 0 or len >= wide.len) return null;
    var windows: [520]u8 = undefined;
    const n = std.unicode.utf16LeToUtf8(&windows, wide[0..len]) catch return null;
    return std.fmt.bufPrint(buf, "{s}\\Fonts", .{windows[0..n]}) catch null;
}

const tests = struct {
    test "the system's fonts are mapped once, till the last to use them closes" {
        const io = std.testing.io;
        var first: System = .open(io);
        var second: System = .open(io);
        try std.testing.expectEqual(2, mapped.users);
        for (first.maps, second.maps) |a, b| if (a) |m| try std.testing.expectEqual(m.memory.ptr, b.?.memory.ptr);
        first.close(io);
        for (second.maps) |m| if (m) |mm| try std.testing.expect(mm.memory[0] != 0xFF);
        second.close(io);
        for (mapped.maps) |m| try std.testing.expect(m == null);
    }

    test "the system's fonts cover the scripts ours don't" {
        var system: System = .open(std.testing.io);
        defer system.close(std.testing.io);
        var out: [scripts][]const u8 = undefined;
        if (system.data(&out).len == 0) return error.SkipZigTest; // none here
        const context = c.ImGui_CreateContext(null);
        defer c.ImGui_DestroyContext(context);
        const atlas = c.ImGui_GetIO().*.Fonts;
        var plain = config();
        plain.SizePixels = 13;
        const font = c.ImFontAtlas_AddFontDefault(atlas, &plain);
        system.mergeInto(atlas, 13, plain);
        try std.testing.expect(c.ImFont_IsGlyphInFont(font, 'A'));
        for ([_]c.ImWchar{ 0x0416, 0x03A9, 0x25CF, 0x3042, 0xD55C, 0x4E2D, 0x570B }) |glyph| { // Ж Ω ● あ 한 中 國
            try std.testing.expect(c.ImFont_IsGlyphInFont(font, glyph));
        }
    }
};

test {
    _ = tests;
}
