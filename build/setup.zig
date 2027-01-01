//! Setup, which is `install/Wraith.exe` in a release, the `wraith` command it puts on PATH, and `wraith-package`.

const std = @import("std");
const common = @import("common.zig");
const Layers = @import("layers.zig").Layers;
const Skry = @import("skry.zig").Skry;

pub fn add(l: Layers, tests: common.Tests) void {
    const b = l.t.b;
    const exe = b.addExecutable(.{ .name = "Wraith", .root_module = module(l) });
    exe.subsystem = .windows;
    // Built for any x64 processor, so it can say if it's too old
    const r = l.t.target.result;
    const any: common.T = .{ .b = b, .target = b.resolveTargetQuery(.{ .cpu_arch = r.cpu.arch, .os_tag = r.os.tag, .abi = r.abi }), .optimize = .small };
    const start = any.module("apps/setup/start.zig", .{ .win32 = Skry.module(any, l.types, l.v.win32) });
    exe.root_module.addObject(b.addObject(.{ .name = "start", .root_module = start }));
    exe.entry = .{ .symbol_name = "wraithStart" };
    common.addResources(b, exe, "Wraith", b.path("shared/resources/wraith.manifest"));
    common.ship(b, exe, "install");

    // Small, as it's all PATH needs
    const shim_module = l.t.module("apps/setup/shim.zig", .{ .lib_os = l.lib.os, .install_current = l.shared.install_current });
    const shim = b.addExecutable(.{ .name = "wraith", .root_module = shim_module });
    common.addResources(b, shim, "Wraith command line", b.path("shared/resources/wraith.manifest"));
    common.ship(b, shim, "install/bin");
    tests.add(&.{ module(l), shim_module });

    // Isn't shipped. Optimized, as it packs hundreds of megabytes
    const host: Layers = .init(.{ .b = b, .target = b.graph.host, .optimize = .ReleaseFast }, l.v);
    const tool = b.addExecutable(.{ .name = "wraith-package", .root_module = host.t.module("apps/package/main.zig", .{ .shared_install = host.shared.install, .shared_plugins = host.shared.plugins, .shared_units = host.shared.units, .lib_files = host.lib.files, .build_info = host.build_info }) });
    common.distStep(b).dependOn(&b.addInstallArtifact(tool, .{ .dest_dir = .{ .override = .{ .custom = "tools" } }, .pdb_dir = .disabled, .implib_dir = .disabled }).step);
    common.distStep(b).dependOn(&b.addInstallDirectory(.{ .source_dir = b.path("docs"), .install_dir = .{ .custom = "dist/docs" }, .install_subdir = "" }).step);
    // For the site's highlighting
    const skry = b.createNamespace().dependency("skry", .{ .target = b.graph.host, .optimize = .safe });
    common.distStep(b).dependOn(&b.addInstallFileWithDir(skry.path("lang/syntax/skry.tmLanguage.json"), .{ .custom = "dist/docs/grammars" }, "skry.tmLanguage.json").step);
    // The API reference
    common.distStep(b).dependOn(&b.addInstallFileWithDir(l.v.api_json, .{ .custom = "dist/docs/api" }, "Wraith.json").step);
}

fn module(l: Layers) *std.Build.Module {
    const m = l.app("apps/setup/main.zig");
    m.addImport("lib_ui", l.lib.ui);
    m.addImport("lib_picker", l.lib.picker);
    m.addImport("wraith_ui", l.lib.ui_types);
    m.addImport("lib_gpu", l.lib.gpu);
    m.addImport("lib_imgui", l.lib.imgui);
    m.addImport("shared_updating", l.shared.updating);
    m.addImport("shared_about", l.shared.about);
    return m;
}
