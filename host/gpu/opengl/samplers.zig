//! Which texture units a program reads, by asking the driver or from its assembly.

const std = @import("std");
const Gl = @import("opengl").OpenGL;
const calls = @import("lib_gpu").opengl.calls;
const Sampler = @import("Programs.zig").Sampler;
const W = @import("wraith").Wraith;

const procOf = calls.procOf;

/// Endings of each kind's names, with what's read.
const kinds = .{
    .{ "1D", "GL_TEXTURE_1D" },
    .{ "2D", "GL_TEXTURE_2D" },
    .{ "3D", "GL_TEXTURE_3D" },
    .{ "CUBE", "GL_TEXTURE_CUBE_MAP" },
    .{ "2D_RECT", "GL_TEXTURE_RECTANGLE" },
    .{ "1D_ARRAY", "GL_TEXTURE_1D_ARRAY" },
    .{ "2D_ARRAY", "GL_TEXTURE_2D_ARRAY" },
    .{ "CUBE_MAP_ARRAY", "GL_TEXTURE_CUBE_MAP_ARRAY" },
    .{ "2D_MULTISAMPLE", "GL_TEXTURE_2D_MULTISAMPLE" },
    .{ "2D_MULTISAMPLE_ARRAY", "GL_TEXTURE_2D_MULTISAMPLE_ARRAY" },
};

/// What a uniform of type `kind` reads. Null if it's no texture, and a buffer's isn't.
fn read(kind: u32) ?struct { target: u32, is_image: bool = false } {
    @setEvalBranchQuota(100_000);
    inline for (kinds) |k| {
        inline for (.{ "GL_SAMPLER_" ++ k[0], "GL_INT_SAMPLER_" ++ k[0], "GL_UNSIGNED_INT_SAMPLER_" ++ k[0], "GL_SAMPLER_" ++ k[0] ++ "_SHADOW" }) |name| {
            if (comptime @hasDecl(Gl, name)) if (kind == @field(Gl, name)) return .{ .target = @field(Gl, k[1]) };
        }
        inline for (.{ "GL_IMAGE_" ++ k[0], "GL_INT_IMAGE_" ++ k[0], "GL_UNSIGNED_INT_IMAGE_" ++ k[0] }) |name| {
            if (comptime @hasDecl(Gl, name)) if (kind == @field(Gl, name)) return .{ .target = 0, .is_image = true };
        }
    }
    return null;
}

const stages = .{
    .{ Gl.GL_REFERENCED_BY_VERTEX_SHADER, W.ShaderStage.vertex },
    .{ Gl.GL_REFERENCED_BY_TESS_CONTROL_SHADER, W.ShaderStage.hull },
    .{ Gl.GL_REFERENCED_BY_TESS_EVALUATION_SHADER, W.ShaderStage.domain },
    .{ Gl.GL_REFERENCED_BY_GEOMETRY_SHADER, W.ShaderStage.geometry },
    .{ Gl.GL_REFERENCED_BY_FRAGMENT_SHADER, W.ShaderStage.pixel },
    .{ Gl.GL_REFERENCED_BY_COMPUTE_SHADER, W.ShaderStage.compute },
};

/// A linked program's, in `a`, and whether it also picks textures by handles of their own.
pub fn of(a: std.mem.Allocator, program: u32, version: u32) error{OutOfMemory}!struct { []const Sampler, bool } {
    var out: std.ArrayList(Sampler) = .empty;
    errdefer out.deinit(a);
    var picks = false;
    const about = procOf("glGetProgramiv") orelse return .{ &.{}, false };
    const uniform = procOf("glGetActiveUniform") orelse return .{ &.{}, false };
    const locate = procOf("glGetUniformLocation") orelse return .{ &.{}, false };
    const index = if (version >= 43) procOf("glGetProgramResourceIndex") else null;
    const resource = if (version >= 43) procOf("glGetProgramResourceiv") else null;
    var numbers: [3]i32 = @splat(0);
    for ([_]u32{ Gl.GL_LINK_STATUS, Gl.GL_ACTIVE_UNIFORMS, Gl.GL_ACTIVE_UNIFORM_MAX_LENGTH }, &numbers) |name, *to| about(program, name, to);
    if (numbers[0] == 0 or numbers[2] <= 0) return .{ &.{}, false };
    const name = try a.alloc(u8, @intCast(numbers[2]));
    defer a.free(name);
    for (0..@intCast(@max(numbers[1], 0))) |i| {
        var len: i32 = 0;
        var count: i32 = 0;
        var kind: u32 = 0;
        uniform(program, @intCast(i), numbers[2], &len, &count, &kind, &name[0]);
        const what = read(kind) orelse continue;
        const its = name[0..@intCast(std.math.clamp(len, 0, numbers[2] - 1))];
        const whole = try a.dupeSentinel(u8, its, 0);
        defer a.free(whole);
        // Any shader that has it, or none if that can't be told
        var in: [stages.len]?W.ShaderStage = @splat(null);
        if (index != null and resource != null) {
            const at = index.?(program, Gl.GL_UNIFORM, whole.ptr);
            var asked: [stages.len]u32 = undefined;
            inline for (stages, &asked) |s, *to| to.* = s[0];
            var has: [stages.len]i32 = @splat(0);
            if (at != Gl.GL_INVALID_INDEX) resource.?(program, Gl.GL_UNIFORM, at, stages.len, &asked[0], stages.len, null, &has[0]);
            inline for (stages, has, &in) |s, x, *to| to.* = if (x != 0) s[1] else null;
        }
        const base = if (std.mem.endsWith(u8, its, "[0]")) its[0 .. its.len - 3] else its;
        for (0..@intCast(@max(count, 1))) |n| {
            const one = if (n == 0) null else try std.fmt.allocPrintSentinel(a, "{s}[{d}]", .{ base, n }, 0);
            defer if (one) |x| a.free(x);
            const location = locate(program, (one orelse whole).ptr);
            // In a block, where it's a handle
            if (location < 0) {
                picks = true;
                break;
            }
            const s: Sampler = .{ .from = .{ .location = location }, .target = what.target, .stage = null, .is_image = what.is_image };
            var is_told = false;
            for (in) |stage| if (stage != null) {
                try out.append(a, .{ .from = s.from, .target = s.target, .stage = stage, .is_image = s.is_image });
                is_told = true;
            };
            if (!is_told) try out.append(a, s);
        }
    }
    return .{ try out.toOwnedSlice(a), picks };
}

