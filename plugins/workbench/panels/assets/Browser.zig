//! Assets: every game asset its plugins list, by folder. Unnamed ones are grouped by source. Details shows the selected one, and plays it.

const std = @import("std");
const lib_view = @import("lib_view");
const described = @import("../../Described.zig");
const Facts = @import("plugins_shared").Facts;
const Shared = @import("../../Shared.zig");
const Finding = @import("Finding.zig");
const Heard = @import("Heard.zig");
const Types = @import("Types.zig");
const ids = @import("plugins_shared").ids;
const units = @import("plugins_shared").units;
const keyOf = @import("plugins_shared").Rows.keyOf;
const Ui = @import("wraith_ui").Wraith.Ui;
const wraith = @import("wraith");
const W = wraith.Wraith;
const skry = wraith.skry;

const Browser = @This();

view: described.Described(Browser),
shared: *Shared,

/// In any of their ids, types or where they're from.
search: lib_view.Text = .{},

/// Which are shown, of `shows`, and of which types.
show: u32 = 0,
types: Types,

// The folders, from when `changes` was read
arena: std.heap.ArenaAllocator,
folders: lib_view.Tree(Folder),
opened: std.hash_map.Auto(u64, void) = .empty,
changes: ?u32 = null,

/// A plugin is working on something, so there may be more to come.
is_listing: bool = false,

made: f64 = 0,

/// The folder whose assets are listed. Its text lasts as long as Wraith does.
in: Folder = everything,

/// Select `in` and scroll to it.
shows_folder: bool = true,

// Its assets, and the selected ones
finding: Finding,
keys: std.ArrayList(u64) = .empty,
sort: Ui.Sort = .{ .column = 0 },
picks: std.ArrayList(u64) = .empty,

/// The sounds in the one Details shows.
heard: Heard,

/// The one to pick and scroll to, once it's found.
reveal: ?u32 = null,
shows_asset: ?u64 = null,

/// `Explore.changes` when it was last built.
controls: u32 = 0,

/// What its commands were last built for.
offered: Offered = .{},

/// What a row says, while it's built.
said: std.heap.ArenaAllocator,

/// The most of the panel the folders take, until it's resized.
const usual_part = 0.4;

const shows = [_]skry.String{ .from("All"), .from("Used"), .from("Loaded") };
const shown = [_]W.AssetShow{ .there, .used, .loaded };

/// Seconds between copies of the folders.
const every = 0.5;

const Folder = struct {
    path: []const u8 = "",
    name: []const u8 = "",
    unnamed: bool = false,

    /// How many are in it, if that's known.
    count: ?u32 = null,

    fn key(f: Folder) u64 {
        return keyOf(.{ f.path, f.unnamed });
    }
};

const everything: Folder = .{ .name = "Everything" };

const columns = [_]Ui.Column{
    .{ .title = .from("Name"), .part = 40, .digits = 14 },
    .{ .title = .from("Type"), .part = 10, .digits = 4 },
    .{ .title = .from("Size"), .part = 12, .digits = 9, .@"align" = .right, .down = true },
    .{ .title = .from("Used"), .part = 10, .digits = 6, .@"align" = .right, .down = true },
    .{ .title = .from("From"), .part = 12, .digits = 7, .extra = true },
    .{ .title = .from("Asks"), .part = 8, .digits = 5, .@"align" = .right, .down = true, .extra = true },
    .{ .title = .from("Folder"), .part = 40, .digits = 14, .sorts = false, .extra = true },
    .{ .title = .from("Named"), .part = 14, .digits = 10, .sorts = false, .extra = true },
};

const sorts = [_]W.AssetSort{ .name, .type, .size, .lastUsed, .from, .asks, .name };

pub fn open(p: *Browser, shared: *Shared) void {
    const a = shared.a;
    p.* = .{
        .view = undefined,
        .shared = shared,
        .arena = .init(a),
        .folders = .init(a),
        .finding = .init(a, shared.api),
        .types = .init(shared),
        .heard = .init(shared),
        .said = .init(a),
    };
    p.view.open(shared, p, .{ .key = .from("assets"), .title = .from("Assets"), .icon = .from("images") });
}

pub fn close(p: *Browser) void {
    const a = p.shared.a;
    p.view.close();
    p.heard.deinit();
    p.search.deinit();
    p.types.deinit();
    p.arena.deinit();
    p.folders.deinit();
    p.opened.deinit(a);
    p.finding.deinit();
    p.keys.deinit(a);
    p.picks.deinit(a);
    p.said.deinit();
}

