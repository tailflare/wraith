//! Compiles `lib/gpu`'s shaders for each API, with reflection as JSON, and makes `compiled.zig` to embed them. Warnings are errors.
//! `shaders <Slang's DLLs> <DXC's DLLs> <file.slang> <out>`

const std = @import("std");
const Compiler = @import("shared_shaders").Compiler;
const W = @import("wraith").Wraith;

const Target = struct { as: W.ShaderTarget, profile: []const u8 };

const targets = [_]Target{
    // Which has no way to ask a texture's size, so D3D10 and 11 change the sampler instead
    .{ .as = .dxbc, .profile = "sm_4_0" },
    .{ .as = .dxil, .profile = "sm_6_0" },
    .{ .as = .spirv, .profile = "sm_6_0" },
};

const by_sampler = [_]W.ShaderDefine{.{ .name = .from("SHARP_BY_SAMPLER"), .value = .from("1") }};

pub fn main(init: std.process.Init) !u8 {
    const a = init.arena.allocator();
    const args = try init.minimal.args.toSlice(a);
    const cwd = std.Io.Dir.cwd();
    const resolve = std.Io.Dir.path.resolve;
    const compiler: Compiler = try .init(a, try resolve(a, &.{args[1]}), try resolve(a, &.{args[2]}));
    const path = try resolve(a, &.{args[3]});
    const code = try cwd.readFileAlloc(init.io, path, a, .unlimited);
    var root: std.Io.Writer.Allocating = .init(a);
    for (targets) |t| {
        try root.writer.print("pub const {t} = struct {{\n", .{t.as});
        const folder = try std.Io.Dir.path.join(a, &.{ args[4], @tagName(t.as) });
        try cwd.createDirPath(init.io, folder);
        for ([_][]const u8{ "vsList", "psList", "vsWhole", "psLive", "psFlat" }) |entry| {
            const made = try compiler.compile(a, .{ .file = .from(path), .code = .from(code), .entry = .from(entry), .stage = .from(null), .defines = .from(if (t.as == .dxbc) &by_sampler else null), .target = .from(t.as), .profile = .from(t.profile) }, null);
            for (made.messages) |m| std.debug.print("{s}({d},{d}): {s}\n", .{ m.file.slice(), m.line, m.column, m.text.slice() });
            if (made.messages.len > 0) return 1;
            for ([_][]const u8{ made.bytecode.?, made.reflection }, [_][]const u8{ "", ".json" }) |data, extension|
                try cwd.writeFile(init.io, .{ .sub_path = try std.fmt.allocPrint(a, "{s}/{s}{s}", .{ folder, entry, extension }), .data = data });
            try root.writer.print("    pub const {s} = @embedFile(\"{t}/{s}\");\n", .{ entry, t.as, entry });
        }
        try root.writer.writeAll("};\n");
    }
    try cwd.writeFile(init.io, .{ .sub_path = try std.Io.Dir.path.join(a, &.{ args[4], "compiled.zig" }), .data = root.written() });
    return 0;
}