/// As `of`, for an assembly pixel program, whose units are fixed.
pub fn ofAssembly(a: std.mem.Allocator, text: []const u8) error{OutOfMemory}![]const Sampler {
    var out: std.ArrayList(Sampler) = .empty;
    errdefer out.deinit(a);
    var lines = std.mem.tokenizeAny(u8, text, "\r\n");
    while (lines.next()) |line| {
        var each = std.mem.tokenizeScalar(u8, line[0 .. std.mem.findScalar(u8, line, '#') orelse line.len], ';');
        while (each.next()) |code| {
            const s = readAssembly(code) orelse continue;
            for (out.items) |x| {
                if (std.meta.eql(x, s)) break;
            } else try out.append(a, s);
        }
    }
    return out.toOwnedSlice(a);
}

/// Like `TEX color, fragment.texcoord[0], texture[1], 2D`.
fn readAssembly(line: []const u8) ?Sampler {
    const word = "texture";
    const at = std.mem.find(u8, line, word) orelse return null;
    var rest = std.mem.trimStart(u8, line[at + word.len ..], " \t");
    var unit: u32 = 0;
    if (std.mem.startsWith(u8, rest, "[")) {
        const end = std.mem.findScalar(u8, rest, ']') orelse return null;
        unit = std.fmt.parseInt(u32, std.mem.trim(u8, rest[1..end], " \t"), 10) catch return null;
        rest = std.mem.trimStart(u8, rest[end + 1 ..], " \t");
    }
    if (!std.mem.startsWith(u8, rest, ",")) return null;
    const kind = std.mem.trim(u8, rest[1..], " \t");
    inline for (.{
        .{ "1D", Gl.GL_TEXTURE_1D },         .{ "2D", Gl.GL_TEXTURE_2D },                .{ "3D", Gl.GL_TEXTURE_3D },
        .{ "CUBE", Gl.GL_TEXTURE_CUBE_MAP }, .{ "RECT", Gl.GL_TEXTURE_RECTANGLE },       .{ "SHADOW1D", Gl.GL_TEXTURE_1D },
        .{ "SHADOW2D", Gl.GL_TEXTURE_2D },   .{ "SHADOWRECT", Gl.GL_TEXTURE_RECTANGLE },
    }) |x| if (std.mem.eql(u8, kind, x[0])) return .{ .from = .{ .unit = unit }, .target = x[1], .stage = .pixel };
    return null;
}

const tests = struct {
    const testing = std.testing;

    test ofAssembly {
        const all = try ofAssembly(testing.allocator,
            \\!!ARBfp1.0
            \\# TEX a, b, texture[7], 2D;
            \\TEX color, fragment.texcoord[0], texture[1], 2D;
            \\TXP again, fragment.texcoord[0], texture [ 1 ] , 2D;
            \\TEX sky, fragment.texcoord[1], texture, CUBE;
            \\MUL result.color, color, sky;
            \\END
        );
        defer testing.allocator.free(all);
        try testing.expectEqualSlices(Sampler, &.{
            .{ .from = .{ .unit = 1 }, .target = Gl.GL_TEXTURE_2D, .stage = .pixel },
            .{ .from = .{ .unit = 0 }, .target = Gl.GL_TEXTURE_CUBE_MAP, .stage = .pixel },
        }, all);
    }

    test read {
        try testing.expectEqual(Gl.GL_TEXTURE_2D, read(Gl.GL_SAMPLER_2D_SHADOW).?.target);
        try testing.expect(read(Gl.GL_IMAGE_2D).?.is_image);
        try testing.expectEqual(null, read(Gl.GL_FLOAT));
    }
};

test {
    _ = tests;
}
