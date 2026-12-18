//! Search: finds a value in memory, then narrows the results as it changes.

const std = @import("std");
const Finding = @import("Finding.zig");
const Shared = @import("../../Shared.zig");
const described = @import("../../Described.zig");
const listing = @import("../Rows.zig");
const units = @import("../../units.zig");
const kinds = @import("../../kinds.zig");
const ways = @import("ways.zig");
const Ui = @import("wraith_ui").Wraith.Ui;
const W = @import("wraith").Wraith;
const skry = @import("wraith").skry;

const Search = @This();

view: described.Described(Search),
shared: *Shared,
finding: Finding,
rows: listing.Rows(Row),

/// It was looking when it was last built.
looking: bool = false,

/// The most results listed. Searching again narrows them down.
const most = 10_000;

const columns = [_]Ui.Column{
    .{ .title = .from("Address"), .part = 30, .digits = 12 },
    .{ .title = .from("Now"), .part = 20, .digits = 8, .@"align" = .right, .down = true },
    .{ .title = .from("Before"), .part = 20, .digits = 8, .@"align" = .right, .down = true },
    .{ .title = .from("Is"), .part = 30, .digits = 3, .sorts = false },
};

const Row = struct {
    key: u64,
    address: usize,

    /// What the last pass read, its first 8 bytes.
    before: u64,
    of: *const Search,

    pub fn text(r: Row, column: usize, a: std.mem.Allocator) []const u8 {
        const api = r.of.shared.api;
        return switch (column) {
            0 => units.say(a, "{X}", .{r.address}),
            1 => a.dupe(u8, r.of.shown(r.now())) catch "",
            2 => units.say(a, "{s}{s}", .{ r.of.shown(std.mem.asBytes(&r.before)[0..@min(r.of.size(), 8)]), if (r.of.size() > 8) "..." else "" }),
            else => a.dupe(u8, api.addresses().nameOf(r.address).slice()) catch "",
        };
    }

    pub fn tone(_: Row, column: usize) Ui.Tone {
        return switch (column) {
            0 => .soft,
            1 => .main,
            2 => .quiet,
            else => .second,
        };
    }

    /// Valid until the second next call into Wraith.
    fn now(r: Row) []const u8 {
        return r.of.shared.api.memory().readAvailable(r.address, r.of.size(), .live).slice();
    }

    fn word(r: Row) u64 {
        var out: u64 = 0;
        const bytes = r.now();
        const n = @min(bytes.len, 8);
        @memcpy(std.mem.asBytes(&out)[0..n], bytes[0..n]);
        return out;
    }

    pub fn order(a: Row, b: Row, column: usize) std.math.Order {
        const kind = a.of.finding.options.kind;
        return switch (column) {
            1 => ways.order(kind, a.word(), b.word()),
            2 => ways.order(kind, a.before, b.before),
            else => std.math.order(a.address, b.address),
        };
    }
};

pub fn open(p: *Search, shared: *Shared) void {
    p.* = .{
        .view = undefined,
        .shared = shared,
        .finding = .{ .shared = shared },
        .rows = .init(shared.a, shared.api.clipboard(), &columns, .{ .column = 0 }),
    };
    p.view.open(shared, p, .{ .key = .from("search"), .title = .from("Search"), .icon = .from("search") });
}

pub fn close(p: *Search) void {
    p.view.close();
    p.finding.deinit();
    p.rows.deinit();
}

fn size(p: *const Search) u32 {
    return p.finding.state.size;
}

/// `bytes` as a value it looks for.
fn shown(p: *const Search, bytes: []const u8) []const u8 {
    if (bytes.len == 0) return "gone";
    return p.shared.api.searches().show(p.finding.options.kind, .from(bytes)).slice();
}

fn list(p: *Search) void {
    p.rows.restart();
    if (p.finding.search.table == null) return;
    for (p.finding.search.hits(0, most).slice()) |hit| {
        p.rows.add(.{ .key = hit.address, .address = hit.address, .before = hit.value, .of = p }) catch return;
    }
}

pub fn seen(p: *Search) void {
    const f = &p.finding;
    const others = f.follow();
    if (others) p.list();
    p.view.count(if (f.begun()) @intCast(f.state.count) else null);
    // Shows the progress as it runs
    if (others or f.running() or p.looking) p.view.changed();
    p.looking = f.running();
}

