//! Every module for a target, with only the imports its layer allows: `lib`, `shared`, `api`, `host`, `apps` and plugins.

const std = @import("std");
const common = @import("common.zig");
const native = @import("native.zig");
const cs = @import("cs.zig");
const Skry = @import("skry.zig").Skry;
const Runtime = @import("skry").Runtime;

const T = common.T;
const Module = std.Build.Module;

/// `lib`: generic, each importing only others in `lib` and skry-libs.
pub const Lib = struct {
    /// Atomics of any width, std alone.
    atomic: *Module,

    os: *Module,

    /// skry-libs' bindings, generated.
    vulkan: *Module,
    opengl: *Module,

    /// Memory and time, counted by who uses it.
    usage: *Module,

    /// .NET's CoreCLR: joining or starting one.
    clr: *Module,

    /// What a DLL leaves the next one loaded in its process.
    handover: *Module,

    /// Windows of our own, tray icons, the folder picker, one instance at a time.
    window: *Module,

    /// Dear ImGui.
    imgui: *Module,

    /// A folder's files or a zip's, all at once.
    files: *Module,

    /// HTTP through WinHTTP.
    http: *Module,

    /// Data in memory, compressed and decompressed.
    compression: *Module,

    /// Sound files decoded.
    audio: *Module,

    /// Vectors, rotations and matrices.
    math: *Module,

    /// Reusable memory.
    memory: *Module,

    /// `Wraith.Math`, generated, as `wraith_math`, with `math`'s types.
    math_types: *Module,

    /// `Wraith.Gpu`, generated, as `wraith_gpu`: texzel's formats.
    gpu_types: *Module,

    /// A test device and swap chain for each graphics API.
    devices: *Module,

    /// Triangles and textures, on any graphics API, and reading a game's frame back.
    gpu: *Module,

    /// Pictures read, written and converted, over texzel.
    images: *Module,

    /// How a UI is drawn over ImGui: painting, fonts, a theme, widgets.
    ui: *Module,

    /// What helps describe a panel through `Wraith.Ui`.
    view: *Module,

    /// Picks files and folders, over `Wraith.Ui`.
    picker: *Module,

    /// `Wraith.Ui`, generated, as `wraith_ui`.
    ui_types: *Module,

    /// skry-libs' `Slang`, generated.
    slang: *Module,

    pub fn init(t: T, v: Skry, types: *Module) Lib {
        const atomic = t.module("lib/atomic/root.zig", .{});
        // One Win32 for all of them, so its types are the same everywhere
        const win32 = Skry.module(t, types, v.win32);
        const os = t.module("lib/os/root.zig", .{ .lib_atomic = atomic, .win32 = win32 });
        const compression = t.module("lib/compression/root.zig", .{});
        const files = t.module("lib/files/root.zig", .{ .lib_compression = compression });
        const audio = t.module("lib/audio/root.zig", .{ .lib_os = os, .audio_c = native.audio(t) });
        const math = t.module("lib/math/root.zig", .{});
        const window = t.module("lib/window/root.zig", .{ .lib_os = os, .lib_math = math });
        // A namespace for each target's, as a package is built one way in each
        const texzel = t.b.createNamespace().dependency("texzel", .{ .target = t.target, .optimize = .fast }).module("texzel");
        const imgui = t.module("lib/imgui/root.zig", .{ .imgui_c = native.imgui(t) });
        const vulkan = Skry.module(t, types, v.vulkan);
        const devices = t.module("lib/devices/root.zig", .{ .lib_os = os, .lib_window = window, .vulkan = vulkan });
        const opengl = Skry.module(t, types, v.opengl);
        const shader_types = Skry.module(t, types, v.shaders);
        const rendering = t.module("lib/gpu/root.zig", .{ .lib_os = os, .lib_window = window, .lib_math = math, .lib_devices = devices, .opengl = opengl, .vulkan = vulkan, .texzel = texzel, .wraith_gpu_shaders = shader_types });
        // None for the layers that compile them
        if (v.shaders_compiled) |file| {
            rendering.addImport("compiled_shaders", t.moduleAt(file, .{}));
        }
        const math_types = t.moduleAt(v.math, .{ .skry = types, .lib_math = math });
        const gpu_types = t.moduleAt(v.gpu, .{ .skry = types, .texzel = texzel });
        const ui_types = t.moduleAt(v.ui, .{ .skry = types, .wraith_math = math_types });
        const memory = t.module("lib/memory/root.zig", .{ .lib_atomic = atomic });
        const view = t.module("lib/view/root.zig", .{ .lib_math = math, .wraith_ui = ui_types });
        const ui = t.module("lib/ui/root.zig", .{ .lib_imgui = imgui, .lib_memory = memory, .lib_gpu = rendering, .lib_os = os, .lib_window = window, .lib_math = math, .lib_view = view, .wraith_ui = ui_types, .prompts_made = common.promptsModule(t.b) });
        ui.addAnonymousImport("mascot.png", .{ .root_source_file = t.b.path("shared/resources/logo.png") });
        return .{
            .atomic = atomic,
            .os = os,
            .usage = t.module("lib/usage/root.zig", .{ .lib_atomic = atomic, .lib_os = os }),
            .clr = t.module("lib/clr/root.zig", .{ .lib_os = os }),
            .files = files,
            .http = t.module("lib/http/root.zig", .{ .lib_os = os }),
            .compression = compression,
            .audio = audio,
            .handover = t.module("lib/handover/root.zig", .{}),
            .window = window,
            .imgui = imgui,
            .math = math,
            .memory = memory,
            .math_types = math_types,
            .gpu_types = gpu_types,
            .vulkan = vulkan,
            .opengl = opengl,
            .devices = devices,
            .gpu = rendering,
            .images = t.module("lib/images/root.zig", .{ .texzel = texzel, .lib_math = math }),
            .ui = ui,
            .view = view,
            .picker = t.module("lib/picker/root.zig", .{ .lib_os = os, .lib_view = view, .wraith_ui = ui_types }),
            .ui_types = ui_types,
            .slang = t.moduleAt(v.slang, .{ .skry = types, .win32 = win32 }),
        };
    }

    pub fn all(l: Lib) [19]*Module {
        return .{ l.atomic, l.os, l.files, l.compression, l.audio, l.memory, l.usage, l.clr, l.handover, l.window, l.imgui, l.math, l.devices, l.gpu, l.images, l.ui, l.view, l.picker, l.http };
    }
};

