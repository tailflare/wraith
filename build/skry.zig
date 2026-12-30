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

    /// Skry's built-in types as Zig, which every generated module imports as `skry`.
    types: LazyPath,

    /// skry-libs' `Win32`. System DLLs are linked, and the rest load on first use so the game doesn't get extra DLLs.
    win32: LazyPath,

    /// skry-libs' `Vulkan`, its loader found on first use, as few games load it.
    vulkan: LazyPath,

    /// skry-libs' `OpenGL`, asked of its DLL or the driver on first use.
    opengl: LazyPath,

    /// skry-libs' `Slang`, its DLL loaded by `shared/shaders`.
    slang: LazyPath,

    /// What `Slang` loads, on the machine building and where shaders are compiled for plugins.
    slang_dlls: skry_libs.SlangDlls,

    /// What `lib/gpu` and its shaders share, as Zig and as Slang.
    shaders: LazyPath,
    shaders_slang: LazyPath,

    /// Null until `compileShaders` is called.
    shaders_compiled: ?LazyPath = null,

    /// Vectors, matrices and places on the screen, for the API, `lib` and the UI.
    math: LazyPath,

    /// `lib/math/skry` with `lib_math`'s types, reflected.
    math_folder: LazyPath,

    /// What pixels are, for the API: `lib/gpu/skry` with the formats texzel has, reflected.
    gpu_folder: LazyPath,
    gpu: LazyPath,

    /// What plugins and programs draw and build a UI with, over `lib/ui`.
    ui: LazyPath,

    /// Wraith's API, `api/`, as Zig.
    api: LazyPath,

    /// And as Skry's JSON, with the libraries it uses, for the site's reference.
    api_json: LazyPath,

    /// What a built-in plugin's `.skry` uses.
    with_api: []const skry_build.Library,

    /// `SkryRt`'s folder, with its `.skry`.
    rt: LazyPath,

    /// The `.skb` of the API, `Wraith.Link`, `Wraith.Commands` and what they use, embedded as Zig.
    sources: LazyPath,

    /// `Wraith.Link` and `Wraith.Commands`, from `shared/link` and `shared/commands`, as Zig.
    link: LazyPath,
    commands: LazyPath,

    /// The API in the other languages, with Skry's types where they're apart, for plugins in them.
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

    /// What `plugins/managed` asks of its helper in a game's .NET, for both ends.
    clr: struct { zig: LazyPath, cs: LazyPath },

    /// What the runtime's tests' plugins find in the game, in each language.
    example: struct { zig: LazyPath, c: LazyPath, cpp: LazyPath, rust: LazyPath, cs: LazyPath, skb: LazyPath },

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

    /// `Wraith.Gpu`, which it uses too.
    gpu_c: LazyPath,
    gpu_cpp: LazyPath,
    gpu_rust: LazyPath,
    gpu_cs: LazyPath,

    /// `Wraith.Ui`, which it uses too.
    ui_c: LazyPath,
    ui_cpp: LazyPath,
    ui_rust: LazyPath,
    ui_cs: LazyPath,

    /// Null until every dependency is fetched and the build runs again.
    pub fn init(b: *std.Build) ?Skry {
        // Zig allows one set of options per namespace, and each target needs different ones
        const tools = b.createNamespace();
        const dep = tools.dependency("skry", .{ .target = b.graph.host, .optimize = .safe });
        const tool = dep.artifact("skry");
        const libs = tools.dependency("skry_libs", .{});
        const lib_math = b.createModule(.{ .root_source_file = b.path("lib/math/root.zig"), .target = b.graph.host });
        const math: skry_build.Library = .{ .name = "Wraith.Math", .dir = withReflected(b, tool, math_dir, .{ .types = math_types, .modules = &.{.{ "lib_math", lib_math }}, .name = math_file }) };
        const ui: skry_build.Library = .{ .name = "Wraith.Ui", .dir = b.path(ui_dir) };
        const texzel = tools.dependency("texzel", .{ .target = b.graph.host, .optimize = .safe }).module("texzel");
        const gpu: skry_build.Library = .{ .name = "Wraith.Gpu", .dir = withReflected(b, tool, gpu_dir, .{ .types = &.{.{ "Wraith.Gpu.Format", "texzel.core.Format" }}, .modules = &.{.{ "texzel", texzel }}, .name = gpu_file }) };
        const only_math: []const skry_build.Library = b.allocator.dupe(skry_build.Library, &.{math}) catch @panic("OOM");
        const uses: []const skry_build.Library = b.allocator.dupe(skry_build.Library, &.{ skry_build.runtimeLibrary(dep), math, gpu, ui }) catch @panic("OOM");
        const rt = dep.path("rt");
        const example = b.path("tests/plugins/skry");
        const with_api: []const skry_build.Library = b.allocator.dupe(skry_build.Library, &.{ uses[0], math, gpu, ui, .{ .name = "Wraith", .dir = b.path("api") } }) catch @panic("OOM");
        const commands_skb = skry_build.generate(b, tool, .{ .as = .skb, .name = "commands", .library = b.path("shared/commands"), .libraries = uses });
        return .{
            .b = b,
            .tool = tool,
            .types = skry_build.skryModule(b, tool),
            .win32 = skry_build.generate(b, tool, .{ .as = .{ .zig = .{ .linked = .{ .only = &system_dlls } } }, .name = "win32.zig", .library = libs.path("win32") }),
            .vulkan = skry_build.generate(b, tool, .{ .as = .{ .zig = .{} }, .name = "vulkan.zig", .library = libs.path("vulkan") }),
            .opengl = skry_build.generate(b, tool, .{ .as = .{ .zig = .{} }, .name = "opengl.zig", .library = libs.path("gl") }),
            .slang_dlls = skry_libs.slangDlls(libs) orelse return null,
            .slang = skry_build.generate(b, tool, .{ .as = .{ .zig = .{} }, .name = "slang.zig", .library = libs.path("slang") }),
            .shaders = skry_build.generate(b, tool, .{ .as = .{ .zig = .{} }, .name = "shaders.zig", .library = b.path(shaders_dir) }),
            .shaders_slang = skry_build.generate(b, tool, .{ .as = .slang, .name = "shaders.gen.slang", .library = b.path(shaders_dir) }),
            .math = skry_build.generate(b, tool, .{ .as = .{ .zig = .{ .types = &.{.{ "Wraith.Math", "lib_math" }} } }, .name = "wraith_math.zig", .library = math.dir }),
            .math_folder = math.dir,
            .gpu_folder = gpu.dir,
            .gpu = skry_build.generate(b, tool, .{ .as = .{ .zig = .{ .types = &.{.{ "Wraith.Gpu.Format", "texzel.core.Format" }} } }, .name = "wraith_gpu.zig", .library = gpu.dir }),
            .ui = skry_build.generate(b, tool, .{ .as = .{ .zig = .{} }, .name = "wraith_ui.zig", .library = ui.dir, .libraries = only_math }),
            .api = skry_build.generate(b, tool, .{ .as = .{ .zig = .{} }, .name = "wraith.zig", .library = b.path("api"), .libraries = uses }),
            .api_json = skry_build.generate(b, tool, .{ .as = .json, .name = "Wraith.json", .library = b.path("api"), .libraries = uses }),
            .with_api = with_api,
            .rt = rt,
            .sources = sourcesOf(b, commands_skb),
            .link = skry_build.generate(b, tool, .{ .as = .{ .zig = .{} }, .name = "wraith_link.zig", .library = b.path("shared/link"), .libraries = uses }),
            .commands = skry_build.generate(b, tool, .{ .as = .{ .zig = .{} }, .name = "wraith_commands.zig", .library = b.path("shared/commands"), .libraries = uses }),
            .api_c = skry_build.generate(b, tool, .{ .as = .{ .c = .{} }, .name = "wraith.h", .library = b.path("api"), .libraries = uses }),
            .api_cpp = skry_build.generate(b, tool, .{ .as = .{ .cpp = .{} }, .name = "wraith.hpp", .library = b.path("api"), .libraries = uses }),
            .skry_cpp = skry_build.skryHeader(b, tool),
            .api_rust = skry_build.generate(b, tool, .{ .as = .{ .rust = .{} }, .name = "wraith.rs", .library = b.path("api"), .libraries = uses }),
            .skry_rust = skry_build.skryCrate(b, tool),
            .api_cs = skry_build.generate(b, tool, .{ .as = .{ .cs = .{} }, .name = "wraith.cs", .library = b.path("api"), .libraries = uses }),
            .skry_cs = skry_build.skryCs(b, tool),
            .shell = skry_build.generate(b, tool, .{ .as = .{ .zig = .{} }, .name = "wraith_shell.zig", .library = builtin(b, "plugins/shell")[0], .libraries = with_api }),
            .studio = skry_build.generate(b, tool, .{ .as = .{ .zig = .{} }, .name = "wraith_studio.zig", .library = builtin(b, "plugins/studio")[0], .libraries = with_api }),
            .workbench = skry_build.generate(b, tool, .{ .as = .{ .zig = .{} }, .name = "wraith_workbench.zig", .library = builtin(b, "plugins/workbench")[0], .libraries = with_api }),
            .clr = .{
                .zig = skry_build.generate(b, tool, .{ .as = .{ .zig = .{} }, .name = "wraith_managed_clr.zig", .library = b.path("plugins/managed/clr") }),
                .cs = skry_build.generate(b, tool, .{ .as = .{ .cs = .{} }, .name = "wraith_managed_clr.cs", .library = b.path("plugins/managed/clr") }),
            },
            .example = .{
                .zig = skry_build.generate(b, tool, .{ .as = .{ .zig = .{} }, .name = "wraith_tests_plugins.zig", .library = example, .libraries = with_api }),
                .skb = skry_build.generate(b, tool, .{ .as = .skb, .name = "example", .library = example, .libraries = with_api }),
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
            .gpu_c = skry_build.generate(b, tool, .{ .as = .{ .c = .{} }, .name = "wraith_gpu.h", .library = gpu.dir }),
            .gpu_cpp = skry_build.generate(b, tool, .{ .as = .{ .cpp = .{} }, .name = "wraith_gpu.hpp", .library = gpu.dir }),
            .gpu_rust = skry_build.generate(b, tool, .{ .as = .{ .rust = .{} }, .name = "wraith_gpu.rs", .library = gpu.dir }),
            .gpu_cs = skry_build.generate(b, tool, .{ .as = .{ .cs = .{} }, .name = "wraith_gpu.cs", .library = gpu.dir }),
            .ui_c = skry_build.generate(b, tool, .{ .as = .{ .c = .{} }, .name = "wraith_ui.h", .library = ui.dir, .libraries = only_math }),
            .ui_cpp = skry_build.generate(b, tool, .{ .as = .{ .cpp = .{} }, .name = "wraith_ui.hpp", .library = ui.dir, .libraries = only_math }),
            .ui_rust = skry_build.generate(b, tool, .{ .as = .{ .rust = .{} }, .name = "wraith_ui.rs", .library = ui.dir, .libraries = only_math }),
            .ui_cs = skry_build.generate(b, tool, .{ .as = .{ .cs = .{} }, .name = "wraith_ui.cs", .library = ui.dir, .libraries = only_math }),
        };
    }

    /// A module with the `.skb` of each library in `skbs`, a folder with `Wraith.Commands.skb` and those it uses.
    fn sourcesOf(b: *std.Build, skbs: LazyPath) LazyPath {
        const out = b.addWriteFiles();
        var text: std.ArrayList(u8) = .empty;
        text.appendSlice(b.allocator, "const Library = @import(\"skry_lang\").skb.Library;\n\n/// Each library's, those it uses first.\npub const skbs = [_]Library{\n") catch @panic("OOM");
        for ([_][]const u8{ "SkryRt", "Wraith.Math", "Wraith.Gpu", "Wraith.Ui", "Wraith", "Wraith.Link", "Wraith.Commands" }) |name| {
            const file = b.fmt("{s}.skb", .{name});
            _ = out.addCopyFile(skbs.path(b, if (std.mem.eql(u8, name, "Wraith.Commands")) file else b.fmt("deps/{s}", .{file})), file);
            text.print(b.allocator, "    .{{ .name = \"{s}\", .text = @embedFile(\"{s}\") }},\n", .{ name, file }) catch @panic("OOM");
        }
        text.appendSlice(b.allocator, "};\n\n/// The API's, as plugins built with it have it in their `deps`.\npub const wraith_skb = @embedFile(\"Wraith.skb\");\n") catch @panic("OOM");
        return out.add("sources.zig", text.items);
    }

    /// A built-in plugin's `.skb` folder, with `deps`, named like `Wraith.Studio`.
    pub fn pluginSkb(v: Skry, folder: []const u8) struct { LazyPath, []const u8 } {
        const b = v.b;
        const library, const name = builtin(b, folder);
        return .{ skry_build.generate(b, v.tool, .{ .as = .skb, .name = std.fs.path.basename(folder), .library = library, .libraries = v.with_api }), name };
    }

    /// A built-in plugin's folder as a library, with its name. Its `skry.json` is made from its `plugin.skry`.
    pub fn builtin(b: *std.Build, folder: []const u8) struct { LazyPath, []const u8 } {
        const manifest = b.fmt("{s}/plugin.skry", .{folder});
        b.dependOnFileContents(b.path(manifest));
        const root = b.package.root;
        const path = if (root.sub_path.len == 0) manifest else b.pathJoin(&.{ root.sub_path, manifest });
        const text = root.root_dir.handle.readFileAlloc(b.graph.io, path, b.allocator, .unlimited) catch |err| std.debug.panic("{s}: {t}", .{ manifest, err });
        const ast = skry_build.syntax.parse(b.allocator, text, null) catch |err| std.debug.panic("{s}: {t}", .{ manifest, err });
        const name = pluginIn(b, ast.items, "") orelse std.debug.panic("{s} has no Wraith.Plugin", .{manifest});
        const out = b.addWriteFiles();
        for (common.filesIn(b, folder, ".skry")) |file| if (std.fs.path.dirname(file) == null) {
            _ = out.addCopyFile(b.path(b.fmt("{s}/{s}", .{ folder, file })), file);
        };
        _ = out.add("skry.json", b.fmt("{{ \"name\": \"{s}\", \"libraries\": {{ \"SkryRt\": {{}}, \"Wraith.Math\": {{}}, \"Wraith.Gpu\": {{}}, \"Wraith.Ui\": {{}}, \"Wraith\": {{}} }} }}\n", .{name}));
        return .{ out.getDirectory(), name };
    }

    /// The namespace of the `Wraith.Plugin` in `items`, which are in `around`.
    fn pluginIn(b: *std.Build, items: []const skry_build.syntax.Ast.Item, around: []const u8) ?[]const u8 {
        var at = around;
        for (items) |item| switch (item.kind) {
            .namespace => |n| {
                const name = std.mem.join(b.allocator, ".", n.name) catch @panic("OOM");
                const full = if (at.len == 0) name else b.fmt("{s}.{s}", .{ at, name });
                if (n.items) |inside| {
                    if (pluginIn(b, inside, full)) |x| return x;
                } else at = full;
            },
            .constant => |x| if (x.type.kind == .name) {
                const p = x.type.kind.name.path;
                if (std.mem.eql(u8, p[p.len - 1], "Plugin")) return at;
            },
            else => {},
        };
        return null;
    }

    /// `skry_lang` and `skry_dyn` for `t`: units, and calls and objects at run time.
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

    pub const math_dir = "lib/math/skry";
    const math_file = "types.skry";
    const gpu_file = "formats.skry";

    /// What `lib/math/skry` declares `extern`, from `lib_math`.
    const math_types: @FieldType(skry_build.Reflect, "types") = &.{
        .{ "Wraith.Math.Size", "lib_math.Size" },
        .{ "Wraith.Math.Point", "lib_math.Point" },
        .{ "Wraith.Math.Rect", "lib_math.Rect" },
        .{ "Wraith.Math.Vec2f", "lib_math.Vec2f" },
        .{ "Wraith.Math.Vec3f", "lib_math.Vec3f" },
        .{ "Wraith.Math.Vec4f", "lib_math.Vec4f" },
        .{ "Wraith.Math.Vec2d", "lib_math.Vec2d" },
        .{ "Wraith.Math.Vec3d", "lib_math.Vec3d" },
        .{ "Wraith.Math.Vec4d", "lib_math.Vec4d" },
        .{ "Wraith.Math.Color", "lib_math.Color" },
        .{ "Wraith.Math.Quatf", "lib_math.Quatf" },
        .{ "Wraith.Math.Quatd", "lib_math.Quatd" },
        .{ "Wraith.Math.Mat4f", "lib_math.Mat4f" },
        .{ "Wraith.Math.Mat4d", "lib_math.Mat4d" },
    };

    /// A library's folder: `folder`'s `.skry`, and the types `r` reflects as `r.name`.
    fn withReflected(b: *std.Build, tool: *std.Build.Step.Compile, folder: []const u8, r: skry_build.Reflect) LazyPath {
        return skry_build.withReflected(b, tool, b.path(folder), r);
    }

    pub const ui_dir = "lib/ui/skry";
    pub const gpu_dir = "lib/gpu/skry";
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
        for ([_][]const u8{ "draw.slang", "look.slang", "picture.slang", "shared.slang", "spots.slang" }) |name| _ = sources.addCopyFile(b.path(b.fmt("{s}/{s}", .{ shaders_dir, name })), name);
        _ = sources.addCopyFile(v.shaders_slang, "shaders.gen.slang");
        const compile = b.addRunArtifact(tool);
        compile.addDirectoryArg(v.slang_dlls.slang);
        compile.addDirectoryArg(v.slang_dlls.dxc);
        compile.addDirectoryArg(sources.getDirectory());
        const out = compile.addOutputDirectoryArg("shaders");
        const checked = b.addRunArtifact(v.tool);
        checked.addArg("slang");
        _ = checked.addOutputFileArg("shaders.gen.slang");
        for ([_][]const u8{ "dxbc", "dxil", "spirv" }) |target| for ([_][]const u8{ "vsList", "psList", "csSpots", "psPlain", "psLook", "csRanges" }, 0..) |entry, i| {
            // The last are only for our own device
            if (i >= 3 and !std.mem.eql(u8, target, "dxbc")) continue;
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
