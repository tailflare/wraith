//! The Plugins window: this game's plugins, and more to install from the catalog.

const std = @import("std");
const wraith = @import("wraith");
const rt = @import("skry_rt_zig");
const lib_view = @import("lib_view");
const listing = @import("shared_plugin_listing");
const handlers = lib_view.handlers;
const answered = lib_view.answered;
const copied = @import("lib_memory").copied;
const Ui = @import("wraith_ui").Wraith.Ui;
const W = wraith.Wraith;
const Skry = wraith.Skry;
const skry = wraith.skry;

const Page = @import("Page.zig").Page;
const PluginLicensesPage = @import("PluginLicensesPage.zig");

const PluginsPage = @This();

pub const options: W.PanelOptions = .{ .key = .from("plugins"), .title = .from("Plugins"), .icon = .from("puzzle"), .size = .{ .width = 760, .height = 540 }, .least = .{ .width = 480, .height = 260 }, .order = 15 };

/// Seconds between tries without the daemon.
const every = 2;

a: std.mem.Allocator,
api: W.Api,
licenses_page: *Page(PluginLicensesPage),
tab: u32 = 0,

picked: std.ArrayList(u8) = .empty,

/// The plugin to warn about turning off, or empty.
warning: std.ArrayList(u8) = .empty,

/// The plugin to warn about uninstalling, or empty. Plugins that need it go too.
uninstall_warning: std.ArrayList(u8) = .empty,

running: Copy(W.PluginInfo) = .{},
listed: Copy(W.PluginListing) = .{},

// Pending calls, `.none` when there's none
asking_running: Skry.Promise(skry.Slice(W.PluginInfo)) = .none,
asking_listed: Skry.Promise(skry.Result(W.CatalogError, skry.Slice(W.PluginListing))) = .none,
changing: Skry.Promise(skry.Result(W.CatalogError, skry.Slice(W.PluginChange))) = .none,
setting: Skry.Promise(W.PluginError) = .none,
reloading: Skry.Promise(W.PluginError) = .none,
asking_work: Skry.Promise(W.PluginWork) = .none,
asking_licenses: Skry.Promise(skry.Result(W.PluginError, skry.Slice(W.PluginLicense))) = .none,
watching: Skry.Promise(W.PluginsChanged) = .none,

/// The last `changes` answer, and when to watch again if it failed.
seen: u64 = 0,
retry_at: f64 = 0,

/// What changed since last asked for.
wanted: struct { running: bool = true, listed: bool = true, work: bool = true } = .{},

/// What the daemon is doing, whoever asked. Its text is in `work_text`.
work: W.PluginWork = .{ .doing = .nothing, .id = .empty, .title = .empty, .done = 0, .total = 0 },
work_text: std.ArrayList(u8) = .empty,

/// The plugin `changing` is about, or empty for every update.
busy: std.ArrayList(u8) = .empty,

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

pub fn init(a: std.mem.Allocator, api: W.Api, licenses_page: *Page(PluginLicensesPage)) PluginsPage {
    return .{ .a = a, .api = api, .licenses_page = licenses_page };
}

pub fn deinit(p: *PluginsPage) void {
    inline for (.{ &p.asking_running, &p.asking_listed, &p.changing, &p.setting, &p.reloading, &p.asking_work, &p.asking_licenses, &p.watching }) |x| x.drop();
    p.work_text.deinit(p.a);
    p.running.clear();
    p.listed.clear();
    p.picked.deinit(p.a);
    p.warning.deinit(p.a);
    p.uninstall_warning.deinit(p.a);
    p.busy.deinit(p.a);
}

/// Checked each frame. True to rebuild, for an answer or to ask again.
pub fn isStale(p: *const PluginsPage) bool {
    inline for (.{ p.asking_running, p.asking_listed, p.changing, p.setting, p.reloading, p.asking_work, p.asking_licenses, p.watching }) |x| if (x.table != null and x.settled()) return true;
    if ((p.wanted.running and p.asking_running.table == null) or (p.wanted.listed and p.asking_listed.table == null) or (p.wanted.work and p.asking_work.table == null)) return true;
    return p.watching.table == null and p.api.time().real() >= p.retry_at;
}

