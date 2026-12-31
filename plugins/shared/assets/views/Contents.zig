//! What an archive or a set holds: a list, and the picked one's views beside it.

const std = @import("std");
const wraith = @import("wraith");
const units = @import("../../units.zig");
const Facts = @import("../../Facts.zig");
const Items = @import("../Items.zig");
const Of = @import("views.zig").Of;
const Common = @import("../../Common.zig");
const Ui = @import("wraith_ui").Wraith.Ui;
const W = wraith.Wraith;

const Contents = @This();

common: *Common,
page: W.ToolPage,
number: u32,
items: Items,
views: W.ToolViews,

/// The one `views` are of.
viewed: ?u64 = null,

/// For a frame's text.
said: std.heap.ArenaAllocator,

pub fn has(of: Of) bool {
    return of.items.len > 0;
}

pub fn open(v: *Contents, of: Of) !void {
    const s = of.common;
    v.* = .{ .common = s, .page = of.page, .number = of.asset.number, .items = .init(s), .views = .none, .said = .init(s.a) };
    errdefer v.items.deinit();
    try v.items.fill(of.items);
    v.views = s.tool.views();
}

pub fn drop(v: *Contents) void {
    v.views.drop();
    v.items.deinit();
    v.said.deinit();
    v.page.drop();
    v.common.a.destroy(v);
}

pub fn seen(v: *Contents) void {
    if (v.views.table == null) return;
    const id = if (v.items.current()) |one| one.id() else null;
    if (!std.meta.eql(id, v.viewed)) {
        v.viewed = id;
        if (id) |x| v.views.show(.of(.{ .asset = .{ .asset = v.number, .item = .from(x) } }));
    }
    if (v.views.follow()) v.page.changed();
}

pub fn build(v: *Contents, ui: Ui.View, _: Ui.View) void {
    const parts = ui.with(.{ .key = .from("parts") }).sides(0.3);
    v.items.build(parts.with(.{ .key = .from("list"), .spacing = 4 }).column(), .init(v, openItem)) catch return ui.with(.{ .tone = .danger }).text("Out of memory.");
    if (v.views.table != null) v.views.build(parts.with(.{ .key = .from("one"), .spacing = 0 }).column());
}

/// In its own document, by its row's key.
fn openItem(v: *Contents, key: u64) void {
    v.common.tool.openDocument(.of(.{ .asset = .{ .asset = v.number, .item = .from(key -% 1) } }));
}

pub fn hasDetails(v: *Contents) bool {
    return v.items.current() != null;
}

pub fn details(v: *Contents, ui: Ui.View) void {
    const one = v.items.current() orelse return;
    _ = v.said.reset(.retain_capacity);
    const a = v.said.allocator();
    const f: Facts = .init(ui, a, v.common, null);
    f.say("Item", .main, one.name);
    if (one.file_size) |n| f.say("Item's size", .plain, units.size(a, n));
    if (v.views.table != null and v.views.hasDetails()) v.views.details(ui);
}

pub fn detailedAsset(v: *Contents) ?W.AssetPart {
    const one = v.items.current() orelse return null;
    return .{ .asset = v.number, .item = .from(one.id()) };
}
