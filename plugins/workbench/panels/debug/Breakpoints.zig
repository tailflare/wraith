//! Breakpoints: all there are, whoever put them there.

const std = @import("std");
const lib_view = @import("lib_view");
const Ui = @import("wraith_ui").Wraith.Ui;
const wraith = @import("wraith");
const W = wraith.Wraith;
const skry = wraith.skry;
const Debugging = @import("../../Debugging.zig");
const Shared = @import("../../Shared.zig");
const described = @import("../../Described.zig");
const problem = @import("problem.zig");
const listing = @import("../Rows.zig");
const units = @import("../../units.zig");
const handlers = lib_view.handlers;

const Breakpoints = @This();

view: described.Described(Breakpoints),
shared: *Shared,
rows: listing.Rows(Row),
seeing: problem.Seeing = .{},

/// The address of a new one is being typed.
adding: bool = false,

/// How many times that's been started.
asked: u64 = 0,
typed: std.ArrayList(u8) = .empty,

const columns = [_]Ui.Column{
    .{ .part = 5, .digits = 2, .sorts = false },
    .{ .title = .from("At"), .part = 46, .digits = 12 },
    .{ .title = .from("When"), .part = 34, .digits = 10 },
    .{ .title = .from("Hits"), .part = 20, .digits = 6, .@"align" = .right, .down = true },
    .{ .title = .from("Number"), .part = 14, .digits = 3, .@"align" = .right, .extra = true },
    .{ .title = .from("Made with"), .part = 22, .digits = 9, .extra = true },
    .{ .title = .from("Whose"), .part = 24, .digits = 9, .extra = true },
};

const Row = struct {
    /// Its id.
    key: u64,
    is: W.Breakpoint,
    at: []const u8,
    when: []const u8,
    whose: []const u8,

    pub fn text(r: Row, column: usize, a: std.mem.Allocator) []const u8 {
        return switch (column) {
            0 => "",
            1 => r.at,
            2 => r.when,
            3 => units.count(a, r.is.hits),
            4 => units.say(a, "{d}", .{r.is.id}),
            5 => if (r.is.options.kind == .hardware) "debug register" else "int3",
            else => r.whose,
        };
    }

    pub fn tone(r: Row, column: usize) Ui.Tone {
        if (!r.is.options.on) return .quiet;
        return switch (column) {
            0 => .danger,
            1 => .plain,
            6 => .second,
            else => .soft,
        };
    }

    pub fn icon(r: Row, column: usize) []const u8 {
        return if (column != 0) "" else if (r.is.options.on) "circle-dot" else "circle";
    }

    pub fn order(a: Row, b: Row, column: usize) std.math.Order {
        return switch (column) {
            0, 1 => std.math.order(a.is.address, b.is.address),
            2 => listing.words(a.when, b.when),
            3 => std.math.order(a.is.hits, b.is.hits),
            4 => std.math.order(a.is.id, b.is.id),
            5 => std.math.order(@backingInt(a.is.options.kind), @backingInt(b.is.options.kind)),
            else => listing.words(a.whose, b.whose),
        };
    }
};

pub fn open(x: *Breakpoints, shared: *Shared) void {
    x.* = .{
        .view = undefined,
        .shared = shared,
        .rows = .init(shared.a, shared.api.clipboard(), &columns, .{ .column = 1 }),
    };
    x.view.open(shared, x, .{ .key = .from("breakpoints"), .title = .from("Breakpoints"), .icon = .from("circle-dot") });
}

pub fn close(x: *Breakpoints) void {
    x.view.close();
    x.rows.deinit();
    x.typed.deinit(x.shared.a);
}

/// While it isn't seen too.
pub fn follow(x: *Breakpoints) void {
    const n = x.shared.debugging.breakpoints.len;
    x.view.count(if (n > 0) n else null);
}

pub fn seen(x: *Breakpoints) void {
    if (x.seeing.isNew(&x.shared.debugging)) x.view.changed();
}

