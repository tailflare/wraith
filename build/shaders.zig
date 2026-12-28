//! Compiles `lib/gpu`'s shaders for each API, with reflection as JSON, and makes `compiled.zig` to embed them. Warnings are errors.
//! `shaders <Slang's DLLs> <DXC's DLLs> <folder of .slang> <out>`

const std = @import("std");
const Compiler = @import("shared_shaders").Compiler;
const W = @import("wraith").Wraith;

const Target = struct { as: W.ShaderTarget, profile: []const u8 };

const targets = [_]Target{
    // Which has no way to ask a texture's size, so D3D10 and 11 change the sampler instead
    .{ .as = .dxbc, .profile = "sm_4_0" },
    .{ .as = .dxil, .profile = "sm_6_0" },
    .{ .as = .spirv, .profile = "sm_6_0" },
    .{ .as = .d3d9, .profile = "sm_3_0" },
};

const by_sampler: W.ShaderDefine = .{ .name = .from("SHARP_BY_SAMPLER"), .value = .from("1") };

const sampled: W.ShaderDefine = .{ .name = .from("SAMPLED"), .value = .from("1") };
const depth: W.ShaderDefine = .{ .name = .from("DEPTH"), .value = .from("1") };

fn as(comptime texel: []const u8) W.ShaderDefine {
    return .{ .name = .from("TEXEL"), .value = .from(texel) };
}

fn in(comptime kind: []const u8) W.ShaderDefine {
    return .{ .name = .from("FROM"), .value = .from(kind) };
}

/// `entry` in `file`, and its name with `defines`. `spots` are for where compute is, `ours` for our own device.
const Shader = struct { file: []const u8 = "draw.slang", entry: []const u8, name: ?[]const u8 = null, defines: []const W.ShaderDefine = &.{}, on: enum { most, spots, d3d9, ours } = .most };

const shaders = [_]Shader{
    .{ .entry = "vsList" },
    .{ .entry = "psList" },
    .{ .file = "shared.slang", .entry = "vsWhole" },
    .{ .entry = "psFlat" },
    .{ .file = "spots.slang", .entry = "csSpots", .on = .spots },
    .{ .file = "spots.slang", .entry = "csSpots", .name = "csSpotsSampled", .defines = &.{sampled}, .on = .spots },
    .{ .file = "spots.slang", .entry = "csSpots", .name = "csSpotsDepth", .defines = &.{depth}, .on = .spots },
    .{ .file = "spots.slang", .entry = "csSpots", .name = "csSpotsDepthSampled", .defines = &.{ depth, sampled }, .on = .spots },
    .{ .file = "spots.slang", .entry = "csSpots", .name = "csSpotsChannel", .defines = &.{.{ .name = .from("CHANNEL"), .value = .from("1") }}, .on = .ours },
    .{ .file = "picture.slang", .entry = "vsCorner", .on = .d3d9 },
    .{ .file = "picture.slang", .entry = "psCopy", .on = .d3d9 },
    .{ .file = "picture.slang", .entry = "psCopy", .name = "psCopyDeep", .defines = &.{in("Texture3D")}, .on = .d3d9 },
    .{ .file = "picture.slang", .entry = "psCopy", .name = "psCopyCube", .defines = &.{in("TextureCube")}, .on = .d3d9 },
    .{ .file = "look.slang", .entry = "psPlain", .on = .ours },
    .{ .file = "look.slang", .entry = "psPlain", .name = "psPlainUint", .defines = &.{as("uint4")}, .on = .ours },
    .{ .file = "look.slang", .entry = "psPlain", .name = "psPlainSint", .defines = &.{as("int4")}, .on = .ours },
    .{ .file = "look.slang", .entry = "psPlain", .name = "psPlainSampled", .defines = &.{sampled}, .on = .ours },
    .{ .file = "look.slang", .entry = "psPlain", .name = "psPlainSampledUint", .defines = &.{ sampled, as("uint4") }, .on = .ours },
    .{ .file = "look.slang", .entry = "psPlain", .name = "psPlainSampledSint", .defines = &.{ sampled, as("int4") }, .on = .ours },
    .{ .file = "look.slang", .entry = "psJoin", .defines = &.{as("uint4")}, .on = .ours },
    .{ .file = "look.slang", .entry = "psLook", .on = .ours },
    .{ .file = "look.slang", .entry = "psSmaller", .on = .ours },
    .{ .file = "look.slang", .entry = "csRanges", .on = .ours },
    .{ .file = "look.slang", .entry = "psAround", .on = .ours },
};

