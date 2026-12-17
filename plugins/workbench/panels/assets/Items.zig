//! The items in an asset that holds many, like a texture set: a list to choose from, or one in its own document.

const std = @import("std");
const lib_view = @import("lib_view");
const rt = @import("skry_rt_zig");
const units = @import("../../units.zig");
const Rows = @import("../Rows.zig");
const Shared = @import("../../Shared.zig");
const Ui = @import("wraith_ui").Wraith.Ui;
const W = @import("wraith").Wraith;
const skry = @import("wraith").skry;

const Items = @This();

const io = std.Io.Threaded.global_single_threaded.io();
const Asking = @TypeOf(@as(W.Assets, undefined).items(0));

shared: *Shared,
number: u32 = 0,
rows: Rows.Rows(Item),
asking: ?Asking = null,

/// The only one to show, for its own document.
alone: ?u64 = null,

/// The handler has answered, and whether it has a list.
is_known: bool = false,
any: bool = false,

/// Why its contents can't be read, or empty.
problem: lib_view.Text = .{},

pub const Item = struct {
    /// Its id plus 1, as 0 means none.
    key: u64,
    name: []const u8,
    width: u32,
    height: u32,
    layers: []const skry.String,

    pub fn id(x: Item) u64 {
        return x.key -% 1;
    }

    pub fn text(x: Item, column: usize, a: std.mem.Allocator) []const u8 {
        if (column == 0) return x.name;
        return if (x.width == 0) "" else units.say(a, "{d} x {d}", .{ x.width, x.height });
    }

    pub fn tone(_: Item, column: usize) Ui.Tone {
        return if (column == 0) .plain else .soft;
    }

    /// In the order they're in by name, and then the biggest.
    pub fn order(x: Item, y: Item, column: usize) std.math.Order {
        return if (column == 0) Rows.words(x.name, y.name) else std.math.order(@as(u64, x.width) * x.height, @as(u64, y.width) * y.height);
    }

    /// The name is cut short if it doesn't fit.
    pub fn tip(x: Item, column: usize, _: std.mem.Allocator) []const u8 {
        return if (column == 0) x.name else "";
    }
};

const columns = [_]Ui.Column{
    .{ .title = .from("Name"), .part = 60, .digits = 10 },
    .{ .title = .from("Size"), .part = 40, .digits = 11, .@"align" = .right, .down = true },
};

pub fn init(shared: *Shared) Items {
    return .{ .shared = shared, .rows = .init(shared.a, shared.api.clipboard(), &columns, .{ .column = 0 }) };
}

pub fn deinit(x: *Items) void {
    x.forget();
    x.rows.deinit();
    x.problem.deinit();
}

fn forget(x: *Items) void {
    if (x.asking) |p| p.drop();
    x.asking = null;
    x.is_known = false;
    x.any = false;
    x.problem.clear();
    x.rows.restart();
}

/// Asks for the contents, if something handles it.
pub fn show(x: *Items, number: u32, alone: ?u64) void {
    x.number = number;
    x.alone = alone;
    x.again();
}

pub fn again(x: *Items) void {
    x.forget();
    const p = x.shared.api.assets().items(x.number);
    if (p.table != null) x.asking = p;
}

/// Call each visible frame. True once its contents are known, with the first one selected.
pub fn follow(x: *Items) bool {
    const p = x.asking orelse return false;
    if (!p.settled()) return false;
    x.asking = null;
    x.take(p) catch |err| {
        const why = x.shared.why(err);
        x.problem.set(x.shared.a, if (why.len > 0) why else "Can't read it") catch {};
        return false;
    };
    x.is_known = true;
    return true;
}

fn take(x: *Items, p: Asking) !void {
    const all = (try (try rt.await(io, p)).get()).slice();
    x.any = all.len > 0;
    for (all) |one| {
        if (x.alone) |id| if (one.id != id) continue;
        const size = one.size.get();
        const layers = try x.rows.arena.allocator().alloc(skry.String, one.layers.len);
        for (layers, one.layers.slice()) |*to, l| to.* = .from(try x.rows.text(l.slice()));
        try x.rows.add(.{ .key = one.id +% 1, .name = try x.rows.text(one.name.slice()), .width = if (size) |s| s.width else 0, .height = if (size) |s| s.height else 0, .layers = layers });
    }
    if (x.any and x.rows.all.items.len == 0) return error.NotFound;
    try x.rows.arrangeNow();
    if (x.rows.shown.items.len > 0) x.rows.pick(x.rows.shown.items[0].key);
}

/// The selected one, even if it's filtered out. Valid until the next call.
pub fn current(x: *const Items) ?Item {
    for (x.rows.all.items) |one| if (x.rows.picks.contains(one.key)) return one;
    return null;
}

pub fn isListed(x: *const Items) bool {
    return x.any and x.alone == null;
}

pub fn build(x: *Items, ui: Ui.View, opened: Rows.Opened) !void {
    ui.with(.{ .key = .from("search") }).search(.from("Search"), .from(x.rows.filter.items), .init(&x.rows, @TypeOf(x.rows).setFilter));
    try x.rows.table(ui.with(.{ .key = .from("items") }), "Empty.", opened);
}

test "one's shown by its size, and the rest by name" {
    const a: Item = .{ .key = 1, .name = "B", .width = 8, .height = 4, .layers = &.{} };
    const b: Item = .{ .key = 2, .name = "a", .width = 16, .height = 4, .layers = &.{} };
    try std.testing.expectEqual(0, a.id());
    try std.testing.expectEqual(.gt, a.order(b, 0));
    try std.testing.expectEqual(.lt, a.order(b, 1));
    var arena: std.heap.ArenaAllocator = .init(std.testing.allocator);
    defer arena.deinit();
    try std.testing.expectEqualStrings("8 x 4", a.text(1, arena.allocator()));
}
