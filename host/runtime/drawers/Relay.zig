//! A `Ui.View` for a drawer in another plugin's panel. Callbacks are held here, as the panel can outlive the drawer.

const std = @import("std");
const Room = @import("lib_memory").Room;
const math = @import("lib_math");
const kit = @import("lib_ui");
const wraith = @import("wraith");
const Ui = @import("wraith_ui").Wraith.Ui;
const Drawers = @import("Drawers.zig");
const Guest = @import("Guest.zig");
const Things = @import("../Things.zig");
const Values = @import("Values.zig");
const skry = wraith.skry;

const Relay = @This();

of: *Call,
ui: Ui.View,

/// One call of the drawer's code, which all it's given of the view is good for.
pub const Call = struct {
    drawers: *Drawers,

    /// The build its values are in, which lasts as long as any handler. Null if there's none.
    build: ?*Values.Build,

    /// The drawer's.
    things: *Things,

    /// The one that called it, if one did.
    guest: ?*const Guest = null,

    /// Null without the memory for it.
    room: ?*Room,

    pub fn init(drawers: *Drawers, build: ?*Values.Build, things: *Things) Call {
        return .{ .drawers = drawers, .build = build, .things = things, .room = drawers.scratch.take() catch null };
    }

    pub fn deinit(x: *Call) void {
        if (x.room) |room| x.drawers.scratch.give(room);
    }

    /// None without the memory for it.
    pub fn view(x: *Call, ui: Ui.View) Ui.View {
        const room = x.room orelse return .none;
        const r = room.arena.allocator().create(Relay) catch return .none;
        r.* = .{ .of = x, .ui = ui };
        return .from(r);
    }
};

/// As the panel's own `addCommands`. They're the host's, so nothing's held for the drawer.
pub fn addCommands(ui: Ui.View, source: kit.Menu.Source, holds: Given("command", 3)) void {
    kit.Panel.addCommands(panels(ui), source, holds);
}

/// The panel's own view, for what isn't the drawer's.
fn panels(ui: Ui.View) Ui.View {
    var now = ui;
    while (now.table == Ui.View.from(@as(*Relay, undefined)).table) now = @as(*const Relay, @ptrCast(@alignCast(now.self.?))).ui;
    return now;
}

/// The type of a parameter of one of `View`'s functions, as the functions' own have no names.
fn Given(comptime function: []const u8, comptime i: usize) type {
    return GivenIn(Ui.View, function, i);
}

fn GivenIn(comptime Of: type, comptime function: []const u8, comptime i: usize) type {
    return @typeInfo(@TypeOf(@field(Of, function))).@"fn".param_types[i].?;
}

/// A place in the panel, or this one again without the memory for it.
fn in(r: *Relay, ui: Ui.View) Ui.View {
    const x = r.of.view(ui);
    return if (x.table == null) .from(r) else x;
}

fn held(r: *Relay, f: anytype) @TypeOf(f) {
    return Held(@TypeOf(f)).make(r.of, f);
}

