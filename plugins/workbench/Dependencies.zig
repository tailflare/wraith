//! Draws a plugin another needs in any panel: a list to choose it from, and the oldest version that works.

const std = @import("std");
const atomic = @import("lib_atomic");
const Pool = @import("lib_memory").Pool;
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
    if (x.asking.table != null) x.asking.drop();
    x.asking = .none;
    if (x.added.table != null) x.added.drop();
    x.release();
}

fn release(x: *Dependencies) void {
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
    if (x.asking.table == null or !x.asking.settled()) return;
    const p = x.asking;
    x.asking = .none;
    defer p.drop();
    var out: skry.Result(W.CatalogError, skry.Slice(W.PluginListing)) = undefined;
    p.take(&out) catch return;
    const listed = out.get() catch |err| return std.log.warn("can't list plugins to depend on: {t}", .{err});
    x.have(listed.slice()) catch {};
}

fn have(x: *Dependencies, all: []const W.PluginListing) error{OutOfMemory}!void {
    x.lock.lockUncancelable(io);
    defer x.lock.unlock(io);
    x.plugins = &.{};
    _ = x.arena.reset(.retain_capacity);
    const a = x.arena.allocator();
    const to = try a.alloc(Plugin, all.len);
    for (all, to) |*from, *one| one.* = .{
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
    ui.with(.{ .key = .from("plugin"), .grow = 1, .tip = now.id }).find("", said, at, one.held(One.all), one.held(One.set));
    ui.with(.{ .key = .from("min"), .width = 100, .tip = .from("The oldest version that works") }).field("Any", now.min.slice(), one.held(One.typed), .none, .none);
}

pub fn summary(_: *Dependencies, _: W.Dependency) skry.String {
    return .from(null);
}

pub fn drop(x: *Dependencies) void {
    x.release();
}

/// The handlers for one, as long as anything holds it.
const One = struct {
    of: *Dependencies,
    value: W.Shown(W.Dependency),
    arena: std.heap.ArenaAllocator,
    refs: atomic.RefCount(u32) = .init(1),

    fn create(x: *Dependencies, value: W.Shown(W.Dependency)) ?*One {
        const o = x.ones.take() catch return null;
        x.refs.retain();
        o.* = .{ .of = x, .value = value, .arena = o.arena };
        return o;
    }

    fn letGo(o: *One) void {
        if (!o.refs.release()) return;
        const x = o.of;
        x.ones.give(o);
        x.release();
    }

    fn held(o: *One, comptime function: anytype) Holding(@TypeOf(function)) {
        o.refs.retain();
        return .owned(o, function, letGo);
    }

    /// The type with `F`, found by its arguments.
    fn Holding(comptime F: type) type {
        const f = @typeInfo(F).@"fn";
        const find = @typeInfo(@TypeOf(Ui.View.find)).@"fn".param_types;
        if (f.return_type.? != void) return find[4].?;
        return if (f.param_types[1].? == i64) find[5].? else @typeInfo(@TypeOf(Ui.View.field)).@"fn".param_types[3].?;
    }

    fn all(o: *One) skry.ConstSlice(Ui.Choice) {
        return o.list() catch .empty;
    }

    fn list(o: *One) error{OutOfMemory}!skry.ConstSlice(Ui.Choice) {
        const x = o.of;
        x.lock.lockUncancelable(io);
        defer x.lock.unlock(io);
        const a = o.arena.allocator();
        const out = try a.alloc(Ui.Choice, x.plugins.len);
        for (out, x.plugins, 0..) |*to, p, i| to.* = .{ .value = @intCast(i), .label = .from(try a.dupe(u8, p.title)) };
        return .from(out);
    }

    fn set(o: *One, to: i64) void {
        const p = (o.plugin(to) catch return) orelse return;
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
};