/// `shared`: Wraith's own code more than one binary needs, over `lib`, the API and Skry.
pub const Shared = struct {
    /// The logo, the version resource and the exes' manifest.
    resources: *Module,

    /// Skry units read at run time: the API's, `Wraith.Link`'s and `Wraith.Commands`'s.
    units: *Module,

    /// Games on disk: what their files say, and which install an exe is.
    games: *Module,

    /// Plugins' folders and manifests.
    plugins: *Module,

    /// What the runtime and the helper say to each other as a game crashes, and our panics.
    crash: *Module,

    /// What compiles shaders, with Slang.
    shaders: *Module,

    /// The log that the runtime and the daemon each have.
    log: *Module,

    /// That log, as the lines a panel shows.
    log_lines: *Module,

    plugin_names: *Module,

    /// How plugins are listed, in the overlay and the launcher.
    plugin_listing: *Module,

    /// Where screenshots go and what they're called.
    screenshots: *Module,

    /// What the built-in plugins have in common.
    builtin: *Module,

    /// `sdk/zig`, what Zig plugins get besides generated code.
    sdk: *Module,

    /// A copy of the game's tweaks.
    tweaks: *Module,

    /// Plugins' settings, as a panel describes them.
    settings: *Module,

    /// Every theme, read for `lib/ui`.
    themes: *Module,

    /// Wraith's install: its versions, its releases, and what Windows knows of it.
    install: *Module,

    /// The site's catalog: the plugins Wraith gets from it, and every game's ids.
    catalog: *Module,

    /// Which of its versions is in use, on std alone.
    install_current: *Module,

    /// How installing and updating look, for setup and the launcher.
    updating: *Module,

    /// `licenses/`, embedded.
    licenses: *Module,

    /// The launcher's and setup's windows about Wraith.
    about: *Module,

    /// What the overlay and the launcher show about Wraith in a page.
    about_page: *Module,

    /// What every program and the runtime have in common: Wraith's files, the daemon, RPC over its pipe.
    core: *Module,

    /// What the daemon and the runtime say to each other.
    link: *Module,

    /// Its types alone.
    link_types: *Module,

    /// What the CLI and the launcher ask of the daemon.
    commands: *Module,

    pub fn init(t: T, v: Skry, types: *Module, api: *Module, rt: Runtime, lib: Lib, build_info: *Module) Shared {
        const skry = v.dyn(t);
        const unit = t.module("shared/units/root.zig", .{ .skry_lang = skry.lang, .skry_dyn = skry.dyn });
        const sources = t.moduleAt(v.sources, .{ .skry_lang = skry.lang });
        unit.addImport("sources", sources);
        const link_zig = t.moduleAt(v.link, .{ .skry = types, .wraith = api });
        const core = t.module("shared/core/root.zig", .{ .lib_os = lib.os, .build_info = build_info, .shared_units = unit, .skry_dyn = skry.dyn, .skry_rpc = rt.rpc, .skry_rt_zig = rt.zig });
        const link = t.module("shared/link/root.zig", .{ .skry_rpc = rt.rpc, .shared_units = unit, .wraith_link = link_zig });
        const commands_zig = t.moduleAt(v.commands, .{ .skry = types, .wraith = api, .wraith_link = link_zig });
        const commands = t.module("shared/commands/root.zig", .{ .skry_rpc = rt.rpc, .shared_units = unit, .wraith_commands = commands_zig });
        const crash = t.module("shared/crash/root.zig", .{ .lib_os = lib.os });
        const resources = t.module("shared/resources/root.zig", .{});
        const settings = t.module("shared/settings/Settings.zig", .{ .lib_memory = lib.memory, .lib_view = lib.view, .wraith = api, .wraith_ui = lib.ui_types });
        const tweaks = t.module("shared/tweaks/Tweaks.zig", .{ .lib_memory = lib.memory, .lib_view = lib.view, .shared_settings = settings, .wraith = api, .wraith_ui = lib.ui_types, .skry_rt_zig = rt.zig });
        const plugin_names = t.module("shared/plugins/names.zig", .{});
        const plugins = t.module("shared/plugins/root.zig", .{ .shared_plugin_names = plugin_names, .lib_files = lib.files, .shared_units = unit, .wraith = api, .skry_dyn = skry.dyn, .skry_lang = skry.lang });
        const install = t.module("shared/install/root.zig", .{ .lib_os = lib.os, .lib_files = lib.files, .build_info = build_info, .wraith = api });
        const games = t.module("shared/games/root.zig", .{ .lib_os = lib.os, .wraith = api });
        const sdk = t.module("sdk/zig/wraith_sdk/root.zig", .{ .wraith = api, .skry_rt_zig = rt.zig });
        return .{
            .crash = crash,
            .resources = resources,
            .units = unit,
            .games = games,
            .plugins = plugins,
            .plugin_names = plugin_names,
            .plugin_listing = t.module("shared/plugins/listing.zig", .{ .wraith = api, .wraith_ui = lib.ui_types }),
            .log_lines = t.module("shared/log/lines.zig", .{ .wraith = api, .wraith_ui = lib.ui_types }),
            .screenshots = t.module("shared/screenshots/names.zig", .{ .wraith = api }),
            .log = t.module("shared/log/Log.zig", .{ .lib_os = lib.os, .shared_crash = crash, .wraith = api }),
            .builtin = t.module("shared/builtin/root.zig", .{ .shared_crash = crash, .wraith = api, .wraith_ui = lib.ui_types, .wraith_sdk = sdk }),
            .sdk = sdk,
            .tweaks = tweaks,
            .settings = settings,
            .themes = t.module("shared/themes/Themes.zig", .{ .shared_resources = resources, .wraith = api, .lib_ui = lib.ui }),
            .install = install,
            .install_current = t.module("shared/install/current.zig", .{}),
            .catalog = t.module("shared/catalog/root.zig", .{ .lib_files = lib.files, .build_info = build_info, .wraith = api, .shared_install = install, .shared_plugins = plugins, .shared_games = games, .shared_units = unit }),
            .updating = t.module("shared/updating/root.zig", .{ .lib_ui = lib.ui, .lib_math = lib.math }),
            .licenses = common.licensesModule(t.b),
            .about = t.module("shared/about/root.zig", .{ .lib_os = lib.os, .lib_ui = lib.ui, .lib_window = lib.window, .lib_view = lib.view, .wraith_ui = lib.ui_types, .shared_licenses = common.licensesModule(t.b) }),
            .about_page = t.module("shared/about/page.zig", .{ .lib_math = lib.math, .lib_view = lib.view, .wraith_ui = lib.ui_types }),
            .core = core,
            .shaders = t.module("shared/shaders/root.zig", .{ .lib_os = lib.os, .slang = lib.slang, .wraith = api }),
            .link = link,
            .link_types = link_zig,
            .commands = commands,
        };
    }

    pub fn all(s: Shared) [22]*Module {
        return .{ s.resources, s.shaders, s.crash, s.log, s.log_lines, s.plugin_names, s.plugin_listing, s.about_page, s.screenshots, s.units, s.games, s.plugins, s.builtin, s.tweaks, s.settings, s.themes, s.install, s.catalog, s.updating, s.core, s.link, s.commands };
    }
};