/// A drawer's function, held for the panel.
fn Held(comptime F: type) type {
    const params = F.params;
    const R = @typeInfo(@TypeOf(F.call)).@"fn".return_type.?;
    return struct {
        const Self = @This();

        link: Drawers.Link,
        build: ?*Values.Build,
        func: Things.Callback(F),

        /// What this is in.
        room: *Room,

        /// Its last result, which the panel uses until it asks again.
        gave: ?*Room = null,

        fn make(x: *Call, f: F) F {
            if (f.table == null) return f;
            const drawers = x.drawers;
            const room = drawers.held.take() catch {
                f.drop();
                return .none;
            };
            const h = room.arena.allocator().create(Self) catch {
                drawers.held.give(room);
                f.drop();
                return .none;
            };
            h.* = .{
                .link = .{ .of = drawers, .things = x.things, .guest = x.guest, .end = end, .destroy = destroy },
                .build = x.build,
                .func = .init(x.things, f),
                .room = room,
            };
            if (!h.link.start()) {
                h.func.end();
                drawers.held.give(room);
                return .none;
            }
            if (x.build) |b| b.refs.retain();
            return switch (params.len) {
                0 => .owned(h, run0, drop),
                1 => .owned(h, run1, drop),
                2 => .owned(h, run2, drop),
                3 => .owned(h, run3, drop),
                else => comptime unreachable,
            };
        }

        fn drop(h: *Self) void {
            h.link.drop();
        }

        fn end(l: *Drawers.Link) void {
            const h: *Self = @alignCast(@fieldParentPtr("link", l));
            h.func.end();
        }

        fn destroy(l: *Drawers.Link) void {
            const h: *Self = @alignCast(@fieldParentPtr("link", l));
            const build = h.build;
            const drawers = l.of;
            if (h.gave) |gave| drawers.held.give(gave);
            drawers.held.give(h.room);
            if (build) |b| b.release();
        }

        fn run0(h: *Self) R {
            return h.run(.{});
        }

        fn run1(h: *Self, x: if (params.len > 0) params[0] else void) R {
            return h.run(.{x});
        }

        fn run2(h: *Self, x: if (params.len > 0) params[0] else void, y: if (params.len > 1) params[1] else void) R {
            return h.run(.{ x, y });
        }

        fn run3(h: *Self, x: if (params.len > 0) params[0] else void, y: if (params.len > 1) params[1] else void, z: if (params.len > 2) params[2] else void) R {
            return h.run(.{ x, y, z });
        }

        fn run(h: *Self, args: anytype) R {
            var out: R = if (R == void) {} else if (R == bool) false else if (R == Ui.LinesPage) .{ .lines = .empty, .next = args[0] } else switch (@typeInfo(R)) {
                .optional => null,
                .pointer => &.{},
                else => .none,
            };
            if (!h.func.enter()) return out;
            const C = struct { h: *Self, args: @TypeOf(args), out: *R };
            h.func.things.tasks.runInGame(C{ .h = h, .args = args, .out = &out }, struct {
                fn run(c: C) void {
                    var call: Call = .init(c.h.link.of, c.h.build, c.h.func.things);
                    call.guest = c.h.link.guest;
                    defer call.deinit();
                    var given = c.args;
                    if (given.len > 0 and @TypeOf(given[0]) == Ui.View) {
                        given[0] = call.view(given[0]);
                        if (given[0].table == null) return;
                    }
                    c.out.* = c.h.func.invoke(given);
                    if (R == []const Ui.Choice) c.out.* = c.h.copy(c.out.*) catch &.{};
                    if (R == Ui.LinesPage) c.out.* = c.h.copyPage(c.out.*) catch .{ .lines = .empty, .next = c.args[0] };
                }
            }.run);
            h.func.leave();
            return out;
        }

        /// Empty, to be filled with its current value.
        fn giving(h: *Self) error{OutOfMemory}!std.mem.Allocator {
            if (h.gave) |gave| _ = gave.arena.reset(.retain_capacity) else h.gave = try h.link.of.held.take();
            return h.gave.?.arena.allocator();
        }

        fn copy(h: *Self, given: []const Ui.Choice) error{OutOfMemory}![]const Ui.Choice {
            const a = try h.giving();
            const all = try a.dupe(Ui.Choice, given);
            for (all) |*one| one.label = .from(try a.dupe(u8, one.label.slice()));
            return all;
        }

        fn copyPage(h: *Self, given: Ui.LinesPage) error{OutOfMemory}!Ui.LinesPage {
            if (given.lines.len == 0) return given;
            const a = try h.giving();
            const all = try a.dupe(Ui.Line, given.lines.slice());
            for (all) |*one| {
                one.from = .from(try a.dupe(u8, one.from.slice()));
                one.text = .from(try a.dupe(u8, one.text.slice()));
            }
            return .{ .lines = .from(all), .next = given.next };
        }
    };
}

// `Wraith.Ui.View`

pub fn with(r: *Relay, options: Ui.With) Ui.View {
    return r.in(r.ui.with(options));
}

pub fn row(r: *Relay) Ui.View {
    return r.in(r.ui.row());
}

