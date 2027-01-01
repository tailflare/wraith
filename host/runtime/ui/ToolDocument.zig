//! A `Wraith.ToolDocument`: one thing's tab in a tool, with its views. Only on the tool's thread unless noted.

const std = @import("std");
const os = @import("lib_os");
const wraith = @import("wraith");
const Docked = @import("Docked.zig");
const Things = @import("../Things.zig");
const ToolViews = @import("ToolViews.zig");
const Ui = @import("wraith_ui").Wraith.Ui;
const W = wraith.Wraith;

const ToolDocument = @This();

thing: Things.Thing,
a: std.mem.Allocator,

of: *Docked,

/// Freed with the document. Old names stay in it until then.
what: *Docked.Subject,

views: *ToolViews,
panel: W.DockPanel = .none,
open: os.atomic.Value(bool) = .init(true),

/// Guards `name`, `view` and the names in `what`.
lock: os.sync.Mutex = .{},

name: []const u8 = "",

/// Title of the view moved here, or empty. In `what`.
view: []const u8 = "",

said: []const u8 = "",

pub const Moved = struct { from: *ToolDocument, id: u64 };

/// Takes over `what`. Has references for the tool and the plugin told of it.
pub fn create(x: *Docked, what: *Docked.Subject, moved: ?Moved) error{ OutOfMemory, Closing }!*ToolDocument {
    const a = x.a;
    const d = try a.create(ToolDocument);
    errdefer a.destroy(d);
    const views = try ToolViews.create(x, x.scene);
    errdefer views.drop();
    d.* = .{ .thing = .{ .things = x.thing.things, .end = end, .destroy = destroy, .refs = .init(2) }, .a = a, .of = x, .what = what, .views = views };
    var said: std.heap.ArenaAllocator = .init(a);
    defer said.deinit();
    views.document = d;
    // So `moveTo` can't fail
    try views.all.ensureTotalCapacity(a, 1);
    views.is_moved = moved != null;
    if (moved) |m| d.view = try d.what.arena.allocator().dupe(u8, m.from.views.titleOf(m.id) orelse return error.Closing);
    d.name = try d.whole(if (moved) |m| m.from.name else d.nameOf(said.allocator()));
    errdefer a.free(d.name);
    const value = what.what.get().?;
    const options: W.DockPanelOptions = .{
        .key = switch (value) {
            .named => |n| n.kind,
            else => .from(@tagName(value)),
        },
        .title = .from(shortened(said.allocator(), d.name)),
        .icon = switch (value) {
            .named => |n| if (n.icon.len > 0) n.icon else .from("file"),
            .asset => .from("file"),
            .entity => .from("box"),
        },
        .document = true,
    };
    d.panel = x.addDocument(options, .init(d, build));
    if (d.panel.table == null) return error.Closing;
    errdefer d.panel.drop();
    try x.thing.things.add(&d.thing);
    x.thing.ref();
    d.panel.closing(.init(d, closed));
    views.show(what.what);
    if (moved) |m| m.from.views.moveTo(m.id, views) catch unreachable;
    return d;
}

fn end(_: *Things.Thing) void {}

fn destroy(t: *Things.Thing) void {
    const d = t.as(ToolDocument);
    d.what.free(d.a);
    d.a.free(d.name);
    d.a.free(d.said);
    d.of.thing.unref();
    d.a.destroy(d);
}

pub fn letGo(d: *ToolDocument) void {
    d.open.store(false, .release);
    d.views.drop();
    d.panel.drop();
    d.thing.unref();
}

fn closed(d: *ToolDocument) void {
    d.of.forgetDocument(d);
}

pub fn isOf(d: *const ToolDocument, to: W.Subject) bool {
    const x = d.what.what.get() orelse return false;
    const y = to.get() orelse return false;
    return switch (x) {
        .asset => |one| y == .asset and one.asset == y.asset.asset and std.meta.eql(one.item.get(), y.asset.item.get()),
        .entity => |one| y == .entity and one == y.entity,
        .named => |one| y == .named and std.mem.eql(u8, one.kind.slice(), y.named.kind.slice()) and std.mem.eql(u8, one.name.slice(), y.named.name.slice()),
    };
}

/// `name`, after the title of a view that was moved here.
fn whole(d: *const ToolDocument, name: []const u8) error{OutOfMemory}![]const u8 {
    return if (d.view.len > 0) std.fmt.allocPrint(d.a, "{s}: {s}", .{ d.view, name }) else d.a.dupe(u8, name);
}

/// Its entity is gone.
fn isPast(d: *const ToolDocument) bool {
    const value = d.what.what.get() orelse return false;
    if (value != .entity) return false;
    const v = d.of.thing.things.api.scene().view();
    if (v.table == null) return false;
    defer v.drop();
    return !v.exists(value.entity);
}

fn nameOf(d: *const ToolDocument, a: std.mem.Allocator) []const u8 {
    return switch (d.what.what.get().?) {
        .named => |x| if (x.title.len > 0) x.title.slice() else x.name.slice(),
        .asset => |x| {
            const all = d.of.thing.things.api.assets().get(&[_]u32{x.asset});
            return if (all.len > 0) assetName(a, all[0].ids.slice()) else "Asset";
        },
        .entity => |entity| {
            if (entity == W.game_entity) return "Game";
            const scene = d.of.thing.things.api.scene();
            const view = scene.view();
            if (view.table == null) return "Entity";
            defer view.drop();
            if (scene.components(W.Name).read(view, entity)) |x| if (x.text.len > 0) return a.dupe(u8, x.text.slice()) catch "";
            return if (view.exists(entity)) std.fmt.allocPrint(a, "Entity {d}", .{@backingInt(entity)}) catch "" else "Entity";
        },
    };
}

