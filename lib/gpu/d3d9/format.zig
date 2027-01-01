//! D3D9's formats. D3D8's have the same numbers.

const std = @import("std");
const os = @import("lib_os");
const root = @import("../root.zig");

pub const D3DFORMAT = os.sys.Win32.Graphics.Direct3D9.D3DFORMAT;

/// A texture's format, and its unused alpha bits, like `X1R5G5B5`'s.
pub const Form = struct {
    format: root.Format,

    /// Mask of each pixel's unused bits.
    unused: []const u8 = "",

    pub fn of(format: D3DFORMAT) ?Form {
        const fourcc = struct {
            fn of(comptime s: *const [4]u8) i32 {
                return @bitCast(std.mem.readInt(u32, s, .little));
            }
        }.of;
        return switch (@backingInt(format)) {
            20 => .{ .format = .b8g8r8_unorm },
            21 => .{ .format = .b8g8r8a8_unorm },
            // `dxgi.Form.solid` handles the alpha
            22 => .{ .format = .b8g8r8a8_unorm },
            23 => .{ .format = .r5g6b5_unorm },
            24 => .{ .format = .a1r5g5b5_unorm, .unused = "\x00\x80" },
            25 => .{ .format = .a1r5g5b5_unorm },
            26 => .{ .format = .a4r4g4b4_unorm },
            28 => .{ .format = .a8_unorm },
            30 => .{ .format = .a4r4g4b4_unorm, .unused = "\x00\xF0" },
            31 => .{ .format = .a2b10g10r10_unorm },
            32 => .{ .format = .r8g8b8a8_unorm },
            33 => .{ .format = .r8g8b8a8_unorm, .unused = "\x00\x00\x00\xFF" },
            34 => .{ .format = .r16g16_unorm },
            35 => .{ .format = .a2r10g10b10_unorm },
            36 => .{ .format = .r16g16b16a16_unorm },
            // Luminance, as texzel reads it from a DDS
            50 => .{ .format = .r8_unorm },
            51 => .{ .format = .r8g8_unorm },
            81 => .{ .format = .r16_unorm },
            111 => .{ .format = .r16_sfloat },
            112 => .{ .format = .r16g16_sfloat },
            113 => .{ .format = .r16g16b16a16_sfloat },
            114 => .{ .format = .r32_sfloat },
            115 => .{ .format = .r32g32_sfloat },
            116 => .{ .format = .r32g32b32a32_sfloat },
            // A depth that shaders can read
            fourcc("INTZ") => .{ .format = .r32_sfloat },
            fourcc("DXT1") => .{ .format = .bc1_rgba_unorm },
            fourcc("DXT2"), fourcc("DXT3") => .{ .format = .bc2_unorm },
            fourcc("DXT4"), fourcc("DXT5") => .{ .format = .bc3_unorm },
            fourcc("ATI1"), fourcc("BC4U") => .{ .format = .bc4_unorm },
            fourcc("ATI2"), fourcc("BC5U") => .{ .format = .bc5_unorm },
            else => null,
        };
    }

    /// Makes `pixels` opaque if the alpha is unused.
    pub fn finish(f: Form, pixels: []u8) void {
        for (pixels, 0..) |*p, i| p.* |= f.unused[i % f.unused.len];
    }
};

/// Like `A8R8G8B8`. Empty if it has no name.
pub fn nameOf(format: D3DFORMAT) []const u8 {
    if (std.enums.tagName(D3DFORMAT, format)) |name| return name["D3DFMT_".len..];
    // Only drivers define these
    inline for (.{ "INTZ", "DF16", "DF24", "RAWZ", "RESZ", "ATI1", "ATI2", "BC4U", "BC5U", "NULL" }) |name| {
        if (@as(u32, @bitCast(@backingInt(format))) == comptime std.mem.readInt(u32, name, .little)) return name;
    }
    return "";
}

/// Formats D3D11 can take unchanged.
pub const alike = [_]struct { D3DFORMAT, root.Dxgi }{
    .{ .D3DFMT_A8R8G8B8, .DXGI_FORMAT_B8G8R8A8_UNORM },
    .{ .D3DFMT_X8R8G8B8, .DXGI_FORMAT_B8G8R8X8_UNORM },
    .{ .D3DFMT_A2B10G10R10, .DXGI_FORMAT_R10G10B10A2_UNORM },
    .{ .D3DFMT_G16R16, .DXGI_FORMAT_R16G16_UNORM },
    .{ .D3DFMT_A16B16G16R16, .DXGI_FORMAT_R16G16B16A16_UNORM },
    .{ .D3DFMT_R16F, .DXGI_FORMAT_R16_FLOAT },
    .{ .D3DFMT_G16R16F, .DXGI_FORMAT_R16G16_FLOAT },
    .{ .D3DFMT_A16B16G16R16F, .DXGI_FORMAT_R16G16B16A16_FLOAT },
    .{ .D3DFMT_R32F, .DXGI_FORMAT_R32_FLOAT },
    .{ .D3DFMT_G32R32F, .DXGI_FORMAT_R32G32_FLOAT },
    .{ .D3DFMT_A32B32G32R32F, .DXGI_FORMAT_R32G32B32A32_FLOAT },
};

pub fn toDxgi(format: D3DFORMAT) ?root.Dxgi {
    return for (alike) |x| {
        if (x[0] == format) break x[1];
    } else null;
}

pub fn fromDxgi(format: root.Dxgi) D3DFORMAT {
    return for (alike) |x| {
        if (x[1] == format) break x[0];
    } else unreachable;
}

/// For formats that can be uploaded.
pub fn numberOf(format: root.Format) ?u32 {
    return switch (format) {
        .b8g8r8a8_unorm => 21,
        .r16g16b16a16_sfloat => 113,
        .bc1_rgba_unorm => 0x31545844,
        .bc2_unorm => 0x33545844,
        .bc3_unorm => 0x35545844,
        else => null,
    };
}