/// Picks it, with nothing left out.
pub fn goTo(p: *Browser, number: u32) void {
    p.search.clear();
    p.show = 0;
    p.in = everything;
    p.shows_folder = true;
    p.shows_asset = null;
    p.setPicks(&[_]u64{keyFor(number)});
    _ = p.said.reset(.retain_capacity);
    if (p.get(keyFor(number))) |x| if (std.ascii.allocLowerString(p.said.allocator(), ids.typeOf(x.type.slice(), x.ids.slice()))) |t| p.turnType(t, true) else |_| {};
    p.reveal = number;
    p.finding.again();
    p.view.changed();
    p.showDetails();
}

fn showDetails(p: *Browser) void {
    p.shared.details.show(.{ .ctx = p, .page = &p.view.page, .build = describe, .commands = commands });
}

/// A row's key for one, as 0 means none.
fn keyFor(number: u32) u64 {
    return @as(u64, number) + 1;
}

// Building

pub fn used(p: *Browser) void {
    if (p.picks.items.len > 0) p.showDetails();
}

pub fn seen(p: *Browser) void {
    const now = p.shared.api.time().real();
    p.makeFolders(now) catch {
        p.changes = null;
    };
    const controls = p.shared.explore.changes.load(.acquire);
    if (controls != p.controls) p.view.changed();
    p.controls = controls;
    if (p.folders.len() == 0) return;
    const is_listing = p.shared.api.tasks().allProgress().len > 0;
    if (is_listing != p.is_listing) p.view.changed();
    p.is_listing = is_listing;
    const is_new = p.finding.follow(now, .{
        .show = shown[@min(p.show, shown.len - 1)],
        .folder = .from(p.in.path),
        .isUnnamed = p.in.unnamed,
        .text = .from(p.search.get()),
        .sort = sorts[p.sort.column],
        .isDown = p.sort.down,
        .without = p.types.without(),
    });
    if (is_new) p.take() catch {};
    const is_late = p.keys.items.len > 0 and p.finding.isLate(now);
    if (is_late) p.keys.clearRetainingCapacity();
    p.view.count(if (p.finding.isLate(now)) null else p.keys.items.len);
    const offered = p.offeredNow();
    if (is_new or is_late or !std.meta.eql(offered, p.offered)) p.view.changed();
    p.offered = offered;
}

/// Updates them if they changed and it's been a while.
fn makeFolders(p: *Browser, now: f64) !void {
    const changes = p.shared.api.assets().changes();
    if (p.changes == changes or (p.changes != null and now - p.made < every)) return;
    const had = p.folders.len();
    p.changes = changes;
    p.made = now;
    try p.types.take();
    p.folders.cut(0);
    _ = p.arena.reset(.retain_capacity);
    defer if (had + p.folders.len() > 0) p.view.changed();
    try p.addFolder(everything, .{});
    try p.addIn("", 0);
    const unnamed = try p.foldersIn("", true);
    if (unnamed.len > 0) {
        var count: u32 = 0;
        for (unnamed) |f| count += f.count;
        const all: Folder = .{ .name = "Unnamed", .unnamed = true, .count = count };
        const is_open = p.opened.contains(all.key());
        try p.addFolder(all, .{ .folds = true, .open = is_open });
        if (is_open) for (unnamed) |f| try p.addFolder(.{ .path = f.path.slice(), .name = if (f.name.len > 0) f.name.slice() else "Somewhere", .unnamed = true, .count = f.count }, .{ .depth = 1 });
    }
    // There's nothing to show at all
    if (p.folders.len() == 1 and p.finding.numbers.items.len == 0 and p.types.all.len == 0) {
        p.folders.cut(0);
        p.changes = null;
    }
}

/// Copied, as the next call's answer can take its place.
fn foldersIn(p: *Browser, path: []const u8, unnamed: bool) ![]const W.AssetFolder {
    return p.arena.allocator().dupe(W.AssetFolder, p.shared.api.assets().folders(path, unnamed, p.types.without().slice()));
}

