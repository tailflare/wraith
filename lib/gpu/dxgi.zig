//! What the Direct3D APIs share.

const std = @import("std");
const os = @import("lib_os");
const root = @import("root.zig");

const sys = os.sys;
const com = os.com;
const FORMAT = root.Dxgi;

const removed = 0x887A0005;
const reset = 0x887A0007;
const hung = 0x887A0006;

pub fn check(hr: sys.Win32.Foundation.HRESULT) root.Failure!void {
    if (com.ok(hr)) return;
    return switch (com.code(hr)) {
        removed, reset, hung => error.DeviceLost,
        else => error.Failed,
    };
}

/// Like `BC7_UNORM`. Empty if it has no name.
pub fn nameOf(format: FORMAT) []const u8 {
    const name = std.enums.tagName(FORMAT, format) orelse return "";
    return name["DXGI_FORMAT_".len..];
}

/// A view of it encodes to sRGB when drawn on.
pub fn isSrgb(format: FORMAT) bool {
    return plain(format) != format;
}

/// `format` without sRGB decoding.
pub fn plain(format: FORMAT) FORMAT {
    return switch (format) {
        .DXGI_FORMAT_R8G8B8A8_UNORM_SRGB => .DXGI_FORMAT_R8G8B8A8_UNORM,
        .DXGI_FORMAT_B8G8R8A8_UNORM_SRGB => .DXGI_FORMAT_B8G8R8A8_UNORM,
        .DXGI_FORMAT_B8G8R8X8_UNORM_SRGB => .DXGI_FORMAT_B8G8R8X8_UNORM,
        .DXGI_FORMAT_BC1_UNORM_SRGB => .DXGI_FORMAT_BC1_UNORM,
        .DXGI_FORMAT_BC2_UNORM_SRGB => .DXGI_FORMAT_BC2_UNORM,
        .DXGI_FORMAT_BC3_UNORM_SRGB => .DXGI_FORMAT_BC3_UNORM,
        .DXGI_FORMAT_BC7_UNORM_SRGB => .DXGI_FORMAT_BC7_UNORM,
        else => |f| f,
    };
}

/// The format that allows both sRGB and plain views, if there is one.
pub fn typeless(format: FORMAT) FORMAT {
    return switch (format) {
        .DXGI_FORMAT_R8G8B8A8_UNORM => .DXGI_FORMAT_R8G8B8A8_TYPELESS,
        .DXGI_FORMAT_B8G8R8A8_UNORM => .DXGI_FORMAT_B8G8R8A8_TYPELESS,
        .DXGI_FORMAT_BC1_UNORM => .DXGI_FORMAT_BC1_TYPELESS,
        .DXGI_FORMAT_BC2_UNORM => .DXGI_FORMAT_BC2_TYPELESS,
        .DXGI_FORMAT_BC3_UNORM => .DXGI_FORMAT_BC3_TYPELESS,
        .DXGI_FORMAT_BC7_UNORM => .DXGI_FORMAT_BC7_TYPELESS,
        else => |f| f,
    };
}

pub fn isBlocks(format: FORMAT) bool {
    return std.mem.startsWith(u8, nameOf(format), "BC");
}

/// What shaders read from a view.
pub const Kind = enum(u2) { color, depth, uint, sint };

pub fn kindOf(view: FORMAT) Kind {
    const name = nameOf(view);
    return switch (view) {
        .DXGI_FORMAT_R32_FLOAT_X8X24_TYPELESS, .DXGI_FORMAT_R24_UNORM_X8_TYPELESS => .depth,
        else => if (std.mem.endsWith(u8, name, "_UINT")) .uint else if (std.mem.endsWith(u8, name, "_SINT")) .sint else .color,
    };
}

