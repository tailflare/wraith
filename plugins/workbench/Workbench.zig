//! The workbench's window: panels, documents, title bar and status. All on the tool's thread except `open`, `close` and its shortcut.

const std = @import("std");
const atomic = @import("lib_atomic");
const builtin = @import("shared_builtin");
const SettingsPage = @import("shared_settings");
const wraith = @import("wraith");
const Settings = @import("wraith_workbench").Wraith.Workbench;
const modes = @import("modes.zig");
const Bar = @import("Bar.zig");
const Status = @import("Status.zig");
const StopBar = @import("StopBar.zig");
const Debugging = @import("Debugging.zig");
const Documents = @import("Documents.zig");
const Edits = @import("Edits.zig");
const Explore = @import("Explore.zig");
const AssetViews = @import("plugins_shared").AssetViews;
const File = @import("File.zig");
const Finder = @import("Finder.zig");
const Page = @import("plugins_shared").Page;
const Scene = @import("panels/scene/Scene.zig");
const Shared = @import("Shared.zig");
const units = @import("plugins_shared").units;
const Ui = @import("wraith_ui").Wraith.Ui;
const W = wraith.Wraith;

const Workbench = @This();

const log = std.log.scoped(.workbench);

/// Each has a `view`, and gets the shared state.
const Panels = struct {
    frames: @import("panels/frames/Frames.zig"),
    timings: @import("panels/Timings.zig"),
    threads: @import("panels/threads/Threads.zig"),
    memory: @import("panels/memory/Memory.zig"),
    log: @import("panels/Log.zig"),
    breakpoints: @import("panels/debug/Breakpoints.zig"),
    stopped: @import("panels/debug/Stopped.zig"),
    registers: @import("panels/debug/Registers.zig"),
    console: @import("panels/console/Console.zig"),
    sessions: @import("panels/Sessions.zig"),
    history: @import("panels/History.zig"),
    claims: @import("panels/Claims.zig"),
    phases: @import("panels/Phases.zig"),
    watches: @import("panels/Watches.zig"),
    addresses: @import("panels/addresses/Addresses.zig"),
    search: @import("panels/search/Search.zig"),
    declarations: @import("panels/declarations/Declarations.zig"),
    project: @import("panels/files/Files.zig"),
    scene: @import("panels/scene/Scene.zig"),
    scene_debug: @import("panels/scene/Debug.zig"),
    details: @import("panels/Details.zig"),
    modules: @import("panels/Modules.zig"),
    environment: @import("panels/Environment.zig"),
    game: @import("panels/Game.zig"),
    input: @import("panels/Input.zig"),
    steps: @import("panels/rendering/Steps.zig"),
    frame: @import("panels/rendering/Frame.zig"),
    textures: @import("panels/rendering/Textures.zig"),
    shaders: @import("panels/rendering/Shaders.zig"),
    game_files: @import("panels/GameFiles.zig"),
    assets: @import("panels/assets/Browser.zig"),
    asset_use: @import("panels/assets/Use.zig"),
};

const panel_names = std.meta.fieldNames(Panels);

/// Whose the Settings panel shows.
const settings_of = "wraith.workbench";

pub const Heaps = builtin.Heaps(enum { main, panels });

a: std.mem.Allocator,
panels_a: std.mem.Allocator,
api: W.Api,
project: *Edits,
tool: W.Tool = .none,

/// There's a `tool`.
ready: atomic.Value(bool) = .init(false),
keys: W.InputContext = .none,

/// Everything below exists, from the first frame.
made: bool = false,

/// The game's view was opened, as Explore was shown. It stays closed if the user closes it.
has_shown_game: bool = false,
shared: Shared,
file: File,
panels: Panels,
pages: [panel_names.len]*Page,
documents: Documents,

/// Our ways to see assets.
asset_views: AssetViews.All,

finder: Finder,
bar: Bar,
status: Status,
stop_bar: StopBar,

/// Holds the middle of two of its modes while nothing is open there.
empty: std.heap.ArenaAllocator,
settings: SettingsPage,
settings_panel: W.DockPanel,
settings_changes: wraith.Skry.Owned,

/// They have, since the last frame.
settings_changed: atomic.Value(bool) = .init(false),

/// What other plugins add to Explore.
explore: Explore = undefined,