fn addIn(p: *Browser, path: []const u8, depth: u32) !void {
    for (try p.foldersIn(path, false)) |f| {
        const one: Folder = .{ .path = f.path.slice(), .name = f.name.slice(), .count = f.count };
        const is_open = p.opened.contains(one.key());
        try p.addFolder(one, .{ .depth = depth, .folds = f.hasFolders, .open = is_open });
        if (is_open) try p.addIn(one.path, depth + 1);
    }
}

fn addFolder(p: *Browser, f: Folder, shape: Ui.Shape) !void {
    try p.folders.add(f, f.key(), shape);
}

fn take(p: *Browser) !void {
    const all = p.finding.numbers.items;
    try p.keys.ensureTotalCapacity(p.shared.a, all.len);
    p.keys.clearRetainingCapacity();
    for (all) |n| p.keys.appendAssumeCapacity(keyFor(n));
    if (p.reveal) |n| p.shows_asset = keyFor(n);
    p.reveal = null;
}

pub fn build(p: *Browser, a: std.mem.Allocator, ui_: Ui.View) !void {
    const ui = ui_.with(.{ .spacing = 0 }).column();
    const top = ui.toolbar();
    top.with(.{ .grow = 1 }).search("Search", p.search.get(), .init(p, setSearch));
    top.with(.{ .width = 74 }).choice("", &shows, p.show, .init(p, setShow));
    if (p.types.all.len > 0) try p.types.put(a, top, p);
    p.shared.explore.put(ui);
    if (p.folders.len() == 0) return ui.with(.{ .padding = 8 }).column().with(.{ .tone = .quiet }).text("No assets. This game needs a plugin that lists them.");

    const parts = ui.split(usual_part);
    const t = parts.with(.{ .size = .small }).tableOf(&[_]Ui.Column{.{ .sorts = false }}, @as([]const u64, p.folders.keys.items), .init(p, folderRow));
    t.tree(@as([]const Ui.Shape, p.folders.shapes.items));
    t.picked(.init(p, setFolder));
    t.opened(.init(p, fold));
    t.folded(.init(p, setFolded));
    if (p.shows_folder) t.show(&[_]u64{p.in.key()});
    // Their details change as they're used
    parts.live(described.often, .init(p, assets));

    if (p.current()) |x| try ids.copies(a, ui_, &p.shared.common, x.ids.slice());
    ui_.line();
    try O.inView(p, a, ui_, &offers(p.offeredNow()));
}

fn folderRow(p: *Browser, in: Ui.View, i: u64) void {
    const f = p.folders.at(i) orelse return;
    const ui = in.with(.{ .grow = 1, .spacing = 8 }).row();
    ui.with(.{ .grow = 1, .cut = true }).text(f.name);
    _ = p.said.reset(.retain_capacity);
    if (f.count) |n| ui.with(.{ .tone = .quiet }).text(units.count(p.said.allocator(), n));
}

fn assets(p: *Browser, ui: Ui.View) void {
    const t = ui.with(.{ .size = .small }).tableOf(@as([]const Ui.Column, &columns), @as([]const u64, p.keys.items), .init(p, assetRow));
    t.sorted(p.sort, .init(p, setSort));
    t.picked(.init(p, picked));
    t.opened(.init(p, openOne));
    t.empty(if (p.finding.isFinding()) "Looking..." else if (p.is_listing) "None yet." else if (p.search.get().len > 0) "No matches." else if (p.show == 1) "The game hasn't used any of these yet." else if (p.show == 2) "The game has none of these loaded." else "Empty.");
    if (p.shows_asset) |key| t.show(&[_]u64{key});
}

fn assetRow(p: *Browser, ui: Ui.View, i: u64) void {
    if (i >= p.keys.items.len) return;
    const x = p.get(p.keys.items[@intCast(i)]) orelse return;
    _ = p.said.reset(.retain_capacity);
    const a = p.said.allocator();
    const all = x.ids.slice();
    const asked: Ui.Tone = if (x.asks > 0) .soft else .quiet;
    ui.with(.{ .tone = if (ids.hasName(all)) .plain else .soft }).text(ids.fullNameOf(a, all));
    ui.with(.{ .tone = .soft }).text(ids.typeOf(x.type.slice(), all));
    ui.with(.{ .tone = .soft }).text(if (x.size.get()) |n| units.size(a, n) else "");
    ui.with(.{ .tone = if (x.asks > 0) .main else .quiet }).text(if (x.lastUsed > 0) units.since(a, p.shared.api.time().real() - x.lastUsed) else "");
    ui.with(.{ .tone = .quiet }).text(x.from.slice());
    ui.with(.{ .tone = asked }).text(units.count(a, x.asks));
    ui.with(.{ .tone = .quiet }).text(ids.folderOf(all));
    ui.with(.{ .tone = .quiet }).text(switch (x.naming) {
        .listed => "listed",
        .used => "this session",
        .saved => "earlier session",
        else => "",
    });
}

