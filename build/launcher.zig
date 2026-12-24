//! `wraith-launcher.exe`.

const std = @import("std");
const common = @import("common.zig");
const Layers = @import("layers.zig").Layers;

/// The launcher into `bin`, and its tests.
pub fn add(l: Layers, tests: common.Tests) void {
    const b = l.t.b;
    const exe = b.addExecutable(.{ .name = "wraith-launcher", .root_module = module(l) });
    exe.subsystem = .windows;
    // MSVC's C library looks for `WinMain` otherwise
    if (!l.t.libCpp()) exe.entry = .{ .symbol_name = "mainCRTStartup" };
    common.addResources(b, exe, "Wraith launcher", b.path("shared/resources/wraith.manifest"));
    common.ship(b, exe, "bin");

    // The installed one, as it starts the daemon from beside it
    const run = std.Build.Step.Run.create(b, "run wraith-launcher");
    run.addFileArg(.{ .relative = .{ .base = .install_bin, .sub_path = "wraith-launcher.exe" } });
    run.step.dependOn(b.getInstallStep());
    run.addPassthruArgs();
    run.stdio = .inherit;
    b.step("launcher", "Build and start the launcher. Pass arguments after --").dependOn(&run.step);

    tests.add(&.{module(l)});
}

/// Of the apps, it alone has our UI and pictures.
fn module(l: Layers) *std.Build.Module {
    const m = l.app("apps/launcher/main.zig");
    m.addImport("lib_ui", l.lib.ui);
    m.addImport("lib_gpu", l.lib.gpu);
    m.addImport("lib_imgui", l.lib.imgui);
    m.addImport("lib_images", l.lib.images);
    m.addImport("shared_themes", l.shared.themes);
    m.addImport("shared_updating", l.shared.updating);
    m.addImport("shared_about", l.shared.about);
    m.addImport("shared_about_page", l.shared.about_page);
    m.addImport("shared_plugin_listing", l.shared.plugin_listing);
    m.addImport("lib_view", l.lib.view);
    m.addImport("lib_picker", l.lib.picker);
    m.addImport("shared_log_lines", l.shared.log_lines);
    m.addImport("shared_screenshots", l.shared.screenshots);
    m.addImport("shared_games", l.shared.games);
    m.addImport("wraith_ui", l.lib.ui_types);
    // For its screenshots' settings
    m.addImport("wraith_shell", l.generated(l.v.shell));
    return m;
}
