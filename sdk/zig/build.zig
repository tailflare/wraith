//! Copied by `wraith sdk` each time it runs, beside the `project.zig` it writes. A plugin's `build.zig` calls `addPlugin`,
//! with `const wraith = @import("wraith")`.

const std = @import("std");
const project = @import("project.zig");

const modules = [_][]const u8{ "skry", "skryrt", "skry_rt_zig", "wraith_math", "wraith_gpu", "wraith_ui", "wraith", "wraith_sdk" } ++ project.libraries;

pub const Options = struct {
    root_source_file: ?std.Build.LazyPath = null,

    /// Other modules for the Zig code, like a package's.
    imports: []const std.Build.Module.Import = &.{},

    /// By path, with `.wraith/include`'s headers. C is C11 and C++ is C++20.
    sources: []const []const u8 = &.{},

    /// Keeps the C++ library's `new` and `delete`, off the plugin's heap.
    keep_new: bool = false,
};

pub const Plugin = struct {
    /// Null if `native` doesn't name one.
    x64: ?*std.Build.Step.Compile,

    x86: ?*std.Build.Step.Compile,

    /// `zig build test`. Add tests of other modules to it.
    tests: *std.Build.Step,
};

pub fn addPlugin(b: *std.Build, options: Options) Plugin {
    const sdk = b.dependency("wraith", .{});
    const optimize = b.standardOptimizeOption(.{});
    const tests = b.step("test", "Run the plugin's tests, for each architecture");
    if (project.native.x64 != null) tests.dependOn(testsFor(b, sdk, options, .x86_64));
    if (project.native.x86 != null) tests.dependOn(testsFor(b, sdk, options, .x86));
    return .{ .x64 = library(b, sdk, options, optimize, project.native.x64, .x86_64), .x86 = library(b, sdk, options, optimize, project.native.x86, .x86), .tests = tests };
}

fn testsFor(b: *std.Build, sdk: *std.Build.Dependency, options: Options, arch: std.Target.Cpu.Arch) *std.Build.Step {
    const zig = options.root_source_file orelse return b.step(b.fmt("test-{t}", .{arch}), "Nothing, as there's no Zig");
    const root = b.createModule(.{ .root_source_file = zig, .target = b.resolveTargetQuery(.{ .cpu_arch = arch, .os_tag = .windows }) });
    addImports(root, sdk, options);
    return &b.addRunArtifact(b.addTest(.{ .root_module = root })).step;
}

fn library(b: *std.Build, sdk: *std.Build.Dependency, options: Options, optimize: std.builtin.OptimizeMode, name: ?[]const u8, arch: std.Target.Cpu.Arch) ?*std.Build.Step.Compile {
    const root = b.createModule(.{ .root_source_file = options.root_source_file, .target = b.resolveTargetQuery(.{ .cpu_arch = arch, .os_tag = .windows }), .optimize = optimize });
    // A module of only C has no imports
    if (options.root_source_file != null) addImports(root, sdk, options);
    addSources(b, root, options);
    const lib = b.addLibrary(.{ .name = name orelse return null, .linkage = .dynamic, .root_module = root });
    b.installArtifact(lib);
    return lib;
}

fn addImports(root: *std.Build.Module, sdk: *std.Build.Dependency, options: Options) void {
    for (modules) |module| root.addImport(module, sdk.module(module));
    for (options.imports) |import| root.addImport(import.name, import.module);
}

fn addSources(b: *std.Build, root: *std.Build.Module, options: Options) void {
    if (options.sources.len == 0) return;
    root.link_libc = true;
    root.addIncludePath(b.path(".wraith/include"));
    _ = addSource(b, root, ".wraith/src/wraith_sdk.c");
    var cpp = false;
    for (options.sources) |path| cpp = addSource(b, root, path) or cpp;
    if (cpp and !options.keep_new) _ = addSource(b, root, ".wraith/src/wraith_sdk_new.cpp");
}

fn addSource(b: *std.Build, root: *std.Build.Module, path: []const u8) bool {
    const cpp = !std.mem.endsWith(u8, path, ".c");
    // Zig's own, as there's no MSVC one
    if (cpp) root.link_libcpp = true;
    root.addCSourceFile(.{ .file = b.path(path), .flags = if (cpp) &.{"-std=c++23"} else &.{"-std=c11"} });
    return cpp;
}

pub fn build(b: *std.Build) void {
    const skry = b.addModule("skry", .{ .root_source_file = b.path("skry.zig") });
    const lib_math = b.addModule("lib_math", .{ .root_source_file = b.path("lib_math.zig") });
    const skryrt = generated(b, "skryrt", &.{.{ .name = "skry", .module = skry }});
    const skry_rt_zig = generated(b, "skry_rt_zig", &.{.{ .name = "api", .module = skryrt }});
    const math = generated(b, "wraith_math", &.{ .{ .name = "skry", .module = skry }, .{ .name = "lib_math", .module = lib_math } });
    const gpu = generated(b, "wraith_gpu", &.{.{ .name = "skry", .module = skry }});
    const ui = generated(b, "wraith_ui", &.{ .{ .name = "skry", .module = skry }, .{ .name = "wraith_math", .module = math } });
    const uses = [_]std.Build.Module.Import{ .{ .name = "skry", .module = skry }, .{ .name = "skryrt", .module = skryrt }, .{ .name = "wraith_math", .module = math }, .{ .name = "wraith_gpu", .module = gpu }, .{ .name = "wraith_ui", .module = ui } };
    const wraith = generated(b, "wraith", &uses);
    _ = b.addModule("wraith_sdk", .{ .root_source_file = b.path("wraith_sdk/root.zig"), .imports = &.{ .{ .name = "wraith", .module = wraith }, .{ .name = "skry_rt_zig", .module = skry_rt_zig } } });
    var imports: std.ArrayList(std.Build.Module.Import) = .empty;
    imports.appendSlice(b.allocator, &(uses ++ [_]std.Build.Module.Import{.{ .name = "wraith", .module = wraith }})) catch @panic("out of memory");
    for (project.libraries) |name| {
        const module = generated(b, name, b.allocator.dupe(std.Build.Module.Import, imports.items) catch @panic("out of memory"));
        imports.append(b.allocator, .{ .name = name, .module = module }) catch @panic("out of memory");
    }
}

fn generated(b: *std.Build, name: []const u8, imports: []const std.Build.Module.Import) *std.Build.Module {
    return b.addModule(name, .{ .root_source_file = b.path(b.fmt("{s}.zig", .{name})), .imports = imports });
}
