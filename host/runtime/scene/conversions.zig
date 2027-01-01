//! The API's `InHost` functions, mostly for `Maps`' `read` and `write`.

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

    pub fn toTransform(matrix: math.Mat4d) callconv(.c) W.Transform {
        return .{ .position = matrix.getTranslation(), .rotation = matrix.rotation(), .scale = matrix.scale() };
    }

    pub fn fromTransform(place: W.Transform) callconv(.c) math.Mat4d {
        return .transform(place.position, place.rotation.normalize(), place.scale);
    }
};

/// The address of the API's function `name`, in full like `Wraith.toRadians`.
pub fn find(name: []const u8) ?usize {
    inline for (@typeInfo(all).@"struct".decl_names) |x| if (std.mem.eql(u8, name, "Wraith." ++ x)) {
        const f: @field(W, x ++ "_fn") = &@field(all, x);
        return @intFromPtr(f);
    }
    return null;
}

/// Called by plugins' generated code.
pub fn locate(_: ?*anyopaque, name: [*:0]const u8, _: *const W.InHost, _: *usize) callconv(.c) usize {
    return find(std.mem.span(name)) orelse 0;
}

const tests = struct {
    test "a colour goes both ways" {
        const to: W.toSrgb_fn = @ptrFromInt(find("Wraith.toSrgb").?);
        const from: W.fromSrgb_fn = @ptrFromInt(find("Wraith.fromSrgb").?);
        // Above 1 too
        for ([_]math.Vec3f{ .init(0.654, 0.868, 1.191), .init(4, 2.84, 1.992), .init(0, 0.02, 0) }) |color| {
            try std.testing.expect(to(from(color)).approxEql(color, 1e-4));
        }
        try std.testing.expectEqual(null, find("Example.toSrgb"));
    }

    test "a place goes to a matrix and back" {
        const turn: math.Quatd = .fromAxisAngle(.init(0, 1, 0), 0.7);
        const place: W.Transform = .{ .position = .init(1, 2, 3), .rotation = turn, .scale = .init(2, 3, 4) };
        const same = all.toTransform(all.fromTransform(place));
        try std.testing.expect(same.position.approxEql(place.position, 1e-9) and same.scale.approxEql(place.scale, 1e-9));
        try std.testing.expect(all.fromTransform(same).approxEql(all.fromTransform(place), 1e-9));
        // A rotation longer than 1 doesn't scale
        var long = place;
        long.rotation = .{ .x = turn.x * 2, .y = turn.y * 2, .z = turn.z * 2, .w = turn.w * 2 };
        try std.testing.expect(all.fromTransform(long).approxEql(all.fromTransform(place), 1e-9));
    }
};

test {
    _ = tests;
}