/// `close` it.
pub fn open(heaps: *Heaps, api: W.Api, project: *Edits) !*Workbench {
    const a = heaps.get(.main);
    const b = try a.create(Workbench);
    b.* = .{ .a = a, .panels_a = heaps.get(.panels), .api = api, .project = project, .shared = undefined, .file = undefined, .panels = undefined, .pages = undefined, .documents = undefined, .asset_views = undefined, .finder = undefined, .bar = undefined, .status = undefined, .stop_bar = undefined, .empty = undefined, .settings = undefined, .settings_panel = .none, .settings_changes = .none };
    b.tool = api.tools().add(.{ .key = .from("workbench"), .title = .from("Workbench"), .icon = .from("app-window"), .size = .{ .width = 1440, .height = 860 }, .open = false, .order = 100 }, .init(b, frame));
    if (b.tool.table == null) {
        a.destroy(b);
        return error.NoTool;
    }
    b.explore = .{ .a = a, .api = api };
    b.explore.open();
    b.tool.takes(.init(b, documentOpened), .init(b, panelAdded));
    b.ready.store(true, .release);
    b.keys = api.input().context(true);
    if (b.keys.table != null) {
        if (b.keys.bindKey(Settings.Look, "open", .{ .inTools = false }, .init(b, keyed))) |_| b.keys.enable(true) else |err| log.warn("can't set its key: {t}", .{err});
    }
    return b;
}

/// In a task.
pub fn close(b: *Workbench) void {
    b.keys.drop();
    b.explore.close();
    // Its thread has ended after this
    b.tool.drop();
    if (b.made) b.free();
    b.explore.deinit();
    b.a.destroy(b);
}

fn keyed(b: *Workbench, e: W.InputEvent) void {
    if (e.what.get()) |what| if (what == .press) b.tool.focus();
}

/// Makes its contents, the first time it's shown.
fn make(b: *Workbench) void {
    const a = b.panels_a;
    b.shared = .init(a, b.api, b.tool, b.project, &b.explore);
    b.shared.open();
    b.file = .init(&b.shared);
    inline for (panel_names, &b.pages) |name, *page| {
        const p = &@field(b.panels, name);
        p.open(&b.shared);
        page.* = &p.view.page;
    }
    b.asset_views = AssetViews.add(&b.shared.common, "workbench");
    b.documents.open(&b.shared, .{ .ctx = &b.panels.scene, .show = Scene.usedNow });
    b.shared.declarations = &b.panels.declarations;
    b.finder = .init(b, a);
    b.bar = .init(b, a);
    b.status = .{ .shared = &b.shared, .arena = .init(a), .families = .init(a, b.api), .file = &b.file, .log = &b.panels.log, .stopped = &b.panels.stopped.view.page };
    b.stop_bar = .{ .d = &b.shared.debugging, .arena = .init(a) };
    b.empty = .init(a);
    b.settings = .init(a, b.api, settings_of);
    b.settings_panel = b.tool.add(.{ .key = .from("settings"), .title = .from("Settings"), .icon = .from("settings"), .size = .{ .width = 560, .height = 420 } }, .init(&b.settings, SettingsPage.build));
    b.settings_changes = b.api.settings().changed(.init(b, settingsChanged));
    b.tool.bar(.init(&b.bar, Bar.build));
    b.tool.status(.init(&b.status, Status.build));
    b.tool.banner(.init(&b.stop_bar, StopBar.build));
    inline for (modes.all, 0..) |mode, i| b.tool.mode(mode.label, .init(b, struct {
        fn arrange(to: *Workbench, at: W.Layout) void {
            modes.all[i].arrange(at, .init(to, switch (i) {
                modes.workspace => nothing,
                modes.rendering => noneDrawn,
                else => noAsset,
            }));
        }
    }.arrange));
    b.made = true;
}

fn free(b: *Workbench) void {
    b.settings_changes.drop();
    b.settings_panel.drop();
    b.settings.deinit();
    b.bar.deinit();
    inline for (panel_names) |name| @field(b.panels, name).close();
    b.documents.close();
    for (b.asset_views) |one| one.drop();
    b.finder.deinit();
    b.status.deinit();
    b.stop_bar.deinit();
    b.empty.deinit();
    b.file.deinit();
    b.shared.deinit();
}

/// It's made by now, as this comes after `frame`.
fn documentOpened(b: *Workbench, document: W.ToolDocument) void {
    b.documents.abouts.add(document);
}