pub fn build(p: *Search, a: std.mem.Allocator, ui: Ui.View) !void {
    const f = &p.finding;
    const top = ui.with(.{ .key = .from("top"), .padding = 8, .spacing = 6 }).column();
    try p.what(a, top.with(.{ .spacing = 6 }).flow());
    p.which(top.with(.{ .spacing = 12 }).flow());
    p.does(a, top.with(.{ .spacing = 6 }).flow());
    if (f.running()) top.bar(.from(f.state.progress));
    if (f.problem.get().len > 0) top.with(.{ .tone = .danger }).text(.from(f.problem.get()));
    if (f.state.count > most) top.with(.{ .size = .small, .tone = .quiet }).text(.from("Showing the first 10,000"));
    // Each value is read when it's drawn
    ui.live(1, .init(p, values));

    if (f.running()) {
        ui.command(.from("Cancel"), .empty, .init(f, Finding.cancel));
    } else ui.command(.from(if (f.begun()) "Next search" else "First search"), .empty, .init(p, look));
    ui.with(.{ .enabled = f.begun() or f.running() }).command(.from("New search"), .empty, .init(p, restart));
    ui.with(.{ .enabled = p.undoes() }).command(.from("Undo the last search"), .empty, .init(p, undo));
    ui.line();
    p.rows.copying(ui, p.shared.keys.panel.now.copy);
    ui.line();
    const any = p.rows.picked() != null;
    Shared.places(ui, any, p, spot);
    ui.line();
    Shared.finding(ui, any, p, spot);
    ui.with(.{ .enabled = any }).command(.from("Add to address list"), p.shared.keys.panel.now.addToList, .init(p, addPicked));
}

fn values(p: *Search, ui: Ui.View) void {
    const f = &p.finding;
    p.rows.table(ui, if (f.running()) "" else if (f.begun()) "No matches." else "Search for a value. When it changes in the game, search again to narrow it down.", .init(p, goTo)) catch {};
}

/// The value to search for.
fn what(p: *Search, a: std.mem.Allocator, ui: Ui.View) !void {
    const f = &p.finding;
    const labels = try a.alloc(skry.String, kinds.all.len);
    for (labels, kinds.all) |*to, k| to.* = .from(k.label);
    ui.with(.{ .key = .from("kind"), .width = 78, .enabled = !f.begun() and !f.running() }).choice(.empty, .from(@as([]const skry.String, labels)), @intCast(kinds.at(f.options.kind)), .init(p, setKind));

    const fitting = try a.alloc(skry.String, ways.all.len);
    var n: u32 = 0;
    var at: u32 = 0;
    for (ways.all) |x| if (ways.fits(x.is, f.options.kind, f.begun())) {
        if (x.is == f.compare) at = n;
        fitting[n] = .from(x.label);
        n += 1;
    };
    ui.with(.{ .key = .from("way"), .width = 98 }).choice(.empty, .from(@as([]const skry.String, fitting[0..n])), at, .init(p, setWay));
    const given = ways.wayOf(f.compare).given;
    if (given == 0) return;
    ui.with(.{ .key = .from("value"), .grow = 1, .width = 120 }).field(.from(kinds.of(f.options.kind).hint), .from(f.value.get()), .init(p, setValue), .init(p, entered), .none);
    if (given == 1) return;
    ui.with(.{ .tone = .quiet }).text(.from("to"));
    ui.with(.{ .key = .from("to"), .grow = 1, .width = 120 }).field(.empty, .from(f.to.get()), .init(p, setTo), .init(p, enteredTo), .none);
}

