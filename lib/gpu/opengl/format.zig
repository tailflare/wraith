//! What OpenGL's internal formats are read as.

const std = @import("std");
const Gl = @import("opengl").OpenGL;
const root = @import("../root.zig");

pub fn isDepth(internal: u32) bool {
    return switch (internal) {
        Gl.GL_DEPTH_COMPONENT, Gl.GL_DEPTH_COMPONENT16, Gl.GL_DEPTH_COMPONENT24, Gl.GL_DEPTH_COMPONENT32, Gl.GL_DEPTH_COMPONENT32F, Gl.GL_DEPTH_STENCIL, Gl.GL_DEPTH24_STENCIL8, Gl.GL_DEPTH32F_STENCIL8 => true,
        else => false,
    };
}

/// What a color's channels are.
pub const Color = struct {
    /// Like `GL_UNSIGNED_NORMALIZED`.
    type: u32,

    /// Red first.
    bits: [4]u32,

    is_srgb: bool = false,

    /// What holds all of it exactly. Null for one that isn't a color.
    pub fn carrier(c: Color) ?*const Carrier {
        if (std.mem.eql(u32, &c.bits, &.{ 0, 0, 0, 0 })) return null;
        // Only halves have what shares an exponent
        const all: [4]u32 = if (c.type == Gl.GL_FLOAT and c.bits[0] == 9) @splat(16) else c.bits;
        for (&carriers) |*x| {
            const fits = for (all, x.bits) |bits, its| {
                if (bits > its) break false;
            } else true;
            if (fits and x.color == c.type) return x;
        }
        return null;
    }

    pub fn format(c: Color, as: *const Carrier) ?root.Format {
        if (c.bits[0] == 0) return .a8_unorm;
        return root.withSrgb(root.fromDxgi(as.dxgi) orelse return null, c.is_srgb);
    }
};

/// A format that OpenGL and D3D11 both have.
pub const Carrier = struct {
    dxgi: root.Dxgi,
    internal: u32,
    color: u32,
    bits: [4]u32,

    /// How its pixels are put in memory, and how many bytes each is.
    channels: u32,

    type: u32,
    bytes: u32,

    pub fn of(dxgi: root.Dxgi) ?*const Carrier {
        for (&carriers) |*x| if (x.dxgi == dxgi) return x;
        return null;
    }
};

/// The smallest first.
const carriers = all: {
    @setEvalBranchQuota(100_000);
    var out: []const Carrier = &.{
        .{ .dxgi = .DXGI_FORMAT_R10G10B10A2_UNORM, .internal = Gl.GL_RGB10_A2, .color = Gl.GL_UNSIGNED_NORMALIZED, .bits = .{ 10, 10, 10, 2 }, .channels = Gl.GL_RGBA, .type = Gl.GL_UNSIGNED_INT_2_10_10_10_REV, .bytes = 4 },
        .{ .dxgi = .DXGI_FORMAT_R11G11B10_FLOAT, .internal = Gl.GL_R11F_G11F_B10F, .color = Gl.GL_FLOAT, .bits = .{ 11, 11, 10, 0 }, .channels = Gl.GL_RGB, .type = Gl.GL_UNSIGNED_INT_10F_11F_11F_REV, .bytes = 4 },
    };
    const colors = .{
        .{ Gl.GL_UNSIGNED_NORMALIZED, "UNORM", "", .{ Gl.GL_UNSIGNED_BYTE, Gl.GL_UNSIGNED_SHORT, 0 } },
        .{ Gl.GL_SIGNED_NORMALIZED, "SNORM", "_SNORM", .{ Gl.GL_BYTE, Gl.GL_SHORT, 0 } },
        .{ Gl.GL_FLOAT, "FLOAT", "F", .{ 0, Gl.GL_HALF_FLOAT, Gl.GL_FLOAT } },
        .{ Gl.GL_UNSIGNED_INT, "UINT", "UI", .{ Gl.GL_UNSIGNED_BYTE, Gl.GL_UNSIGNED_SHORT, Gl.GL_UNSIGNED_INT } },
        .{ Gl.GL_INT, "SINT", "I", .{ Gl.GL_BYTE, Gl.GL_SHORT, Gl.GL_INT } },
    };
    const names = .{ .{ "R", "R{0d}", Gl.GL_RED, Gl.GL_RED_INTEGER, 1 }, .{ "RG", "R{0d}G{0d}", Gl.GL_RG, Gl.GL_RG_INTEGER, 2 }, .{ "RGBA", "R{0d}G{0d}B{0d}A{0d}", Gl.GL_RGBA, Gl.GL_RGBA_INTEGER, 4 } };
    // Eights go before what's above
    for (.{ 8, 16, 32 }, 0..) |size, i| {
        var these: []const Carrier = &.{};
        for (names) |n| for (colors) |c| {
            if (c[3][i] == 0) continue;
            const is_whole = c[0] == Gl.GL_UNSIGNED_INT or c[0] == Gl.GL_INT;
            var bits: [4]u32 = @splat(0);
            for (bits[0..n[4]]) |*b| b.* = size;
            these = these ++ .{Carrier{
                .dxgi = @field(root.Dxgi, std.fmt.comptimePrint("DXGI_FORMAT_" ++ n[1] ++ "_{1s}", .{ size, c[1] })),
                .internal = @field(Gl, std.fmt.comptimePrint("GL_{s}{d}{s}", .{ n[0], size, c[2] })),
                .color = c[0],
                .bits = bits,
                .channels = if (is_whole) n[3] else n[2],
                .type = c[3][i],
                .bytes = size / 8 * n[4],
            }};
        };
        out = if (size == 8) these ++ out else out ++ these;
    }
    break :all out[0..out.len].*;
};