pub const Layers = struct {
    t: T,
    lib: Lib,
    shared: Shared,
    build_info: *Module,

    /// Skry's built-in types.
    types: *Module,

    /// `api`, generated, as `wraith`.
    api: *Module,

    /// skry_rt: promises, its Zig library and RPC, one of each in a binary.
    rt: Runtime,

    v: Skry,

    pub fn init(t: T, v: Skry) Layers {
        const types = v.typesFor(t);
        const rt = v.runtime(t, types);
        const lib: Lib = .init(t, v, types);
        // With skry_rt's types as `SkryRt`, so a plugin's `Runtime` is the host's
        const api = t.moduleAt(v.api, .{ .skry = types, .skryrt = rt.api, .wraith_math = lib.math_types, .wraith_gpu = lib.gpu_types, .wraith_ui = lib.ui_types });
        const build_info = common.buildInfo(t);
        return .{ .t = t, .v = v, .types = types, .lib = lib, .shared = .init(t, v, types, api, rt, lib, build_info), .build_info = build_info, .api = api, .rt = rt };
    }

    /// `host/fibers`: tasks as fibers.
    pub fn fibers(l: Layers) *Module {
        return l.t.module("host/fibers/root.zig", .{ .lib_os = l.lib.os, .lib_usage = l.lib.usage, .lib_memory = l.lib.memory });
    }

    /// `host/asm`, `host/mem`, `host/hook` and `host/debug`.
    pub const Code = struct { @"asm": *Module, mem: *Module, hook: *Module, debug: *Module };

    pub fn code(l: Layers) Code {
        const asm_ = l.t.module("host/asm/root.zig", .{ .zydis = native.zydis(l.t), .wraith = l.api, .lib_os = l.lib.os });
        const mem = l.t.module("host/mem/root.zig", .{ .host_asm = asm_, .wraith = l.api, .lib_os = l.lib.os, .lib_usage = l.lib.usage });
        const hook = l.t.module("host/hook/root.zig", .{ .host_asm = asm_, .host_mem = mem, .lib_os = l.lib.os, .lib_usage = l.lib.usage });
        const debug = l.t.module("host/debug/root.zig", .{ .host_asm = asm_, .host_mem = mem, .host_hook = hook, .wraith = l.api, .lib_os = l.lib.os, .lib_usage = l.lib.usage });
        return .{ .@"asm" = asm_, .mem = mem, .hook = hook, .debug = debug };
    }

    /// `host/gpu`: what the game does with its graphics API and where it presents, over its `hook`.
    pub fn gpu(l: Layers, hook: *Module) *Module {
        return l.t.module("host/gpu/root.zig", .{ .host_hook = hook, .lib_gpu = l.lib.gpu, .lib_handover = l.lib.handover, .lib_math = l.lib.math, .lib_window = l.lib.window, .lib_memory = l.lib.memory, .lib_os = l.lib.os, .lib_devices = l.lib.devices, .opengl = l.lib.opengl, .vulkan = l.lib.vulkan, .wraith = l.api });
    }

    /// `host/input`: the game's input, over its `hook`.
    pub fn input(l: Layers, hook: *Module) *Module {
        return l.t.module("host/input/root.zig", .{ .host_hook = hook, .lib_os = l.lib.os, .lib_window = l.lib.window, .lib_math = l.lib.math, .lib_view = l.lib.view, .wraith = l.api, .wraith_ui = l.lib.ui_types });
    }

    /// `host/runtime`, the runtime DLL: `api`, `host`, `shared` and `lib`.
    pub fn runtime(l: Layers) *Module {
        return l.runtimeFrom("host/runtime/root.zig");
    }

    /// The runtime, with another root file.
    pub fn runtimeFrom(l: Layers, root: []const u8) *Module {
        const skry = l.v.dyn(l.t);
        const game = l.code();
        return l.t.module(root, .{
            .build_info = l.build_info,
            .lib_atomic = l.lib.atomic,
            .lib_os = l.lib.os,
            .lib_memory = l.lib.memory,
            .lib_files = l.lib.files,
            .lib_http = l.lib.http,
            .lib_usage = l.lib.usage,
            .lib_handover = l.lib.handover,
            .host_fibers = l.fibers(),
            .host_asm = game.@"asm",
            .host_mem = game.mem,
            .host_hook = game.hook,
            .host_debug = game.debug,
            .host_gpu = l.gpu(game.hook),
            .host_input = l.input(game.hook),
            .lib_math = l.lib.math,
            .lib_window = l.lib.window,
            .lib_devices = l.lib.devices,
            .lib_gpu = l.lib.gpu,
            .lib_images = l.lib.images,
            .lib_audio = l.lib.audio,
            .lib_view = l.lib.view,
            .lib_compression = l.lib.compression,
            .wraith = l.api,
            .wraith_ui = l.lib.ui_types,
            .skry_lang = skry.lang,
            .skry_dyn = skry.dyn,
            .skry_rt = l.rt.rt,
            .skry_rt_zig = l.rt.zig,
            .shared_units = l.shared.units,
            .wraith_sdk = l.shared.sdk,
            .shared_plugins = l.shared.plugins,
            .shared_core = l.shared.core,
            .shared_crash = l.shared.crash,
            .shared_log = l.shared.log,
            .shared_link = l.shared.link,
            .shared_games = l.shared.games,
            .shared_resources = l.shared.resources,
            .shared_themes = l.shared.themes,
            .lib_imgui = l.lib.imgui,
            .lib_ui = l.lib.ui,
            .lib_picker = l.lib.picker,
        });
    }

    /// A plugin: its generated code alone, the API's and that of the libraries it uses.
    pub fn plugin(l: Layers, path: []const u8) *Module {
        return l.t.module(path, .{ .wraith = l.api, .wraith_math = l.lib.math_types, .wraith_gpu = l.lib.gpu_types, .wraith_ui = l.lib.ui_types, .skryrt = l.rt.api });
    }

    /// `shared/script`: what script languages share, over the API a plugin has.
    pub fn script(l: Layers) *Module {
        const skry = l.v.dyn(l.t);
        return l.t.module("shared/script/root.zig", .{ .shared_builtin = l.shared.builtin, .lib_atomic = l.lib.atomic, .lib_memory = l.lib.memory, .wraith = l.api, .skry_lang = skry.lang, .skry_dyn = skry.dyn, .skry_rt_zig = l.rt.zig });
    }

    /// Fails the build if plugin `id` imports `lib/ui` or ImGui. Plugins have to use `Wraith.Ui`.
    fn undrawn(l: Layers, id: []const u8, m: *Module) *Module {
        for (m.getGraph().modules) |one| if (one == l.lib.ui or one == l.lib.imgui) std.debug.panic("plugin {s} imports lib/ui or ImGui. Use Wraith.Ui instead", .{id});
        // It's shared, so more may be added to it
        m.cached_graph = .{ .modules = &.{}, .names = &.{} };
        return m;
    }

    /// `plugins/shared`: what more than one of our tools has.
    pub fn tools(l: Layers) *Module {
        return l.t.module("plugins/shared/root.zig", .{
            .lib_atomic = l.lib.atomic,
            .lib_memory = l.lib.memory,
            .lib_view = l.lib.view,
            .shared_builtin = l.shared.builtin,
            .shared_screenshots = l.shared.screenshots,
            .wraith = l.api,
            .wraith_ui = l.lib.ui_types,
            .wraith_math = l.lib.math_types,
            .wraith_gpu = l.lib.gpu_types,
            .skry_rt_zig = l.rt.zig,
        });
    }

    /// The module of built-in plugin `id`. Game plugins only get the API.
    pub fn builtin(l: Layers, id: []const u8) *Module {
        const path = l.t.b.fmt("plugins/{s}/root.zig", .{id});
        if (std.mem.eql(u8, id, "shell")) return l.undrawn(id, l.t.module(path, .{
            .lib_atomic = l.lib.atomic,
            .lib_memory = l.lib.memory,
            .lib_view = l.lib.view,
            .shared_settings = l.shared.settings,
            .shared_screenshots = l.shared.screenshots,
            .shared_log_lines = l.shared.log_lines,
            .shared_licenses = l.shared.licenses,
            .shared_about_page = l.shared.about_page,
            .shared_plugin_listing = l.shared.plugin_listing,
            .shared_builtin = l.shared.builtin,
            .shared_tweaks = l.shared.tweaks,
            .wraith = l.api,
            .wraith_ui = l.lib.ui_types,
            .wraith_math = l.lib.math_types,
            .wraith_shell = l.generated(l.v.shell),
            .skry_rt_zig = l.rt.zig,
        }));
        if (std.mem.eql(u8, id, "studio")) return l.undrawn(id, l.t.module(path, .{
            .lib_atomic = l.lib.atomic,
            .lib_memory = l.lib.memory,
            .lib_view = l.lib.view,
            .shared_settings = l.shared.settings,
            .shared_builtin = l.shared.builtin,
            .wraith = l.api,
            .wraith_ui = l.lib.ui_types,
            .wraith_math = l.lib.math_types,
            .plugins_shared = l.tools(),
            .wraith_studio = l.generated(l.v.studio),
            .skry_rt_zig = l.rt.zig,
        }));
        if (std.mem.eql(u8, id, "workbench")) return l.undrawn(id, l.t.module(path, .{
            .lib_atomic = l.lib.atomic,
            .lib_memory = l.lib.memory,
            .lib_view = l.lib.view,
            .shared_settings = l.shared.settings,
            .shared_log_lines = l.shared.log_lines,
            .shared_builtin = l.shared.builtin,
            .shared_tweaks = l.shared.tweaks,
            .shared_plugin_names = l.shared.plugin_names,
            .shared_screenshots = l.shared.screenshots,
            .wraith = l.api,
            .wraith_ui = l.lib.ui_types,
            .wraith_math = l.lib.math_types,
            .wraith_gpu = l.lib.gpu_types,
            .plugins_shared = l.tools(),
            .wraith_workbench = l.generated(l.v.workbench),
            .skry_rt_zig = l.rt.zig,
        }));
        if (std.mem.eql(u8, id, "sounds")) return l.t.module(path, .{ .shared_builtin = l.shared.builtin, .wraith = l.api, .skry_rt_zig = l.rt.zig });
        if (std.mem.eql(u8, id, "managed")) return l.t.module(path, .{
            .lib_os = l.lib.os,
            .lib_clr = l.lib.clr,
            .lib_memory = l.lib.memory,
            .shared_builtin = l.shared.builtin,
            .wraith = l.api,
            .wraith_managed_clr = l.generated(l.v.clr.zig),
            .clr_helper = cs.helper(l.t, l.v),
            .skry_rt_zig = l.rt.zig,
        });
        if (std.mem.eql(u8, id, "lua")) return l.t.module(path, .{ .lib_atomic = l.lib.atomic, .shared_script = l.script(), .lua = native.lua(l.t) });
        if (std.mem.eql(u8, id, "js")) return l.t.module(path, .{ .lib_atomic = l.lib.atomic, .shared_script = l.script(), .quickjs = native.quickjs(l.t) });
        std.debug.panic("plugins/{s} isn't a built-in", .{id});
    }

    /// A library's generated Zig, on the API.
    pub fn generated(l: Layers, zig: std.Build.LazyPath) *Module {
        return l.t.moduleAt(zig, .{ .skry = l.types, .wraith = l.api, .wraith_math = l.lib.math_types, .wraith_gpu = l.lib.gpu_types, .wraith_ui = l.lib.ui_types, .skryrt = l.rt.api });
    }

    /// `apps/helper`.
    pub fn helper(l: Layers) *Module {
        return l.t.module("apps/helper/main.zig", .{
            .build_info = l.build_info,
            .lib_os = l.lib.os,
            .lib_window = l.lib.window,
            .lib_imgui = l.lib.imgui,
            .lib_ui = l.lib.ui,
            .lib_usage = l.lib.usage,
            .lib_view = l.lib.view,
            .shared_crash = l.shared.crash,
            .shared_resources = l.shared.resources,
            .shared_core = l.shared.core,
            .shared_link = l.shared.link,
            .shared_shaders = l.shared.shaders,
            .wraith = l.api,
            .skry_rt = l.rt.rt,
            .skry_rt_zig = l.rt.zig,
        });
    }

    /// `apps/proxy` built as `dll`. Kept small, as it stays in the game.
    pub fn proxy(l: Layers, dll: []const u8) *Module {
        const options = l.t.b.addOptions();
        options.addOption([]const u8, "dll", dll);
        return l.t.module("apps/proxy/root.zig", .{ .lib_os = l.lib.os, .wraith_link = l.shared.link_types, .install_current = l.shared.install_current, .proxy_options = options.createModule() });
    }

    /// `apps`: `shared`, `lib` and the API.
    pub fn app(l: Layers, path: []const u8) *Module {
        return l.t.module(path, .{
            .build_info = l.build_info,
            .lib_atomic = l.lib.atomic,
            .lib_files = l.lib.files,
            .lib_os = l.lib.os,
            .lib_math = l.lib.math,
            .lib_window = l.lib.window,
            .shared_resources = l.shared.resources,
            .shared_core = l.shared.core,
            .shared_install = l.shared.install,
            .shared_catalog = l.shared.catalog,
            .shared_log = l.shared.log,
            .shared_link = l.shared.link,
            .shared_commands = l.shared.commands,
            .shared_games = l.shared.games,
            .shared_plugins = l.shared.plugins,
            .shared_plugin_listing = l.shared.plugin_listing,
            .shared_units = l.shared.units,
            .wraith = l.api,
            .skry_dyn = l.v.dyn(l.t).dyn,
            .skry_rt = l.rt.rt,
            .skry_rt_zig = l.rt.zig,
        });
    }
};
