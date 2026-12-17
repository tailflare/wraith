//! What every part of the build uses: a target to make modules for, tests, and where things install.

const std = @import("std");
const rc = @import("rc");
const zon = @import("../build.zig.zon");

const Module = std.Build.Module;
const LazyPath = std.Build.LazyPath;

/// A target and mode to make modules for. Imports are a struct: `t.module("host/mem/root.zig", .{ .lib_os = os })`.
pub const T = struct {
    b: *std.Build,
    target: std.Build.ResolvedTarget,
    optimize: std.builtin.OptimizeMode,

    /// `-Drelease`: what ships.
    release: bool = false,

    pub fn module(t: T, path: []const u8, imports: anytype) *Module {
        return t.moduleAt(t.b.path(path), imports);
    }

    /// A module whose root file is generated.
    pub fn moduleAt(t: T, root: LazyPath, imports: anytype) *Module {
        return t.b.createModule(.{ .root_source_file = root, .target = t.target, .optimize = t.optimize, .imports = importsOf(t.b, imports) });
    }

    /// Of C alone, with libc.
    pub fn cModule(t: T) *Module {
        return t.b.createModule(.{ .target = t.target, .optimize = t.optimize, .link_libc = true });
    }

    /// Whether C++ needs Zig's library. MSVC's comes with its C one.
    pub fn libCpp(t: T) bool {
        return t.target.result.abi != .msvc;
    }

    /// `x64` or `x86`, as DLLs are suffixed.
    pub fn arch(t: T) []const u8 {
        return if (t.target.result.cpu.arch == .x86) "x86" else "x64";
    }

    /// The same, 32-bit.
    pub fn x86(t: T) T {
        const r = t.target.result;
        return .{ .b = t.b, .target = t.b.resolveTargetQuery(.{ .cpu_arch = .x86, .os_tag = r.os.tag, .abi = r.abi }), .optimize = t.optimize, .release = t.release };
    }

    pub fn library(t: T, name: []const u8, root: *Module) *std.Build.Step.Compile {
        return t.b.addLibrary(.{ .name = name, .linkage = .dynamic, .root_module = root });
    }
};

/// A struct's fields as imports, each named as its field.
pub fn importsOf(b: *std.Build, imports: anytype) []const Module.Import {
    const I = @TypeOf(imports);
    switch (@typeInfo(I)) {
        // A list of them already
        .pointer => return imports,
        .@"struct" => |s| {
            const out = b.allocator.alloc(Module.Import, s.field_names.len) catch @panic("out of memory");
            inline for (s.field_names, 0..) |name, i| out[i] = .{ .name = name, .module = @field(imports, name) };
            return out;
        },
        else => @compileError("imports are a struct of modules, or a list of imports"),
    }
}

/// `test` runs what changed since it last passed, `test-full` runs everything.
pub const Tests = struct {
    b: *std.Build,
    cached: *std.Build.Step,
    full: *std.Build.Step,

    /// `-Dtests`: only of modules with this in their paths, like `host/runtime`.
    of: []const u8,

    /// `-Dfilter`: only run tests with one of these in their names, like `tests_managed`.
    filters: []const []const u8,

    pub fn init(b: *std.Build) Tests {
        const t: Tests = .{
            .b = b,
            .cached = b.step("test", "Run tests whose code changed"),
            .full = b.step("test-full", "Run every test, changed or not"),
            .of = b.option([]const u8, "tests", "Only test modules with this in their paths, like host/runtime") orelse "",
            .filters = b.option([]const []const u8, "filter", "Only run tests with this in their names, like tests_managed") orelse &.{},
        };
        // Everything installed builds too, so code no test reaches still compiles
        t.dependOn(b.getInstallStep());
        return t;
    }

    /// Each module's own tests.
    pub fn add(t: Tests, modules: []const *Module) void {
        for (modules) |m| if (t.covers(m.root_source_file.?.getDisplayName())) t.addCompiled(t.b.addTest(.{ .root_module = m, .filters = t.filters }));
    }

    pub fn covers(t: Tests, path: []const u8) bool {
        const slashed = t.b.allocator.dupe(u8, path) catch @panic("OOM");
        std.mem.replaceScalar(u8, slashed, '\\', '/');
        return std.mem.indexOf(u8, slashed, t.of) != null;
    }

    pub fn addCompiled(t: Tests, compile: *std.Build.Step.Compile) void {
        t.cached.dependOn(&t.b.addRunArtifact(compile).step);
        const run = t.b.addRunArtifact(compile);
        run.has_side_effects = true;
        t.full.dependOn(&run.step);
    }

    pub fn dependOn(t: Tests, step: *std.Build.Step) void {
        t.cached.dependOn(step);
        t.full.dependOn(step);
    }
};

/// Into `zig-out/<dir>`, and `zig-out/dist/<dir>` for `dist`, without an import library.
pub fn ship(b: *std.Build, artifact: *std.Build.Step.Compile, dir: []const u8) void {
    installed(b, &b.addInstallArtifact(artifact, .{ .dest_dir = .{ .override = .{ .custom = dir } }, .implib_dir = .disabled }).step);
    distStep(b).dependOn(&b.addInstallArtifact(artifact, .{ .dest_dir = .{ .override = .{ .custom = b.fmt("dist/{s}", .{dir}) } }, .implib_dir = .disabled }).step);
}