fn panelAdded(b: *Workbench, panel: W.ToolPart) void {
    b.documents.abouts.addPanel(panel);
}

/// A task.
fn settingsChanged(b: *Workbench) void {
    b.settings_changed.store(true, .release);
    if (b.settings_panel.table != null) b.settings_panel.changed();
}

/// Closed if they're seen.
pub fn toggleSettings(b: *Workbench) void {
    const p = b.settings_panel;
    if (p.table == null) return;
    if (p.isSeen()) p.setOpen(false) else p.focus();
}

fn nothing(b: *Workbench, ui: Ui.View) void {
    _ = b.empty.reset(.retain_capacity);
    Documents.none(&b.shared, b.empty.allocator(), ui) catch {};
}

/// In Explore's middle, while nothing's open.
fn noAsset(b: *Workbench, ui: Ui.View) void {
    Documents.middle(ui, "Open something from Assets to see it here.").with(.{ .size = .small, .icon = .from("images") }).button("Assets", .init(&b.panels.assets.view.page, toPage));
}

/// In Rendering's.
fn noneDrawn(b: *Workbench, ui: Ui.View) void {
    Documents.middle(ui, "Take a frame to see it here.").with(.{ .size = .small, .icon = .from("monitor-play") }).button("Frame", .init(&b.panels.frame.view.page, toPage));
}

fn toPage(page: *Page) void {
    page.panel.focus();
}

/// Shown and in use.
fn show(_: *Workbench, page: *Page) void {
    page.focus();
}

/// Adds what panels have for the address list, and shows what was undone in it.
fn list(b: *Workbench) void {
    if (b.shared.listed.takeUndone()) |id| {
        const p = &b.panels.addresses;
        b.show(&p.view.page);
        if (id != 0) p.list.pick(id);
    }
    const new = &b.shared.listing;
    if (new.items.len == 0) return;
    defer new.clearRetainingCapacity();
    const p = &b.panels.addresses;
    b.show(&p.view.page);
    p.take(new.items);
}

/// What panels ask of the project's files.
fn edit(b: *Workbench) void {
    if (b.shared.saving) b.file.save();
    b.shared.saving = false;
    b.shared.rewrites.show(&b.shared, b.shared.framed.allocator());
    const to = b.shared.edit orelse return;
    b.shared.edit = null;
    b.documents.edit(&b.shared, to) catch |err| {
        b.panels.project.failed(units.say(b.empty.allocator(), "can't open {s}: {s}", .{ to.path, b.shared.why(err) }));
        return b.show(&b.panels.project.view.page);
    };
    b.panels.project.failed("");
}

/// Where a panel's asked to go in the game.
fn go(b: *Workbench) void {
    if (b.shared.patches.takeUndone()) |x| b.shared.go = .{ .in = if (x.is_asm) .disassembly else .hex, .address = x.address, .size = @max(x.size, 1) };
    const to = b.shared.go orelse return;
    b.shared.go = null;
    b.documents.go(b.shared.framed.allocator(), to) catch {};
}

/// Shows the selected stopped thread, when it stops or is selected.
fn debug(b: *Workbench) void {
    const d = &b.shared.debugging;
    const shows = d.shows orelse return;
    d.shows = null;
    const t = d.current() orelse return;
    if (shows == .all) {
        b.tool.focus();
        b.tool.setMode(modes.workspace);
        b.show(&b.panels.stopped.view.page);
    }
    const views = &b.documents.disassembly;
    const at = Debugging.ipOf(&t.cpu);
    const p = views.following() orelse {
        if (views.last() == null) views.goTo(b.shared.framed.allocator(), .{ .address = at }, true) catch {};
        return;
    };
    p.reveal(at);
    if (shows == .all) p.in.focus();
}

