//! Search everything: panels, open documents, files, tweaks, declarations and addresses.

const std = @import("std");
const Settings = @import("wraith_workbench").Wraith.Workbench;
const lib_view = @import("lib_view");
const Page = @import("Described.zig").Page;
const Ui = @import("wraith_ui").Wraith.Ui;
const skry = @import("wraith").skry;
const copied = @import("lib_memory").copied;
const AddressBar = @import("places/AddressBar.zig");
const Workbench = @import("Workbench.zig");
const words = @import("panels/declarations/words.zig");
const units = @import("units.zig");
const Shared = @import("Shared.zig");
const W = @import("wraith").Wraith;
const Text = lib_view.Text;

const Finder = @This();

b: *Workbench,
text: Text = .{},

/// The files, places and tweaks there were as it opened.
arena: std.heap.ArenaAllocator,
files: []const []const u8 = &.{},
places: []const Place = &.{},
tweaks: []const Tweak = &.{},

/// The matches, best first.
rows: std.ArrayList(Row) = .empty,
at: usize = 0,

/// They've to be found again.
stale: bool = true,

/// Of the declarations, when `rows` were found.
copies: u32 = 0,

/// It's open, and has the keyboard each time it's opened.
asking: bool = false,
opened: u32 = 0,

/// For building a row.
said: std.heap.ArenaAllocator,

const Tweak = struct { title: []const u8, id: []const u8, says: []const u8, action: bool };
const Place = struct { name: []const u8, whose: []const u8, address: ?usize, code: bool };

const Row = struct {
    name: []const u8,

    /// The lowest first.
    rank: u64,
    what: union(enum) {
        page: *Page,
        file,
        tweak: *const Tweak,
        place: *const Place,
        declared: struct { from: *const W.TypeSourceInfo, is: *const W.Declared },
        hex: usize,
        code: usize,

        /// The last view of its kind.
        view: Shared.Go.In,
    },

    fn before(_: void, a: Row, b: Row) bool {
        return a.rank < b.rank;
    }
};

/// The order of equally good matches.
const Order = enum { open, tweak, file, panel, place, declared, wraiths };

const wide = 640;
const row_h = 26;
const most = 15;

pub fn init(b: *Workbench, a: std.mem.Allocator) Finder {
    return .{ .b = b, .arena = .init(a), .said = .init(a) };
}

pub fn deinit(f: *Finder) void {
    f.said.deinit();
    f.text.deinit();
    f.rows.deinit(f.b.shared.a);
    f.arena.deinit();
}

/// Over everything in the window, while it's open. Each frame.
pub fn build(f: *Finder, ui: Ui.View) void {
    if (!f.asking) return;
    f.find() catch {};
    var key: [24]u8 = undefined;
    const in = ui.with(.{ .key = .from("anything"), .width = wide }).dialog(.empty, .init(f, close));
    in.with(.{ .key = .from(std.fmt.bufPrint(&key, "opened {d}", .{f.opened}) catch unreachable), .on = true }).finder(.from("Search files, tweaks, panels, types, functions or addresses"), .from(f.text.get()), .{
        .count = f.rows.items.len,
        .height = row_h,
        .at = f.at,
        .seen = most,
        .none = .from(if (f.b.panels.declarations.listed.copying) "Loading..." else "No matches."),
    }, .init(f, described), .init(f, typed), .init(f, moved), .init(f, picked));
}

fn close(f: *Finder) void {
    f.asking = false;
}

fn described(f: *Finder, ui: Ui.View, i: u64) void {
    if (i >= f.rows.items.len) return;
    _ = f.said.reset(.retain_capacity);
    const row = f.rows.items[@intCast(i)];
    ui.with(.{ .width = 16, .tone = .quiet, .icon = .from(mark(row)) }).text(.empty);
    ui.with(.{ .grow = 1, .cut = true }).text(.from(row.name));
    ui.with(.{ .tone = .quiet, .size = .small, .cut = true }).text(.from(says(f.said.allocator(), row, &f.b.shared.keys.any.now)));
}

fn typed(f: *Finder, text: skry.String) void {
    f.text.set(f.b.shared.a, text.slice()) catch return;
    f.stale = true;
    f.find() catch {};
}

