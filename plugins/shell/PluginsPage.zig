//! The Plugins window: those in this game, turned on and off, and more to install from the catalog.

const std = @import("std");
const wraith = @import("wraith");
const rt = @import("skry_rt_zig");
const handlers = @import("lib_view").handlers;
const copied = @import("lib_memory").copied;
const Ui = @import("wraith_ui").Wraith.Ui;
const W = wraith.Wraith;
const Skry = wraith.Skry;
const skry = wraith.skry;

const PluginsPage = @This();

pub const options: W.PanelOptions = .{ .key = .from("plugins"), .title = .from("Plugins"), .icon = .from("puzzle"), .size = .{ .width = 760, .height = 540 }, .least = .{ .width = 480, .height = 260 }, .order = 15 };

/// How often the list is asked for while it's open, in seconds.
const every = 2;

a: std.mem.Allocator,
api: W.Api,
tab: u32 = 0,

/// The plugin shown beside the list, or empty.
picked: std.ArrayList(u8) = .empty,

/// The plugin asking whether to turn it off, or empty.
warning: std.ArrayList(u8) = .empty,

/// The plugin asking whether to uninstall it and those that need it, or empty.
uninstall_warning: std.ArrayList(u8) = .empty,

/// The last answers, each with what it points at.
running: Copy(W.PluginInfo) = .{},
listed: Copy(W.PluginListing) = .{},

// Pending calls, `.none` when there's none
asking_running: Skry.Promise(skry.Slice(W.PluginInfo)) = .none,
asking_listed: Skry.Promise(skry.Result(W.CatalogError, skry.Slice(W.PluginListing))) = .none,
changing: Skry.Promise(skry.Result(W.CatalogError, skry.Slice(W.PluginChange))) = .none,
setting: Skry.Promise(W.PluginError) = .none,
reloading: Skry.Promise(W.PluginError) = .none,

/// The plugin `changing` is about, or empty for every update.
busy: std.ArrayList(u8) = .empty,
asked: f64 = -every,

fn Copy(comptime T: type) type {
    return struct {
        arena: ?std.heap.ArenaAllocator = null,
        items: []const T = &.{},
        heard: bool = false,

        fn set(c: *@This(), a: std.mem.Allocator, list: []const T) void {
            var arena: std.heap.ArenaAllocator = .init(a);
            const items = arena.allocator().alloc(T, list.len) catch return arena.deinit();
            for (list, items) |x, *to| to.* = copied(arena.allocator(), x) catch return arena.deinit();
            c.clear();
            c.* = .{ .arena = arena, .items = items, .heard = true };
        }

        fn clear(c: *@This()) void {
            if (c.arena) |*arena| arena.deinit();
            c.* = .{};
        }
    };
}

pub fn init(a: std.mem.Allocator, api: W.Api) PluginsPage {
    return .{ .a = a, .api = api };
}

pub fn deinit(p: *PluginsPage) void {
    inline for (.{ &p.asking_running, &p.asking_listed, &p.changing, &p.setting, &p.reloading }) |x| if (x.table != null) x.drop();
    p.running.clear();
    p.listed.clear();
    p.picked.deinit(p.a);
    p.warning.deinit(p.a);
    p.uninstall_warning.deinit(p.a);
    p.busy.deinit(p.a);
}

/// Each frame. Whether it should be built again, for an answer or to ask again.
pub fn isStale(p: *const PluginsPage) bool {
    inline for (.{ p.asking_running, p.asking_listed, p.changing, p.setting, p.reloading }) |x| if (x.table != null and x.settled()) return true;
    return p.api.time().real() - p.asked >= every;
}

fn ask(p: *PluginsPage) void {
    p.asked = p.api.time().real();
    if (p.asking_running.table == null) p.asking_running = p.api.plugins().list();
    if (p.asking_listed.table == null) p.asking_listed = p.api.plugins().available();
}

