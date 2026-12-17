//! Asset use: the game's latest asset requests, including ones that weren't found.

const std = @import("std");
const Shared = @import("../../Shared.zig");
const described = @import("../../Described.zig");
const Finding = @import("Finding.zig");
const ids = @import("ids.zig");
const units = @import("../../units.zig");
const listing = @import("../Rows.zig");
const Ui = @import("wraith_ui").Wraith.Ui;
const wraith = @import("wraith");
const W = wraith.Wraith;
const skry = wraith.skry;
const Allocator = std.mem.Allocator;

const Use = @This();

view: described.Described(Use),
shared: *Shared,
done: listing.Rows(Done),
missing: listing.Rows(Missing),
finding: Finding,

/// Which is shown, of `shows`.
show: u32 = 0,

/// What wasn't there is in Activity too.
all: bool = false,

const shows = [_]skry.String{ .from("Activity"), .from("Not found") };

const none = "Nothing yet. This game needs a plugin that tracks asset use.";

const done_columns = [_]Ui.Column{
    .{ .title = .from("When"), .part = 10, .digits = 7, .@"align" = .right, .sorts = false },
    .{ .title = .from("Did"), .part = 14, .digits = 10, .sorts = false },
    .{ .title = .from("Name"), .part = 26, .digits = 14, .sorts = false },
    .{ .title = .from("Type"), .part = 12, .digits = 6, .sorts = false },
    .{ .title = .from("From"), .part = 12, .digits = 8, .sorts = false },
    .{ .title = .from("Took"), .part = 10, .digits = 7, .@"align" = .right, .sorts = false, .extra = true },
    .{ .title = .from("Thread"), .part = 10, .digits = 6, .@"align" = .right, .sorts = false, .extra = true },
    .{ .title = .from("IDs"), .part = 24, .digits = 16, .sorts = false, .extra = true },
    .{ .title = .from("Source"), .part = 16, .digits = 10, .sorts = false, .extra = true },
    .{ .title = .from("Folder"), .part = 40, .digits = 16, .sorts = false },
};

const Done = struct {
    key: u64,
    d: W.AssetActivity,

    /// Seconds since it was.
    ago: f64,

    fn did(r: Done) []const u8 {
        if (r.d.outcome == .missing) return "not found";
        if (r.d.onlyChecked) return "checked";
        return if (r.d.outcome == .loaded) "loaded" else "requested";
    }

    pub fn text(r: Done, column: usize, a: Allocator) []const u8 {
        const all_ids = r.d.ids.slice();
        return switch (column) {
            0 => units.since(a, r.ago),
            1 => if (r.d.count > 1) units.say(a, "{s} x{d}", .{ r.did(), r.d.count }) else r.did(),
            2 => ids.nameOf(a, all_ids),
            3 => ids.typeOf(r.d.type.slice(), all_ids),
            4 => r.d.from.slice(),
            5 => if (r.d.took > 0) units.time(a, @trunc(r.d.took * std.time.ns_per_s)) else "",
            6 => units.say(a, "{d}", .{r.d.thread}),
            7 => ids.others(a, all_ids),
            8 => r.d.source.slice(),
            else => ids.folderOf(all_ids),
        };
    }

    pub fn tone(r: Done, column: usize) Ui.Tone {
        return switch (column) {
            1 => if (r.d.outcome == .missing) .warning else if (r.d.onlyChecked) .soft else .main,
            2 => .plain,
            3, 4, 5 => .soft,
            else => .quiet,
        };
    }

    /// The newest first, as they're added.
    pub fn order(_: Done, _: Done, _: usize) std.math.Order {
        return .eq;
    }
};

const missing_columns = [_]Ui.Column{
    .{ .title = .from("Name"), .part = 26, .digits = 14 },
    .{ .title = .from("Used"), .part = 10, .digits = 7, .@"align" = .right, .down = true },
    .{ .title = .from("Asks"), .part = 8, .digits = 5, .@"align" = .right, .down = true },
    .{ .title = .from("Checks"), .part = 8, .digits = 6, .@"align" = .right, .down = true },
    .{ .title = .from("Type"), .part = 12, .digits = 6 },
    .{ .title = .from("Folder"), .part = 40, .digits = 16 },
    .{ .title = .from("IDs"), .part = 24, .digits = 16, .extra = true },
    .{ .title = .from("Source"), .part = 16, .digits = 10, .extra = true },
};