/// The current one. Valid until the second next call.
fn get(p: *const Browser, key: u64) ?W.Asset {
    const all = p.shared.api.assets().get(&[_]u32{@intCast(key - 1)});
    return if (all.len > 0) all[0] else null;
}

/// The last selected one, from `get`.
fn current(p: *const Browser) ?W.Asset {
    return p.get(p.picks.getLastOrNull() orelse return null);
}

fn of(ctx: *anyopaque) *Browser {
    return @ptrCast(@alignCast(ctx));
}

fn describe(ctx: *anyopaque, a: std.mem.Allocator, ui: Ui.View) !void {
    const p = of(ctx);
    const x = p.current() orelse return ui.with(.{ .tone = .quiet }).text("Select an asset to see more.");
    const all = x.ids.slice();
    const f: Facts = .init(ui, a, &p.shared.common, null);
    const top = f.heading(units.say(a, "{s}, from {s}", .{ kindOf(x.kind), x.plugin.slice() }), ids.nameOf(a, all));
    if (x.isReadable) top.with(.{ .key = .from("open"), .size = .small }).button("Open", try lib_view.handlers.press(a, openIt, .{ p, x.number }));
    top.with(.{ .key = .from("activity"), .icon = .from("activity"), .tone = .quiet, .enabled = x.asks + x.checks > 0, .tip = .from("Show when the game used it") }).button("", try lib_view.handlers.press(a, showActivity, .{ p, x.number }));
    if (!ids.hasName(all)) f.note(.quiet, "The game's archives don't include its name. Wraith learns it when the game uses it.");
    if (x.hasSound) try p.heard.build(a, f, &x);
    for (all) |id| f.say(ids.kindName(id.kind), .plain, ids.scoped(a, id));
    switch (x.naming) {
        .listed => f.say("Named", .soft, "from the plugin's list"),
        .used => f.say("Named", .soft, "from this session"),
        .saved => f.say("Named", .soft, "from an earlier session"),
        else => {},
    }
    f.say("Type", .soft, ids.typeOf(x.type.slice(), all));
    f.say("Size", .soft, if (x.size.get()) |n| units.say(a, "{s} ({s} bytes)", .{ units.size(a, n), units.count(a, n) }) else "");
    f.say("From", .soft, x.from.slice());
    f.say("Used", .soft, if (x.lastUsed > 0) units.say(a, "{s} ago", .{units.since(a, p.shared.api.time().real() - x.lastUsed)}) else "not yet");
    if (x.asks > 0) f.say("Requested", .soft, units.count(a, x.asks));
    if (x.loads > 0) f.say("Loaded", .soft, if (x.isLoaded) units.say(a, "{s}, and in memory now", .{units.count(a, x.loads)}) else units.count(a, x.loads));
    if (x.misses > 0) f.say("Not found", .warning, units.count(a, x.misses));
    if (x.checks > 0) f.say("Checked", .soft, units.count(a, x.checks));
    const part: W.Detailed = .of(.{ .asset = .{ .asset = x.number, .item = .from(if (x.hasSound) try p.heard.item(a) else null) } });
    _ = try p.shared.details.asset_tabs.put(ui, part, &.{.from("File")});
    p.shared.details.asset_tabs.sections(ui, part);
}

fn showActivity(p: *Browser, number: u32) void {
    p.shared.asset = .{ .number = number, .in = .use };
}

/// By its row's key.
fn openOne(p: *Browser, key: u64) void {
    p.openIt(@intCast(key - 1));
}

fn openIt(p: *Browser, number: u32) void {
    p.shared.asset = .{ .number = number, .in = .opened };
}

fn kindOf(kind: W.AssetKind) []const u8 {
    return switch (kind) {
        .file => "File",
        .container => "Archive",
        .object => "Object",
        .scene => "Scene",
        else => "Asset",
    };
}

// Actions