pub fn flow(r: *Relay) Ui.View {
    return r.in(r.ui.flow());
}

pub fn column(r: *Relay) Ui.View {
    return r.in(r.ui.column());
}

pub fn grid(r: *Relay, width: f32) Ui.View {
    return r.in(r.ui.grid(width));
}

pub fn card(r: *Relay) Ui.View {
    return r.in(r.ui.card());
}

pub fn box(r: *Relay) Ui.View {
    return r.in(r.ui.box());
}

pub fn toolbar(r: *Relay) Ui.View {
    return r.in(r.ui.toolbar());
}

pub fn menu(r: *Relay, label: []const u8) Ui.View {
    return r.in(r.ui.menu(label));
}

pub fn popup(r: *Relay, label: []const u8, width: f32) Ui.View {
    return r.in(r.ui.popup(label, width));
}

pub fn section(r: *Relay, label: []const u8) Ui.View {
    return r.in(r.ui.section(label));
}

pub fn corner(r: *Relay) Ui.View {
    return r.in(r.ui.corner());
}

pub fn named(r: *Relay, label: []const u8) Ui.View {
    return r.in(r.ui.named(label));
}

pub fn over(r: *Relay, at: Ui.Corner) Ui.View {
    return r.in(r.ui.over(at));
}

pub fn scroll(r: *Relay, height: f32) Ui.View {
    return r.in(r.ui.scroll(height));
}

pub fn split(r: *Relay, part: f32) Ui.View {
    return r.in(r.ui.split(part));
}

pub fn sides(r: *Relay, part: f32) Ui.View {
    return r.in(r.ui.sides(part));
}

pub fn dialog(r: *Relay, label: []const u8, closed: Given("dialog", 2)) Ui.View {
    return r.in(r.ui.dialog(label, r.held(closed)));
}

pub fn aside(r: *Relay, size: math.Vec2f, closed: Given("aside", 2)) Ui.View {
    return r.in(r.ui.aside(size, r.held(closed)));
}

pub fn text(r: *Relay, said: []const u8) void {
    r.ui.text(said);
}

pub fn title(r: *Relay, said: []const u8) void {
    r.ui.title(said);
}

pub fn heading(r: *Relay, said: []const u8) void {
    r.ui.heading(said);
}

pub fn subject(r: *Relay, said: []const u8) Ui.View {
    return r.in(r.ui.subject(said));
}

pub fn tag(r: *Relay, said: []const u8) void {
    r.ui.tag(said);
}

pub fn link(r: *Relay, said: []const u8, clicked: Given("link", 2)) void {
    r.ui.link(said, r.held(clicked));
}

pub fn markdown(r: *Relay, said: []const u8, opened: Given("markdown", 2)) void {
    r.ui.markdown(said, r.held(opened));
}

pub fn bar(r: *Relay, part: Given("bar", 1)) void {
    r.ui.bar(part);
}

pub fn gap(r: *Relay) void {
    r.ui.gap();
}

pub fn button(r: *Relay, label: []const u8, clicked: Given("button", 2)) void {
    r.ui.button(label, r.held(clicked));
}

pub fn press(r: *Relay, clicked: Given("press", 1)) void {
    r.ui.press(r.held(clicked));
}

pub fn doubled(r: *Relay, clicked: Given("doubled", 1)) void {
    r.ui.doubled(r.held(clicked));
}

pub fn typed(r: *Relay, now: []const u8, changed: Given("typed", 2)) void {
    r.ui.typed(now, r.held(changed));
}

pub fn action(r: *Relay, label: []const u8, work: Given("action", 2)) void {
    r.ui.action(label, r.held(work));
}

pub fn toggle(r: *Relay, label: []const u8, on: bool, changed: Given("toggle", 3)) void {
    r.ui.toggle(label, on, r.held(changed));
}

pub fn slider(r: *Relay, label: []const u8, value: f64, range: Ui.Range, changed: Given("slider", 4)) void {
    r.ui.slider(label, value, range, r.held(changed));
}

