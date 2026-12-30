//! Compiles D3D9 shaders: Slang writes HLSL and Windows' compiler does the rest. Registers are read back from the result.

const std = @import("std");
const S = @import("slang").Slang;
const W = @import("wraith").Wraith;
const Win32 = @import("lib_os").sys.Win32;
const Fxc = Win32.Graphics.Direct3D.Fxc;
const ID3DBlob = Win32.Graphics.Direct3D.ID3DBlob;
const Allocator = std.mem.Allocator;

/// Shader models it can be, as `Wraith.ShaderSource.profile` says them. The first is the usual one.
const models = [_][]const u8{ "sm_3_0", "sm_2_b", "sm_2_a", "sm_2_0" };

pub const Compiled = struct {
    /// Null if it didn't compile. See `said`.
    bytecode: ?[]const u8,

    registers: []const W.ShaderRegister,

    /// As the compiler gives it.
    said: []const u8,
};

/// Null if D3D9 has no such stage or model.
pub fn profileOf(a: Allocator, stage: S.SlangStage, model: []const u8) error{OutOfMemory}!?[:0]const u8 {
    const kind: []const u8 = switch (stage) {
        .SLANG_STAGE_VERTEX => "vs",
        .SLANG_STAGE_FRAGMENT => "ps",
        else => return null,
    };
    const name = if (model.len == 0) models[0] else model;
    for (models) |m| {
        if (std.mem.eql(u8, m, name)) return try std.fmt.allocPrintSentinel(a, "{s}{s}", .{ kind, m["sm".len..] }, 0);
    }
    return null;
}

/// Results are in `a`, an arena.
pub fn compile(a: Allocator, hlsl: []const u8, entry: [:0]const u8, profile: [:0]const u8) error{OutOfMemory}!Compiled {
    var code: ?*ID3DBlob = null;
    var why: ?*ID3DBlob = null;
    const hr = Fxc.D3DCompile(@constCast(hlsl.ptr), hlsl.len, null, null, null, entry, profile, Fxc.D3DCOMPILE_OPTIMIZATION_LEVEL3, 0, @ptrCast(&code), @ptrCast(&why));
    defer if (code) |x| {
        _ = x.Release();
    };
    defer if (why) |x| {
        _ = x.Release();
    };
    const said = if (why) |x| try a.dupe(u8, std.mem.trimEnd(u8, bytesOf(x), "\x00")) else "";
    if (@backingInt(hr) < 0) return .{ .bytecode = null, .registers = &.{}, .said = said };
    const bytecode = try a.alignedAlloc(u8, .of(u32), code.?.GetBufferSize());
    @memcpy(bytecode, bytesOf(code.?));
    return .{ .bytecode = bytecode, .registers = try registersOf(a, bytecode), .said = said };
}

fn bytesOf(blob: *ID3DBlob) []const u8 {
    return @as([*]const u8, @ptrCast(blob.GetBufferPointer().?))[0..blob.GetBufferSize()];
}

/// The table of constants in a comment at its start, as `d3dx9shader.h` lays it out.
const Table = struct {
    a: Allocator,
    bytes: []const u8,
    out: std.ArrayList(W.ShaderRegister) = .empty,

    const Type = struct { class: Class, rows: u16, columns: u16, elements: u16, members: u16, members_at: u32 };
    const Class = enum(u16) { scalar, vector, matrix_rows, matrix_columns, object, @"struct" };

    fn int(t: *const Table, comptime T: type, at: usize) T {
        return std.mem.readInt(T, t.bytes[at..][0..@sizeOf(T)], .little);
    }

    /// Less the `_0` Slang puts after each name.
    fn nameAt(t: *const Table, at: usize) []const u8 {
        return plain(std.mem.sliceTo(t.bytes[at..], 0));
    }

    fn typeAt(t: *const Table, at: usize) Type {
        return .{ .class = @fromBackingInt(t.int(u16, at)), .rows = t.int(u16, at + 4), .columns = t.int(u16, at + 6), .elements = t.int(u16, at + 8), .members = t.int(u16, at + 10), .members_at = t.int(u32, at + 12) };
    }

    fn read(t: *Table) error{OutOfMemory}!void {
        const count = t.int(u32, 12);
        const constants = t.int(u32, 16);
        for (0..count) |i| {
            const at = constants + i * 20;
            const name = std.mem.sliceTo(t.bytes[t.int(u32, at)..], 0);
            const kind: W.ShaderRegisterKind = switch (t.int(u16, at + 4)) {
                0 => .boolean,
                1 => .integer,
                2 => .constant,
                else => .sampler,
            };
            var next: u32 = t.int(u16, at + 6);
            const registers: u32 = t.int(u16, at + 8);
            if (kind == .sampler) {
                // Like `wrap_0+picture_0`
                const plus = std.mem.indexOfScalar(u8, name, '+');
                try t.out.append(t.a, .{
                    .name = .from(plain(if (plus) |p| name[p + 1 ..] else name)),
                    .sampler = .from(if (plus) |p| plain(name[0..p]) else null),
                    .kind = kind,
                    .index = next,
                    .count = registers,
                });
                continue;
            }
            // Slang's buffer for loose globals
            const said = plain(name);
            try t.add(if (std.mem.eql(u8, said, "globalParams")) "" else said, t.int(u32, at + 12), kind, &next, next + registers);
        }
    }

    /// Adds the registers of `name`, starting at `next`. Ones from `end` on are unused and skipped.
    fn add(t: *Table, name: []const u8, type_at: usize, kind: W.ShaderRegisterKind, next: *u32, end: u32) error{OutOfMemory}!void {
        const is = t.typeAt(type_at);
        if (is.class == .@"struct") {
            for (0..@max(is.elements, 1)) |e| for (0..is.members) |m| {
                const at = is.members_at + m * 8;
                const of = if (is.elements > 1) try std.fmt.allocPrint(t.a, "{s}[{d}]", .{ name, e }) else name;
                const full = if (of.len == 0) t.nameAt(t.int(u32, at)) else try std.fmt.allocPrint(t.a, "{s}.{s}", .{ of, t.nameAt(t.int(u32, at)) });
                try t.add(full, t.int(u32, at + 4), kind, next, end);
            };
            return;
        }
        if (next.* >= end) return;
        const each: u32 = if (kind == .boolean) @as(u32, is.rows) * is.columns else switch (is.class) {
            .matrix_rows => is.rows,
            .matrix_columns => is.columns,
            else => 1,
        };
        const all = each * @max(is.elements, 1);
        try t.out.append(t.a, .{ .name = .from(name), .sampler = .from(null), .kind = kind, .index = next.*, .count = @min(all, end - next.*) });
        next.* += all;
    }
};