fn setSearch(p: *Browser, text: []const u8) void {
    p.search.set(p.shared.a, text) catch return;
    p.finding.again();
}

fn setShow(p: *Browser, to: u32) void {
    p.show = to;
    p.finding.again();
}

pub fn turnType(p: *Browser, name: []const u8, on: bool) void {
    p.types.turn(name, on) catch {};
    p.turnedSome();
}

pub fn turnAllTypes(p: *Browser, on: bool) void {
    p.types.turnAll(on) catch {};
    p.turnedSome();
}

pub fn resetTypes(p: *Browser) void {
    p.types.reset();
    p.turnedSome();
}

/// The folders only count enabled types.
fn turnedSome(p: *Browser) void {
    p.changes = null;
    p.finding.again();
}

pub fn setTypeSearch(p: *Browser, text: []const u8) void {
    p.types.search.set(p.shared.a, text) catch {};
}

fn setSort(p: *Browser, to: Ui.Sort) void {
    p.sort = to;
    p.finding.again();
}

fn setFolder(p: *Browser, all: []const u64) void {
    p.shows_folder = false;
    if (all.len == 0) return;
    const key = all[@intCast(all.len - 1)];
    if (key == p.in.key()) return;
    p.in = (p.folders.find(key) orelse return).*;
    p.finding.again();
}

fn setFolded(p: *Browser, key: u64, _: bool) void {
    p.fold(key);
}

fn fold(p: *Browser, key: u64) void {
    if (!p.folders.folds(key)) return;
    if (!p.opened.remove(key)) p.opened.put(p.shared.a, key, {}) catch return;
    p.changes = null;
}

fn picked(p: *Browser, all: []const u64) void {
    p.shows_asset = null;
    p.setPicks(all);
}

fn setPicks(p: *Browser, all: []const u64) void {
    p.picks.clearRetainingCapacity();
    p.picks.appendSlice(p.shared.a, all) catch {};
    p.heard.keep(if (p.picks.getLastOrNull()) |key| @intCast(key - 1) else null);
}

const Does = enum { open, activity, forget, forget_all };
const O = @import("plugins_shared").offers.Offers(Browser, Does, do);

/// Commands for the selection.
const Offered = struct { key: u64 = 0, readable: bool = false, used: bool = false, known: bool = false, several: bool = false };

fn offeredNow(p: *const Browser) Offered {
    const x = p.current() orelse return .{};
    return .{
        .key = keyFor(x.number),
        .readable = x.isReadable,
        .used = x.asks + x.checks > 0,
        .known = (x.naming == .used or x.naming == .saved) and x.ids.len > 0 and !ids.hasName(x.ids.slice()[0..1]),
        .several = p.picks.items.len > 1,
    };
}

fn offers(now: Offered) [5]O.Offer {
    return .{
        .{ .does = .open, .label = "Open", .enabled = now.readable, .tip = if (now.readable) "Contents" else "The plugin can't read it" },
        .{ .does = .activity, .label = "Show activity", .enabled = now.used, .tip = "Show when the game used it" },
        .line,
        .{ .does = .forget, .label = if (now.several) "Forget names" else "Forget name", .enabled = now.known or now.several, .tip = "It comes back when the game uses it again" },
        .{ .does = .forget_all, .label = "Forget all names", .danger = true, .tip = "Clears every learned name. They come back as the game uses them" },
    };
}

fn do(p: *Browser, what: Does) void {
    switch (what) {
        .open => if (p.current()) |x| p.openIt(x.number),
        .activity => if (p.current()) |x| {
            p.shared.asset = .{ .number = x.number, .in = .use };
        },
        .forget => p.forget(),
        .forget_all => p.shared.api.assets().forgetAllNames(),
    }
}

/// For Details, while it shows the selected one.
fn commands(ctx: *anyopaque, a: std.mem.Allocator, ui: Ui.View) !void {
    const p = of(ctx);
    if (p.current()) |x| try ids.copies(a, ui, &p.shared.common, x.ids.slice());
    ui.line();
    try O.inView(p, a, ui, &offers(p.offeredNow()));
}

fn forget(p: *Browser) void {
    var numbers: std.ArrayList(u32) = .empty;
    defer numbers.deinit(p.shared.a);
    for (p.picks.items) |key| numbers.append(p.shared.a, @intCast(key - 1)) catch return;
    p.shared.api.assets().forgetNames(numbers.items);
}
