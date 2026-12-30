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

    /// `-Dtests`: only of modules with one of these in their paths, like `host/runtime`.
    of: []const []const u8,

    /// `-Dfilter`: only run tests with one of these in their names, like `tests_managed`.
    filters: []const []const u8,

    /// `-Dparts`: how many programs a slow module's tests are run as at once.
    parts: u32,

    pub fn init(b: *std.Build) Tests {
        const t: Tests = .{
            .b = b,
            .cached = b.step("test", "Run tests whose code changed"),
            .full = b.step("test-full", "Run every test, changed or not"),
            .of = b.option([]const []const u8, "tests", "Only test modules with this in their paths, like host/runtime") orelse &.{""},
            .filters = b.option([]const []const u8, "filter", "Only run tests with this in their names, like tests_managed") orelse &.{},
            .parts = b.option(u32, "parts", "How many programs to run slow tests as at once") orelse @intCast(@max(2, (std.Thread.getCpuCount() catch 4) -| 2)),
        };
        // Everything installed builds too, so code no test reaches still compiles
        t.dependOn(b.getInstallStep());
        return t;
    }

    /// Each module's own tests.
    pub fn add(t: Tests, modules: []const *Module) void {
        for (modules) |m| t.addAs(m, .{});
    }

    pub const How = struct {
        name: []const u8 = "test",

        /// Instead of `-Dfilter`'s.
        filters: ?[]const []const u8 = null,

        /// Runs `Tests.parts` programs at once, each with some of the tests.
        split: bool = false,

        /// Runs while no other tests do, for those that need the mouse, the focus or window order.
        alone: bool = false,
    };

    pub fn addAs(t: Tests, m: *Module, how: How) void {
        if (!t.covers(m.root_source_file.?.getDisplayName())) return;
        const compile = t.b.addTest(.{ .name = how.name, .root_module = m, .filters = how.filters orelse t.filters, .test_runner = .{ .path = t.b.path("build/test_runner.zig"), .mode = .server } });
        const exe = exeOf(t.b, compile);
        const parts = if (how.split) t.parts else 1;
        for (0..parts) |i| for ([_]*std.Build.Step{ t.cached, t.full }) |step| {
            const run = if (exe) |file| t.b.addRunFile(file) else t.b.addRunArtifact(compile);
            if (exe != null) run.enableTestRunnerMode();
            if (parts != 1) run.addArg(t.b.fmt("--part={d}/{d}", .{ i, parts }));
            if (how.alone) run.addArg("--alone");
            if (step == t.full) run.has_side_effects = true;
            step.dependOn(&run.step);
        };
    }

    pub fn covers(t: Tests, path: []const u8) bool {
        const slashed = t.b.allocator.dupe(u8, path) catch @panic("OOM");
        std.mem.replaceScalar(u8, slashed, '\\', '/');
        for (t.of) |part| if (std.mem.find(u8, slashed, part) != null) return true;
        return false;
    }

    /// 32-bit ones get 4 GB of addresses, as graphics drivers take most of 2.
    fn exeOf(b: *std.Build, compile: *std.Build.Step.Compile) ?std.Build.LazyPath {
        if (compile.rootModuleTarget().cpu.arch != .x86) return null;
        const tool = b.addRunArtifact(b.addExecutable(.{ .name = "large", .root_module = b.createModule(.{ .root_source_file = b.path("build/large.zig"), .target = b.graph.host }) }));
        tool.addFileArg(compile.getEmittedBin());
        tool.addFileArg(compile.getEmittedPdb());
        const exe = tool.addOutputFileArg("test.exe");
        _ = tool.addOutputFileArg("test.pdb");
        return exe;
    }

    pub fn dependOn(t: Tests, step: *std.Build.Step) void {
        t.cached.dependOn(step);
        t.full.dependOn(step);
    }
};

/// Into `zig-out/<dir>`, and for `dist` into `zig-out/dist/framework/<dir>` with its PDB in `zig-out/dist/symbols/<dir>`, without an import library.
pub fn ship(b: *std.Build, artifact: *std.Build.Step.Compile, dir: []const u8) void {
    installed(b, &b.addInstallArtifact(artifact, .{ .dest_dir = .{ .override = .{ .custom = dir } }, .implib_dir = .disabled }).step);
    distStep(b).dependOn(&b.addInstallArtifact(artifact, .{
        .dest_dir = .{ .override = .{ .custom = distDir(b, dir) } },
        .pdb_dir = if (artifact.producesPdbFile()) .{ .override = .{ .custom = b.fmt("dist/symbols/{s}", .{dir}) } } else .disabled,
        .implib_dir = .disabled,
    }).step);
}