/// A file into `dir`, as `ship` puts artifacts.
pub fn shipFile(b: *std.Build, file: std.Build.LazyPath, dir: []const u8) void {
    const name = std.fs.path.basename(file.getDisplayName());
    installed(b, &b.addInstallFileWithDir(file, .{ .custom = dir }, name).step);
    distStep(b).dependOn(&b.addInstallFileWithDir(file, .{ .custom = b.fmt("dist/{s}", .{dir}) }, name).step);
}

/// A folder's files into `dir`, as `ship` puts artifacts.
pub fn shipFolder(b: *std.Build, folder: std.Build.LazyPath, dir: []const u8) void {
    installed(b, &b.addInstallDirectory(.{ .source_dir = folder, .install_dir = .{ .custom = dir }, .install_subdir = "" }).step);
    distStep(b).dependOn(&b.addInstallDirectory(.{ .source_dir = folder, .install_dir = .{ .custom = b.fmt("dist/{s}", .{dir}) }, .install_subdir = "" }).step);
}

/// Leaves no `.skry` in `dir` but `files`, as one a plugin no longer has would still be read.
pub fn onlySkry(b: *std.Build, dir: []const u8, files: []const []const u8) void {
    const tool = b.addExecutable(.{ .name = "stale", .root_module = b.createModule(.{ .root_source_file = b.path("build/stale.zig"), .target = b.graph.host }) });
    for ([_][]const u8{ dir, b.fmt("dist/{s}", .{dir}) }, 0..) |at, i| {
        const run = b.addRunArtifact(tool);
        run.addFileArg(.{ .relative = .{ .base = .install_prefix, .sub_path = at } });
        run.addArgs(files);
        run.has_side_effects = true;
        if (i == 0) installed(b, &run.step) else distStep(b).dependOn(&run.step);
    }
}

/// Installs to `zig-out` after `zig build stop`, as running programs lock the files.
fn installed(b: *std.Build, step: *std.Build.Step) void {
    step.dependOn(stopStep(b));
    b.getInstallStep().dependOn(step);
}

/// `zig build stop`, which `build` makes first.
pub fn stopStep(b: *std.Build) *std.Build.Step {
    return &b.package.top_level_steps.get("stop").?.step;
}

/// `zig build dist`, which `build` makes first.
pub fn distStep(b: *std.Build) *std.Build.Step {
    return &b.package.top_level_steps.get("dist").?.step;
}

/// `version`, from `build.zig.zon`, and whether it's a release.
pub fn buildInfo(t: T) *Module {
    const options = t.b.addOptions();
    options.addOption([]const u8, "version", zon.version);
    options.addOption(bool, "release", t.release);
    return options.createModule();
}

/// Windows' version info and icon, from `shared/resources/version.rc`, and an exe's manifest.
pub fn addResources(b: *std.Build, artifact: *std.Build.Step.Compile, description: []const u8, manifest: ?LazyPath) void {
    const ver = std.SemanticVersion.parse(zon.version) catch @panic("build.zig.zon: invalid .version");
    const m = artifact.root_module;
    const compiled: rc.Compiler = .init(b, b.dependency("rc", .{}), .{
        .rc_files = &.{b.path("shared/resources/version.rc")},
        .target = m.resolved_target.?,
        .optimize = m.optimize.?,
        .manifest = if (manifest) |file| .{ .file = file, .for_dll = false } else null,
        .rc_options = .{ .defines = &.{
            b.fmt("WRAITH_VER_NUM={d},{d},{d},0", .{ ver.major, ver.minor, ver.patch }),
            b.fmt("WRAITH_VER_STR=\"{d}.{d}.{d}.0\"", .{ ver.major, ver.minor, ver.patch }),
            b.fmt("WRAITH_FILE_TYPE={s}", .{if (artifact.isDynamicLibrary()) "VFT_DLL" else "VFT_APP"}),
            b.fmt("WRAITH_DESCRIPTION=\"{s}\"", .{description}),
            b.fmt("WRAITH_FILE_NAME=\"{s}\"", .{artifact.out_filename}),
        } },
    });
    m.addObjectFile(compiled.getObjectFile());
}

/// Every file under `dir` ending in `ext`, relative to it. The build's set up again when one's added.
pub fn filesIn(b: *std.Build, dir: []const u8, ext: []const u8) []const []const u8 {
    b.dependOnDirectoryMetadata(b.path(dir));
    const io = b.graph.io;
    var d = b.package.root.openDir(io, dir, .{ .iterate = true }) catch std.debug.panic("can't read {s}", .{dir});
    defer d.close(io);
    var walker = d.walk(b.allocator) catch @panic("out of memory");
    defer walker.deinit(io);
    var files: std.ArrayList([]const u8) = .empty;
    while (walker.next(io) catch std.debug.panic("can't read {s}", .{dir})) |e| {
        if (e.kind == .directory) b.dependOnDirectoryMetadata(b.path(b.pathJoin(&.{ dir, e.path })));
        if (e.kind == .file and std.mem.endsWith(u8, e.basename, ext)) files.append(b.allocator, b.dupe(e.path)) catch @panic("out of memory");
    }
    return files.items;
}
