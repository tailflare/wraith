//! Compiles what `Wraith.ShaderSource` says with Slang, for the helper and `build/shaders.zig`.

const std = @import("std");
const os = @import("lib_os");
const S = @import("slang").Slang;
const wraith = @import("wraith");
const d3d9 = @import("d3d9.zig");
pub const disassemble = @import("text.zig").of;
const W = wraith.Wraith;
const skry = wraith.skry;
const Allocator = std.mem.Allocator;

/// Slang, loaded for good.
pub const Compiler = struct {
    global: *S.IGlobalSession,

    /// `slang` and `dxc` are the folders their DLLs are in, as whole paths.
    pub fn init(a: Allocator, slang: []const u8, dxc: []const u8) error{ OutOfMemory, NotLoaded }!Compiler {
        const dll = try std.fs.path.join(a, &.{ slang, "slang.dll" });
        defer a.free(dll);
        // Its exports are found by its name from here
        _ = os.Library.open(a, dll) catch |err| return if (err == error.OutOfMemory) error.OutOfMemory else error.NotLoaded;
        var global: ?*S.IGlobalSession = null;
        if (S.slang_createGlobalSession2(&.{}, &global) < 0) return error.NotLoaded;
        for ([_]S.SlangPassThrough{ .SLANG_PASS_THROUGH_DXC, .SLANG_PASS_THROUGH_GLSLANG, .SLANG_PASS_THROUGH_SPIRV_OPT }, [_][]const u8{ dxc, slang, slang }) |compiler, in| {
            const folder = try a.dupeSentinel(u8, in, 0);
            defer a.free(folder);
            global.?.setDownstreamCompilerPath(compiler, folder);
        }
        return .{ .global = global.? };
    }

    /// Compiles `source`. Includes come from `files`, or disk if null. The result is in `a`, an arena.
    pub fn compile(c: Compiler, a: Allocator, source: W.ShaderSource, files: ?Files) error{OutOfMemory}!Made {
        var said: Said = .{ .a = a };
        var made: Made = .{};
        made.bytecode = c.build(a, source, files, &made, &said) catch |err| switch (err) {
            error.OutOfMemory => return error.OutOfMemory,
            error.Wrong => null,
        };
        made.messages = try messagesOf(a, said.text.items, made.bytecode == null);
        return made;
    }

    fn build(c: Compiler, a: Allocator, source: W.ShaderSource, files: ?Files, made: *Made, said: *Said) error{ OutOfMemory, Wrong }![]const u8 {
        const target = source.target.get() orelse return said.wrong("no target given", .{});
        const format: S.SlangCompileTarget, const usual = switch (target) {
            .dxbc => .{ .SLANG_DXBC, "sm_5_0" },
            .dxil => .{ .SLANG_DXIL, "sm_6_0" },
            .spirv => .{ .SLANG_SPIRV, "sm_6_0" },
            .glsl => .{ .SLANG_GLSL, "glsl_450" },
            // Its built-in ones are too old for Slang, so this only lists what it generates for
            .d3d9 => .{ .SLANG_HLSL, "sm_4_0" },
            _ => return said.wrong("unknown target", .{}),
        };
        const name = if (source.profile.len == 0 or target == .d3d9) usual else source.profile.slice();
        const profile = c.global.findProfile(try a.dupeSentinel(u8, name, 0));
        if (@backingInt(profile) == 0) return said.wrong("no profile {s}", .{name});

        const asked: []const W.ShaderDefine = source.defines.optional() orelse &.{};
        const defines = try a.alloc(S.PreprocessorMacroDesc, asked.len);
        for (asked, defines) |d, *o| o.* = .{ .name = try a.dupeSentinel(u8, d.name.slice(), 0), .value = try a.dupeSentinel(u8, d.value.slice(), 0) };
        var system: System = .{ .files = files orelse undefined, .said = said };
        var session: ?*S.ISession = null;
        try said.check(c.global.createSession(&.{
            .targets = &[_]S.TargetDesc{.{ .format = format, .profile = profile }},
            .targetCount = 1,
            .preprocessorMacros = defines.ptr,
            .preprocessorMacroCount = @intCast(defines.len),
            .compilerOptionEntries = &[_]S.CompilerOptionEntry{.{ .name = .EnableMachineReadableDiagnostics, .value = .{ .kind = .Int, .intValue0 = 1 } }},
            .compilerOptionEntryCount = 1,
            .searchPaths = &[_][*:0]const u8{libraries},
            .searchPathCount = if (files == null) 0 else 1,
            .fileSystem = if (files == null) null else @ptrCast(&system),
        }, &session), null);
        defer _ = session.?.release();

        var why: ?*S.ISlangBlob = null;
        const path = try a.dupeSentinel(u8, source.file.slice(), 0);
        const code = try a.dupeSentinel(u8, source.code.optional() orelse return said.wrong("no code", .{}), 0);
        const module = session.?.loadModuleFromSourceString("compiled", path, code, &why) orelse return said.fails(&why);
        try said.take(&why);

        const entry_name = try a.dupeSentinel(u8, source.entry.slice(), 0);
        var entry: ?*S.IEntryPoint = null;
        if (source.stage.get()) |stage| {
            try said.check(module.findAndCheckEntryPoint(entry_name, switch (stage) {
                .vertex => .SLANG_STAGE_VERTEX,
                .hull => .SLANG_STAGE_HULL,
                .domain => .SLANG_STAGE_DOMAIN,
                .geometry => .SLANG_STAGE_GEOMETRY,
                .pixel => .SLANG_STAGE_FRAGMENT,
                .compute => .SLANG_STAGE_COMPUTE,
                .amplification => .SLANG_STAGE_AMPLIFICATION,
                .mesh => .SLANG_STAGE_MESH,
                _ => return said.wrong("unknown stage", .{}),
            }, &entry, &why), &why);
        } else if (module.findEntryPointByName(entry_name, &entry) < 0) return said.wrong("no function {s} with a stage, like [shader(\"pixel\")]", .{entry_name});
        defer _ = entry.?.release();

        var both: ?*S.IComponentType = null;
        try said.check(session.?.createCompositeComponentType(&[_]?*S.IComponentType{ module.asIComponentType(), entry.?.asIComponentType() }, 2, &both, &why), &why);
        defer _ = both.?.release();
        var program: ?*S.IComponentType = null;
        try said.check(both.?.link(&program, &why), &why);
        defer _ = program.?.release();
        var bytecode: ?*S.ISlangBlob = null;
        try said.check(program.?.getEntryPointCode(0, 0, &bytecode, &why), &why);
        defer _ = bytecode.?.release();
        if (target == .d3d9) {
            const layout = program.?.getLayout(0, null) orelse return said.wrong("Slang didn't give a stage for {s}", .{entry_name});
            const stage = S.spReflectionEntryPoint_getStage(S.spReflection_getEntryPointByIndex(layout, 0));
            const d3d9_profile = try d3d9.profileOf(a, stage, source.profile.slice()) orelse return said.wrong("D3D9 only supports vertex and pixel shaders, with sm_2_0, sm_2_a, sm_2_b or sm_3_0", .{});
            const x = try d3d9.compile(a, std.mem.trimEnd(u8, textOf(bytecode.?), "\x00"), entry_name, d3d9_profile);
            try said.text.appendSlice(a, x.said);
            made.registers = x.registers;
            return x.bytecode orelse error.Wrong;
        }
        var reflection: ?*S.ISlangBlob = null;
        if (program.?.getLayout(0, null)) |layout| if (S.spReflection_ToJson(layout, null, &reflection) >= 0) {
            defer _ = reflection.?.release();
            made.reflection = try a.dupe(u8, textOf(reflection.?));
        };
        return a.dupe(u8, textOf(bytecode.?));
    }
};