fn moved(f: *Finder, at: u64) void {
    f.at = @intCast(at);
}

fn picked(f: *Finder, one: Ui.FinderPick) void {
    if (one.at >= f.rows.items.len) return;
    f.asking = false;
    f.go(f.rows.items[@intCast(one.at)], one.ctrl);
}

pub fn start(f: *Finder) void {
    f.text.clear();
    f.asking = true;
    f.opened +%= 1;
    f.stale = true;
    f.rows.clearRetainingCapacity();
    f.take() catch {};
}

fn take(f: *Finder) !void {
    f.files = &.{};
    f.places = &.{};
    f.tweaks = &.{};
    _ = f.arena.reset(.retain_capacity);
    const a = f.arena.allocator();
    const api = f.b.shared.api;
    const files = (try copied(a, api.project().list(.empty, .empty))).slice();
    var names: std.ArrayList([]const u8) = try .initCapacity(a, files.len);
    for (files) |one| if (!Shared.isWraiths(one.slice())) names.appendAssumeCapacity(one.slice());
    f.files = names.items;
    const all = (try copied(a, api.addresses().list(.empty))).slice();
    const places = try a.alloc(Place, all.len);
    for (all, places) |one, *to| to.* = .{
        .name = one.name.slice(),
        .whose = if (one.plugin.optional()) |id| try a.dupe(u8, f.b.shared.titles.of(id)) else "Addresses",
        .address = one.address.get(),
        .code = one.kind.get() == .function,
    };
    f.places = places;
    const infos = f.b.shared.tweaks.all;
    // A plugin's tweaks aren't in a file that's open here
    var tweaks: std.ArrayList(Tweak) = try .initCapacity(a, infos.len);
    for (infos) |*one| if (one.plugin.len == 0) tweaks.appendAssumeCapacity(.{
        .title = try a.dupe(u8, one.title.slice()),
        .id = try a.dupe(u8, one.id.slice()),
        .says = try std.fmt.allocPrint(a, "{s}, {s}", .{ switch (one.kind) {
            .tweak => "Tweak",
            .group => "Group",
            else => "Action",
        }, if (one.places.len > 0) one.places.slice()[0].file.slice() else "" }),
        .action = one.kind == .action,
    });
    f.tweaks = tweaks.items;
}

/// Searches again if the text or the list changed.
fn find(f: *Finder) !void {
    const declarations = &f.b.panels.declarations;
    declarations.refresh();
    if (f.copies != declarations.copies) f.stale = true;
    if (!f.stale) return;
    f.stale = false;
    f.copies = declarations.copies;
    f.rows.clearRetainingCapacity();
    f.at = 0;
    const text = std.mem.trim(u8, f.text.get(), " \t");
    const documents = &f.b.documents;
    inline for (.{ &documents.hex, &documents.disassembly, &documents.typed, &documents.assets }) |views| {
        var i = views.all.items.len;
        while (i > 0) {
            i -= 1;
            const page = &views.all.items[i].view.view.page;
            try f.add(text, page.title, .open, .{ .page = page });
        }
    }
    for (f.tweaks) |*one| try f.add(text, one.title, .tweak, .{ .tweak = one });
    for (f.files) |path| try f.add(text, path, .file, .file);
    for (&f.b.pages) |page| try f.add(text, page.title, .panel, .{ .page = page });
    try f.add(text, "Hex view", .panel, .{ .view = .hex });
    try f.add(text, "Disassembly", .panel, .{ .view = .disassembly });
    if (text.len == 0) return;
    for (f.places) |*one| try f.add(text, one.name, .place, .{ .place = one });
    for (declarations.listed.sources.items) |s| for (s.all) |*one| {
        try f.add(text, one.name.slice(), if (s.info.origin == .wraith) .wraiths else .declared, .{ .declared = .{ .from = &s.info, .is = one } });
    };
    if (f.addressed(text)) |address| {
        const name = try std.fmt.allocPrint(f.arena.allocator(), "0x{X}", .{address});
        const runs = if (f.b.shared.api.memory().regionAt(address).get()) |region| region.executable else |_| false;
        try f.rows.append(f.b.shared.a, .{ .name = name, .rank = if (runs) 1 else 0, .what = .{ .hex = address } });
        try f.rows.append(f.b.shared.a, .{ .name = name, .rank = if (runs) 0 else 1, .what = .{ .code = address } });
    }
    std.mem.sort(Row, f.rows.items, {}, Row.before);
}