pub fn number(r: *Relay, label: []const u8, value: f64, range: Ui.Range, changed: Given("number", 4)) void {
    r.ui.number(label, value, range, r.held(changed));
}

pub fn stepper(r: *Relay, label: []const u8, value: f64, range: Ui.Range, changed: Given("stepper", 4)) void {
    r.ui.stepper(label, value, range, r.held(changed));
}

pub fn numbers(r: *Relay, label: []const u8, values: []const f64, range: Ui.Range, changed: Given("numbers", 4)) void {
    r.ui.numbers(label, values, range, r.held(changed));
}

pub fn vectors(r: *Relay, values: []const math.Vec3d, range: Ui.Range, changed: Given("vectors", 3)) void {
    r.ui.vectors(values, range, r.held(changed));
}

pub fn rotations(r: *Relay, values: []const math.Quatd, changed: Given("rotations", 2)) void {
    r.ui.rotations(values, r.held(changed));
}

pub fn color(r: *Relay, label: []const u8, values: []const math.Color, is_hdr: bool, changed: Given("color", 4)) void {
    r.ui.color(label, values, is_hdr, r.held(changed));
}

pub fn reset(r: *Relay, tip: []const u8, clicked: Given("reset", 2)) void {
    r.ui.reset(tip, r.held(clicked));
}

pub fn field(r: *Relay, label: []const u8, has: []const u8, changed: Given("field", 3), entered: Given("field", 4), done: Given("field", 5)) void {
    r.ui.field(label, has, r.held(changed), r.held(entered), r.held(done));
}

pub fn search(r: *Relay, hint: []const u8, has: []const u8, changed: Given("search", 3)) void {
    r.ui.search(hint, has, r.held(changed));
}

pub fn choice(r: *Relay, label: []const u8, options: []const skry.String, picked: u32, changed: Given("choice", 4)) void {
    r.ui.choice(label, options, picked, r.held(changed));
}

pub fn pick(r: *Relay, label: []const u8, choices: []const Ui.Choice, value: i64, changed: Given("pick", 4)) void {
    r.ui.pick(label, choices, value, r.held(changed));
}

pub fn find(r: *Relay, label: []const u8, now: []const u8, value: i64, choices: Given("find", 4), changed: Given("find", 5)) void {
    r.ui.find(label, now, value, r.held(choices), r.held(changed));
}

pub fn chord(r: *Relay, label: []const u8, now: []const u8, changed: Given("chord", 3)) void {
    r.ui.chord(label, now, r.held(changed));
}

pub fn tabs(r: *Relay, labels: []const skry.String, picked: u32, changed: Given("tabs", 3)) void {
    r.ui.tabs(labels, picked, r.held(changed));
}

pub fn command(r: *Relay, label: []const u8, keys: []const Ui.Chord, run: Given("command", 3)) void {
    r.ui.command(label, keys, r.held(run));
}

pub fn line(r: *Relay) void {
    r.ui.line();
}

pub fn live(r: *Relay, ms: u32, build: Given("live", 2)) void {
    r.ui.live(ms, r.held(build));
}

pub fn finder(r: *Relay, hint: []const u8, has: []const u8, rows: Ui.Finding, each: Given("finder", 4), typing: Given("finder", 5), moved: Given("finder", 6), picked: Given("finder", 7)) void {
    r.ui.finder(hint, has, rows, r.held(each), r.held(typing), r.held(moved), r.held(picked));
}

pub fn list(r: *Relay, count: u64, height: f32, each: Given("list", 3)) void {
    r.ui.list(count, height, r.held(each));
}

pub fn listAt(r: *Relay, count: u64, height: f32, at: u64, each: Given("listAt", 4)) void {
    r.ui.listAt(count, height, at, r.held(each));
}

pub fn tableOf(r: *Relay, columns: []const Ui.Column, keys: []const u64, each: Given("tableOf", 3)) Ui.Table {
    const made = r.ui.tableOf(columns, keys, r.held(each));
    const t = r.of.room.?.arena.allocator().create(Table) catch return .from(&Table.nowhere);
    t.* = .{ .r = r, .t = made };
    return .from(t);
}