pub const Made = struct {
    /// Null if it didn't compile.
    bytecode: ?[]const u8 = null,

    messages: []const W.ShaderMessage = &.{},

    /// D3D9's alone.
    registers: []const W.ShaderRegister = &.{},

    /// As JSON, as `slangc -reflection-json` writes it. Empty if it didn't compile, or for D3D9.
    reflection: []const u8 = "",

    pub fn compiled(m: *const Made) W.ShaderCompiled {
        return .{ .bytecode = .from(m.bytecode), .messages = .from(m.messages), .registers = .from(m.registers) };
    }
};

/// The folder Slang looks in for what isn't beside a file, which starts with a library's name.
const libraries = "library:";

/// `path` relative to that, with `/`, if it's inside.
fn inLibrary(path: []const u8) ?[]const u8 {
    return if (std.mem.startsWith(u8, path, libraries)) std.mem.trimStart(u8, path[libraries.len..], "/\\") else null;
}

/// Where what a shader includes is.
pub const Files = struct {
    context: *anyopaque,

    /// Reads the file at `path`, a full path or a library's, like `Acme/Noise.slang`. `why` has any problem.
    read: *const fn (context: *anyopaque, a: Allocator, path: []const u8, why: *[]const u8) W.FilesError.Error![]const u8,
};