fn add(f: *Finder, text: []const u8, name: []const u8, order: Order, what: @FieldType(Row, "what")) !void {
    const fits = lib_view.ranking.of(name, text) orelse return;
    // After an address, which has the first two
    const rank = ((@as(u64, fits) * 8 + @backingInt(order) + 1) << 32) | @as(u32, @intCast(@min(name.len, std.math.maxInt(u32))));
    try f.rows.append(f.b.shared.a, .{ .name = name, .rank = rank, .what = what });
}

/// The address `text` refers to, if it's written as one. Skips ones that would need a scan.
fn addressed(f: *const Finder, text: []const u8) ?usize {
    const api = f.b.shared.api;
    const at = AddressBar.bare(text) orelse at: {
        if (!isLocation(text)) return null;
        break :at api.addresses().find(.from(text), .empty).get() catch return null;
    };
    return if (api.memory().isReadable(at, 1)) at else null;
}

fn isLocation(text: []const u8) bool {
    if (std.mem.findScalar(u8, text, '?') != null) return false;
    return text[0] == '[' or std.ascii.startsWithIgnoreCase(text, "0x") or std.mem.findAny(u8, text, "+!") != null;
}

fn mark(row: Row) []const u8 {
    return switch (row.what) {
        .page => |page| if (page.icon.len > 0) page.icon else "panel-left",
        .file => "file-code",
        .tweak => |one| if (one.action) "play" else "sliders-horizontal",
        .place => "map-pin",
        .declared => |one| if (one.is.kind == .function) "square-function" else "braces",
        .hex => "binary",
        .code => "cpu",
        .view => |in| if (in == .hex) "binary" else "cpu",
    };
}

fn says(a: std.mem.Allocator, row: Row, keys: *const Settings.Keys) []const u8 {
    return switch (row.what) {
        .page => |page| if (page.document) "Open" else "Panel",
        .file => "File",
        .tweak => |one| one.says,
        .place => |one| if (one.address) |at| units.say(a, "{s}, 0x{X}", .{ one.whose, at }) else units.say(a, "{s}, not found", .{one.whose}),
        .declared => |one| units.say(a, "{s}, {s}", .{ words.kind(one.is.kind), one.from.title.slice() }),
        .hex => "Show in hex",
        .code => "Show in disassembly",
        .view => |in| lib_view.keys.listed(a, (if (in == .hex) keys.hex else keys.disassembly).slice()) catch "",
    };
}

/// `new` opens another tab, even if one like it is open.
fn go(f: *Finder, row: Row, new: bool) void {
    const s = &f.b.shared;
    switch (row.what) {
        .page => |page| s.raise = page,
        .file => s.edit = .{ .path = row.name },
        .tweak => |one| f.b.panels.project.seek(one.id),
        .place => |one| if (one.address) |at| {
            s.go = .{ .in = if (one.code) .disassembly else .hex, .address = at, .new = new };
        } else {
            f.b.panels.declarations.seek(.missing, one.name) catch return;
            s.raise = &f.b.panels.declarations.view.page;
        },
        .declared => |one| s.over = .{ .source = one.from.id.slice(), .name = one.is.name.slice(), .new = new },
        .view => |in| f.b.documents.goTo(s, in, new),
        .hex => |at| s.go = .{ .in = .hex, .address = at, .new = new },
        .code => |at| s.go = .{ .in = .disassembly, .address = at, .new = new },
    }
}

const testing = std.testing;

test "what's written as a place, and not what'd be scanned for" {
    for ([_][]const u8{ "[game.exe+0x10]", "0x1000", "game.exe+10", "user32.dll!GetMessageW" }) |text| try testing.expect(isLocation(text));
    for ([_][]const u8{ "player", "48 8B ?? 05", "scripts/a.wrs" }) |text| try testing.expect(!isLocation(text));
}
