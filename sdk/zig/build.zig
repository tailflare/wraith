//! Copied by `wraith sdk`, each time it runs, beside `project.zig`, which it writes. A plugin's `build.zig` calls `addPlugin`,
//! with `const wraith = @import("wraith")`.

const std = @import("std");
const project = @import("project.zig");

/// What its code imports.
const modules = [_][]const u8{ "skry", "skryrt", "skry_rt_zig", "wraith_math", "wraith_gpu", "wraith_ui", "wraith", "wraith_sdk" } ++ project.libraries;

pub const Options = struct {
    root_source_file: std.Build.LazyPath,
};

/// Each architecture's library, if `native` names one.
pub const Plugin = struct { x64: ?*std.Build.Step.Compile, x86: ?*std.Build.Step.Compile };

/// Builds and installs a library for each architecture `native` names.
pub fn addPlugin(b: *std.Build, options: Options) Plugin {
    const sdk = b.dependency("wraith", .{});
    const optimize = b.standardOptimizeOption(.{});
    const tests = b.step("test", "Run the plugin's tests, for each architecture");
    if (project.native.x64 != null) tests.dependOn(testsFor(b, sdk, options, .x86_64));
    if (project.native.x86 != null) tests.dependOn(testsFor(b, sdk, options, .x86));
    return .{ .x64 = library(b, sdk, options, optimize, project.native.x64, .x86_64), .x86 = library(b, sdk, options, optimize, project.native.x86, .x86) };
}

fn testsFor(b: *std.Build, sdk: *std.Build.Dependency, options: Options, arch: std.Target.Cpu.Arch) *std.Build.Step {
    const root = b.createModule(.{ .root_source_file = options.root_source_file, .target = b.resolveTargetQuery(.{ .cpu_arch = arch, .os_tag = .windows }) });
    for (modules) |module| root.addImport(module, sdk.module(module));
    return &b.addRunArtifact(b.addTest(.{ .root_module = root })).step;
}

fn library(b: *std.Build, sdk: *std.Build.Dependency, options: Options, optimize: std.builtin.OptimizeMode, name: ?[]const u8, arch: std.Target.Cpu.Arch) ?*std.Build.Step.Compile {
    const root = b.createModule(.{ .root_source_file = options.root_source_file, .target = b.resolveTargetQuery(.{ .cpu_arch = arch, .os_tag = .windows }), .optimize = optimize });
    for (modules) |module| root.addImport(module, sdk.module(module));
    const lib = b.addLibrary(.{ .name = name orelse return null, .linkage = .dynamic, .root_module = root });
    b.installArtifact(lib);
    return lib;
}

pub fn build(b: *std.Build) void {
    const skry = b.addModule("skry", .{ .root_source_file = b.path("skry.zig") });
    const lib_math = b.addModule("lib_math", .{ .root_source_file = b.path("lib_math.zig") });
    const skryrt = generated(b, "skryrt", &.{.{ .name = "skry", .module = skry }});
    _ = generated(b, "skry_rt_zig", &.{.{ .name = "api", .module = skryrt }});
    const math = generated(b, "wraith_math", &.{ .{ .name = "skry", .module = skry }, .{ .name = "lib_math", .module = lib_math } });
    const gpu = generated(b, "wraith_gpu", &.{.{ .name = "skry", .module = skry }});
    const ui = generated(b, "wraith_ui", &.{ .{ .name = "skry", .module = skry }, .{ .name = "wraith_math", .module = math } });
    const uses = [_]std.Build.Module.Import{ .{ .name = "skry", .module = skry }, .{ .name = "skryrt", .module = skryrt }, .{ .name = "wraith_math", .module = math }, .{ .name = "wraith_gpu", .module = gpu }, .{ .name = "wraith_ui", .module = ui } };
    const wraith = generated(b, "wraith", &uses);
    _ = b.addModule("wraith_sdk", .{ .root_source_file = b.path("wraith_sdk/root.zig"), .imports = &.{.{ .name = "wraith", .module = wraith }} });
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