/// `Files` as Slang has them. It outlives the session.
const System = struct {
    vtbl: *const S.ISlangFileSystem.VTable = &S.ISlangFileSystem.Impl(System).vtable,
    files: Files,
    said: *Said,

    pub fn queryInterface(s: *System, id: *const wraith.Skry.Guid, out: ?*?*anyopaque) S.SlangResult {
        out.?.* = s.castAs(id);
        return if (out.?.* == null) S.SLANG_E_NO_INTERFACE else 0;
    }

    pub fn castAs(s: *System, id: *const wraith.Skry.Guid) ?*anyopaque {
        inline for (.{ S.ISlangFileSystem, S.ISlangCastable, S.ISlangUnknown }) |T| if (std.meta.eql(id.*, T.IID)) return s;
        return null;
    }

    pub fn addRef(_: *System) u32 {
        return 1;
    }

    pub fn release(_: *System) u32 {
        return 1;
    }

    pub fn loadFile(s: *System, path: ?[*:0]const u8, out: ?*?*S.ISlangBlob) S.SlangResult {
        return s.load(std.mem.span(path.?), out.?) catch S.SLANG_E_OUT_OF_MEMORY;
    }

    fn load(s: *System, path: []const u8, out: *?*S.ISlangBlob) error{OutOfMemory}!S.SlangResult {
        const a = s.said.a;
        const full = if (inLibrary(path)) |x| try std.fs.path.resolvePosix(a, &.{x}) else try std.fs.path.resolve(a, &.{path});
        var why: []const u8 = "";
        const data = s.files.read(s.files.context, a, full, &why) catch |err| {
            // It reports that itself
            if (err != error.NotFound) _ = s.said.wrong("can't read {s}: {s}", .{ full, if (why.len > 0) why else @errorName(err) }) catch {};
            return S.SLANG_E_NOT_FOUND;
        };
        // A copy
        out.* = S.slang_createBlob(data.ptr, data.len) orelse return error.OutOfMemory;
        return 0;
    }
};

/// Everything Slang and the compilers it calls said.
const Said = struct {
    a: Allocator,
    text: std.ArrayList(u8) = .empty,

    fn take(s: *Said, why: *?*S.ISlangBlob) error{OutOfMemory}!void {
        const blob = why.* orelse return;
        defer _ = blob.release();
        why.* = null;
        try s.text.appendSlice(s.a, std.mem.trimEnd(u8, textOf(blob), "\x00"));
        try s.text.append(s.a, '\n');
    }

    fn fails(s: *Said, why: *?*S.ISlangBlob) error{ OutOfMemory, Wrong } {
        try s.take(why);
        return error.Wrong;
    }

    fn check(s: *Said, result: S.SlangResult, why: ?*?*S.ISlangBlob) error{ OutOfMemory, Wrong }!void {
        if (why) |w| try s.take(w);
        if (result >= 0) return;
        if (s.text.items.len == 0) return s.wrong("Slang failed with 0x{x} and gave no reason", .{@as(u32, @bitCast(result))});
        return error.Wrong;
    }

    fn wrong(s: *Said, comptime fmt: []const u8, args: anytype) error{ OutOfMemory, Wrong } {
        try s.text.print(s.a, "\terror\t\t0\t0\t0\t0\t" ++ fmt ++ "\n", args);
        return error.Wrong;
    }
};

fn textOf(blob: *S.ISlangBlob) []const u8 {
    const size = blob.getBufferSize();
    return if (size == 0) "" else @as([*]const u8, @ptrCast(blob.getBufferPointer().?))[0..size];
}

/// Parses every compiler message in `text`. Slang's are tab separated, FXC's and DXC's are like `fxc 47.0: C:\a.slang(3): warning X4008: ...`. Other lines join the one before.
fn messagesOf(a: Allocator, text: []const u8, failed: bool) error{OutOfMemory}![]W.ShaderMessage {
    var out: std.ArrayList(W.ShaderMessage) = .empty;
    var lines = std.mem.tokenizeAny(u8, text, "\r\n");
    var after = false;
    next: while (lines.next()) |line| {
        var m: W.ShaderMessage, const kind = fieldsOf(line) orelse prefixed(line) orelse .{ .{ .warning = !failed, .file = .empty, .line = 0, .column = 0, .text = .from(line) }, .more };
        if (kind == .span and after) continue;
        if (inLibrary(m.file.slice())) |x| m.file = .from(x) else if (std.fs.path.isAbsolute(m.file.slice())) m.file = .from(try std.fs.path.resolve(a, &.{m.file.slice()}));
        after = kind == .whole and m.file.len == 0 and aftermath(m.text.slice()) and placed(out.items);
        if (after) continue;
        const last = if (out.items.len == 0) null else &out.items[out.items.len - 1];
        if (kind != .whole) if (last) |l| {
            const before = l.text.slice();
            const here = m.line == l.line and m.column == l.column and std.mem.eql(u8, m.file.slice(), l.file.slice());
            // The same message, with where it's from
            const starts = std.mem.trimEnd(u8, m.text.slice(), ".");
            if (kind == .span and here and std.mem.startsWith(u8, starts, before)) {
                l.text = m.text;
            } else if (kind == .more or here) {
                l.text = .from(try std.fmt.allocPrint(a, "{s}\n{s}", .{ before, m.text.slice() }));
            } else l.text = .from(try std.fmt.allocPrint(a, "{s}\n{s}({d},{d}): {s}", .{ before, m.file.slice(), m.line, m.column, m.text.slice() }));
            continue;
        };
        // FXC says some over and over
        for (out.items) |o| if (o.line == m.line and o.column == m.column and o.warning == m.warning and std.mem.eql(u8, o.file.slice(), m.file.slice()) and std.mem.eql(u8, o.text.slice(), m.text.slice())) continue :next;
        try out.append(a, m);
    }
    if (failed) for (out.items) |m| {
        if (!m.warning) break;
    } else try out.append(a, .{ .warning = false, .file = .empty, .line = 0, .column = 0, .text = .from("it didn't compile, and the compiler gave no reason") });
    return out.items;
}

