//! Plugins from the catalog, by hand and built in. Installs, updates and uninstalls them.

const std = @import("std");
const W = @import("wraith").Wraith;
const C = @import("shared_commands").Commands;
const listing = @import("shared_plugin_listing");
const engines = @import("shared_games").detect.rules;
const License = @import("shared_about").License;
const Calls = @import("Calls.zig");
const Model = @import("Model.zig");
const Cached = @import("cached.zig").Cached;

const Plugins = @This();

m: *Model,
all: Cached(W.PluginListing, "Wraith.PluginListing") = .{},
asking: bool = false,

/// Names for engines and features. At most one.
names: Cached(C.Names, "Wraith.Commands.Names") = .{},

/// Changed since the request, so ask again after it.
again: bool = false,

show: Show = .yours,
find: std.ArrayList(u8) = .empty,

/// Asked for here, shown until the list updates.
busy: std.ArrayList(Work) = .empty,

/// The daemon's, for anyone. At most one.
work: Cached(W.PluginWork, "Wraith.PluginWork") = .{},
asking_work: bool = false,
work_again: bool = false,

asks: u64 = 0,

/// Being confirmed, with those that need it, or empty.
warning: std.ArrayList(u8) = .empty,

/// Whose licences were last requested.
licensed: std.ArrayList(u8) = .empty,

/// The plugin a link offers to install, or empty.
offer: std.ArrayList(u8) = .empty,

/// The version it offers, or empty for the newest.
offer_version: std.ArrayList(u8) = .empty,

/// To install, or empty.
file_path: std.ArrayList(u8) = .empty,

/// At most one.
file: Cached(C.PackageFile, "Wraith.Commands.PackageFile") = .{},

/// To ignore late answers.
file_reads: u64 = 0,

file_installed: bool = false,

pub const Show = enum { yours, installed, updates, all };

pub const Work = struct {
    /// "" for every update.
    id: []const u8,

    doing: W.PluginDoing,

    /// The request whose answer shows it. 0 while it runs.
    until: u64 = 0,
};

pub const Shown = struct {
    doing: W.PluginDoing,

    /// "" for several.
    id: []const u8,

    title: []const u8 = "",
    done: u64 = 0,
    total: u64 = 0,
};

pub fn deinit(p: *Plugins) void {
    p.all.clear();
    p.names.clear();
    p.find.deinit(p.m.a);
    p.warning.deinit(p.m.a);
    p.offer.deinit(p.m.a);
    p.offer_version.deinit(p.m.a);
    p.licensed.deinit(p.m.a);
    p.file_path.deinit(p.m.a);
    p.file.clear();
    for (p.busy.items) |w| p.m.a.free(w.id);
    p.busy.deinit(p.m.a);
    p.work.clear();
}

pub fn joined(p: *Plugins) void {
    p.asking = false;
    p.again = false;
    p.asking_work = false;
    p.work_again = false;
    p.readFile();
}

pub fn daemonWork(p: *const Plugins) ?*const W.PluginWork {
    return if (p.work.items.len == 1) &p.work.items[0] else null;
}

pub fn askWork(p: *Plugins) void {
    const d = p.m.daemon orelse return;
    if (p.asking_work) {
        p.work_again = true;
        return;
    }
    p.asking_work = true;
    p.m.calls.askQuietly(d.pluginWork(), p, heardWork);
}

fn heardWork(p: *Plugins, answer: ?W.PluginWork) void {
    p.asking_work = false;
    if (answer) |w| {
        p.work.set(p.m.a, p.m.unit, &.{w});
        p.m.changed();
    }
    if (!p.work_again) return;
    p.work_again = false;
    p.askWork();
}

pub fn ask(p: *Plugins) void {
    const d = p.m.daemon orelse return;
    if (p.asking) {
        p.again = true;
        return;
    }
    p.asking = true;
    p.asks += 1;
    p.m.calls.askQuietly(d.available(null), Asked{ .p = p, .n = p.asks }, heard);
}

const Asked = struct { p: *Plugins, n: u64 };