/// Skips calls already pending.
fn ask(p: *PluginsPage) void {
    const plugins = p.api.plugins();
    if (p.wanted.running and p.asking_running.table == null) {
        p.wanted.running = false;
        p.asking_running = plugins.list();
    }
    if (p.wanted.listed and p.asking_listed.table == null) {
        p.wanted.listed = false;
        p.asking_listed = plugins.available();
    }
    if (p.wanted.work and p.asking_work.table == null) {
        p.wanted.work = false;
        p.asking_work = plugins.work();
    }
    if (p.watching.table == null and p.api.time().real() >= p.retry_at) p.watching = plugins.changes(p.seen);
}

/// Takes any answers, then asks again if it's time.
fn hear(p: *PluginsPage) void {
    if (answered(&p.asking_running)) |got| if (got) |list| p.running.set(p.a, list) else |_| {}
    // Without the daemon the list stays as it was
    if (answered(&p.asking_listed)) |got| if (got) |list| p.listed.set(p.a, list) else |_| {}
    if (answered(&p.changing)) |got| {
        if (got) |changes| p.told(changes) else |err| p.failed(err);
        p.done();
    }
    for ([_]*Skry.Promise(W.PluginError){ &p.setting, &p.reloading }) |slot| if (answered(slot)) |got| {
        got catch |err| p.failed(err);
        p.wanted.running = true;
    }
    if (answered(&p.asking_work)) |got| if (got) |work| p.heardWork(work) else |_| {}
    if (answered(&p.asking_licenses)) |got| if (got) |all| p.showLicenses(all) else |err| p.failed(err);
    if (answered(&p.watching)) |got| if (got) |now| {
        p.seen = now.change;
        p.wanted.running = p.wanted.running or now.list;
        p.wanted.listed = p.wanted.listed or now.available;
        p.wanted.work = p.wanted.work or now.work;
    } else |_| {
        // Without the daemon, still ask for running plugins now and then
        p.retry_at = p.api.time().real() + every;
        p.wanted.running = true;
    }
    p.ask();
}

fn heardWork(p: *PluginsPage, w: W.PluginWork) void {
    p.work_text.clearRetainingCapacity();
    p.work_text.appendSlice(p.a, w.id.slice()) catch return;
    p.work_text.appendSlice(p.a, w.title.slice()) catch return;
    p.work = w;
    p.work.id = .from(p.work_text.items[0..w.id.len]);
    p.work.title = .from(p.work_text.items[w.id.len..]);
}

/// Shows the daemon's installs, updates and uninstalls, over the window.
fn showWork(p: *PluginsPage, a: std.mem.Allocator, ui: Ui.View) !void {
    const w = &p.work;
    const verb = switch (w.doing) {
        .nothing, .checking => return,
        .installing => "Installing",
        .updating => "Updating",
        .uninstalling => "Uninstalling",
        _ => "Changing",
    };
    const name = if (w.title.len > 0) w.title.slice() else if (w.id.len > 0) p.titleOf(w.id.slice()) else "plugins";
    const box = ui.with(.{ .spacing = 6 }).box();
    if (w.total > 0) {
        box.text(try std.fmt.allocPrint(a, "{s} {s}, {d}% of {d:.1} MB", .{ verb, name, w.done * 100 / w.total, @as(f64, @floatFromInt(w.total)) / 1e6 }));
        box.bar(@as(f32, @floatFromInt(w.done)) / @as(f32, @floatFromInt(w.total)));
    } else {
        box.text(try std.fmt.allocPrint(a, "{s} {s}", .{ verb, name }));
        box.bar(null);
    }
}

fn done(p: *PluginsPage) void {
    p.busy.clearRetainingCapacity();
    p.wanted.running = true;
    p.wanted.listed = true;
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
    return listing.titleOf(p.listed.items, id);
}

fn listingOf(p: *const PluginsPage, id: []const u8) ?*const W.PluginListing {
    return listing.find(p.listed.items, id);
}