/// Extra messages from Slang after the real error, about our file name and giving up.
fn aftermath(text: []const u8) bool {
    return std.mem.eql(u8, text, "import failed due to compilation error") or std.mem.eql(u8, text, "compilation ceased");
}

fn placed(all: []const W.ShaderMessage) bool {
    for (all) |m| if (!m.warning and m.file.len > 0) return true;
    return false;
}

const Read = struct { W.ShaderMessage, enum { whole, span, more } };

fn fieldsOf(line: []const u8) ?Read {
    var it = std.mem.splitScalar(u8, line, '\t');
    _ = it.next();
    const kind = it.next() orelse return null;
    const file = it.next() orelse return null;
    const at = std.fmt.parseInt(u32, it.next() orelse return null, 10) catch return null;
    const column = std.fmt.parseInt(u32, it.next() orelse return null, 10) catch return null;
    _ = it.next() orelse return null;
    _ = it.next() orelse return null;
    return .{
        .{ .warning = std.mem.eql(u8, kind, "warning"), .file = .from(file), .line = at, .column = column, .text = .from(it.rest()) },
        if (std.mem.eql(u8, kind, "span") or std.mem.eql(u8, kind, "note")) .span else .whole,
    };
}

fn prefixed(line: []const u8) ?Read {
    inline for (.{ "): warning ", "): error " }, .{ true, false }) |mark, warning| if (std.mem.indexOf(u8, line, mark)) |end| {
        const open = std.mem.lastIndexOfScalar(u8, line[0..end], '(') orelse return null;
        var place = std.mem.splitAny(u8, line[open + 1 .. end], ",-");
        const at = std.fmt.parseInt(u32, place.first(), 10) catch return null;
        const column = std.fmt.parseInt(u32, place.next() orelse "0", 10) catch 0;
        // After the compiler's name, like `fxc 47.0: `
        const start = if (std.mem.indexOf(u8, line[0..open], ": ")) |i| i + 2 else 0;
        return .{ .{ .warning = warning, .file = .from(line[start..open]), .line = at, .column = column, .text = .from(line[end + mark.len ..]) }, .whole };
    };
    return null;
}

const tests = struct {
    test messagesOf {
        var arena: std.heap.ArenaAllocator = .init(std.testing.allocator);
        defer arena.deinit();
        const a = arena.allocator();
        const eql = std.testing.expectEqualStrings;
        const all = try messagesOf(a, "E30015\terror\tC:\\a.slang\t2\t88\t2\t92\tundefined identifier\r\n" ++
            "E30015\tspan\tC:\\a.slang\t2\t88\t2\t92\tundefined identifier 'nope'.\r\n" ++
            "E30015\tnote\tC:\\b.slang\t1\t3\t1\t4\tdid you mean 'none'?\r\n" ++
            "fxc 47.0: C:\\a.slang(3): warning X4008:  division by zero\r\n" ++
            "fxc 47.0: C:\\a.slang(3): warning X4008:  division by zero\r\nand more\r\n" ++
            "E1\terror\t\t0\t0\t0\t0\timport failed due to compilation error\r\nE1\tspan\t\t0\t0\t0\t0\timport of module 'compiled' failed\r\nE2\terror\t\t0\t0\t0\t0\tcompilation ceased\r\n", true);
        try std.testing.expectEqual(2, all.len);
        try eql("undefined identifier 'nope'.\nC:\\b.slang(1,3): did you mean 'none'?", all[0].text.slice());
        try std.testing.expect(!all[0].warning and all[1].warning);
        try std.testing.expectEqual(88, all[0].column);
        try eql("C:\\a.slang", all[1].file.slice());
        try std.testing.expectEqual(3, all[1].line);
        try eql("X4008:  division by zero\nand more", all[1].text.slice());
        try std.testing.expectEqual(1, (try messagesOf(a, "", true)).len);
        try std.testing.expectEqual(0, (try messagesOf(a, "", false)).len);
    }
};

test {
    _ = tests;
    _ = d3d9;
    _ = @import("text.zig");
}