/// How shaders read a texture's bytes, with sRGB left encoded.
pub const Seen = struct {
    /// The copy's format, which allows `view`.
    copy: FORMAT,

    view: FORMAT,

    pub fn of(f: FORMAT) ?Seen {
        switch (f) {
            .DXGI_FORMAT_R32G8X24_TYPELESS, .DXGI_FORMAT_D32_FLOAT_S8X24_UINT, .DXGI_FORMAT_R32_FLOAT_X8X24_TYPELESS => return .{ .copy = .DXGI_FORMAT_R32G8X24_TYPELESS, .view = .DXGI_FORMAT_R32_FLOAT_X8X24_TYPELESS },
            .DXGI_FORMAT_R24G8_TYPELESS, .DXGI_FORMAT_D24_UNORM_S8_UINT, .DXGI_FORMAT_R24_UNORM_X8_TYPELESS => return .{ .copy = .DXGI_FORMAT_R24G8_TYPELESS, .view = .DXGI_FORMAT_R24_UNORM_X8_TYPELESS },
            .DXGI_FORMAT_D32_FLOAT, .DXGI_FORMAT_R32_TYPELESS, .DXGI_FORMAT_R32_FLOAT => return .{ .copy = .DXGI_FORMAT_R32_TYPELESS, .view = .DXGI_FORMAT_R32_FLOAT },
            .DXGI_FORMAT_D16_UNORM, .DXGI_FORMAT_R16_TYPELESS, .DXGI_FORMAT_R16_UNORM => return .{ .copy = .DXGI_FORMAT_R16_TYPELESS, .view = .DXGI_FORMAT_R16_UNORM },
            else => {},
        }
        const view = plain(typedOf(f));
        const name = nameOf(view);
        // Video formats and the like need more than this
        if (std.mem.findScalar(u8, name, '_') == null or std.mem.endsWith(u8, name, "_TYPELESS")) return null;
        return .{ .copy = typeless(view), .view = view };
    }

    /// The most likely format for a typeless one.
    fn typedOf(f: FORMAT) FORMAT {
        return switch (f) {
            .DXGI_FORMAT_R32G32B32A32_TYPELESS => .DXGI_FORMAT_R32G32B32A32_FLOAT,
            .DXGI_FORMAT_R32G32B32_TYPELESS => .DXGI_FORMAT_R32G32B32_FLOAT,
            .DXGI_FORMAT_R16G16B16A16_TYPELESS => .DXGI_FORMAT_R16G16B16A16_FLOAT,
            .DXGI_FORMAT_R32G32_TYPELESS => .DXGI_FORMAT_R32G32_FLOAT,
            .DXGI_FORMAT_R10G10B10A2_TYPELESS => .DXGI_FORMAT_R10G10B10A2_UNORM,
            .DXGI_FORMAT_R8G8B8A8_TYPELESS => .DXGI_FORMAT_R8G8B8A8_UNORM,
            .DXGI_FORMAT_R16G16_TYPELESS => .DXGI_FORMAT_R16G16_FLOAT,
            .DXGI_FORMAT_R8G8_TYPELESS => .DXGI_FORMAT_R8G8_UNORM,
            .DXGI_FORMAT_R8_TYPELESS => .DXGI_FORMAT_R8_UNORM,
            .DXGI_FORMAT_BC1_TYPELESS => .DXGI_FORMAT_BC1_UNORM,
            .DXGI_FORMAT_BC2_TYPELESS => .DXGI_FORMAT_BC2_UNORM,
            .DXGI_FORMAT_BC3_TYPELESS => .DXGI_FORMAT_BC3_UNORM,
            .DXGI_FORMAT_BC4_TYPELESS => .DXGI_FORMAT_BC4_UNORM,
            .DXGI_FORMAT_BC5_TYPELESS => .DXGI_FORMAT_BC5_UNORM,
            .DXGI_FORMAT_B8G8R8A8_TYPELESS => .DXGI_FORMAT_B8G8R8A8_UNORM,
            .DXGI_FORMAT_B8G8R8X8_TYPELESS => .DXGI_FORMAT_B8G8R8X8_UNORM,
            .DXGI_FORMAT_BC6H_TYPELESS => .DXGI_FORMAT_BC6H_UF16,
            .DXGI_FORMAT_BC7_TYPELESS => .DXGI_FORMAT_BC7_UNORM,
            else => f,
        };
    }
};

/// The bytes copied from a texture. Depths become R32 or R16.
pub const Form = union(enum) {
    plain: root.Format,

    /// 24 bits of depth under 8 of anything.
    depth24,

    /// 32 bits of depth, then 32 of stencil if the API doesn't split them.
    depth32,

    /// BGRA with unused alpha.
    solid,

    pub fn of(f: FORMAT) ?Form {
        return switch (f) {
            .DXGI_FORMAT_R32G8X24_TYPELESS, .DXGI_FORMAT_D32_FLOAT_S8X24_UINT, .DXGI_FORMAT_R32_FLOAT_X8X24_TYPELESS => .depth32,
            .DXGI_FORMAT_D32_FLOAT, .DXGI_FORMAT_R32_TYPELESS => .{ .plain = .r32_sfloat },
            .DXGI_FORMAT_R24G8_TYPELESS, .DXGI_FORMAT_D24_UNORM_S8_UINT, .DXGI_FORMAT_R24_UNORM_X8_TYPELESS => .depth24,
            .DXGI_FORMAT_D16_UNORM => .{ .plain = .r16_unorm },
            else => .{ .plain = root.fromDxgi(f) orelse return null },
        };
    }

    pub fn format(f: Form) root.Format {
        return switch (f) {
            .plain => |x| x,
            .depth24, .depth32 => .r32_sfloat,
            .solid => .b8g8r8a8_unorm,
        };
    }

    /// Turns copied `pixels` into what `format` says.
    pub fn finish(f: Form, pixels: []u8) void {
        if (f == .depth24 or f == .solid) for (std.mem.bytesAsSlice(u32, pixels)) |*p| {
            p.* = if (f == .solid) p.* | 0xFF000000 else @bitCast(@as(f32, @floatFromInt(p.* & 0xFFFFFF)) / 0xFFFFFF);
        }
    }
};