fn infoOf(p: *const PluginsPage, id: []const u8) ?*const W.PluginInfo {
    for (p.running.items) |*i| if (std.mem.eql(u8, i.id.slice(), id)) return i;
    return null;
}

/// Uses the id for plugins that aren't running.
fn namesOf(p: *const PluginsPage, a: std.mem.Allocator, ids: []const skry.String) ![]const []const u8 {
    const names = try a.alloc([]const u8, ids.len);
    for (ids, names) |id, *name| name.* = if (p.infoOf(id.slice())) |one| one.title.slice() else id.slice();
    return names;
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
    ui.tabs(&labels, p.tab, .init(p, setTab));
    try p.showWork(a, ui);
    if (p.tab == 0) try p.here(a, ui) else try p.getMore(a, ui);
}

fn setTab(p: *PluginsPage, tab: u32) void {
    p.tab = tab;
}

fn here(p: *PluginsPage, a: std.mem.Allocator, ui: Ui.View) !void {
    if (!p.running.heard) return ui.with(.{ .tone = .quiet }).text("Loading...");
    var updates: usize = 0;
    for (p.listed.items) |*l| updates += @intFromBool(listing.hasUpdate(l));
    const top = ui.row();
    top.gap();
    top.with(.{ .enabled = p.reloading.table == null }).button("RELOAD ALL", try handlers.press(a, reload, .{ p, "" }));
    if (updates > 0) top.with(.{ .tone = .main, .enabled = !p.isWorking() }).button(try std.fmt.allocPrint(a, "UPDATE ALL · {d}", .{updates}), try handlers.press(a, update, .{ p, "" }));
    const sides = ui.sides(0.5);
    const list = sides.scroll(0).with(.{ .spacing = 8 }).column();
    // Built-ins show even when off, to turn on again. In the catalog's order
    var shown: std.ArrayList(*const W.PluginInfo) = .empty;
    for (p.running.items) |*one| if (one.fits and (one.source != .builtin or one.off)) try shown.append(a, one);
    std.mem.sort(*const W.PluginInfo, shown.items, p, struct {
        fn less(q: *const PluginsPage, x: *const W.PluginInfo, y: *const W.PluginInfo) bool {
            return listing.rankIn(q.listed.items, x.id.slice()) < listing.rankIn(q.listed.items, y.id.slice());
        }
    }.less);
    for (shown.items) |one| try p.row(a, list, one);
    var others: usize = 0;
    for (p.running.items) |*one| others += @intFromBool(!one.fits);
    if (others > 0) {
        const fold = list.with(.{ .folded = true, .spacing = 8 }).section("FOR OTHER GAMES");
        for (p.running.items) |*one| if (!one.fits) try p.row(a, fold, one);
    }
    var builtins: usize = 0;
    for (p.running.items) |*one| builtins += @intFromBool(one.source == .builtin and !one.off);
    if (builtins > 0) {
        const fold = list.with(.{ .folded = true, .spacing = 8 }).section("BUILT-INS");
        for (p.running.items) |*one| if (one.source == .builtin and !one.off) try p.row(a, fold, one);
    }
    const right = sides.scroll(0).with(.{ .spacing = 12 }).column();
    const one = p.infoOf(p.picked.items) orelse return right.with(.{ .tone = .quiet }).text("Pick a plugin.");
    try p.detail(a, right, one);
}

