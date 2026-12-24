//! Draws a plugin another needs in any panel: a list to choose it from, and the oldest version that works.

const std = @import("std");
const atomic = @import("lib_atomic");
const lib_view = @import("lib_view");
const Pool = @import("lib_memory").Pool;
const Field = @import("Field.zig").Field;
const wraith = @import("wraith");
const Ui = @import("wraith_ui").Wraith.Ui;
const W = wraith.Wraith;
const Skry = wraith.Skry;
const skry = wraith.skry;

const Dependencies = @This();

const io = @import("shared_builtin").io;

const Listing = Skry.Promise(skry.Result(W.CatalogError, skry.Slice(W.PluginListing)));

a: std.mem.Allocator,

/// Referenced by the workbench, the drawer and each used one of `ones`, as the last two can outlast the workbench.
refs: atomic.RefCount(u32) = .init(1),
added: Skry.Owned = .none,
ones: Pool(One),
api: W.Api,

/// The tool's thread's.
asking: Listing = .none,

/// For `plugins`, all in `arena`, as any panel's thread reads them.
lock: std.Io.Mutex = .init,
arena: std.heap.ArenaAllocator,
plugins: []const Plugin = &.{},

const Plugin = struct {
    id: []const u8,
    title: []const u8,

    /// The one here, or else the newest. Null for a built-in, which comes with Wraith.
    version: ?[]const u8,
};

/// `close` it.
pub fn open(a: std.mem.Allocator, api: W.Api) error{OutOfMemory}!*Dependencies {
    const x = try a.create(Dependencies);
    x.* = .{ .a = a, .ones = .init(a), .api = api, .arena = .init(a) };
    x.refs.retain();
    x.added = api.drawers(W.Dependency).add(.from(x));
    return x;
}

pub fn close(x: *Dependencies) void {
    x.asking.drop();
    x.asking = .none;
    x.added.drop();
    x.release();
}

pub fn release(x: *Dependencies) void {
    if (!x.refs.release()) return;
    x.ones.deinit();
    x.arena.deinit();
    x.a.destroy(x);
}

/// Asks which plugins there are for this game.
pub fn ask(x: *Dependencies) void {
    if (x.asking.table == null) x.asking = x.api.plugins().available();
}

/// Call each frame.
pub fn follow(x: *Dependencies) void {
    const listed = (lib_view.answered(&x.asking) orelse return) catch |err| return std.log.warn("can't list plugins to depend on: {t}", .{err});
    x.have(listed) catch {};
}

fn have(x: *Dependencies, listed: []const W.PluginListing) error{OutOfMemory}!void {
    x.lock.lockUncancelable(io);
    defer x.lock.unlock(io);
    x.plugins = &.{};
    _ = x.arena.reset(.retain_capacity);
    const a = x.arena.allocator();
    const to = try a.alloc(Plugin, listed.len);
    for (listed, to) |*from, *one| one.* = .{
        .id = try a.dupe(u8, from.id.slice()),
        .title = try a.dupe(u8, from.manifest.plugin.title.slice()),
        .version = if (from.builtin) null else try a.dupe(u8, from.installed.optional() orelse from.manifest.plugin.version.slice()),
    };
    x.plugins = to;
}

// `Wraith.Drawer`

pub fn draw(x: *Dependencies, ui: Ui.View, value: W.Shown(W.Dependency)) void {
    const now = value.get();
    const id = now.id.slice();
    const one = One.create(x, value) orelse return;
    defer one.letGo();
    var at: i64 = -1;
    const said = blk: {
        x.lock.lockUncancelable(io);
        defer x.lock.unlock(io);
        for (x.plugins, 0..) |p, i| if (std.mem.eql(u8, p.id, id)) {
            at = @intCast(i);
            break :blk one.arena.allocator().dupe(u8, p.title) catch return;
        };
        break :blk if (id.len > 0) id else "Pick a plugin";
    };
    if (!value.canSet()) {
        ui.with(.{ .grow = 1 }).text(said);
        return ui.with(.{ .key = .from("min"), .tone = .quiet }).text(now.min.slice());
    }
    ui.with(.{ .key = .from("plugin"), .grow = 1, .tip = now.id }).find("", said, at, one.held(all), one.held(set));
    ui.with(.{ .key = .from("min"), .width = 100, .tip = .from("The oldest version that works") }).field("Any", now.min.slice(), one.held(typed), .none, .none);
}

pub fn summary(_: *Dependencies, _: W.Dependency) skry.String {
    return .from(null);
}

pub fn drop(x: *Dependencies) void {
    x.release();
}

// Its handlers

const One = Field(Dependencies, W.Dependency);

fn all(o: *One) skry.ConstSlice(Ui.Choice) {
    return list(o) catch .empty;
}

fn list(o: *One) error{OutOfMemory}!skry.ConstSlice(Ui.Choice) {
    _ = o.arena.reset(.retain_capacity);
    const x = o.of;
    x.lock.lockUncancelable(io);
    defer x.lock.unlock(io);
    const a = o.arena.allocator();
    const out = try a.alloc(Ui.Choice, x.plugins.len);
    for (out, x.plugins, 0..) |*to, p, i| to.* = .{ .value = @intCast(i), .label = .from(try a.dupe(u8, p.title)) };
    return .from(out);
}

fn set(o: *One, to: i64) void {
    const p = (plugin(o, to) catch return) orelse return;
    o.value.set(.{ .id = .from(p.id), .min = .from(p.version) });
}

fn plugin(o: *One, at: i64) error{OutOfMemory}!?Plugin {
    const x = o.of;
    x.lock.lockUncancelable(io);
    defer x.lock.unlock(io);
    if (at < 0 or at >= x.plugins.len) return null;
    const p = x.plugins[@intCast(at)];
    const a = o.arena.allocator();
    return .{ .id = try a.dupe(u8, p.id), .title = p.title, .version = if (p.version) |v| try a.dupe(u8, v) else null };
}

fn typed(o: *One, text: []const u8) void {
    var now = o.value.get();
    now.min = .from(if (text.len > 0) text else null);
    o.value.set(now);
}