pub fn lines(r: *Relay, limit: u64, none: []const u8, since: Given("lines", 3), cleared: Given("lines", 4)) void {
    r.ui.lines(limit, none, r.held(since), r.held(cleared));
}

pub fn editor(r: *Relay, of: Ui.Editor, height: f32) Ui.Editing {
    const made = r.ui.editor(of, height);
    const e = r.of.room.?.arena.allocator().create(Editing) catch return .from(&Editing.nowhere);
    e.* = .{ .r = r, .e = made };
    return .from(e);
}

pub fn canvas(r: *Relay, height: f32, draw: Given("canvas", 2)) void {
    r.ui.canvas(height, r.held(draw));
}

pub fn backdrop(r: *Relay, draw: Given("backdrop", 1)) void {
    r.ui.backdrop(r.held(draw));
}

/// A `Wraith.Ui.Editing` likewise.
const Editing = struct {
    r: ?*Relay,
    e: Ui.Editing,

    /// Returned if out of memory.
    var nowhere: Editing = .{ .r = null, .e = .none };

    fn Of(comptime function: []const u8) type {
        return GivenIn(Ui.Editing, function, 1);
    }

    pub fn changed(x: *Editing, run: Of("changed")) void {
        const r = x.r orelse return run.drop();
        x.e.changed(r.held(run));
    }

    pub fn entered(x: *Editing, run: Of("entered")) void {
        const r = x.r orelse return run.drop();
        x.e.entered(r.held(run));
    }

    pub fn stepped(x: *Editing, run: Of("stepped")) void {
        const r = x.r orelse return run.drop();
        x.e.stepped(r.held(run));
    }

    pub fn completes(x: *Editing, asks: Of("completes")) void {
        const r = x.r orelse return asks.drop();
        x.e.completes(r.held(asks));
    }
};

/// A `Wraith.Ui.Table` likewise.
const Table = struct {
    r: ?*Relay,
    t: Ui.Table,

    /// Returned if out of memory.
    var nowhere: Table = .{ .r = null, .t = .none };

    fn held(x: *Table, f: anytype) @TypeOf(f) {
        return Held(@TypeOf(f)).make(x.r.?.of, f);
    }

    pub fn tree(x: *Table, shapes: []const Ui.Shape) void {
        if (x.r != null) x.t.tree(shapes);
    }

    pub fn sorted(x: *Table, by: ?Ui.Sort, changed: GivenIn(Ui.Table, "sorted", 2)) void {
        if (x.r == null) return changed.drop();
        x.t.sorted(by, x.held(changed));
    }

    pub fn picked(x: *Table, changed: GivenIn(Ui.Table, "picked", 1)) void {
        if (x.r == null) return changed.drop();
        x.t.picked(x.held(changed));
    }

    pub fn picks(x: *Table, keys: []const u64) void {
        if (x.r != null) x.t.picks(keys);
    }

    pub fn lit(x: *Table, keys: []const u64) void {
        if (x.r != null) x.t.lit(keys);
    }

    pub fn hovered(x: *Table, changed: GivenIn(Ui.Table, "hovered", 1)) void {
        if (x.r == null) return changed.drop();
        x.t.hovered(x.held(changed));
    }

    pub fn opened(x: *Table, run: GivenIn(Ui.Table, "opened", 1)) void {
        if (x.r == null) return run.drop();
        x.t.opened(x.held(run));
    }

    pub fn folded(x: *Table, changed: GivenIn(Ui.Table, "folded", 1)) void {
        if (x.r == null) return changed.drop();
        x.t.folded(x.held(changed));
    }

    pub fn dragged(x: *Table, dropped: GivenIn(Ui.Table, "dragged", 1)) void {
        if (x.r == null) return dropped.drop();
        x.t.dragged(x.held(dropped));
    }

    pub fn empty(x: *Table, said: []const u8) void {
        if (x.r != null) x.t.empty(said);
    }

    pub fn show(x: *Table, keys: []const u64) void {
        if (x.r != null) x.t.show(keys);
    }
};
