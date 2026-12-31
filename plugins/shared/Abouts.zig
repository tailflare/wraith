//! A tool's open documents about something, and the panels plugins added to it, for Details and what lists them. The tool's thread.

const std = @import("std");
const ids = @import("assets/ids.zig");
const units = @import("units.zig");
const CameraViews = @import("camera/Views.zig");
const Common = @import("Common.zig");
const Details = @import("Details.zig");
const Facts = @import("Facts.zig");
const Page = @import("Page.zig");
const Text = @import("lib_view").Text;
const Ui = @import("wraith_ui").Wraith.Ui;
const W = @import("wraith").Wraith;

const Abouts = @This();

common: *Common,
details: *Details,
all: std.ArrayList(*About) = .empty,

/// Has Details show the selection, for documents about what's in the scene that say nothing themselves.
picked: Picked,

/// Where an asset's shown in a list of them, in a tool with one.
lists: ?Lists = null,

pub const Picked = struct { ctx: *anyopaque, show: *const fn (ctx: *anyopaque) void };

pub const Lists = struct {
    ctx: *anyopaque,

    /// `asset` is a `W.Asset.number`.
    func: *const fn (ctx: *anyopaque, asset: u32) void,
};

pub fn close(x: *Abouts) void {
    for (x.all.items) |one| one.free();
    x.all.deinit(x.common.a);
}

/// It's just opened.
pub fn add(x: *Abouts, document: W.ToolDocument) void {
    const subject = document.subject().get();
    const icon = if (subject != null and subject.? == .named) subject.?.named.icon.slice() else "";
    x.tryAdd(document.asToolPart(), document, icon) catch document.drop();
}

/// A plugin's added it.
pub fn addPanel(x: *Abouts, panel: W.ToolPart) void {
    x.tryAdd(panel, .none, "") catch panel.drop();
}

fn tryAdd(x: *Abouts, part: W.ToolPart, document: W.ToolDocument, icon: []const u8) error{OutOfMemory}!void {
    const a = x.common.a;
    try x.all.ensureUnusedCapacity(a, 1);
    const one = try a.create(About);
    one.* = .{ .of = x, .part = part, .document = document, .page = .{ .about = part, .key = "about", .title = "", .icon = icon, .document = document.table != null } };
    one.follow();
    x.all.appendAssumeCapacity(one);
}

/// Each frame.
pub fn follow(x: *Abouts) void {
    var i: usize = 0;
    while (i < x.all.items.len) {
        const one = x.all.items[i];
        if (!one.part.isGone()) {
            one.follow();
            i += 1;
            continue;
        }
        _ = x.all.orderedRemove(i);
        one.free();
    }
}

pub const About = struct {
    of: *Abouts,
    part: W.ToolPart,

    /// `part`, or none for a panel.
    document: W.ToolDocument,

    page: Page,
    title: Text = .{},

    fn free(x: *About) void {
        x.of.details.gone(x);
        x.part.drop();
        x.title.deinit();
        x.of.common.a.destroy(x);
    }

    fn follow(x: *About) void {
        const title = x.part.title();
        if (!std.mem.eql(u8, title, x.title.get())) x.title.set(x.of.common.a, title) catch {};
        x.page.title = x.title.get();
        if (!x.part.isUsed()) return;
        const has = x.part.hasDetails();
        if (x.document.table == null and !has and x.part.detailedAsset() == null) return x.of.details.gone(x);
        if (!has and x.isInScene()) return x.of.picked.show(x.of.picked.ctx);
        x.of.details.show(.{ .ctx = x, .page = &x.page, .build = describe, .commands = commands });
    }

    /// About an entity, or the game's view.
    fn isInScene(x: *const About) bool {
        if (x.document.table == null) return false;
        const subject = x.document.subject();
        return CameraViews.isOf(subject) or (subject.get() orelse return false) == .entity;
    }

    /// What it's about, if that's an asset.
    fn asset(x: *const About) ?W.AssetPart {
        if (x.document.table == null) return null;
        const subject = x.document.subject().get() orelse return null;
        return if (subject == .asset) subject.asset else null;
    }

    fn describe(ctx: *anyopaque, a: std.mem.Allocator, ui: Ui.View) !void {
        const x: *About = @ptrCast(@alignCast(ctx));
        const has = x.part.hasDetails();
        const name = try a.dupe(u8, x.title.get());
        const part = x.part.detailedAsset() orelse x.asset();
        const all = if (part) |one| x.of.common.api.assets().get(&[_]u32{one.asset}) else &.{};
        // A view of something else says itself what it picks
        if (all.len > 0 and (x.asset() != null or !has)) x.top(a, ui, all[0], name) else if (!has) _ = ui.with(.{ .key = .from("name") }).subject(name);
        if (has) x.part.details(ui);
        if (all.len == 0) return;
        const of: W.Detailed = .of(.{ .asset = part.? });
        const tabs = &x.of.details.asset_tabs;
        _ = try tabs.put(ui, of, &.{.from("File")});
        tabs.sections(ui, of);
    }

    fn top(x: *const About, a: std.mem.Allocator, ui: Ui.View, one: W.Asset, title: []const u8) void {
        const f: Facts = .init(ui, a, x.of.common, null);
        const all = one.ids.slice();
        const item = if (x.asset()) |of| of.item.get() != null else false;
        const name = if (x.document.table != null) title else ids.nameOf(a, all);
        _ = f.heading(if (item) units.say(a, "In {s}, from {s}", .{ ids.nameOf(a, all), one.plugin.slice() }) else units.say(a, "From {s}", .{one.plugin.slice()}), name);
        for (all) |id| f.say(ids.kindName(id.kind), .plain, ids.scoped(a, id));
        f.say("Type", .soft, ids.typeOf(one.type.slice(), all));
        if (one.size.get()) |n| f.say(if (item) "Whole size" else "Size", .plain, units.size(a, n));
    }

    fn commands(ctx: *anyopaque, _: std.mem.Allocator, ui: Ui.View) !void {
        const x: *About = @ptrCast(@alignCast(ctx));
        if (x.of.lists != null and x.asset() != null) ui.command("Show in Assets", &.{}, .init(x, browse));
    }

    fn browse(x: *About) void {
        const one = x.asset() orelse return;
        if (x.of.lists) |lists| lists.func(lists.ctx, one.asset);
    }
};