/// Built-in or essential, which warn before turning off.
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
    name.text(try std.fmt.allocPrint(a, "{s}  {s}", .{ one.title.slice(), one.version.slice() }));
    name.with(.{ .size = .small, .tone = switch (one.state) {
        .failed => .danger,
        .running => .quiet,
        else => .warning,
    } }).text(if (one.off) "off" else std.enums.tagName(W.PluginState, one.state) orelse "?");
    if (one.replaces.get()) |was| name.with(.{ .size = .small, .tone = .second }).text(if (was == .builtin) "dev build, in place of the built-in" else "dev build, in place of the installed copy");
    const tip: skry.String = .from(try std.fmt.allocPrint(a, "{s} {s}", .{ if (one.off) "Turn on" else "Turn off", one.title.slice() }));
    const warned = (p.isSet(one) or one.neededBy.slice().len > 0) and !one.off;
    r.with(.{ .tip = tip }).toggle("", !one.off, if (warned) try handlers.toggled(a, warn, .{ p, id }) else try handlers.toggled(a, set, .{ p, id }));
    if (!std.mem.eql(u8, p.warning.items, id)) return;

    var said: std.ArrayList(u8) = .empty;
    try said.print(a, "{s} {s} in this game. Turn it off only if it causes trouble.", .{ if (one.source == .builtin) "Wraith comes with" else if (p.isSet(one)) "Wraith needs" else "Other plugins need", one.title.slice() });
    const by = try p.namesOf(a, one.neededBy.slice());
    if (by.len > 0) try said.print(a, " {s} {s}", .{ try listing.joined(a, by), if (by.len == 1) "needs it, so it stops too." else "need it, so they stop too." });
    const box = ui.with(.{ .tone = .warning, .spacing = 10 }).card();
    box.text(said.items);
    const acts = box.with(.{ .spacing = 10 }).row();
    acts.with(.{ .tone = .danger }).button("TURN OFF ANYWAY", try handlers.press(a, set, .{ p, id, false }));
    acts.button("KEEP IT ON", .init(p, unwarn));
}

fn detail(p: *PluginsPage, a: std.mem.Allocator, ui: Ui.View, one: *const W.PluginInfo) !void {
    const l = p.listingOf(one.id.slice());
    const id = try a.dupe(u8, one.id.slice());
    ui.heading(one.title.slice());
    const author = if (l) |x| x.manifest.plugin.author.optional() else null;
    ui.with(.{ .size = .small, .tone = .quiet }).text(if (author) |by| try std.fmt.allocPrint(a, "by {s} · {s}", .{ by, one.version.slice() }) else one.version.slice());
    if (one.problem.optional()) |why| ui.with(.{ .tone = .danger }).text(why);
    if (l) |x| if (x.manifest.plugin.summary.optional()) |summary| ui.text(summary);
    if (one.neededBy.len > 0) ui.named("Needed by").text(try std.mem.join(a, ", ", try p.namesOf(a, one.neededBy.slice())));
    if (one.source == .dev) ui.named("Folder").text(one.folder.slice());
    const acts = ui.with(.{ .spacing = 10 }).flow();
    if (!one.off) acts.with(.{ .enabled = p.reloading.table == null }).button("RELOAD", try handlers.press(a, reload, .{ p, id }));
    if (one.hasLicenses) acts.with(.{ .enabled = p.asking_licenses.table == null }).button("LICENCES", try handlers.press(a, askLicenses, .{ p, id, try a.dupe(u8, one.title.slice()) }));
    const x = l orelse return;
    const working = p.isWorking();
    if (listing.hasUpdate(x)) acts.with(.{ .tone = .main, .enabled = !working }).button(try std.fmt.allocPrint(a, "UPDATE {s}", .{x.manifest.plugin.version.slice()}), try handlers.press(a, update, .{ p, id }));
    if (x.page.optional()) |page| acts.button("ON THE SITE", try handlers.press(a, follow, .{ p, try a.dupe(u8, page) }));
    if (x.installed.optional() != null and !x.builtin and !x.byHand and !x.essential) {
        const warning = std.mem.eql(u8, p.uninstall_warning.items, id);
        const above = x.neededBy.slice();
        const press = if (above.len > 0) try handlers.press(a, warnUninstall, .{ p, id }) else try handlers.press(a, uninstall, .{ p, id });
        acts.with(.{ .tone = .danger, .enabled = !working, .on = warning }).button(if (above.len > 0) "UNINSTALL..." else "UNINSTALL", press);
        if (warning) {
            const box = ui.with(.{ .tone = .warning, .spacing = 10 }).card();
            box.text(try listing.takesAlong(a, p.listed.items, one.title.slice(), above));
            const sure = box.with(.{ .spacing = 10 }).row();
            sure.with(.{ .tone = .danger }).button(if (above.len == 1) "UNINSTALL BOTH" else "UNINSTALL ALL", try handlers.press(a, uninstall, .{ p, id }));
            sure.button("KEEP THEM", .init(p, unwarnUninstall));
        }
    }
}