/// Takes any answers, then asks again if it's time.
fn hear(p: *PluginsPage) void {
    if (p.asking_running.table != null and p.asking_running.settled()) {
        const x = p.asking_running;
        p.asking_running = .none;
        defer x.drop();
        var out: skry.Slice(W.PluginInfo) = undefined;
        if (x.take(&out).check()) |_| p.running.set(p.a, out.slice()) else |_| {}
    }
    if (p.asking_listed.table != null and p.asking_listed.settled()) {
        const x = p.asking_listed;
        p.asking_listed = .none;
        defer x.drop();
        var out: skry.Result(W.CatalogError, skry.Slice(W.PluginListing)) = undefined;
        x.take(&out).check() catch {};
        // Without the daemon the list stays as it was
        if (out.get()) |list| p.listed.set(p.a, list.slice()) else |_| {}
    }
    if (p.changing.table != null and p.changing.settled()) {
        const x = p.changing;
        p.changing = .none;
        defer x.drop();
        var out: skry.Result(W.CatalogError, skry.Slice(W.PluginChange)) = undefined;
        if (x.take(&out).check()) |_| {
            if (out.get()) |changes| p.told(changes.slice()) else |err| p.failed(err);
        } else |err| p.failed(err);
        p.done();
    }
    if (p.setting.table != null and p.setting.settled()) {
        const x = p.setting;
        p.setting = .none;
        defer x.drop();
        var out: W.PluginError = undefined;
        if (x.take(&out).check()) |_| out.check() catch |err| p.failed(err) else |err| p.failed(err);
        p.asked = -every;
    }
    if (p.reloading.table != null and p.reloading.settled()) {
        const x = p.reloading;
        p.reloading = .none;
        defer x.drop();
        var out: W.PluginError = undefined;
        if (x.take(&out).check()) |_| out.check() catch |err| p.failed(err) else |err| p.failed(err);
        p.asked = -every;
    }
    if (p.api.time().real() - p.asked >= every) p.ask();
}

fn done(p: *PluginsPage) void {
    p.busy.clearRetainingCapacity();
    p.asked = -every;
}

fn told(p: *PluginsPage, changes: []const W.PluginChange) void {
    for (changes) |c| {
        const title = p.titleOf(c.id.slice());
        const now = c.version.optional() orelse {
            p.toast(.info, title, "Uninstalled");
            continue;
        };
        const text = if (c.was.optional() != null) std.fmt.allocPrint(p.a, "Updated to {s}", .{now}) catch continue else p.a.dupe(u8, "Installed") catch continue;
        defer p.a.free(text);
        p.toast(.success, title, text);
    }
}

fn failed(p: *PluginsPage, err: anyerror) void {
    const said = rt.explanation(p.api.runtime(), err);
    p.toast(.failure, "Plugins", if (said.len > 0) said else @errorName(err));
}

fn toast(p: *PluginsPage, kind: Ui.ToastKind, title: []const u8, text: []const u8) void {
    _ = p.api.toasts().push(.{ .kind = kind, .title = .from(title), .text = .from(text), .seconds = 3 });
}

fn titleOf(p: *const PluginsPage, id: []const u8) []const u8 {
    for (p.listed.items) |*l| if (std.mem.eql(u8, l.id.slice(), id)) return l.manifest.plugin.title.slice();
    return id;
}

fn listingOf(p: *const PluginsPage, id: []const u8) ?*const W.PluginListing {
    for (p.listed.items) |*l| if (std.mem.eql(u8, l.id.slice(), id)) return l;
    return null;
}

fn infoOf(p: *const PluginsPage, id: []const u8) ?*const W.PluginInfo {
    for (p.running.items) |*i| if (std.mem.eql(u8, i.id.slice(), id)) return i;
    return null;
}

/// Whether the catalog has a newer version than the one installed.
fn hasUpdate(l: *const W.PluginListing) bool {
    if (l.builtin or l.byHand) return false;
    const have = l.installed.optional() orelse return false;
    const now = std.SemanticVersion.parse(have) catch return !std.mem.eql(u8, have, l.manifest.version.slice());
    const next = std.SemanticVersion.parse(l.manifest.version.slice()) catch return false;
    return next.order(now) == .gt;
}

fn isMore(l: *const W.PluginListing) bool {
    return l.installed.optional() == null and !l.builtin;
}

