//! The API's functions that are `InHost`, most for `Maps`' `read` and `write`.

const std = @import("std");
const math = @import("lib_math");
const wraith = @import("wraith");
const W = wraith.Wraith;

const all = struct {
    pub fn toRadians(angle: f64) callconv(.c) f64 {
        return std.math.degreesToRadians(angle);
    }

    pub fn toDegrees(angle: f64) callconv(.c) f64 {
        return std.math.radiansToDegrees(angle);
    }

    pub fn fromSrgb(color: math.Vec3f) callconv(.c) math.Color {
        return .fromSrgb(color.x, color.y, color.z);
    }

    pub fn toSrgb(color: math.Color) callconv(.c) math.Vec3f {
        const r, const g, const b = color.toSrgb();
        return .init(r, g, b);
    }
};

/// Where the API's function `name` is, in full, like `Wraith.toRadians`.
pub fn find(name: []const u8) ?usize {
    inline for (@typeInfo(all).@"struct".decl_names) |x| if (std.mem.eql(u8, name, "Wraith." ++ x)) {
        const f: @field(W, x ++ "_fn") = &@field(all, x);
        return @intFromPtr(f);
    };
    return null;
}

/// What a plugin's generated code finds them by.
pub fn locate(_: ?*anyopaque, name: [*:0]const u8, _: *const W.InHost, _: *usize) callconv(.c) usize {
    return find(std.mem.span(name)) orelse 0;
}

const tests = struct {
    test "a colour goes both ways" {
        const to: W.toSrgb_fn = @ptrFromInt(find("Wraith.toSrgb").?);
        const from: W.fromSrgb_fn = @ptrFromInt(find("Wraith.fromSrgb").?);
        // Brighter than 1 too
        for ([_]math.Vec3f{ .init(0.654, 0.868, 1.191), .init(4, 2.84, 1.992), .init(0, 0.02, 0) }) |color| {
            try std.testing.expect(to(from(color)).approxEql(color, 1e-4));
        }
        try std.testing.expectEqual(null, find("Example.toSrgb"));
    }
};

test {
    _ = tests;
}