pub fn build(x: *Breakpoints, a: std.mem.Allocator, ui: Ui.View) !void {
    problem.build(&x.shared.debugging, ui);
    ui.live(described.often, .init(x, list));
    const corner = ui.corner();
    if (x.adding) {
        // Its own each time, so it has the keyboard again
        corner.with(.{ .key = .from(std.mem.asBytes(&x.asked)), .width = 250, .on = true }).field(.from("An address, a name or game.exe+0x1234"), .from(x.typed.items), .init(x, setTyped), .init(x, add), .none);
        corner.with(.{ .key = .from("stop"), .tone = .quiet, .icon = .from("x"), .tip = .from("Cancel") }).button(.empty, .init(x, stopAsking));
    } else corner.with(.{ .key = .from("add"), .icon = .from("plus"), .tip = .from("By address or name. You can also add one from the disassembly") }).button(.from("Add"), .init(x, ask));

    const d = &x.shared.debugging;
    const one = x.rows.picked();
    const has = one != null;
    const on = for (x.rows.shown.items) |row| {
        if (x.rows.picks.contains(row.key) and !row.is.options.on) break false;
    } else true;
    ui.command(.from("Add..."), .empty, .init(x, ask));
    ui.with(.{ .enabled = has, .tip = .from("Disabled breakpoints stay in the list") }).command(.from(if (on) "Turn off" else "Turn on"), x.shared.keys.panel.now.turn, try handlers.press(a, change, .{ x, Change{ .on = !on } }));
    ui.line();
    for (Debugging.stops) |s| ui.with(.{ .enabled = has, .on = has and one.?.is.options.stop == s.mode, .tip = .from(s.tip) }).command(.from(s.command), .empty, try handlers.press(a, change, .{ x, Change{ .stop = s.mode } }));
    ui.line();
    for (Debugging.kinds) |k| ui.with(.{ .enabled = has, .on = has and one.?.is.options.kind == k.kind, .tip = .from(k.tip) }).command(.from(k.command), .empty, try handlers.press(a, change, .{ x, Change{ .kind = k.kind } }));
    ui.line();
    x.rows.copying(ui, x.shared.keys.panel.now.copy);
    ui.with(.{ .enabled = has }).command(.from("Copy address"), x.shared.keys.panel.now.copyAddress, .init(x, copyAddress));
    ui.with(.{ .enabled = has }).command(.from("Delete"), x.shared.keys.panel.now.delete, try handlers.press(a, change, .{ x, @as(Change, .gone) }));
    ui.with(.{ .enabled = d.breakpoints.len > 0 }).command(.from("Delete all"), .empty, .init(d, Debugging.removeAll));
    ui.line();
    Shared.places(ui, has, x, spot);
}

fn list(x: *Breakpoints, ui: Ui.View) void {
    x.rows.restart();
    x.take() catch {};
    x.rows.table(ui, "No breakpoints. Add one here or from the disassembly.", .init(x, goTo)) catch {};
}

fn goTo(x: *Breakpoints, key: u64) void {
    if (x.rows.find(key)) |one| x.shared.go = .{ .in = .disassembly, .address = one.is.address };
}

fn spot(x: *Breakpoints) ?Shared.Spot {
    return .{ .address = (x.rows.picked() orelse return null).is.address };
}

fn copyAddress(x: *Breakpoints) void {
    if (x.rows.picked()) |one| x.shared.copyAddress(one.is.address);
}

fn ask(x: *Breakpoints) void {
    x.adding = true;
    x.asked += 1;
    x.typed.clearRetainingCapacity();
}

fn stopAsking(x: *Breakpoints) void {
    x.adding = false;
}

fn setTyped(x: *Breakpoints, text: skry.String) void {
    x.typed.clearRetainingCapacity();
    x.typed.appendSlice(x.shared.a, text.slice()) catch {};
}

/// With Enter. It's asked for again if it can't be there.
fn add(x: *Breakpoints, text: skry.String) void {
    if (x.shared.debugging.add(text.slice())) x.adding = false else x.asked += 1;
}

fn take(x: *Breakpoints) !void {
    const d = &x.shared.debugging;
    const a = x.rows.arena.allocator();
    for (d.breakpoints) |*b| try x.rows.add(.{
        .key = b.id,
        .is = b.*,
        .at = d.where(a, b.address),
        .when = Debugging.when(a, b),
        .whose = try x.rows.text(x.shared.titles.of(b.plugin.slice())),
    });
}

const Change = union(enum) { on: bool, stop: W.StopMode, kind: W.BreakpointKind, gone };

/// Changes the selected ones.
fn change(x: *Breakpoints, to: Change) void {
    const d = &x.shared.debugging;
    for (x.rows.shown.items) |row| {
        if (!x.rows.picks.contains(row.key)) continue;
        var options = row.is.options;
        switch (to) {
            .on => |on| options.on = on,
            .stop => |stop| options.stop = stop,
            .kind => |kind| options.kind = kind,
            .gone => {
                d.remove(row.is.address);
                continue;
            },
        }
        d.set(row.is.address, options);
    }
}
