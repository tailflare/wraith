//! The items in an asset that holds many, like a texture set or an archive: a list to choose from, or one in its own document.

const std = @import("std");
const lib_view = @import("lib_view");
const units = @import("../../units.zig");
const Rows = @import("../Rows.zig");
const Shared = @import("../../Shared.zig");
const Ui = @import("wraith_ui").Wraith.Ui;
const W = @import("wraith").Wraith;
const skry = @import("wraith").skry;

const Items = @This();

const Asking = @TypeOf(@as(W.Assets, undefined).itemsAsync(0));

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
    has_picture: bool = true,
    has_sound: bool = false,
    has_animation: bool = false,

    /// In bytes, if they can be read.
    file_size: ?u64 = null,

    pub fn id(x: Item) u64 {
        return x.key -% 1;
    }

    pub fn text(x: Item, column: usize, a: std.mem.Allocator) []const u8 {
        if (column == 0) return x.name;
        if (x.width != 0) return units.say(a, "{d} x {d}", .{ x.width, x.height });
        return if (x.file_size) |n| units.size(a, n) else "";
    }

    pub fn tone(_: Item, column: usize) Ui.Tone {
        return if (column == 0) .plain else .soft;
    }

    /// In the order they're in by name, and then the biggest.
    pub fn order(x: Item, y: Item, column: usize) std.math.Order {
        if (column == 0) return Rows.words(x.name, y.name);
        const sizes = std.math.order(@as(u64, x.width) * x.height, @as(u64, y.width) * y.height);
        return if (sizes == .eq) std.math.order(x.file_size orelse 0, y.file_size orelse 0) else sizes;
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
    const p = x.shared.api.assets().itemsAsync(x.number);
    if (p.table != null) x.asking = p;
}

/// Call each visible frame. True once its contents are known, with the first one selected.
pub fn follow(x: *Items) bool {
    const got = lib_view.answered(&x.asking) orelse return false;
    x.take(got) catch |err| {
        const why = x.shared.why(err);
        x.problem.set(x.shared.a, if (why.len > 0) why else "Can't read it") catch {};
        return false;
    };
    x.is_known = true;
    return true;
}

fn take(x: *Items, got: anyerror![]const W.AssetItem) !void {
    const all = try got;
    x.any = all.len > 0;
    for (all) |one| {
        if (x.alone) |id| if (one.id != id) continue;
        const size = one.size.get();
        const layers = try x.rows.arena.allocator().alloc(skry.String, one.layers.len);
        for (layers, one.layers.slice()) |*to, l| to.* = .from(try x.rows.text(l.slice()));
        try x.rows.add(.{ .key = one.id +% 1, .name = try x.rows.text(one.name.slice()), .width = if (size) |s| s.width else 0, .height = if (size) |s| s.height else 0, .layers = layers, .has_picture = one.hasPicture, .has_sound = one.hasSound, .has_animation = one.hasAnimation, .file_size = one.fileSize.get() });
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
    ui.with(.{ .key = .from("search") }).search("Search", x.rows.filter.items, .init(&x.rows, @TypeOf(x.rows).setFilter));
    try x.rows.table(ui.with(.{ .key = .from("items") }), "Empty.", opened);
}

const tests = struct {
    test "one's shown by its size, and the rest by name" {
        const a: Item = .{ .key = 1, .name = "B", .width = 8, .height = 4, .layers = &.{} };
        const b: Item = .{ .key = 2, .name = "a", .width = 16, .height = 4, .layers = &.{} };
        try std.testing.expectEqual(0, a.id());
        try std.testing.expectEqual(.gt, a.order(b, 0));
        try std.testing.expectEqual(.lt, a.order(b, 1));
        var arena: std.heap.ArenaAllocator = .init(std.testing.allocator);
        defer arena.deinit();
        try std.testing.expectEqualStrings("8 x 4", a.text(1, arena.allocator()));
        const file: Item = .{ .key = 3, .name = "c", .width = 0, .height = 0, .layers = &.{}, .has_picture = false, .file_size = 12 };
        try std.testing.expectEqualStrings(units.size(arena.allocator(), 12), file.text(1, arena.allocator()));
    }
};

test {
    _ = tests;
}
