//! Integer formats as floats, which texzel doesn't decode.

const std = @import("std");
const texzel = @import("texzel");

const core = texzel.core;
const Float = texzel.pixel_formats.RGBA32F;
const Raw = core.RawImageData(Float);

/// Each value as it is, grey if there's one channel. Unsupported for packed ones.
pub fn decode(a: std.mem.Allocator, format: core.Format, size: core.Dimensions, bytes: []const u8) error{ OutOfMemory, Unsupported }!*Raw {
    const info = format.info() orelse return error.Unsupported;
    const layout = switch (info.layout) {
        .unpacked => |u| u,
        else => return error.Unsupported,
    };
    const raw = Raw.init(a, size) catch return error.OutOfMemory;
    const step = layout.channels.len * layout.bytes;
    for (raw.data, 0..) |*p, i| {
        p.* = .{ .r = 0, .g = 0, .b = 0, .a = 1 };
        for (layout.channels, 0..) |channel, c| {
            const at = bytes[i * step + c * layout.bytes ..];
            const value: f32 = switch (layout.bytes) {
                inline 1, 2, 4 => |n| if (info.numeric == .sint) @floatFromInt(std.mem.readInt(@Int(.signed, n * 8), at[0..n], .little)) else @floatFromInt(std.mem.readInt(@Int(.unsigned, n * 8), at[0..n], .little)),
                else => {
                    raw.deinit();
                    return error.Unsupported;
                },
            };
            switch (channel) {
                'r' => p.r = value,
                'g' => p.g = value,
                'b' => p.b = value,
                'a' => p.a = value,
                else => {},
            }
        }
        if (layout.channels.len == 1) {
            p.g = p.r;
            p.b = p.r;
        }
    }
    return raw;
}