/// Which memory, and how.
fn which(p: *Search, ui: Ui.View) void {
    const f = &p.finding;
    const o = &f.options;
    const unknown = f.compare == .unknown;
    inline for (.{
        .{ "aligned", "Aligned", "Faster. Most values are aligned to their size", o.kind != .text and o.kind != .bytes },
        .{ "ignoreCase", "Ignore case", "", o.kind == .text or o.kind == .utf16 },
        .{ "writable", "Writable", "Only search writable memory", true },
        .{ "mapped", "Mapped files", "Include mapped files and shared memory", true },
        .{ "pause", "Pause game", "Pause the game while searching", true },
    }) |x| if (x[3]) {
        // While everything's read it always does
        const always = comptime std.mem.eql(u8, x[0], "pause");
        ui.with(.{ .key = .from(x[0]), .size = .small, .tip = .from(x[2]), .enabled = !f.begun() and !f.running() and !(always and unknown) }).toggle(.from(x[1]), @field(o, x[0]) or (always and unknown), .init(p, struct {
            fn set(to: *Search, on: bool) void {
                @field(to.finding.options, x[0]) = on;
            }
        }.set));
    };
}

/// What can be done, and how it went.
fn does(p: *Search, a: std.mem.Allocator, ui: Ui.View) void {
    const f = &p.finding;
    if (f.running()) {
        ui.with(.{ .key = .from("cancel"), .icon = .from("x"), .tip = .from("Keeps the previous results") }).button(.from("Cancel"), .init(f, Finding.cancel));
    } else ui.with(.{ .key = .from("look"), .icon = .from("search"), .tone = .main, .tip = .from(if (f.begun()) "Search the results again (Enter)" else "Search the game's memory (Enter)") }).button(.from(if (f.begun()) "Next search" else "First search"), .init(p, look));
    ui.with(.{ .key = .from("new"), .enabled = f.begun() or f.running(), .tip = .from("Start a new search") }).button(.from("New"), .init(p, restart));
    ui.with(.{ .key = .from("undo"), .icon = .from("undo-2"), .tone = .quiet, .enabled = p.undoes(), .tip = .from("Undo the last search") }).button(.empty, .init(p, undo));
    const quiet = ui.with(.{ .key = .from("went"), .tone = .quiet });
    if (f.running()) {
        if (f.state.running) quiet.text(.from(units.say(a, "{d}%", .{@as(u32, @trunc(f.state.progress * 100))})));
    } else if (f.begun()) {
        const seconds = @as(f64, @floatFromInt(f.state.took)) / std.time.ns_per_s;
        const nth = units.nth(a, f.state.passes);
        quiet.text(.from(if (f.state.took == 0) nth else units.say(a, "{s}  {d:.2} s", .{ nth, seconds })));
    }
}

// What it does, by a button or a command

fn look(p: *Search) void {
    p.finding.look();
}

fn restart(p: *Search) void {
    p.finding.restart();
    p.list();
}

fn undoes(p: *const Search) bool {
    return !p.finding.running() and p.finding.state.undoes;
}

fn undo(p: *Search) void {
    if (p.finding.undo()) p.list();
}

fn setKind(p: *Search, i: u32) void {
    p.finding.options.kind = kinds.all[i].is;
    p.finding.settle();
    p.finding.problem.clear();
}

/// Chooses the `i`th available one.
fn setWay(p: *Search, i: u32) void {
    const f = &p.finding;
    var n: u32 = 0;
    for (ways.all) |x| if (ways.fits(x.is, f.options.kind, f.begun())) {
        if (n == i) {
            f.compare = x.is;
            return f.problem.clear();
        }
        n += 1;
    };
}

fn setValue(p: *Search, text: skry.String) void {
    p.finding.value.set(p.shared.a, text.slice()) catch {};
    p.finding.problem.clear();
}

fn setTo(p: *Search, text: skry.String) void {
    p.finding.to.set(p.shared.a, text.slice()) catch {};
    p.finding.problem.clear();
}

fn entered(p: *Search, text: skry.String) void {
    p.setValue(text);
    p.look();
}

fn enteredTo(p: *Search, text: skry.String) void {
    p.setTo(text);
    p.look();
}

fn goTo(p: *Search, key: u64) void {
    p.shared.go = .{ .in = .hex, .address = @intCast(key), .size = p.size() };
}

fn spot(p: *Search) ?Shared.Spot {
    return .{ .address = (p.rows.picked() orelse return null).address, .size = p.size() };
}

fn addPicked(p: *Search) void {
    for (p.rows.shown.items) |x| if (p.rows.picks.contains(x.key)) p.shared.list(.{ .address = x.address, .kind = p.finding.options.kind, .size = p.size() });
}