const Missing = struct {
    key: u64,
    it: W.Asset,
    ago: f64,

    pub fn text(r: Missing, column: usize, a: Allocator) []const u8 {
        const all_ids = r.it.ids.slice();
        return switch (column) {
            0 => ids.nameOf(a, all_ids),
            1 => units.since(a, r.ago),
            2 => units.count(a, r.it.asks),
            3 => units.count(a, r.it.checks),
            4 => ids.typeOf(r.it.type.slice(), all_ids),
            5 => ids.folderOf(all_ids),
            6 => ids.others(a, all_ids),
            else => r.it.source.slice(),
        };
    }

    pub fn tone(r: Missing, column: usize) Ui.Tone {
        return switch (column) {
            0 => .plain,
            2 => if (r.it.asks == 0) .quiet else .warning,
            3 => if (r.it.checks == 0) .quiet else .soft,
            4 => .soft,
            else => .quiet,
        };
    }

    pub fn order(a: Missing, b: Missing, column: usize) std.math.Order {
        const x = a.it.ids.slice();
        const y = b.it.ids.slice();
        return switch (column) {
            0, 6 => ids.order(x, y),
            // The last used first
            1 => std.math.order(b.ago, a.ago),
            2 => std.math.order(a.it.asks, b.it.asks),
            3 => std.math.order(a.it.checks, b.it.checks),
            4 => listing.words(ids.typeOf(a.it.type.slice(), x), ids.typeOf(b.it.type.slice(), y)),
            5 => listing.words(ids.folderOf(x), ids.folderOf(y)),
            else => listing.words(a.it.source.slice(), b.it.source.slice()),
        };
    }
};

pub fn open(p: *Use, shared: *Shared) void {
    p.* = .{
        .view = undefined,
        .shared = shared,
        .done = .init(shared.a, shared.api.clipboard(), &done_columns, null),
        .missing = .init(shared.a, shared.api.clipboard(), &missing_columns, .{ .column = 1, .down = true }),
        .finding = .init(shared.a, shared.api),
    };
    p.view.open(shared, p, .{ .key = .from("asset_use"), .title = .from("Asset use"), .icon = .from("image") });
}

pub fn close(p: *Use) void {
    p.view.close();
    p.done.deinit();
    p.missing.deinit();
    p.finding.deinit();
}

/// Only shows uses of this one, or ones with the same name.
pub fn goTo(p: *Use, number: u32) void {
    const all = p.shared.api.assets().get(.from(&[_]u32{number})).slice();
    if (all.len == 0) return;
    var buf: [32]u8 = undefined;
    var fixed: std.heap.FixedBufferAllocator = .init(&buf);
    p.show = 0;
    p.all = true;
    p.done.setFilter(.from(ids.nameOf(fixed.allocator(), all[0].ids.slice())));
    p.view.changed();
}

pub fn build(p: *Use, a: Allocator, ui: Ui.View) !void {
    ui.live(described.often, .init(p, list));
    const corner = ui.corner();
    if (p.show == 0) corner.with(.{ .tip = .from("Include missing assets") }).toggle(.from("Not found"), p.all, .init(p, setAll));
    corner.with(.{ .key = .from("show"), .width = 90 }).choice(.empty, .from(@as([]const skry.String, &shows)), p.show, .init(p, setShow));
    if (p.show == 1) {
        p.missing.search(corner);
        p.missing.copying(ui, p.shared.keys.panel.now.copy);
        if (p.missing.picked()) |one| try ids.copies(a, ui, p.shared, one.it.ids.slice());
        return;
    }
    p.done.search(corner);
    p.done.copying(ui, p.shared.keys.panel.now.copy);
    const one = p.done.picked();
    if (one) |x| try ids.copies(a, ui, p.shared, x.d.ids.slice());
    ui.line();
    ui.with(.{ .enabled = one != null and one.?.d.outcome != .missing }).command(.from("Show in Explore"), .empty, .init(p, showIt));
}

fn list(p: *Use, ui: Ui.View) void {
    if (p.show == 0) {
        p.done.restart();
        p.takeDone() catch {};
        p.view.count(null);
        return p.done.table(ui.with(.{ .key = .from("activity") }).column(), none, .none) catch {};
    }
    _ = p.finding.follow(p.shared.api.time().real(), .{ .show = .missing });
    p.missing.restart();
    p.takeMissing() catch {};
    p.view.count(p.missing.all.items.len);
    p.missing.table(ui.with(.{ .key = .from("missing") }).column(), if (p.finding.asking == null) "None." else "Looking...", .none) catch {};
}

fn setAll(p: *Use, on: bool) void {
    p.all = on;
}

fn setShow(p: *Use, to: u32) void {
    p.show = to;
}

fn showIt(p: *Use) void {
    const one = p.done.picked() orelse return;
    p.shared.asset = .{ .number = one.d.asset, .in = .browser };
}

/// Their text stays as long as Wraith does.
fn takeDone(p: *Use) !void {
    const now = p.shared.api.time().real();
    const all = p.shared.api.assets().activity().slice();
    for (0..all.len) |back| {
        const d = all[all.len - 1 - back];
        if (d.outcome == .missing and !p.all) continue;
        try p.done.add(.{ .key = d.number, .d = d, .ago = now - d.time });
    }
}

fn takeMissing(p: *Use) !void {
    const now = p.shared.api.time().real();
    for (p.shared.api.assets().get(.from(p.finding.numbers.items)).slice()) |one| try p.missing.add(.{ .key = one.number, .it = one, .ago = now - one.lastUsed });
}