fn heard(asked: Asked, answer: ?Calls.Answer(@TypeOf(C.Daemon.available(undefined, undefined)))) void {
    const p = asked.p;
    if (asked.n == p.asks) p.asking = false;
    if (answer) |x| p.all.set(p.m.a, p.m.unit, x);
    // Listing got the catalog, which has the names
    if (p.m.daemon) |d| p.m.calls.askQuietly(d.names(), p, heardNames);
    // The list shows it, or the daemon is gone
    var i: usize = 0;
    while (i < p.busy.items.len) {
        const w = p.busy.items[i];
        if (w.until == 0 or w.until > asked.n) {
            i += 1;
            continue;
        }
        p.m.a.free(w.id);
        _ = p.busy.orderedRemove(i);
    }
    p.m.changed();
    if (!p.again or p.asking) return;
    p.again = false;
    p.ask();
}

fn heardNames(p: *Plugins, answer: ?C.Names) void {
    p.names.set(p.m.a, p.m.unit, &.{answer orelse return});
    p.m.changed();
}

/// The site's name for engine `id`, or Wraith's.
pub fn engineName(p: *const Plugins, id: []const u8) []const u8 {
    for (p.names.items) |n| for (n.engines.slice()) |e| if (std.ascii.eqlIgnoreCase(e.id.slice(), id)) return e.name.slice();
    return engines.labelOfId(id);
}

/// The daemon's, or ours until the list shows it.
pub fn working(p: *const Plugins) ?Shown {
    if (p.daemonWork()) |w| switch (w.doing) {
        // The Play button shows these
        .nothing, .checking => {},
        else => return .{ .doing = w.doing, .id = w.id.slice(), .title = w.title.slice(), .done = w.done, .total = w.total },
    };
    const b = if (p.busy.items.len > 0) p.busy.items[0] else return null;
    return .{ .doing = b.doing, .id = b.id };
}

pub fn listingOf(p: *const Plugins, id: []const u8) ?*const W.PluginListing {
    return listing.find(p.all.items, id);
}

pub fn updates(p: *const Plugins) usize {
    var n: usize = 0;
    for (p.all.items) |*l| n += @intFromBool(listing.hasUpdate(l));
    return n;
}

pub fn setShow(p: *Plugins, show: Show) void {
    p.show = show;
    p.m.changed();
}

pub fn showAll(p: *Plugins) void {
    p.setFind("");
    p.setShow(.all);
}

pub fn setFind(p: *Plugins, text: []const u8) void {
    p.m.write(&p.find, text);
    p.m.changed();
}

/// Lists built-ins separately.
pub fn picked(p: *const Plugins, a: std.mem.Allocator, builtins: bool) error{OutOfMemory}![]const *const W.PluginListing {
    var out: std.ArrayList(*const W.PluginListing) = .empty;
    for (p.all.items) |*l| {
        if (l.builtin != builtins) continue;
        if (!builtins and !switch (p.show) {
            .yours => l.yours > 0 or l.installed.optional() != null,
            .installed => l.installed.optional() != null,
            .updates => listing.hasUpdate(l),
            .all => true,
        }) continue;
        if (p.find.items.len > 0 and !matches(l, p.find.items)) continue;
        try out.append(a, l);
    }
    return out.items;
}

fn matches(l: *const W.PluginListing, text: []const u8) bool {
    const about = &l.manifest.plugin;
    for ([_]?[]const u8{ about.title.slice(), l.id.slice(), about.summary.optional(), about.author.optional() }) |field| {
        if (std.ascii.findIgnoreCase(field orelse continue, text) != null) return true;
    }
    return false;
}

pub fn isBusy(p: *const Plugins, id: []const u8) bool {
    for (p.busy.items) |w| if (std.mem.eql(u8, w.id, id) or w.id.len == 0) return true;
    return false;
}