fn isWorking(p: *const PluginsPage) bool {
    return p.changing.table != null;
}

pub fn build(p: *PluginsPage, a: std.mem.Allocator, ui: Ui.View) !void {
    p.hear();
    var more: usize = 0;
    for (p.listed.items) |*l| more += @intFromBool(isMore(l));
    const labels = [_]skry.String{ .from("In this game"), if (more > 0) .from(try std.fmt.allocPrint(a, "Get more · {d}", .{more})) else .from("Get more") };
    ui.tabs(.from(&labels), p.tab, .init(p, setTab));
    if (p.tab == 0) try p.here(a, ui) else try p.getMore(a, ui);
}

fn setTab(p: *PluginsPage, tab: u32) void {
    p.tab = tab;
}

fn here(p: *PluginsPage, a: std.mem.Allocator, ui: Ui.View) !void {
    if (!p.running.heard) return ui.with(.{ .tone = .quiet }).text(.from("Loading…"));
    var updates: usize = 0;
    for (p.listed.items) |*l| updates += @intFromBool(hasUpdate(l));
    const top = ui.row();
    top.gap();
    top.with(.{ .enabled = p.reloading.table == null }).button(.from("RELOAD ALL"), try handlers.press(a, reload, .{ p, "" }));
    if (updates > 0) top.with(.{ .tone = .main, .enabled = !p.isWorking() }).button(.from(try std.fmt.allocPrint(a, "UPDATE ALL · {d}", .{updates})), try handlers.press(a, update, .{ p, "" }));
    const sides = ui.sides(0.5);
    const list = sides.scroll(0).with(.{ .spacing = 8 }).column();
    for (p.running.items) |*one| if (!p.isSet(one) or one.off) try p.row(a, list, one);
    var fixed: usize = 0;
    for (p.running.items) |*one| fixed += @intFromBool(p.isSet(one) and !one.off);
    if (fixed > 0) {
        const fold = list.with(.{ .folded = true, .spacing = 8 }).section(.from("ESSENTIALS AND BUILT-INS"));
        for (p.running.items) |*one| if (p.isSet(one) and !one.off) try p.row(a, fold, one);
    }
    const right = sides.scroll(0).with(.{ .spacing = 12 }).column();
    const one = p.infoOf(p.picked.items) orelse return right.with(.{ .tone = .quiet }).text(.from("Pick a plugin."));
    try p.detail(a, right, one);
}

/// Built-ins and essentials, which are only turned off after a warning.
fn isSet(p: *const PluginsPage, one: *const W.PluginInfo) bool {
    if (one.source == .builtin) return true;
    return if (p.listingOf(one.id.slice())) |l| l.essential else false;
}

fn row(p: *PluginsPage, a: std.mem.Allocator, ui: Ui.View, one: *const W.PluginInfo) !void {
    const id = try a.dupe(u8, one.id.slice());
    const picked = std.mem.eql(u8, p.picked.items, id);
    const r = ui.with(.{ .key = one.id, .on = picked, .spacing = 10 }).row();
    r.press(try handlers.press(a, pick, .{ p, id }));
    const name = r.with(.{ .grow = 1, .spacing = 2 }).column();
    name.text(.from(try std.fmt.allocPrint(a, "{s}  {s}", .{ one.title.slice(), one.version.slice() })));
    name.with(.{ .size = .small, .tone = switch (one.state) {
        .failed => .danger,
        .running => .quiet,
        else => .warning,
    } }).text(.from(if (one.off) "off" else std.enums.tagName(W.PluginState, one.state) orelse "?"));
    if (one.replaces.get()) |was| name.with(.{ .size = .small, .tone = .second }).text(.from(if (was == .builtin) "dev build, in place of the built-in" else "dev build, in place of the installed copy"));
    const tip: skry.String = .from(try std.fmt.allocPrint(a, "{s} {s}", .{ if (one.off) "Turn on" else "Turn off", one.title.slice() }));
    const warned = (p.isSet(one) or one.neededBy.slice().len > 0) and !one.off;
    r.with(.{ .tip = tip }).toggle(.empty, !one.off, if (warned) try handlers.toggled(a, warn, .{ p, id }) else try handlers.toggled(a, set, .{ p, id }));
    if (!std.mem.eql(u8, p.warning.items, id)) return;

    var said: std.ArrayList(u8) = .empty;
    try said.print(a, "{s} {s} in this game. Turn it off only if it causes trouble.", .{ if (one.source == .builtin) "Wraith comes with" else if (p.isSet(one)) "Wraith needs" else "Other plugins need", one.title.slice() });
    const by = one.neededBy.slice();
    for (by, 0..) |x, i| try said.print(a, "{s}{s}", .{ if (i == 0) " " else if (i + 1 == by.len) " and " else ", ", if (p.infoOf(x.slice())) |i_| i_.title.slice() else x.slice() });
    if (by.len > 0) try said.appendSlice(a, if (by.len == 1) " needs it, so it stops too." else " need it, so they stop too.");
    const box = ui.with(.{ .tone = .warning, .spacing = 10 }).card();
    box.text(.from(said.items));
    const acts = box.with(.{ .spacing = 10 }).row();
    acts.with(.{ .tone = .danger }).button(.from("TURN OFF ANYWAY"), try handlers.press(a, set, .{ p, id, false }));
    acts.button(.from("KEEP IT ON"), .init(p, unwarn));
}

