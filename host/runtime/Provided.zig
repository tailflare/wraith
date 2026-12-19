//! `Wraith.Plugins` for one plugin. Provided objects are called directly, which is safe as their users stop first.

const std = @import("std");
const wraith = @import("wraith");
const skry = wraith.skry;
const W = wraith.Wraith;
const Skry = wraith.Skry;
const Packages = @import("Packages.zig");
const Plugin = @import("Plugin.zig");
const Plugins = @import("Plugins.zig");
const Things = @import("Things.zig");
const Locating = @import("Locating.zig");

const Provided = @This();

const log = std.log.scoped(.plugins);

plugin: *Plugin,

/// The owner of what it provides.
things: *Things,

/// What one plugin gives, the newest of a trait counting.
pub const List = Things.Newest(Given, unheard);

const Given = struct {
    /// Its trait's. The name's its code's own.
    of: Skry.TypeId,
    it: Skry.Any,
};

fn unheard(_: ?Given) void {}

fn isNamed(name: []const u8, g: Given) bool {
    return std.mem.eql(u8, name, g.of.name.slice());
}

pub fn provide(p: *Provided, T: Skry.TypeId, it: Skry.Any) Skry.Owned {
    if (it.table == null) return .none;
    return .from(p.plugin.provided.say(p.things, .{ .of = T, .it = it }) catch return .none);
}

pub fn locate(p: *Provided, attribute: skry.String, by: W.DeclFinder) Skry.Owned {
    return .from(Locating.add(p.plugin, p.things, attribute.slice(), by));
}

pub fn get(p: *Provided, T: Skry.TypeId) Skry.Any {
    const name = T.name.slice();
    if (p.in(p.plugin, T, name)) |it| return it;
    for (p.plugin.depends) |d| if (p.in(d, T, name)) |it| return it;
    return .none;
}

fn in(p: *Provided, from: *Plugin, T: Skry.TypeId, name: []const u8) ?Skry.Any {
    const g = from.provided.find(name, isNamed) orelse return null;
    if (g.of.hash == T.hash) return g.it;
    log.warn("{s} was built with another version of {s} than {s} has", .{ p.plugin.id, name, from.id });
    return null;
}

// Everyone's

pub fn list(p: *Provided) Skry.Promise(skry.Slice(W.PluginInfo)) {
    return p.plugin.host.plugins.list();
}

pub fn set(p: *Provided, id: skry.String, on: bool) Skry.Promise(W.PluginError) {
    return p.plugin.host.plugins.set(id, on);
}

pub fn writePackage(p: *Provided, path: skry.String, files: skry.ConstSlice(W.FileData)) Skry.Promise(W.PackageError) {
    return p.plugin.host.plugins.writePackage(path, files);
}

pub fn readPackage(p: *Provided, path: skry.String) Skry.Promise(Packages.Result) {
    return p.plugin.host.plugins.readPackage(path);
}

pub fn installPackage(p: *Provided, path: skry.String) Skry.Promise(W.PackageError) {
    return p.plugin.host.plugins.installPackage(path);
}

pub fn available(p: *Provided) Skry.Promise(Plugins.Control.Listed) {
    return p.plugin.host.plugins.available();
}

pub fn install(p: *Provided, id: skry.String) Skry.Promise(Plugins.Control.Changed) {
    return p.plugin.host.plugins.install(id);
}

pub fn update(p: *Provided, id: skry.String) Skry.Promise(Plugins.Control.Changed) {
    return p.plugin.host.plugins.update(id);
}

pub fn uninstall(p: *Provided, id: skry.String) Skry.Promise(Plugins.Control.Changed) {
    return p.plugin.host.plugins.uninstall(id);
}

pub fn work(p: *Provided) Skry.Promise(W.PluginWork) {
    return p.plugin.host.plugins.work();
}

pub fn changes(p: *Provided, from: u64) Skry.Promise(W.PluginsChanged) {
    return p.plugin.host.plugins.changes(from);
}

pub fn reload(p: *Provided, id: skry.String) Skry.Promise(W.PluginError) {
    return p.plugin.host.plugins.reload(id);
}