const Busy = struct {
    p: *Plugins,
    id: []const u8,

    fn start(p: *Plugins, id: []const u8, doing: W.PluginDoing) ?Busy {
        if (p.isBusy(id)) return null;
        const copy = p.m.a.dupe(u8, id) catch return null;
        p.busy.append(p.m.a, .{ .id = copy, .doing = doing }) catch {
            p.m.a.free(copy);
            return null;
        };
        p.m.changed();
        return .{ .p = p, .id = copy };
    }

    /// The next list removes it.
    fn end(b: Busy) void {
        const p = b.p;
        for (p.busy.items) |*w| if (w.id.ptr == b.id.ptr) {
            w.until = p.asks + 1;
        }
        p.asking = false;
        p.ask();
        p.m.game.askListed();
        p.m.changed();
    }

    const Answer = ?Calls.Answer(@TypeOf(C.Daemon.installPlugin(undefined, undefined, undefined, undefined)));

    fn changed(b: Busy, _: Answer) void {
        b.end();
    }

    fn installedFile(b: Busy, answer: Answer) void {
        const p = b.p;
        // Unless another was opened since
        if (answer != null and p.file.items.len > 0 and std.mem.eql(u8, p.file.items[0].manifest.id.slice(), b.id)) p.file_installed = true;
        b.end();
    }
};

pub fn install(p: *Plugins, id: []const u8) void {
    p.installFrom(id, null);
}

/// Null uses the first that has it.
pub fn installFrom(p: *Plugins, id: []const u8, repository: ?[]const u8) void {
    const d = p.m.daemon orelse return;
    const b = Busy.start(p, id, .installing) orelse return;
    _ = p.m.calls.ask(d.installPlugin(b.id, null, repository), b, Busy.changed);
}

/// Empty for every plugin.
pub fn update(p: *Plugins, id: []const u8) void {
    const d = p.m.daemon orelse return;
    const b = Busy.start(p, id, .updating) orelse return;
    _ = p.m.calls.ask(d.updatePlugins(if (id.len == 0) null else b.id), b, Busy.changed);
}

/// From `wraith://install/<id>` or `wraith://install/<id>@<version>`.
pub const Offer = struct { id: []const u8, version: ?[]const u8 };

pub fn offerOf(link: []const u8) ?Offer {
    const scheme = "wraith:";
    if (!std.ascii.startsWithIgnoreCase(link, scheme)) return null;
    var rest = std.mem.trimStart(u8, link[scheme.len..], "/");
    rest = std.mem.trimEnd(u8, rest, "/");
    const verb = "install/";
    if (!std.ascii.startsWithIgnoreCase(rest, verb)) return null;
    rest = rest[verb.len..];
    const at = std.mem.indexOfScalar(u8, rest, '@');
    const id = rest[0 .. at orelse rest.len];
    const version = if (at) |i| rest[i + 1 ..] else null;
    if (!plain(id, "") or (version != null and !plain(version.?, "+"))) return null;
    return .{ .id = id, .version = version };
}

/// Only letters, digits, `.`, `-`, `_` and `also`. Not empty.
fn plain(text: []const u8, also: []const u8) bool {
    if (text.len == 0) return false;
    for (text) |c| if (!std.ascii.isAlphanumeric(c) and std.mem.indexOfScalar(u8, ".-_", c) == null and std.mem.indexOfScalar(u8, also, c) == null) return false;
    return true;
}

/// Offers `link`'s plugin, or a `.wrp` by full path. False for unknown links.
pub fn follow(p: *Plugins, link: []const u8) bool {
    if (std.fs.path.isAbsolute(link)) {
        p.setFile(link);
        return true;
    }
    const o = offerOf(link) orelse return false;
    p.m.write(&p.offer, o.id);
    p.m.write(&p.offer_version, o.version orelse "");
    p.m.changed();
    return true;
}

pub fn installOffered(p: *Plugins) void {
    const d = p.m.daemon orelse return;
    const b = Busy.start(p, p.offer.items, .installing) orelse return;
    const version: ?[]const u8 = if (p.offer_version.items.len > 0) p.offer_version.items else null;
    _ = p.m.calls.ask(d.installPlugin(b.id, version, null), b, Busy.changed);
}