/// Where `dist` puts what's shipped in `dir`: the framework's folder, which releases zip.
fn distDir(b: *std.Build, dir: []const u8) []const u8 {
    return b.fmt("dist/framework/{s}", .{dir});
}

/// A file into `dir`, as `ship` puts artifacts.
pub fn shipFile(b: *std.Build, file: std.Build.LazyPath, dir: []const u8) void {
    const name = std.fs.path.basename(file.getDisplayName());
    installed(b, &b.addInstallFileWithDir(file, .{ .custom = dir }, name).step);
    distStep(b).dependOn(&b.addInstallFileWithDir(file, .{ .custom = distDir(b, dir) }, name).step);
}

/// A folder's files into `dir`, as `ship` puts artifacts.
pub fn shipFolder(b: *std.Build, folder: std.Build.LazyPath, dir: []const u8) void {
    installed(b, &b.addInstallDirectory(.{ .source_dir = folder, .install_dir = .{ .custom = dir }, .install_subdir = "" }).step);
    distStep(b).dependOn(&b.addInstallDirectory(.{ .source_dir = folder, .install_dir = .{ .custom = distDir(b, dir) }, .install_subdir = "" }).step);
}

/// Deletes every `.skry` in `dir` but `files`, as a leftover one would still be read.
pub fn onlySkry(b: *std.Build, dir: []const u8, files: []const []const u8) void {
    const tool = b.addExecutable(.{ .name = "stale", .root_module = b.createModule(.{ .root_source_file = b.path("build/stale.zig"), .target = b.graph.host }) });
    for ([_][]const u8{ dir, distDir(b, dir) }, 0..) |at, i| {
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

/// `licenses/` embedded, as `shared_licenses`: each file's name without its number, in the numbers' order.
pub fn licensesModule(b: *std.Build) *std.Build.Module {
    if (licenses_made) |m| return m;
    const Named = struct {
        file: []const u8,
        number: u32,

        fn less(_: void, x: @This(), y: @This()) bool {
            return x.number < y.number;
        }
    };
    var all: std.ArrayList(Named) = .empty;
    for (filesIn(b, "licenses", ".md")) |file| {
        const dash = std.mem.indexOfScalar(u8, file, '-') orelse std.debug.panic("licenses/{s} has no number", .{file});
        const number = std.fmt.parseInt(u32, file[0..dash], 10) catch std.debug.panic("licenses/{s} has no number", .{file});
        all.append(b.allocator, .{ .file = file, .number = number }) catch @panic("out of memory");
    }
    std.mem.sort(Named, all.items, {}, Named.less);
    const out = b.addWriteFiles();
    var text: std.ArrayList(u8) = .empty;
    const w = &text;
    w.appendSlice(b.allocator, "//! Generated from `licenses/`.\n\npub const License = struct { name: []const u8, text: []const u8 };\n\npub const all = [_]License{\n") catch @panic("out of memory");
    for (all.items) |n| {
        _ = out.addCopyFile(b.path(b.pathJoin(&.{ "licenses", n.file })), n.file);
        const name = n.file[std.mem.indexOfScalar(u8, n.file, '-').? + 1 .. n.file.len - ".md".len];
        w.appendSlice(b.allocator, b.fmt("    .{{ .name = \"{f}\", .text = @embedFile(\"{f}\") }},\n", .{ std.zig.fmtString(name), std.zig.fmtString(n.file) })) catch @panic("out of memory");
    }
    w.appendSlice(b.allocator, "};\n") catch @panic("out of memory");
    licenses_made = b.createModule(.{ .root_source_file = out.add("licenses.zig", text.items) });
    return licenses_made.?;
}

/// Made once, for every target.
var licenses_made: ?*std.Build.Module = null;

/// The buttons in `lib/ui/draw/prompts`, as a font and a list of names.
pub fn promptsModule(b: *std.Build) *std.Build.Module {
    if (prompts_made) |m| return m;
    const dir = "lib/ui/draw/prompts";
    const tool = b.addRunArtifact(b.addExecutable(.{ .name = "prompts", .root_module = b.createModule(.{ .root_source_file = b.path("build/prompts.zig"), .target = b.graph.host }) }));
    _ = tool.addOutputFileArg("Prompts.ttf");
    const list = tool.addOutputFileArg("prompts.zig");
    for (filesIn(b, dir, ".svg")) |file| tool.addFileArg(b.path(b.pathJoin(&.{ dir, file })));
    prompts_made = b.createModule(.{ .root_source_file = list });
    return prompts_made.?;
}

/// Made once, for every target.
var prompts_made: ?*std.Build.Module = null;

/// `zig build stop`, which `build` makes first.
pub fn stopStep(b: *std.Build) *std.Build.Step {
    return &b.package.top_level_steps.get("stop").?.step;
}

/// `zig build dist`, which `build` makes first.
pub fn distStep(b: *std.Build) *std.Build.Step {
    return &b.package.top_level_steps.get("dist").?.step;
}

/// `-Dversion`, and where releases are. The same for every module, as `build` sets it first.
pub var info: Info = .{};

pub const Info = struct {
    version: []const u8 = zon.version,

    /// Where Wraith updates from.
    releases: []const u8 = "https://repo.wraith.io/wraith",

    /// What signs them, its public half. GitHub has the secret one, as `WRAITH_RELEASE_KEY`.
    releases_key: []const u8 = "8208417a2058d3de1745e78efd5fd6793b0231c1f1c22a72a76698ad769c5a7d",

    /// Where plugins and the games index come from: the site's catalog.
    catalog: []const u8 = "https://repo.wraith.io/catalog",

    /// What signs it, the hub index key's public half. The site has the secret one, as `INDEX_KEY`.
    catalog_key: []const u8 = "9e0facce6333fdb24317161e61026a8cbc7b3b3286c125783ee3d64157ca977c",

    /// The site, for links to its pages.
    site: []const u8 = "https://wraith.io",

    pub fn read(b: *std.Build) Info {
        var i: Info = .{};
        if (b.option([]const u8, "version", "The version being built, 0.0.0 if it isn't a release")) |v| i.version = v;
        if (b.option([]const u8, "releases", "Where Wraith updates from, as a URL or a folder")) |v| i.releases = v;
        if (b.option([]const u8, "releases-key", "The public key its releases are signed with")) |v| i.releases_key = v;
        if (b.option([]const u8, "catalog", "Where plugins come from, as a URL or a folder")) |v| i.catalog = v;
        if (b.option([]const u8, "catalog-key", "The public key the catalog is signed with")) |v| i.catalog_key = v;
        if (b.option([]const u8, "site", "The site, for links to its pages")) |v| i.site = v;
        return i;
    }
};

/// `info`, and whether it's a release.
pub fn buildInfo(t: T) *Module {
    const options = t.b.addOptions();
    options.addOption([]const u8, "version", info.version);
    options.addOption([]const u8, "releases", info.releases);
    options.addOption([]const u8, "releases_key", info.releases_key);
    options.addOption([]const u8, "catalog", info.catalog);
    options.addOption([]const u8, "catalog_key", info.catalog_key);
    options.addOption([]const u8, "site", info.site);
    options.addOption(bool, "release", t.release);
    return options.createModule();
}

/// Windows' version info and icon, from `shared/resources/version.rc`, and an exe's manifest.
pub fn addResources(b: *std.Build, artifact: *std.Build.Step.Compile, description: []const u8, manifest: ?LazyPath) void {
    const ver = std.SemanticVersion.parse(info.version) catch std.debug.panic("{s} isn't a version", .{info.version});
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
    const files = filesUnder(b, b.package.root, dir, ext);
    for (files) |f| if (std.fs.path.dirname(f)) |sub| b.dependOnDirectoryMetadata(b.path(b.pathJoin(&.{ dir, sub })));
    return files;
}

/// The same, under a package's `root`.
pub fn filesUnder(b: *std.Build, root: std.Build.Cache.Path, dir: []const u8, ext: []const u8) []const []const u8 {
    const io = b.graph.io;
    var d = root.openDir(io, dir, .{ .iterate = true }) catch std.debug.panic("can't read {s}", .{dir});
    defer d.close(io);
    var walker = d.walk(b.allocator) catch @panic("out of memory");
    defer walker.deinit(io);
    var files: std.ArrayList([]const u8) = .empty;
    while (walker.next(io) catch std.debug.panic("can't read {s}", .{dir})) |e| {
        if (e.kind == .file and std.mem.endsWith(u8, e.basename, ext)) files.append(b.allocator, b.dupe(e.path)) catch @panic("out of memory");
    }
    return files.items;
}