fn getMore(p: *PluginsPage, a: std.mem.Allocator, ui: Ui.View) !void {
    if (!p.listed.heard) return ui.with(.{ .tone = .quiet }).text("Loading...");
    const list = ui.scroll(0).with(.{ .spacing = 8 }).column();
    var any = false;
    for (p.listed.items) |*l| {
        if (!isMore(l)) continue;
        any = true;
        const id = try a.dupe(u8, l.id.slice());
        const c = list.with(.{ .key = l.id }).card().with(.{ .spacing = 12 }).row();
        const about = c.with(.{ .grow = 1, .spacing = 2 }).column();
        about.heading(try std.fmt.allocPrint(a, "{s} {s}", .{ l.manifest.plugin.title.slice(), l.manifest.plugin.version.slice() }));
        if (l.manifest.plugin.summary.optional()) |summary| about.with(.{ .tone = .quiet }).text(summary);
        if (l.tags.len > 0) {
            const tags = about.with(.{ .spacing = 6 }).flow();
            for (l.tags.slice()) |t| tags.with(.{ .key = t.id, .size = .small, .tone = listing.toneOf(t.tone) }).tag(t.title.slice());
        }
        if (std.mem.eql(u8, p.busy.items, id)) {
            c.with(.{ .size = .small, .tone = .main }).text("INSTALLING...");
        } else c.with(.{ .tone = .main, .enabled = !p.isWorking() }).button("INSTALL", try handlers.press(a, install, .{ p, id }));
    }
    if (!any) list.with(.{ .tone = .quiet }).text("Nothing more for this game.");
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
    p.setting = p.api.plugins().set(id, on);
}

fn start(p: *PluginsPage, id: []const u8) bool {
    if (p.isWorking()) return false;
    p.busy.clearRetainingCapacity();
    p.busy.appendSlice(p.a, id) catch return false;
    return true;
}

fn install(p: *PluginsPage, id: []const u8) void {
    if (p.start(id)) p.changing = p.api.plugins().install(id);
}

/// All if `id` is "".
fn update(p: *PluginsPage, id: []const u8) void {
    if (p.start(id)) p.changing = p.api.plugins().update(if (id.len == 0) null else id);
}

fn uninstall(p: *PluginsPage, id: []const u8) void {
    p.uninstall_warning.clearRetainingCapacity();
    if (p.start(id)) p.changing = p.api.plugins().uninstall(id);
}

fn warnUninstall(p: *PluginsPage, id: []const u8) void {
    p.uninstall_warning.clearRetainingCapacity();
    p.uninstall_warning.appendSlice(p.a, id) catch {};
}

fn unwarnUninstall(p: *PluginsPage) void {
    p.uninstall_warning.clearRetainingCapacity();
}

/// From its newest files. All if `id` is "".
fn reload(p: *PluginsPage, id: []const u8) void {
    if (p.reloading.table != null) return;
    p.reloading = p.api.plugins().reload(if (id.len == 0) null else id);
}

fn askLicenses(p: *PluginsPage, id: []const u8, title: []const u8) void {
    if (p.asking_licenses.table != null) return;
    const said = std.fmt.allocPrint(p.a, "{s} licences", .{title}) catch return;
    defer p.a.free(said);
    p.licenses_page.panel.setTitle(said);
    p.asking_licenses = p.api.plugins().licenses(id);
}

fn showLicenses(p: *PluginsPage, all: []const W.PluginLicense) void {
    p.licenses_page.of.give(all) catch return p.failed(error.OutOfMemory);
    p.licenses_page.panel.changed();
    p.licenses_page.panel.setOpen(true);
}

fn follow(p: *PluginsPage, url: []const u8) void {
    p.api.openLink(url);
}