pub fn pickFile(p: *Plugins) void {
    p.m.pick("A PLUGIN TO INSTALL", .{ .kinds = &.{.{ .name = "Plugins", .extensions = &.{"wrp"} }}, .tag = "wrp" }, p, openFile);
}

fn openFile(p: *Plugins, path: []const u8) void {
    p.setFile(path);
    p.readFile();
}

fn setFile(p: *Plugins, path: []const u8) void {
    p.file.clear();
    p.file_installed = false;
    // Ignore answers for the last file
    p.file_reads += 1;
    p.m.write(&p.file_path, path);
    p.m.changed();
}

/// If it isn't read yet.
pub fn readFile(p: *Plugins) void {
    const d = p.m.daemon orelse return;
    if (p.file_path.items.len == 0 or p.file.heard) return;
    p.file_reads += 1;
    _ = p.m.calls.ask(d.readPackage(p.file_path.items), Asked{ .p = p, .n = p.file_reads }, heardFile);
}

fn heardFile(asked: Asked, answer: ?C.PackageFile) void {
    const p = asked.p;
    if (asked.n != p.file_reads) return;
    p.file.set(p.m.a, p.m.unit, &.{answer orelse {
        // Read again once connected
        if (p.m.daemon != null) p.dismissFile();
        return;
    }});
    p.m.changed();
}

pub fn installFile(p: *Plugins) void {
    const d = p.m.daemon orelse return;
    if (p.file.items.len == 0) return;
    const b = Busy.start(p, p.file.items[0].manifest.id.slice(), .installing) orelse return;
    _ = p.m.calls.ask(d.installPackage(p.file_path.items), b, Busy.installedFile);
}

pub fn dismissFile(p: *Plugins) void {
    p.setFile("");
}

pub fn dismiss(p: *Plugins) void {
    p.offer.clearRetainingCapacity();
    p.offer_version.clearRetainingCapacity();
    p.m.changed();
}

/// In their own window.
pub fn showLicenses(p: *Plugins, id: []const u8) void {
    const d = p.m.daemon orelse return;
    p.m.write(&p.licensed, if (p.listingOf(id)) |l| l.manifest.plugin.title.slice() else id);
    _ = p.m.calls.ask(d.pluginLicenses(id), p, heardLicenses);
}

fn heardLicenses(p: *Plugins, answer: ?[]const W.PluginLicense) void {
    const all = answer orelse return;
    if (all.len == 0) return;
    const given = p.m.a.alloc(License, all.len) catch return p.m.say("Out of memory.");
    defer p.m.a.free(given);
    for (all, given) |*one, *to| to.* = .{ .name = one.name.slice(), .text = one.text.slice() };
    p.m.front.pluginLicenses(p.m.front.ctx, p.licensed.items, given);
}

/// Asks first.
pub fn warn(p: *Plugins, id: []const u8) void {
    p.m.write(&p.warning, id);
    p.m.changed();
}

pub fn unwarn(p: *Plugins) void {
    p.warning.clearRetainingCapacity();
    p.m.changed();
}

pub fn uninstall(p: *Plugins, id: []const u8) void {
    p.warning.clearRetainingCapacity();
    const d = p.m.daemon orelse return;
    const b = Busy.start(p, id, .uninstalling) orelse return;
    _ = p.m.calls.ask(d.uninstallPlugin(b.id), b, Busy.changed);
}

const tests = struct {
    test "a link offers a plugin, at a version or its newest" {
        const o = offerOf("wraith://install/granblue-relink@1.2.0/").?;
        try std.testing.expectEqualStrings("granblue-relink", o.id);
        try std.testing.expectEqualStrings("1.2.0", o.version.?);
        try std.testing.expectEqual(null, offerOf("WRAITH:install/tools").?.version);
        try std.testing.expectEqual(null, offerOf("wraith://install/"));
        try std.testing.expectEqual(null, offerOf("wraith://install/a b"));
        try std.testing.expectEqual(null, offerOf("wraith://open/tools"));
    }
};

test {
    _ = tests;
}