pub fn main(init: std.process.Init) !u8 {
    const a = init.arena.allocator();
    const args = try init.minimal.args.toSlice(a);
    const cwd = std.Io.Dir.cwd();
    const resolve = std.Io.Dir.path.resolve;
    const compiler: Compiler = try .init(a, try resolve(a, &.{args[1]}), try resolve(a, &.{args[2]}));
    const from = try resolve(a, &.{args[3]});
    var root: std.Io.Writer.Allocating = .init(a);
    try root.writer.writeAll(
        \\/// What a vertex shader reads from a field of the vertex.
        \\pub const Input = struct { field: []const u8, semantic: [:0]const u8, index: u32, location: u32, is_float: bool };
        \\
        \\
    );
    for (targets) |t| {
        try root.writer.print("pub const {t} = struct {{\n", .{t.as});
        const folder = try std.Io.Dir.path.join(a, &.{ args[4], @tagName(t.as) });
        try cwd.createDirPath(init.io, folder);
        for (shaders) |s| {
            const is_had = switch (s.on) {
                .most => t.as != .d3d9,
                .spots => t.as != .d3d9,
                .d3d9 => t.as == .d3d9,
                .ours => t.as == .dxbc,
            };
            if (!is_had) continue;
            const path = try std.Io.Dir.path.join(a, &.{ from, s.file });
            const code = try cwd.readFileAlloc(init.io, path, a, .unlimited);
            const name = s.name orelse s.entry;
            const defines = switch (t.as) {
                .dxbc => try std.mem.concat(a, W.ShaderDefine, &.{ s.defines, &.{by_sampler} }),
                else => s.defines,
            };
            const made = try compiler.compile(a, .{ .file = .from(path), .code = .from(code), .entry = .from(s.entry), .stage = .from(null), .defines = .from(defines), .target = .from(t.as), .profile = .from(if (t.as == .dxbc and s.on != .most) "sm_5_0" else t.profile) }, null);
            for (made.messages) |m| std.debug.print("{s}({d},{d}): {s}\n", .{ m.file.slice(), m.line, m.column, m.text.slice() });
            if (made.messages.len > 0) return 1;
            for ([_][]const u8{ made.bytecode.?, made.reflection }, [_][]const u8{ "", ".json" }) |data, extension|
                try cwd.writeFile(init.io, .{ .sub_path = try std.fmt.allocPrint(a, "{s}/{s}{s}", .{ folder, name, extension }), .data = data });
            try root.writer.print("    pub const {s} = @embedFile(\"{t}/{s}\");\n", .{ name, t.as, name });
            // Where each constant, texture and buffer goes
            try root.writer.print("    pub const {s}At = struct {{\n", .{name});
            for (made.registers) |r| try root.writer.print("        pub const @\"{s}\" = {d};\n", .{ r.name.slice(), r.index });
            if (t.as != .d3d9) try writePlaces(a, &root.writer, made.reflection);
            try root.writer.writeAll("    };\n");
            if (t.as != .d3d9) try writeInputs(a, &root.writer, name, made.reflection);
        }
        try root.writer.writeAll("};\n");
    }
    try cwd.writeFile(init.io, .{ .sub_path = try std.Io.Dir.path.join(a, &.{ args[4], "compiled.zig" }), .data = root.written() });
    return 0;
}

/// The register or binding of all `reflection` says a file has. SPIR-V's constants are pushed, so they have none.
fn writePlaces(a: std.mem.Allocator, w: *std.Io.Writer, reflection: []const u8) !void {
    const Said = struct { parameters: []const struct { name: []const u8, binding: ?struct { index: u32 = 0 } = null } };
    const said = try std.json.parseFromSliceLeaky(Said, a, reflection, .{ .ignore_unknown_fields = true });
    for (said.parameters) |p| if (p.binding) |b| try w.print("        pub const @\"{s}\" = {d};\n", .{ p.name, b.index });
}

/// What `reflection` says a vertex shader reads from its vertex, if it has one.
fn writeInputs(a: std.mem.Allocator, w: *std.Io.Writer, name: []const u8, reflection: []const u8) !void {
    const Of = struct { scalarType: []const u8 = "" };
    const Field = struct { name: []const u8, semanticName: []const u8 = "", semanticIndex: u32 = 0, binding: ?struct { index: u32 = 0 } = null, type: struct { scalarType: []const u8 = "", elementType: ?Of = null } };
    const Said = struct { entryPoints: []const struct { stage: []const u8, parameters: []const struct { type: struct { fields: []const Field = &.{} } } = &.{} } };
    const said = try std.json.parseFromSliceLeaky(Said, a, reflection, .{ .ignore_unknown_fields = true });
    for (said.entryPoints) |e| {
        if (!std.mem.eql(u8, e.stage, "vertex")) continue;
        for (e.parameters) |p| {
            if (p.type.fields.len == 0) continue;
            try w.print("    pub const {s}Inputs = [_]Input{{\n", .{name});
            for (p.type.fields) |f| {
                const of = if (f.type.elementType) |x| x.scalarType else f.type.scalarType;
                try w.print("        .{{ .field = \"{s}\", .semantic = \"{s}\", .index = {d}, .location = {d}, .is_float = {} }},\n", .{ f.name, f.semanticName, f.semanticIndex, if (f.binding) |b| b.index else 0, std.mem.startsWith(u8, of, "float") });
            }
            try w.writeAll("    };\n");
        }
    }
}