fn detail(p: *PluginsPage, a: std.mem.Allocator, ui: Ui.View, one: *const W.PluginInfo) !void {
    const l = p.listingOf(one.id.slice());
    const id = try a.dupe(u8, one.id.slice());
    ui.heading(one.title);
    const author = if (l) |x| x.manifest.plugin.author.optional() else null;
    ui.with(.{ .size = .small, .tone = .quiet }).text(.from(if (author) |by| try std.fmt.allocPrint(a, "by {s} · {s}", .{ by, one.version.slice() }) else one.version.slice()));
    if (one.problem.optional()) |why| ui.with(.{ .tone = .danger }).text(.from(why));
    if (l) |x| if (x.manifest.plugin.summary.optional()) |summary| ui.text(.from(summary));
    const by = one.neededBy.slice();
    if (by.len > 0) {
        var names: std.ArrayList(u8) = .empty;
        for (by, 0..) |x, i| try names.print(a, "{s}{s}", .{ if (i > 0) ", " else "", if (p.infoOf(x.slice())) |i_| i_.title.slice() else x.slice() });
        ui.named(.from("Needed by")).text(.from(names.items));
    }
    if (one.source == .dev) ui.named(.from("Folder")).text(one.folder);
    const acts = ui.with(.{ .spacing = 10 }).flow();
    if (!one.off) acts.with(.{ .enabled = p.reloading.table == null }).button(.from("RELOAD"), try handlers.press(a, reload, .{ p, id }));
    const x = l orelse return;
    const working = p.isWorking();
    if (hasUpdate(x)) acts.with(.{ .tone = .main, .enabled = !working }).button(.from(try std.fmt.allocPrint(a, "UPDATE {s}", .{x.manifest.version.slice()})), try handlers.press(a, update, .{ p, id }));
    if (x.page.optional()) |page| acts.button(.from("ON THE SITE"), try handlers.press(a, follow, .{ p, try a.dupe(u8, page) }));
    if (x.installed.optional() != null and !x.builtin and !x.byHand and !x.essential) {
        const warning = std.mem.eql(u8, p.uninstall_warning.items, id);
        const above = x.neededBy.slice();
        const press = if (above.len > 0) try handlers.press(a, warnUninstall, .{ p, id }) else try handlers.press(a, uninstall, .{ p, id });
        acts.with(.{ .tone = .danger, .enabled = !working, .on = warning }).button(.from(if (above.len > 0) "UNINSTALL…" else "UNINSTALL"), press);
        if (warning) {
            var said: std.ArrayList(u8) = .empty;
            for (above, 0..) |n, i| try said.print(a, "{s}{s}", .{ if (i == 0) "" else if (i + 1 == above.len) " and " else ", ", p.titleOf(n.slice()) });
            try said.print(a, " {s} on {s} and won't start without it, so {s} uninstalled too.", .{ if (above.len == 1) "relies" else "rely", one.title.slice(), if (above.len == 1) "it's" else "they're" });
            const box = ui.with(.{ .tone = .warning, .spacing = 10 }).card();
            box.text(.from(said.items));
            const sure = box.with(.{ .spacing = 10 }).row();
            sure.with(.{ .tone = .danger }).button(.from(if (above.len == 1) "UNINSTALL BOTH" else "UNINSTALL ALL"), try handlers.press(a, uninstall, .{ p, id }));
            sure.button(.from("KEEP THEM"), .init(p, unwarnUninstall));
        }
    }
}

