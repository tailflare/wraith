//! Skry's generator, run on the machine building, and what it makes of skry-libs.

const std = @import("std");
const skry_build = @import("skry");
const skry_libs = @import("skry_libs");
const common = @import("common.zig");
const T = common.T;

const Module = std.Build.Module;
const LazyPath = std.Build.LazyPath;

/// In every process with a window, or in none's way.
const system_dlls = [_][]const u8{ "kernel32.dll", "ntdll.dll", "user32.dll", "gdi32.dll", "advapi32.dll", "version.dll", "api-ms-win-core-memory-l1-1-6.dll" };

pub const Skry = struct {
    b: *std.Build,
    tool: *std.Build.Step.Compile,

    /// Skry's own types as Zig, which every generated module imports as `skry`.
    types: LazyPath,

    /// skry-libs' `Win32`. System DLLs are linked, and the rest load on first use so the game doesn't get extra DLLs.
    win32: LazyPath,

    /// skry-libs' `Vulkan`, its loader found on first use, as few games load it.
    vulkan: LazyPath,

    /// skry-libs' `Slang`, its DLL loaded by `shared/shaders`.
    slang: LazyPath,

    /// What `Slang` loads, on the machine building and where shaders are compiled for plugins.
    slang_dlls: skry_libs.SlangDlls,

    /// What `lib/gpu` and its shaders share, as Zig and as Slang.
    shaders: LazyPath,
    shaders_slang: LazyPath,

    /// `compileShaders`' own, once it's been called.
    shaders_compiled: ?LazyPath = null,

    /// Vectors, matrices and places on the screen, for the API, `lib` and the UI.
    math: LazyPath,

    /// What plugins and programs draw and build a UI with, over `lib/ui`.
    ui: LazyPath,

    /// skry-libs' `WebView2`, on its `Win32`.
    webview2: LazyPath,

    /// Wraith's API, `api/`, as Zig.
    api: LazyPath,

    /// Every `.skry` needed at run time, embedded as Zig.
    sources: LazyPath,

    /// Wraith's own conversations, `shared/link` and `shared/commands`, as Zig.
    link: LazyPath,
    commands: LazyPath,

    /// It in the other languages, with Skry's own types where they're apart, for plugins in them.
    api_c: LazyPath,
    api_cpp: LazyPath,
    skry_cpp: LazyPath,
    api_rust: LazyPath,
    skry_rust: LazyPath,
    api_cs: LazyPath,
    skry_cs: LazyPath,

    /// The shell's settings, Studio's and the workbench's.
    shell: LazyPath,
    studio: LazyPath,
    workbench: LazyPath,

    /// What the Granite plugin provides.
    granite: LazyPath,

    /// What the Granblue plugin finds in its game.
    granblue_relink: LazyPath,

    /// And the Baldur's Gate one.
    baldurs_gate_3: LazyPath,

    /// What `plugins/managed` asks of its helper in a game's .NET, for both ends.
    clr: struct { zig: LazyPath, cs: LazyPath },

    /// What the runtime's tests' plugins find in the game, in each language.
    example: struct { zig: LazyPath, c: LazyPath, cpp: LazyPath, rust: LazyPath, cs: LazyPath },

    /// skry_rt's `SkryRt` for each language except Zig, which has it built in.
    rt_c: LazyPath,
    rt_cpp: LazyPath,
    rt_rust: LazyPath,
    rt_cs: LazyPath,

    /// What awaits a promise in C#.
    await_cs: LazyPath,

    /// `Wraith.Math`, which the API uses too.
    math_c: LazyPath,
    math_cpp: LazyPath,
    math_rust: LazyPath,
    math_cs: LazyPath,

    /// `Wraith.Ui`, which it uses too.
    ui_c: LazyPath,
    ui_cpp: LazyPath,
    ui_rust: LazyPath,
    ui_cs: LazyPath,

    /// Null until every dependency is fetched and the build runs again.
    pub fn init(b: *std.Build) ?Skry {
        // Zig allows one set of options per namespace, and targets need their own.
        const tools = b.createNamespace();
        const dep = tools.dependency("skry", .{ .target = b.graph.host, .optimize = .safe });
        const tool = dep.artifact("skry");
        const libs = tools.dependency("skry_libs", .{});
        const math: skry_build.Library = .{ .name = "Wraith.Math", .dir = b.path(math_dir) };
        const ui: skry_build.Library = .{ .name = "Wraith.Ui", .dir = b.path(ui_dir) };
        const only_math: []const skry_build.Library = b.allocator.dupe(skry_build.Library, &.{math}) catch @panic("OOM");
        const uses: []const skry_build.Library = b.allocator.dupe(skry_build.Library, &.{ skry_build.runtimeLibrary(dep), math, ui }) catch @panic("OOM");
        const rt = dep.path("rt");
        const example = b.path("tests/plugins/skry");
        const with_api: []const skry_build.Library = b.allocator.dupe(skry_build.Library, &.{ uses[0], math, ui, .{ .name = "Wraith", .dir = b.path("api") } }) catch @panic("OOM");
        return .{
            .b = b,
            .tool = tool,
            .types = skry_build.skryModule(b, tool),
            .win32 = skry_build.generate(b, tool, .{ .as = .{ .zig = .{ .linked = .{ .only = &system_dlls } } }, .name = "win32.zig", .library = libs.path("win32") }),
            .vulkan = skry_build.generate(b, tool, .{ .as = .{ .zig = .{} }, .name = "vulkan.zig", .library = libs.path("vulkan") }),
            .slang_dlls = skry_libs.slangDlls(libs) orelse return null,
            .slang = skry_build.generate(b, tool, .{ .as = .{ .zig = .{} }, .name = "slang.zig", .library = libs.path("slang") }),
            .webview2 = skry_build.generate(b, tool, .{ .as = .{ .zig = .{ .linked = .all } }, .name = "webview2.zig", .library = libs.path("webview2") }),
            .shaders = skry_build.generate(b, tool, .{ .as = .{ .zig = .{} }, .name = "shaders.zig", .library = b.path(shaders_dir) }),
            .shaders_slang = skry_build.generate(b, tool, .{ .as = .slang, .name = "shaders.gen.slang", .library = b.path(shaders_dir) }),
            .math = skry_build.generate(b, tool, .{ .as = .{ .zig = .{ .types = &.{.{ "Wraith.Math", "lib_math" }} } }, .name = "wraith_math.zig", .library = math.dir }),
            .ui = skry_build.generate(b, tool, .{ .as = .{ .zig = .{} }, .name = "wraith_ui.zig", .library = ui.dir, .libraries = only_math }),
            .api = skry_build.generate(b, tool, .{ .as = .{ .zig = .{} }, .name = "wraith.zig", .library = b.path("api"), .libraries = uses }),
            .sources = sourcesOf(b, dep),
            .link = skry_build.generate(b, tool, .{ .as = .{ .zig = .{} }, .name = "wraith_link.zig", .library = b.path("shared/link"), .libraries = uses }),
            .commands = skry_build.generate(b, tool, .{ .as = .{ .zig = .{} }, .name = "wraith_commands.zig", .library = b.path("shared/commands"), .libraries = uses }),
            .api_c = skry_build.generate(b, tool, .{ .as = .{ .c = .{} }, .name = "wraith.h", .library = b.path("api"), .libraries = uses }),
            .api_cpp = skry_build.generate(b, tool, .{ .as = .{ .cpp = .{} }, .name = "wraith.hpp", .library = b.path("api"), .libraries = uses }),
            .skry_cpp = skry_build.skryHeader(b, tool),
            .api_rust = skry_build.generate(b, tool, .{ .as = .{ .rust = .{} }, .name = "wraith.rs", .library = b.path("api"), .libraries = uses }),
            .skry_rust = skry_build.skryCrate(b, tool),
            .api_cs = skry_build.generate(b, tool, .{ .as = .{ .cs = .{} }, .name = "wraith.cs", .library = b.path("api"), .libraries = uses }),
            .skry_cs = skry_build.skryCs(b, tool),
            .shell = skry_build.generate(b, tool, .{ .as = .{ .zig = .{} }, .name = "wraith_shell.zig", .library = b.path("plugins/shell"), .libraries = with_api }),
            .studio = skry_build.generate(b, tool, .{ .as = .{ .zig = .{} }, .name = "wraith_studio.zig", .library = b.path("plugins/studio"), .libraries = with_api }),
            .workbench = skry_build.generate(b, tool, .{ .as = .{ .zig = .{} }, .name = "wraith_workbench.zig", .library = b.path("plugins/workbench"), .libraries = with_api }),
            .granite = skry_build.generate(b, tool, .{ .as = .{ .zig = .{} }, .name = "granite.zig", .library = b.path("plugins/granite"), .libraries = with_api }),
            .granblue_relink = skry_build.generate(b, tool, .{ .as = .{ .zig = .{} }, .name = "granblue_relink.zig", .library = b.path("plugins/granblue_relink"), .libraries = with_api }),
            .baldurs_gate_3 = skry_build.generate(b, tool, .{ .as = .{ .zig = .{} }, .name = "baldurs_gate_3.zig", .library = b.path("plugins/baldurs_gate_3"), .libraries = with_api }),
            .clr = .{
                .zig = skry_build.generate(b, tool, .{ .as = .{ .zig = .{} }, .name = "wraith_managed_clr.zig", .library = b.path("plugins/managed/clr") }),
                .cs = skry_build.generate(b, tool, .{ .as = .{ .cs = .{} }, .name = "wraith_managed_clr.cs", .library = b.path("plugins/managed/clr") }),
            },
            .example = .{
                .zig = skry_build.generate(b, tool, .{ .as = .{ .zig = .{} }, .name = "wraith_tests_plugins.zig", .library = example, .libraries = with_api }),
                .c = skry_build.generate(b, tool, .{ .as = .{ .c = .{} }, .name = "wraith_tests_plugins.h", .library = example, .libraries = with_api }),
                .cpp = skry_build.generate(b, tool, .{ .as = .{ .cpp = .{} }, .name = "wraith_tests_plugins.hpp", .library = example, .libraries = with_api }),
                .rust = skry_build.generate(b, tool, .{ .as = .{ .rust = .{} }, .name = "wraith_tests_plugins.rs", .library = example, .libraries = with_api }),
                .cs = skry_build.generate(b, tool, .{ .as = .{ .cs = .{} }, .name = "wraith_tests_plugins.cs", .library = example, .libraries = with_api }),
            },
            .rt_c = skry_build.generate(b, tool, .{ .as = .{ .c = .{} }, .name = "skryrt.h", .library = rt }),
            .rt_cpp = skry_build.generate(b, tool, .{ .as = .{ .cpp = .{} }, .name = "skryrt.hpp", .library = rt }),
            .rt_rust = skry_build.generate(b, tool, .{ .as = .{ .rust = .{} }, .name = "skryrt.rs", .library = rt }),
            .rt_cs = skry_build.generate(b, tool, .{ .as = .{ .cs = .{} }, .name = "skryrt.cs", .library = rt }),
            .await_cs = dep.path("rt/cs/SkryRt.cs"),
            .math_c = skry_build.generate(b, tool, .{ .as = .{ .c = .{} }, .name = "wraith_math.h", .library = math.dir }),
            .math_cpp = skry_build.generate(b, tool, .{ .as = .{ .cpp = .{} }, .name = "wraith_math.hpp", .library = math.dir }),
            .math_rust = skry_build.generate(b, tool, .{ .as = .{ .rust = .{} }, .name = "wraith_math.rs", .library = math.dir }),
            .math_cs = skry_build.generate(b, tool, .{ .as = .{ .cs = .{} }, .name = "wraith_math.cs", .library = math.dir }),
            .ui_c = skry_build.generate(b, tool, .{ .as = .{ .c = .{} }, .name = "wraith_ui.h", .library = ui.dir, .libraries = only_math }),
            .ui_cpp = skry_build.generate(b, tool, .{ .as = .{ .cpp = .{} }, .name = "wraith_ui.hpp", .library = ui.dir, .libraries = only_math }),
            .ui_rust = skry_build.generate(b, tool, .{ .as = .{ .rust = .{} }, .name = "wraith_ui.rs", .library = ui.dir, .libraries = only_math }),
            .ui_cs = skry_build.generate(b, tool, .{ .as = .{ .cs = .{} }, .name = "wraith_ui.cs", .library = ui.dir, .libraries = only_math }),
        };
    }

    /// A module with each library's `.skry` embedded, as `lang.library.Given`s by name.
    fn sourcesOf(b: *std.Build, dep: *std.Build.Dependency) LazyPath {
        const out = b.addWriteFiles();
        const Library = struct { name: []const u8, dir: LazyPath, files: []const []const u8, uses: []const u8 };
        var text: std.ArrayList(u8) = .empty;
        text.appendSlice(b.allocator, "const Given = @import(\"skry_lang\").library.Given;\n") catch @panic("OOM");
        for ([_]Library{
            .{ .name = "SkryRt", .dir = dep.path("rt"), .files = &.{"rt.skry"}, .uses = "" },
            .{ .name = "Wraith.Math", .dir = b.path(math_dir), .files = common.filesIn(b, math_dir, ".skry"), .uses = "" },
            .{ .name = "Wraith.Ui", .dir = b.path(ui_dir), .files = common.filesIn(b, ui_dir, ".skry"), .uses = "\"Wraith.Math\"" },
            .{ .name = "Wraith", .dir = b.path("api"), .files = common.filesIn(b, "api", ".skry"), .uses = "\"SkryRt\", \"Wraith.Math\", \"Wraith.Ui\"" },
            .{ .name = "Wraith.Link", .dir = b.path("shared/link"), .files = common.filesIn(b, "shared/link", ".skry"), .uses = "\"Wraith\"" },
            .{ .name = "Wraith.Commands", .dir = b.path("shared/commands"), .files = common.filesIn(b, "shared/commands", ".skry"), .uses = "\"Wraith\", \"Wraith.Link\"" },
        }) |l| {
            text.print(b.allocator, "\npub const {s}: Given = .{{ .name = \"{s}\", .files = .{{ .libraries = &.{{{s}}}, .inputs = &.{{\n", .{ std.mem.cutPrefix(u8, l.name, "Wraith.") orelse l.name, l.name, l.uses }) catch @panic("OOM");
            for (l.files) |found| {
                const path = b.fmt("{s}/{s}", .{ l.name, found });
                std.mem.replaceScalar(u8, path, '\\', '/');
                _ = out.addCopyFile(l.dir.path(b, found), path);
                text.print(b.allocator, "    .{{ .path = \"{s}\", .source = @embedFile(\"{s}\") }},\n", .{ path, path }) catch @panic("OOM");
            }
            text.appendSlice(b.allocator, "} } };\n") catch @panic("OOM");
        }
        return out.add("sources.zig", text.items);
    }

    /// `skry_lang` and `skry_dyn` for `t`, for units, and calls and objects at run time.
    pub fn dyn(_: Skry, t: T) struct { lang: *Module, dyn: *Module } {
        const d = t.b.createNamespace().dependency("skry", .{ .target = t.target, .optimize = t.optimize });
        return .{ .lang = d.module("skry_lang"), .dyn = d.module("skry_dyn") };
    }

    /// skry_rt for `t` on its `types`: promises, its Zig library and RPC. Once for each binary.
    pub fn runtime(v: Skry, t: T, types: *Module) skry_build.Runtime {
        const d = t.b.createNamespace().dependency("skry", .{ .target = t.target, .optimize = t.optimize });
        return skry_build.runtime(t.b, d, v.tool, types);
    }

    /// A folder of the DLLs `shared/shaders` loads, for what ships and the tests.
    pub fn shaderDlls(v: Skry) LazyPath {
        const out = v.b.addWriteFiles();
        for ([_][]const u8{ "slang.dll", "slang-compiler.dll", "slang-glslang.dll" }) |name| _ = out.addCopyFile(v.slang_dlls.slang.path(v.b, name), name);
        _ = out.addCopyFile(v.slang_dlls.dxc.path(v.b, "dxcompiler.dll"), "dxcompiler.dll");
        return out.getDirectory();
    }

    /// Our license and everyone else's, for what ships. .NET's are in its own folder.
    pub fn licenses(v: Skry) LazyPath {
        const b = v.b;
        const out = b.addWriteFiles();
        _ = out.addCopyFile(b.path("LICENSE"), "LICENSE.txt");
        for ([_][]const u8{ "LICENSE-EXCEPTION.md", "THIRD_PARTY_LICENSES.md" }) |name| _ = out.addCopyFile(b.path(name), name);
        _ = out.addCopyDirectory(b.path("lib/ui/draw/fonts"), "fonts", .{ .include_extensions = &.{"-LICENSE.txt"} });
        const slang = v.slang_dlls.slang.dirname();
        _ = out.addCopyFile(slang.path(b, "LICENSE"), "slang/LICENSE.txt");
        _ = out.addCopyDirectory(slang.path(b, "third-party-notices"), "slang/third-party-notices", .{});
        const dxc = v.slang_dlls.dxc.dirname().dirname();
        for ([_][]const u8{ "LICENSE-MS.txt", "LICENCE-MIT.txt", "LICENSE-LLVM.txt" }) |name| _ = out.addCopyFile(dxc.path(b, name), b.fmt("dxc/{s}", .{name}));
        return out.getDirectory();
    }

    const math_dir = "lib/math/skry";
    const ui_dir = "lib/ui/skry";
    const shaders_dir = "lib/gpu/shaders";

    /// `zig build shaders`: generates the Slang for `lib/gpu`'s shaders, checked in for editors. A test checks it's up to date.
    pub fn addShaders(v: Skry, tests: common.Tests) void {
        const b = v.b;
        const write = b.addUpdateSourceFiles();
        write.addCopyFileToSource(v.shaders_slang, shaders_dir ++ "/shaders.gen.slang");
        b.step("shaders", "Generate the Slang for lib/gpu's shaders").dependOn(&write.step);
        const same = b.addRunArtifact(b.addExecutable(.{ .name = "same", .root_module = b.createModule(.{ .root_source_file = b.path("build/same.zig"), .target = b.graph.host }) }));
        same.addFileArg(v.shaders_slang);
        same.addFileArg(b.path(shaders_dir ++ "/shaders.gen.slang"));
        same.addArg("lib/gpu/shaders' .skry has changed, run `zig build shaders`");
        tests.dependOn(&same.step);
    }

    /// Compiles `lib/gpu`'s shaders with `build/shaders.zig` into a Zig file that embeds them. Checks Slang's offsets against Skry's.
    pub fn compileShaders(v: Skry, tool: *std.Build.Step.Compile) LazyPath {
        const b = v.b;
        // It includes generated headers
        const sources = b.addWriteFiles();
        const draw = sources.addCopyFile(b.path(shaders_dir ++ "/draw.slang"), "draw.slang");
        _ = sources.addCopyFile(v.shaders_slang, "shaders.gen.slang");
        const compile = b.addRunArtifact(tool);
        compile.addDirectoryArg(v.slang_dlls.slang);
        compile.addDirectoryArg(v.slang_dlls.dxc);
        compile.addFileArg(draw);
        const out = compile.addOutputDirectoryArg("shaders");
        const checked = b.addRunArtifact(v.tool);
        checked.addArg("slang");
        _ = checked.addOutputFileArg("shaders.gen.slang");
        for ([_][]const u8{ "dxbc", "dxil", "spirv" }) |target| for ([_][]const u8{ "vsList", "psList" }) |entry| {
            checked.addArg("--reflection");
            checked.addFileArg(out.path(b, b.fmt("{s}/{s}.json", .{ target, entry })));
        };
        checked.addDirectoryArg2(b.path(shaders_dir), .{});
        const good = b.addWriteFiles();
        good.step.dependOn(&checked.step);
        return good.addCopyDirectory(out, "shaders", .{}).path(b, "compiled.zig");
    }

    /// Skry's types as a module for `t`, which every generated module there shares.
    pub fn typesFor(v: Skry, t: T) *Module {
        return t.moduleAt(v.types, .{});
    }

    /// Generated Zig `file` as a module, with Skry's types.
    pub fn module(t: T, types: *Module, file: LazyPath) *Module {
        return t.moduleAt(file, .{ .skry = types });
    }
};