fn plain(name: []const u8) []const u8 {
    const digits = std.mem.trimEnd(u8, name, "0123456789");
    return if (digits.len > 1 and digits.len < name.len and digits[digits.len - 1] == '_') digits[0 .. digits.len - 1] else name;
}

fn registersOf(a: Allocator, bytecode: []align(4) const u8) error{OutOfMemory}![]const W.ShaderRegister {
    const tokens = std.mem.bytesAsSlice(u32, bytecode);
    var i: usize = 1;
    // Comments are first, each saying how many tokens it has
    while (i + 1 < tokens.len and tokens[i] & 0xffff == 0xfffe) {
        const len = tokens[i] >> 16;
        if (len > 1 and tokens[i + 1] == @as(u32, @bitCast([4]u8{ 'C', 'T', 'A', 'B' }))) {
            var t: Table = .{ .a = a, .bytes = std.mem.sliceAsBytes(tokens[i + 2 ..][0 .. len - 1]) };
            try t.read();
            return t.out.items;
        }
        i += 1 + len;
    }
    return &.{};
}

const tests = struct {
    const builtin = @import("builtin");

    const testing = std.testing;

    test "where a shader's constants and textures are" {
        // Slang is x64 only
        if (builtin.cpu.arch != .x86_64) return error.SkipZigTest;
        var arena: std.heap.ArenaAllocator = .init(testing.allocator);
        defer arena.deinit();
        const a = arena.allocator();
        const hlsl =
            \\struct Light_0 { float4 at_0; float3 color_0; };
            \\struct A_1 { float2 p_0; Light_0 lights_0[2]; column_major float3x2 turn_0; float weights_0[3]; int n_0; };
            \\struct G_0 { float4 glow_0; float size_0; float unused_0; };
            \\cbuffer A_0 : register(b0) { A_1 A_0; }
            \\cbuffer globalParams_0 : register(b1) { G_0 globalParams_0; }
            \\Texture2D<float4> picture_2_0 : register(t0);
            \\SamplerState wrap_0 : register(s0);
            \\float4 main(float2 uv : TEXCOORD0) : SV_TARGET {
            \\    float4 c = A_0.lights_0[0].at_0 * A_0.lights_0[1].color_0.x * globalParams_0.glow_0 * globalParams_0.size_0;
            \\    c.xy += mul(A_0.turn_0, uv).xy * A_0.p_0 * A_0.weights_0[2];
            \\    return A_0.n_0 > 2 ? c : picture_2_0.Sample(wrap_0, uv);
            \\}
        ;
        const profile = (try profileOf(a, .SLANG_STAGE_FRAGMENT, "")).?;
        try testing.expectEqualStrings("ps_3_0", profile);
        const made = try compile(a, hlsl, "main", profile);
        errdefer std.debug.print("{s}\n", .{made.said});
        try testing.expectEqual(0xffff0300, std.mem.readInt(u32, made.bytecode.?[0..4], .little));
        var text: std.Io.Writer.Allocating = .init(a);
        for (made.registers) |r| try text.writer.print("{s}{s}{s} {t} {d} {d}\n", .{ r.name.slice(), if (r.sampler.optional() == null) "" else " by ", r.sampler.optional() orelse "", r.kind, r.index, r.count });
        try testing.expectEqualStrings(
            \\A.p constant 0 1
            \\A.lights[0].at constant 1 1
            \\A.lights[0].color constant 2 1
            \\A.lights[1].at constant 3 1
            \\A.lights[1].color constant 4 1
            \\A.turn constant 5 2
            \\A.weights constant 7 3
            \\A.n constant 10 1
            \\glow constant 11 1
            \\size constant 12 1
            \\picture_2 by wrap sampler 1 1
            \\
        , text.written());

        const wrong = try compile(a, "float4 main() : SV_TARGET { return nope; }", "main", profile);
        try testing.expectEqual(null, wrong.bytecode);
        try testing.expect(std.mem.indexOf(u8, wrong.said, "nope") != null);
        try testing.expectEqualStrings("vs_2_0", (try profileOf(a, .SLANG_STAGE_VERTEX, "sm_2_0")).?);
        try testing.expectEqual(null, try profileOf(a, .SLANG_STAGE_VERTEX, "sm_4_0"));
        try testing.expectEqual(null, try profileOf(a, .SLANG_STAGE_COMPUTE, ""));
    }
};

test {
    _ = tests;
}