/// What a panel asks to have opened, shown or closed.
fn settle(b: *Workbench) void {
    const s = &b.shared;
    if (s.over) |over| {
        s.over = null;
        b.documents.over(b.shared.framed.allocator(), over) catch {};
    }
    if (s.console) |to| {
        s.console = null;
        b.panels.console.goOn(to);
        b.show(&b.panels.console.view.page);
    }
    if (s.raise) |page| {
        s.raise = null;
        b.show(page);
    }
    if (s.asset) |to| {
        s.asset = null;
        switch (to.in) {
            .browser => {
                b.panels.assets.goTo(to.number);
                s.visit = &b.panels.assets.view.page;
            },
            .use => {
                b.panels.asset_use.goTo(to.number);
                s.visit = &b.panels.asset_use.view.page;
            },
            .opened => b.tool.openDocument(.of(.{ .asset = .{ .asset = to.number, .item = .none } })),
        }
    }
    if (s.rendering.opens) |one| {
        s.rendering.opens = null;
        switch (one) {
            .texture => |x| b.documents.texture(b.shared.framed.allocator(), x),
            .shader => |x| {
                b.panels.shaders.goTo(&x);
                b.show(&b.panels.shaders.view.page);
            },
        }
    }
    if (s.entity) |entity| {
        s.entity = null;
        b.panels.scene.goTo(entity);
        s.visit = &b.panels.scene.view.page;
    }
    if (s.visit) |page| {
        s.visit = null;
        if (page.panel.table != null and !page.panel.isOpen()) for (&modes.all, 0..) |*mode, i| if (mode.has(page.key)) {
            b.tool.setMode(@intCast(i));
            break;
        };
        b.show(page);
    }
    if (s.opens_details) {
        s.opens_details = false;
        s.details.pinned = null;
        b.show(&b.panels.details.view.page);
    }
    if (s.new_file) {
        s.new_file = false;
        b.panels.project.askNew();
    }
}

/// Call each frame before anything is built, and once with false when it's hidden.
fn frame(b: *Workbench, seen: bool) void {
    if (!b.ready.load(.acquire)) return;
    if (!seen) {
        if (!b.made) return;
        b.panels.scene.setShown(false);
        b.panels.input.setShown(false);
        b.shared.rendering.show(false);
        b.shared.common.hide();
        return b.shared.calls.settle();
    }
    if (!b.made) b.make();
    _ = b.shared.framed.reset(.retain_capacity);
    b.tool.setTheme(b.shared.api.settings().of(Settings.Look).get().theme.get());
    b.panels.scene.setShown(true);
    b.panels.input.setShown(true);
    const mode = b.tool.currentMode();
    b.shared.rendering.show(mode == modes.rendering);
    if (mode == modes.explore and !b.has_shown_game) {
        b.has_shown_game = true;
        b.panels.scene.cameras.showGames(b.tool);
    }
    b.panels.log.follow();
    b.panels.console.follow();
    if (b.settings_changed.swap(false, .acq_rel)) {
        b.shared.readKeys();
        b.panels.scene.keys_changes +%= 1;
        b.shared.again();
    }
    b.shared.follow();
    b.panels.project.follow();
    b.panels.scene.follow();
    b.panels.breakpoints.follow();
    b.panels.stopped.follow();
    b.panels.watches.follow();
    // First, or those would be closed as gone
    for (b.shared.moves.items) |one| if (b.documents.files.named(one.from)) |f| f.renamed(one.to);
    b.shared.moved();
    b.documents.follow();
    b.file.follow();
    b.shared.followPanels();
    b.shared.calls.settle();
    b.list();
    b.debug();
    b.go();
    b.edit();
    b.settle();
}

const tests = struct {
    test {
        _ = @import("Importers.zig");
        _ = Explore;
        _ = @import("panels/frames/scale.zig");
        _ = @import("kinds.zig");
        _ = @import("panels/rendering/details.zig");
        _ = @import("panels/rendering/Order.zig");
        _ = @import("panels/rendering/Taken.zig");
        _ = @import("panels/rendering/stepping.zig");
        _ = @import("panels/rendering/scope.zig");
        _ = @import("panels/rendering/names.zig");
        _ = @import("panels/rendering/wording.zig");
        _ = @import("panels/search/ways.zig");
        _ = @import("panels/console/Value.zig");
        _ = @import("panels/files/Marks.zig");
        _ = Documents;
        _ = Edits;
        _ = Finder;
        _ = @import("panels/debug/lanes.zig");
        _ = @import("panels/debug/cpu.zig");
        _ = Debugging;
        _ = @import("panels/files/Tree.zig");
        _ = @import("panels/files/NewFile.zig");
        _ = @import("panels/files/Tweak.zig");
        _ = @import("panels/files/Writing.zig");
        inline for (@typeInfo(Panels).@"struct".field_types) |T| _ = T;
    }
};

test {
    _ = tests;
}
