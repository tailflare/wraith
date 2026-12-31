//! What the game's textures and shaders are called, and what's known of them for Details.

const std = @import("std");
const Shared = @import("../../Shared.zig");
const listing = @import("plugins_shared").Rows;
const Facts = @import("plugins_shared").Facts;
const units = @import("plugins_shared").units;
const W = @import("wraith").Wraith;

/// Another at the same address has another, unless it's just like it.
pub fn keyOf(t: *const W.SeenTexture) u64 {
    return listing.keyOf(.{ t.handle, t.size.width, t.size.height, t.levels, t.format.slice() });
}

/// Like `1024 x 512`, with its depth or layers if it has more than one.
pub fn sizeOf(a: std.mem.Allocator, t: *const W.SeenTexture) []const u8 {
    if (t.shape == .cube) return units.say(a, "{d} x {d} cube", .{ t.size.width, t.size.height });
    const more = @max(t.depth, t.layers);
    if (more > 1) return units.say(a, "{d} x {d} x {d}", .{ t.size.width, t.size.height, more });
    return units.say(a, "{d} x {d}", .{ t.size.width, t.size.height });
}

/// Like `1024`, or `1024 x 512` if it isn't square.
pub fn shortSize(a: std.mem.Allocator, t: *const W.SeenTexture) []const u8 {
    if (t.shape == .cube or @max(t.depth, t.layers) > 1 or t.size.width != t.size.height) return sizeOf(a, t);
    return units.say(a, "{d}", .{t.size.width});
}

pub fn typeOf(t: *const W.SeenTexture) []const u8 {
    if (t.target) return "Drawn into";
    return switch (t.shape) {
        .cube => "Cube",
        .volume => "Volume",
        .line => "Line",
        else => if (t.layers > 1) "Array" else "Flat",
    };
}

pub fn titleOf(a: std.mem.Allocator, t: *const W.SeenTexture) []const u8 {
    return units.say(a, "{s} {s}", .{ sizeOf(a, t), t.format.slice() });
}

pub fn texture(f: Facts, t: *const W.SeenTexture) !void {
    const a = f.a;
    try Shared.of(f.common).rendering.control(f, .{ .texture = t.* });
    try Shared.of(f.common).replacing.control(f, t);
    f.say("Size", .plain, sizeOf(a, t));
    f.say("Format", .plain, t.format.slice());
    f.say("Mips", .plain, units.count(a, t.levels));
    f.say("Type", .soft, typeOf(t));
    if (t.draws.get()) |n| f.say("Draws", .soft, units.say(a, "{s} in the last frame", .{units.count(a, n)}));
    if (t.uses > 0) f.say("Bound", .soft, timesOf(a, t.uses));
    if (t.writes > 0) f.say("Written", .soft, timesOf(a, t.writes));
    f.say("Handle", .soft, units.say(a, "0x{X}", .{t.handle}));
}

fn timesOf(a: std.mem.Allocator, n: anytype) []const u8 {
    return if (n == 1) "Once" else units.say(a, "{s} times", .{units.count(a, n)});
}

/// `Pixel`, or `Unknown`.
pub fn stageOf(s: *const W.SeenShader) []const u8 {
    return switch (s.stage.get() orelse return "Unknown") {
        .vertex => "Vertex",
        .hull => "Hull",
        .domain => "Domain",
        .geometry => "Geometry",
        .pixel => "Pixel",
        .compute => "Compute",
        else => |x| std.enums.tagName(@TypeOf(x), x) orelse "Unknown",
    };
}

fn codeOf(format: W.ShaderTarget) []const u8 {
    return switch (format) {
        .dxbc => "DXBC",
        .dxil => "DXIL",
        .spirv => "SPIR-V",
        .glsl => "GLSL",
        .d3d9 => "D3D bytecode",
        else => "Unknown",
    };
}

/// Empty for one made before Wraith came.
pub fn hashOf(a: std.mem.Allocator, s: *const W.SeenShader) []const u8 {
    return if (s.hash == 0) "" else units.say(a, "{X:0>16}", .{s.hash});
}

pub fn shaderTitle(a: std.mem.Allocator, s: *const W.SeenShader) []const u8 {
    return units.say(a, "{s} {s}", .{ stageOf(s), if (s.hash == 0) "shader" else hashOf(a, s) });
}

pub fn shader(f: Facts, s: *const W.SeenShader) !void {
    const a = f.a;
    try Shared.of(f.common).rendering.control(f, .{ .shader = s.* });
    f.say("Stage", .plain, stageOf(s));
    if (s.format.get()) |x| f.say("Type", .plain, codeOf(x));
    f.say("Hash", .plain, hashOf(a, s));
    if (s.length > 0) f.say("Size", .plain, units.size(a, s.length));
    if (s.draws.get()) |n| f.say("Draws", .soft, units.say(a, "{s} in the last frame", .{units.count(a, n)}));
    if (s.uses > 0) f.say("Bound", .soft, timesOf(a, s.uses));
    f.say("Handle", .soft, units.say(a, "0x{X}", .{s.handle}));
}

const tests = struct {
    const testing = std.testing;

    test "what a texture and a shader are called" {
        var arena: std.heap.ArenaAllocator = .init(testing.allocator);
        defer arena.deinit();
        const a = arena.allocator();
        try testing.expectEqualStrings("64 x 32 BC7_UNORM", titleOf(a, &.{ .handle = 1, .shape = .flat, .size = .{ .width = 64, .height = 32 }, .format = .from("BC7_UNORM") }));
        try testing.expectEqualStrings("64 x 64 cube", sizeOf(a, &.{ .handle = 1, .shape = .cube, .size = .{ .width = 64, .height = 64 }, .layers = 6 }));
        try testing.expectEqualStrings("64 x 64 x 4", sizeOf(a, &.{ .handle = 1, .shape = .volume, .size = .{ .width = 64, .height = 64 }, .depth = 4 }));
        try testing.expectEqualStrings("Pixel 000000000000ABCD", shaderTitle(a, &.{ .handle = 1, .stage = .from(.pixel), .hash = 0xABCD, .length = 4 }));
    }

    test timesOf {
        var arena: std.heap.ArenaAllocator = .init(testing.allocator);
        defer arena.deinit();
        try testing.expectEqualStrings("Once", timesOf(arena.allocator(), 1));
        try testing.expectEqualStrings("2,855 times", timesOf(arena.allocator(), 2855));
    }
};

test {
    _ = tests;
}