/// Null for what isn't compressed, or as the driver picks.
pub fn compressedOf(internal: u32) ?root.Format {
    return switch (internal) {
        Gl.GL_COMPRESSED_RGB_S3TC_DXT1_EXT, Gl.GL_COMPRESSED_RGBA_S3TC_DXT1_EXT => .bc1_rgba_unorm,
        Gl.GL_COMPRESSED_SRGB_S3TC_DXT1_EXT, Gl.GL_COMPRESSED_SRGB_ALPHA_S3TC_DXT1_EXT => .bc1_rgba_srgb,
        Gl.GL_COMPRESSED_RGBA_S3TC_DXT3_EXT => .bc2_unorm,
        Gl.GL_COMPRESSED_SRGB_ALPHA_S3TC_DXT3_EXT => .bc2_srgb,
        Gl.GL_COMPRESSED_RGBA_S3TC_DXT5_EXT => .bc3_unorm,
        Gl.GL_COMPRESSED_SRGB_ALPHA_S3TC_DXT5_EXT => .bc3_srgb,
        Gl.GL_COMPRESSED_RED_RGTC1 => .bc4_unorm,
        Gl.GL_COMPRESSED_SIGNED_RED_RGTC1 => .bc4_snorm,
        Gl.GL_COMPRESSED_RG_RGTC2 => .bc5_unorm,
        Gl.GL_COMPRESSED_SIGNED_RG_RGTC2 => .bc5_snorm,
        Gl.GL_COMPRESSED_RGB_BPTC_SIGNED_FLOAT => .bc6h_sfloat,
        Gl.GL_COMPRESSED_RGB_BPTC_UNSIGNED_FLOAT => .bc6h_ufloat,
        Gl.GL_COMPRESSED_RGBA_BPTC_UNORM => .bc7_unorm,
        Gl.GL_COMPRESSED_SRGB_ALPHA_BPTC_UNORM => .bc7_srgb,
        else => null,
    };
}

const tests = struct {
    test compressedOf {
        try std.testing.expectEqual(.bc7_unorm, compressedOf(Gl.GL_COMPRESSED_RGBA_BPTC_UNORM));
        try std.testing.expectEqual(null, compressedOf(Gl.GL_COMPRESSED_RGBA));
        try std.testing.expect(isDepth(Gl.GL_DEPTH24_STENCIL8));
    }

    test Color {
        const unorm = Gl.GL_UNSIGNED_NORMALIZED;
        for ([_]struct { Color, root.Dxgi }{
            .{ .{ .type = unorm, .bits = .{ 5, 6, 5, 0 } }, .DXGI_FORMAT_R8G8B8A8_UNORM },
            .{ .{ .type = unorm, .bits = .{ 8, 0, 0, 0 } }, .DXGI_FORMAT_R8_UNORM },
            .{ .{ .type = unorm, .bits = .{ 10, 10, 10, 2 } }, .DXGI_FORMAT_R10G10B10A2_UNORM },
            .{ .{ .type = unorm, .bits = .{ 12, 12, 12, 0 } }, .DXGI_FORMAT_R16G16B16A16_UNORM },
            .{ .{ .type = Gl.GL_FLOAT, .bits = .{ 9, 9, 9, 0 } }, .DXGI_FORMAT_R16G16B16A16_FLOAT },
            .{ .{ .type = Gl.GL_FLOAT, .bits = .{ 32, 32, 32, 0 } }, .DXGI_FORMAT_R32G32B32A32_FLOAT },
            .{ .{ .type = Gl.GL_INT, .bits = .{ 16, 16, 0, 0 } }, .DXGI_FORMAT_R16G16_SINT },
        }) |c| try std.testing.expectEqual(c[1], c[0].carrier().?.dxgi);
        try std.testing.expectEqual(null, (Color{ .type = 0, .bits = @splat(0) }).carrier());
    }
};

test {
    _ = tests;
}