/// A path's file name, else a name, else the first id.
fn assetName(a: std.mem.Allocator, all: []const W.AssetId) []const u8 {
    if (all.len == 0) return "Asset";
    const id = best: {
        for ([_]W.AssetIdKind{ .path, .name }) |kind| for (all) |one| if (one.kind == kind) break :best one;
        break :best all[0];
    };
    return switch (id.kind) {
        .path => std.fs.path.basename(id.text.slice()),
        .hash => std.fmt.allocPrint(a, "{X:0>16}", .{id.value}) catch "",
        .number => std.fmt.allocPrint(a, "{d}", .{id.value}) catch "",
        else => id.text.slice(),
    };
}

/// Keeps both ends, as some names are hashes.
fn shortened(a: std.mem.Allocator, name: []const u8) []const u8 {
    if (name.len <= 28) return name;
    return std.fmt.allocPrint(a, "{s}...{s}", .{ name[0..boundary(name, 14)], name[boundary(name, name.len - 10)..] }) catch name;
}

/// `at`, or the start of its character.
fn boundary(text: []const u8, at: usize) usize {
    var i = at;
    while (i > 0 and text[i] & 0xC0 == 0x80) i -= 1;
    return i;
}

/// Call each frame, before building it.
pub fn follow(d: *ToolDocument) void {
    if (d.views.isOver() or d.isPast()) return d.close();
    if (!d.panel.isSeen()) return;
    if (d.views.follow()) d.panel.changed();
    d.panel.setCount(d.views.count());
    if (d.views.itemName()) |name| if (!std.mem.eql(u8, name, d.name)) d.entitle(name);
}

fn entitle(d: *ToolDocument, name: []const u8) void {
    const new = d.whole(name) catch return;
    {
        d.lock.lock();
        defer d.lock.unlock();
        d.a.free(d.name);
        d.name = new;
    }
    var said: std.heap.ArenaAllocator = .init(d.a);
    defer said.deinit();
    d.panel.setTitle(shortened(said.allocator(), new));
}

fn build(d: *ToolDocument, ui: Ui.View) void {
    d.views.build(ui.with(.{ .spacing = 0 }).column());
}

// `Wraith.ToolDocument`

pub fn drop(d: *ToolDocument) void {
    d.thing.drop();
}

pub fn subject(d: *ToolDocument) W.Subject {
    d.lock.lock();
    defer d.lock.unlock();
    return d.what.what;
}

pub fn close(d: *ToolDocument) void {
    if (!d.isGone()) d.of.closeDocument(d);
}

/// Called by its tool.
pub fn rename(d: *ToolDocument, name: []const u8, to: []const u8) void {
    var value = d.what.what.get() orelse return;
    if (value != .named or d.isGone()) return;
    const a = d.what.arena.allocator();
    value.named.name = .from(a.dupe(u8, name) catch return);
    value.named.title = .from(a.dupe(u8, to) catch return);
    {
        d.lock.lock();
        defer d.lock.unlock();
        d.what.what = .of(value);
    }
    d.views.renamed(value.named.name.slice());
    d.entitle(if (to.len > 0) to else name);
}

pub fn title(d: *ToolDocument) []const u8 {
    d.lock.lock();
    defer d.lock.unlock();
    if (!std.mem.eql(u8, d.said, d.name)) {
        const copy = d.a.dupe(u8, d.name) catch return d.said;
        d.a.free(d.said);
        d.said = copy;
    }
    return d.said;
}

pub fn isGone(d: *ToolDocument) bool {
    return !d.open.load(.acquire);
}

pub fn isUsed(d: *ToolDocument) bool {
    return !d.isGone() and d.panel.isUsed();
}

pub fn focus(d: *ToolDocument) void {
    if (!d.isGone()) d.panel.focus();
}

pub fn hasDetails(d: *ToolDocument) bool {
    return !d.isGone() and d.views.hasDetails();
}

pub fn details(d: *ToolDocument, ui: Ui.View) void {
    if (!d.isGone()) d.views.details(ui);
}

pub fn detailedAsset(d: *ToolDocument) ?W.AssetPart {
    return if (d.isGone()) null else d.views.detailedAsset();
}

const tests = struct {
    test "a long name's shortened between characters" {
        var arena: std.heap.ArenaAllocator = .init(std.testing.allocator);
        defer arena.deinit();
        const a = arena.allocator();
        try std.testing.expectEqualStrings("a.tex", shortened(a, "a.tex"));
        try std.testing.expectEqualStrings("0123456789abcd...uvwxyz.tex", shortened(a, "0123456789abcdefghijklmnopqrstuvwxyz.tex"));
        try std.testing.expectEqualStrings("0123456789abc...uvwxyz.tex", shortened(a, "0123456789abc\u{e9}fghijklmnopqrstuvwxyz.tex"));
    }

    test "an asset's called what reads best" {
        const path: W.AssetId = .{ .kind = .path, .scope = .empty, .text = .from("model/a.tex"), .value = 0 };
        const hash: W.AssetId = .{ .kind = .hash, .scope = .empty, .text = .empty, .value = 0xAB };
        var arena: std.heap.ArenaAllocator = .init(std.testing.allocator);
        defer arena.deinit();
        try std.testing.expectEqualStrings("a.tex", assetName(arena.allocator(), &.{ hash, path }));
        try std.testing.expectEqualStrings("00000000000000AB", assetName(arena.allocator(), &.{hash}));
    }
};

test {
    _ = tests;
}