fn getMore(p: *PluginsPage, a: std.mem.Allocator, ui: Ui.View) !void {
    if (!p.listed.heard) return ui.with(.{ .tone = .quiet }).text(.from("Loading…"));
    const list = ui.scroll(0).with(.{ .spacing = 8 }).column();
    var any = false;
    for (p.listed.items) |*l| {
        if (!isMore(l)) continue;
        any = true;
        const id = try a.dupe(u8, l.id.slice());
        const c = list.with(.{ .key = l.id }).card().with(.{ .spacing = 12 }).row();
        const about = c.with(.{ .grow = 1, .spacing = 2 }).column();
        about.heading(.from(try std.fmt.allocPrint(a, "{s} {s}", .{ l.manifest.plugin.title.slice(), l.manifest.version.slice() })));
        if (l.manifest.plugin.summary.optional()) |summary| about.with(.{ .tone = .quiet }).text(.from(summary));
        if (std.mem.eql(u8, p.busy.items, id)) {
            c.with(.{ .size = .small, .tone = .main }).text(.from("INSTALLING…"));
        } else c.with(.{ .tone = .main, .enabled = !p.isWorking() }).button(.from("INSTALL"), try handlers.press(a, install, .{ p, id }));
    }
    if (!any) list.with(.{ .tone = .quiet }).text(.from("Nothing more for this game."));
}

fn pick(p: *PluginsPage, id: []const u8) void {
    p.picked.clearRetainingCapacity();
    p.picked.appendSlice(p.a, id) catch {};
}

fn warn(p: *PluginsPage, id: []const u8, on: bool) void {
    if (on) return;
    p.warning.clearRetainingCapacity();
    p.warning.appendSlice(p.a, id) catch {};
}

fn unwarn(p: *PluginsPage) void {
    p.warning.clearRetainingCapacity();
}

fn set(p: *PluginsPage, id: []const u8, on: bool) void {
    p.warning.clearRetainingCapacity();
    if (p.setting.table != null) return;
    p.setting = p.api.plugins().set(.from(id), on);
}

fn start(p: *PluginsPage, id: []const u8) bool {
    if (p.isWorking()) return false;
    p.busy.clearRetainingCapacity();
    p.busy.appendSlice(p.a, id) catch return false;
    return true;
}

fn install(p: *PluginsPage, id: []const u8) void {
    if (p.start(id)) p.changing = p.api.plugins().install(.from(id));
}

/// Plugin `id`, or every one with "".
fn update(p: *PluginsPage, id: []const u8) void {
    if (p.start(id)) p.changing = p.api.plugins().update(.from(if (id.len == 0) null else id));
}

fn uninstall(p: *PluginsPage, id: []const u8) void {
    p.uninstall_warning.clearRetainingCapacity();
    if (p.start(id)) p.changing = p.api.plugins().uninstall(.from(id));
}

fn warnUninstall(p: *PluginsPage, id: []const u8) void {
    p.uninstall_warning.clearRetainingCapacity();
    p.uninstall_warning.appendSlice(p.a, id) catch {};
}

fn unwarnUninstall(p: *PluginsPage) void {
    p.uninstall_warning.clearRetainingCapacity();
}

/// Plugin `id`, or every one with "", from its newest files.
fn reload(p: *PluginsPage, id: []const u8) void {
    if (p.reloading.table != null) return;
    p.reloading = p.api.plugins().reload(.from(if (id.len == 0) null else id));
}

fn follow(p: *PluginsPage, url: []const u8) void {
    p.api.openLink(.from(url));
}
