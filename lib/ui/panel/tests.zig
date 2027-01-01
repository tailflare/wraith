//! A panel's two sides together.

const std = @import("std");
const math = @import("lib_math");
const skry = @import("wraith_ui").skry;
const Skry = @import("wraith_ui").Skry;
const Editor = @import("Editor.zig");
const Layout = @import("Layout.zig");
const Panel = @import("Panel.zig");
const Tree = @import("Tree.zig");
const Id = Tree.Id;
const controls = @import("controls.zig");
const Rect = @import("../draw/paint.zig").Rect;
const Vec2f = @import("lib_math").Vec2f;

const testing = std.testing;
const c = @import("lib_imgui").c;
const Surface = @import("../surface/Surface.zig");
const Ui = @import("wraith_ui").Wraith.Ui;
const fixed = @import("lib_view").keys.fixed;

/// Fills a surface, both sides on this thread.
const Test = struct {
    s: Surface,
    p: *Panel,
    rung: u32 = 0,

    shown: Rect = .{ .x = 0, .y = 0, .w = width, .h = height },

    /// The window's.
    tall: u32 = height,

    const width = 300;
    const height = 200;

    fn init(t: *Test, ctx: anytype, comptime build: fn (@TypeOf(ctx), Ui.View) void) !void {
        t.* = .{ .s = try .init(testing.allocator, Surface.test_options), .p = undefined };
        errdefer t.s.deinit();
        t.p = try .create(.{ .a = testing.allocator, .build = .init(ctx, build), .wake = .{ .ctx = t, .func = rang } });
    }

    fn deinit(t: *Test) void {
        t.p.destroy();
        t.s.deinit();
    }

    fn rang(ctx: *anyopaque) void {
        const t: *Test = @ptrCast(@alignCast(ctx));
        t.rung += 1;
    }

    /// With `run` before each.
    fn frames(t: *Test, n: usize) void {
        for (0..n) |_| {
            t.p.run();
            t.frame();
        }
    }

    fn frame(t: *Test) void {
        t.s.begin(width, t.tall, 1, 0.02);
        defer t.s.end();
        c.ImGui_SetNextWindowPos(.{ .x = 0, .y = 0 }, c.ImGuiCond_Always);
        c.ImGui_SetNextWindowSize(.{ .x = width, .y = @floatFromInt(t.tall) }, c.ImGuiCond_Always);
        _ = c.ImGui_Begin("Test", null, c.ImGuiWindowFlags_NoDecoration);
        defer c.ImGui_End();
        t.s.ui.begin();
        t.p.show(&t.s.ui, t.shown);
    }

    fn at(t: *Test, x: f32, y: f32) void {
        t.s.mouse(.{ .x = x, .y = y });
        t.frames(2);
    }

    /// Without `run` in between.
    fn click(t: *Test, x: f32, y: f32) void {
        t.at(x, y);
        for ([_]bool{ true, false }) |down| {
            t.s.button(.left, down);
            t.frame();
        }
    }
};

const Thing = struct {
    on: bool = false,
    value: f64 = 0,
    name: [32]u8 = undefined,
    len: usize = 0,
    builds: u32 = 0,
    clicks: u32 = 0,

    /// Text length at Enter.
    entered: usize = 0,

    /// Times it was left, and whether the last was by Escape.
    dones: u32 = 0,
    escaped: bool = false,
    refuse: bool = false,
    first: bool = true,

    fn build(t: *Thing, ui: Ui.View) void {
        t.builds += 1;
        if (t.first) ui.toggle("On", t.on, .init(t, setOn));
        ui.slider("", t.value, .{ .min = 0, .max = 10, .step = 1 }, .init(t, setValue));
        ui.field("", t.name[0..t.len], .init(t, setName), .init(t, enter), .init(t, finish));
        ui.with(.{ .width = 100 }).button("Go", .init(t, go));
        ui.with(.{ .width = 100, .enabled = false }).button("Not", .init(t, go));
    }

    fn setOn(t: *Thing, on: bool) void {
        if (!t.refuse) t.on = on;
    }

    fn setValue(t: *Thing, value: f64) void {
        t.value = value;
    }

    /// In capitals.
    fn setName(t: *Thing, name: []const u8) void {
        t.len = @min(name.len, t.name.len);
        std.ascii.upperString(t.name[0..t.len], name[0..t.len]);
    }

    fn enter(t: *Thing, name: []const u8) void {
        t.entered = name.len;
        t.len = 0;
    }

    fn finish(t: *Thing, escaped: bool) void {
        t.dones += 1;
        t.escaped = escaped;
    }

    fn go(t: *Thing) void {
        t.clicks += 1;
        t.first = false;
    }
};

test "built once, then only as something's done" {
    var x: Thing = .{};
    var t: Test = undefined;
    try t.init(&x, Thing.build);
    defer t.deinit();
    t.frames(10);
    try testing.expectEqual(1, x.builds);
    t.p.changed();
    t.p.changed();
    try testing.expectEqual(1, t.rung);
    t.frames(3);
    try testing.expectEqual(2, x.builds);
    // Closed, it isn't built or told
    t.p.setOpen(false);
    t.frames(2);
    t.p.changed();
    t.frames(2);
    try testing.expectEqual(2, x.builds);
    try testing.expect(t.p.tree == null);
    t.p.setOpen(true);
    t.frames(2);
    try testing.expectEqual(3, x.builds);
}

test "a switch moves before its handler's run, and back if it's refused" {
    var x: Thing = .{};
    var t: Test = undefined;
    try t.init(&x, Thing.build);
    defer t.deinit();
    t.click(280, 18);
    const id = t.p.tree.?.root.first.?.id;
    const hasState = struct {
        fn of(p: *Panel, i: Id) bool {
            const k = p.laid.states.get(i).?;
            return k.n > p.answered and k.now.on;
        }
    }.of;
    try testing.expect(!x.on and hasState(t.p, id) and t.rung == 1);
    t.frames(1);
    try testing.expect(x.on and !hasState(t.p, id) and x.builds == 2);
    try testing.expect(t.p.tree.?.root.first.?.what.toggle.on);
    x.refuse = true;
    t.click(280, 18);
    t.frames(1);
    try testing.expect(x.on and t.p.tree.?.root.first.?.what.toggle.on);
}

test "a slider's dragged by its steps, and only the last of them's heard" {
    var x: Thing = .{};
    var t: Test = undefined;
    try t.init(&x, Thing.build);
    defer t.deinit();
    t.at(10, 64);
    t.s.button(.left, true);
    for (0..20) |i| {
        t.s.mouse(.{ .x = 10 + @as(f32, @floatFromInt(i)) * 20, .y = 64 });
        t.frame();
    }
    try testing.expectEqual(1, t.p.said.items.len);
    t.frames(1);
    try testing.expectEqual(10, x.value);
    try testing.expectEqual(2, x.builds);
    t.s.mouse(.{ .x = 110, .y = 64 });
    t.frames(2);
    try testing.expect(x.value > 2 and x.value < 8 and x.value == @round(x.value));
}

/// A slider that takes any value.
const Slid = struct {
    value: f64,

    fn build(x: *Slid, ui: Ui.View) void {
        ui.slider("", x.value, .{ .min = 0, .max = 1 }, .init(x, set));
    }

    fn set(x: *Slid, to: f64) void {
        x.value = to;
    }

    fn dragged(start: f64, from: f32, to: f32) !f64 {
        var x: Slid = .{ .value = start };
        var t: Test = undefined;
        try t.init(&x, Slid.build);
        defer t.deinit();
        t.at(from, 14);
        t.s.button(.left, true);
        t.frames(1);
        t.s.mouse(.{ .x = to, .y = 14 });
        t.frames(2);
        return x.value;
    }
};

test "a slider's held by all of its handle, past either end of its line" {
    const a = try Slid.dragged(0.5, 60, 50);
    const b = try Slid.dragged(0.5, 60, 100);
    const wide: f32 = @floatCast(50 / (b - a));
    const left = 50 - @as(f32, @floatCast(a)) * wide;
    const middle = left + wide / 2;
    try testing.expectApproxEqAbs(0.5, try Slid.dragged(0, left - 4, middle - 4), 0.01);
    try testing.expectApproxEqAbs(0.5, try Slid.dragged(1, left + wide + 4, middle + 4), 0.01);
    // Not moved, so not changed
    try testing.expectEqual(0.503, try Slid.dragged(0.503, middle + 4, middle + 4));
    // Past the handle doesn't grab it
    try testing.expectEqual(1, try Slid.dragged(1, left + wide + 8, middle));
}

const Stepped = struct {
    value: f64 = 1228588,

    fn build(x: *Stepped, ui: Ui.View) void {
        ui.with(.{ .width = 200 }).stepper("", x.value, .{ .min = 0, .max = 1230000, .step = 1000 }, .init(x, set));
    }

    fn set(x: *Stepped, to: f64) void {
        x.value = to;
    }
};

test "a stepper's buttons change it by its step from where it is, within its range, and a click on it types" {
    var x: Stepped = .{};
    var t: Test = undefined;
    try t.init(&x, Stepped.build);
    defer t.deinit();
    t.frames(2);
    const right = t.p.tree.?.root.first.?.at.right();
    t.click(right - 10, 18);
    t.frames(2);
    try testing.expectEqual(1229588, x.value);
    t.click(right - 10, 18);
    t.frames(2);
    try testing.expectEqual(1230000, x.value);
    t.click(10, 18);
    t.frames(2);
    try testing.expectEqual(1229000, x.value);
    t.click(right / 2, 18);
    t.frames(3);
    write(&t, "1234", c.ImGuiKey_Enter);
    try testing.expectEqual(1234, x.value);
    // A step every 8 pixels
    t.at(100, 18);
    t.s.button(.left, true);
    t.frames(1);
    for ([_]f32{ 110, 121, 133 }) |to| {
        t.s.mouse(.{ .x = to, .y = 18 });
        t.frames(2);
    }
    t.s.button(.left, false);
    t.frames(3);
    try testing.expectEqual(5234, x.value);
    // Drags don't start typing
    write(&t, "7", c.ImGuiKey_Enter);
    try testing.expectEqual(5234, x.value);
    // Repeats while held
    t.at(right - 10, 18);
    t.s.button(.left, true);
    t.frames(120);
    t.s.button(.left, false);
    t.frames(2);
    try testing.expect(x.value > 8000);
}

fn write(t: *Test, text: []const u8, last: c.ImGuiKey) void {
    for (text) |letter| {
        t.s.char(letter);
        t.frames(1);
    }
    for ([_]bool{ true, false }) |down| {
        t.s.key(last, down);
        t.frames(1);
    }
    t.frames(2);
}

test "a slider's value is typed as it's clicked, or the slider is with Ctrl or Shift" {
    var x: Thing = .{ .value = 2 };
    var t: Test = undefined;
    try t.init(&x, Thing.build);
    defer t.deinit();
    t.click(270, 64);
    t.frames(3);
    // The old text is selected
    write(&t, "7", c.ImGuiKey_Enter);
    try testing.expectEqual(7, x.value);
    for ([_]c.ImGuiKey{ c.ImGuiMod_Ctrl, c.ImGuiMod_Shift }, [_]f32{ 4, 5 }) |mod, to| {
        t.s.key(mod, true);
        t.click(110, 64);
        t.s.key(mod, false);
        t.frames(3);
        // The click doesn't change it
        try testing.expect(x.value != 3);
        write(&t, &.{'0' + @as(u8, @intFromFloat(to))}, c.ImGuiKey_Enter);
        try testing.expectEqual(to, x.value);
    }
    t.click(270, 64);
    t.frames(3);
    write(&t, "9", c.ImGuiKey_Escape);
    try testing.expectEqual(5, x.value);
    // Over the maximum, and set by clicking away
    t.click(270, 64);
    t.frames(3);
    t.s.char('4');
    t.s.char('2');
    t.frames(3);
    t.click(150, 190);
    t.frames(2);
    try testing.expectEqual(10, x.value);
}

const Items = struct {
    value: i64 = 2,
    choices: [40]Ui.Choice = undefined,

    fn build(x: *Items, ui: Ui.View) void {
        for (&x.choices, 0..) |*to, i| to.* = .{ .value = @intCast(i * 2), .label = .from(if (i == 30) "Tear Balm" else "Potion") };
        ui.pick("", @as([]const Ui.Choice, &x.choices), x.value, .init(x, set));
    }

    fn set(x: *Items, to: i64) void {
        x.value = to;
    }
};

const Noted = struct {
    value: i64 = 0,

    fn build(x: *Noted, ui: Ui.View) void {
        ui.pick("", &[_]Ui.Choice{ .{ .value = 0, .label = .from("All"), .note = .from("7") }, .{ .value = 1, .label = .from("Swords") } }, x.value, .init(x, set));
    }

    fn set(x: *Noted, to: i64) void {
        x.value = to;
    }
};

test "a choice with a note is picked by its name, and its value can't be typed" {
    var x: Noted = .{};
    var t: Test = undefined;
    try t.init(&x, Noted.build);
    defer t.deinit();
    t.click(150, 18);
    t.frames(4);
    write(&t, "swo", c.ImGuiKey_Enter);
    try testing.expectEqual(1, x.value);
    t.s.key(c.ImGuiMod_Ctrl, true);
    t.click(150, 18);
    t.s.key(c.ImGuiMod_Ctrl, false);
    t.frames(3);
    write(&t, "all", c.ImGuiKey_Enter);
    try testing.expectEqual(0, x.value);
}

test "one's picked from the sheet, found by its name, or typed though it isn't there" {
    var x: Items = .{};
    var t: Test = undefined;
    try t.init(&x, Items.build);
    defer t.deinit();
    t.click(150, 18);
    t.frames(4);
    write(&t, "tear", c.ImGuiKey_Enter);
    try testing.expectEqual(60, x.value);
    t.s.key(c.ImGuiMod_Ctrl, true);
    t.click(150, 18);
    t.s.key(c.ImGuiMod_Ctrl, false);
    t.frames(3);
    write(&t, "0x1F", c.ImGuiKey_Enter);
    try testing.expectEqual(31, x.value);
}

test "what's typed stays as it's built again, as the handler has it" {
    var x: Thing = .{};
    var t: Test = undefined;
    try t.init(&x, Thing.build);
    defer t.deinit();
    t.click(150, 110);
    for ("wraith") |letter| {
        t.s.char(letter);
        t.frames(1);
    }
    t.frames(4);
    try testing.expectEqualStrings("WRAITH", x.name[0..x.len]);
    const id = t.p.tree.?.root.first.?.next.?.next.?.id;
    try testing.expectEqualStrings("WRAITH", t.p.laid.states.get(id).?.text.?.get());
    t.s.char('s');
    t.frames(4);
    try testing.expectEqualStrings("WRAITHS", x.name[0..x.len]);
    for ([_]bool{ true, false }) |down| {
        t.s.key(c.ImGuiKey_Enter, down);
        t.frames(2);
    }
    t.frames(2);
    try testing.expectEqual(7, x.entered);
    try testing.expectEqualStrings("", t.p.laid.states.get(id).?.text.?.get());
    try testing.expectEqual(1, x.dones);

    // A click elsewhere keeps the typed text
    t.click(150, 110);
    t.s.char('a');
    t.frames(4);
    try testing.expectEqual(1, x.dones);
    t.click(350, 290);
    t.frames(4);
    try testing.expectEqual(2, x.dones);
    try testing.expect(!x.escaped);
    try testing.expectEqualStrings("A", x.name[0..x.len]);

    // Escape, and the old text
    t.click(150, 110);
    t.s.char('b');
    t.frames(4);
    for ([_]bool{ true, false }) |down| {
        t.s.key(c.ImGuiKey_Escape, down);
        t.frames(2);
    }
    t.frames(2);
    try testing.expectEqual(3, x.dones);
    try testing.expect(x.escaped);
    try testing.expectEqualStrings("A", x.name[0..x.len]);
    try testing.expectEqual(7, x.entered);
}

const Asking = struct {
    len: usize = 0,

    fn build(x: *Asking, ui: Ui.View) void {
        ui.with(.{ .on = true }).field("", "", .init(x, set), .none, .none);
    }

    fn set(x: *Asking, text: []const u8) void {
        x.len = text.len;
    }
};

test "a field that's on has the keyboard as it's first seen, till it's left" {
    var x: Asking = .{};
    var t: Test = undefined;
    try t.init(&x, Asking.build);
    defer t.deinit();
    t.frames(6);
    // It only undoes once typed in
    try testing.expect(t.s.typing != null and !t.s.undoes);
    t.s.char('a');
    t.frames(4);
    try testing.expectEqual(1, x.len);
    try testing.expect(t.s.undoes);
    for ([_]bool{ true, false }) |down| {
        t.s.key(c.ImGuiKey_Enter, down);
        t.frames(2);
    }
    t.s.char('b');
    t.frames(4);
    try testing.expect(x.len <= 1);
}

test "a field that comes above a table with the keyboard takes it" {
    const Renaming = struct {
        asks: bool = false,
        len: usize = 0,

        fn build(x: *@This(), ui: Ui.View) void {
            const in = ui.with(.{ .spacing = 0 }).column();
            if (x.asks) in.with(.{ .on = true }).field("", "", .init(x, set), .none, .none);
            _ = in.with(.{ .key = .from("rows") }).tableOf(&[_]Ui.Column{.{ .sorts = false }}, &[_]u64{ 1, 2, 3, 4 }, .init(x, row));
        }

        fn row(_: *@This(), ui: Ui.View, _: u64) void {
            ui.text("One");
        }

        fn set(x: *@This(), text: []const u8) void {
            x.len = text.len;
        }
    };
    var x: Renaming = .{};
    var t: Test = undefined;
    try t.init(&x, Renaming.build);
    defer t.deinit();
    t.frames(3);
    t.click(80, 40);
    t.frames(3);
    x.asks = true;
    t.p.changed();
    t.frames(6);
    t.s.char('a');
    t.frames(4);
    try testing.expectEqual(1, x.len);
}

const Sides = struct {
    ran: [2]u32 = @splat(0),

    fn build(x: *Sides, ui: Ui.View) void {
        const row = ui.with(.{ .spacing = 0 }).row();
        for (&x.ran, [_]Ui.Column{ .{ .title = .from("A") }, .{ .title = .from("B") } }) |*n, column| {
            const side = row.with(.{ .grow = 1 }).column();
            _ = side.tableOf(&[_]Ui.Column{column}, &[_]u64{ 1, 2 }, .init(x, one));
            side.command("Run", fixed("Delete").slice(), .init(n, struct {
                fn f(of: *u32) void {
                    of.* += 1;
                }
            }.f));
        }
    }

    fn one(_: *Sides, ui: Ui.View, _: u64) void {
        ui.text("Thing");
    }
};

test "the commands of one of two tables side by side are by where the keyboard is, or the mouse" {
    var x: Sides = .{};
    var t: Test = undefined;
    try t.init(&x, Sides.build);
    defer t.deinit();
    t.frames(4);
    t.click(40, 32 + 15);
    t.frames(2);
    // The row keeps the keyboard
    t.at(Test.width - 40, 32 + 15);
    for ([_]bool{ true, false }) |down| {
        t.s.key(c.ImGuiKey_Delete, down);
        t.frames(2);
    }
    try testing.expectEqualSlices(u32, &.{ 1, 0 }, &x.ran);
}

test "a click goes to the same thing once it's built again, or nowhere" {
    var x: Thing = .{};
    var t: Test = undefined;
    try t.init(&x, Thing.build);
    defer t.deinit();
    t.click(50, 156);
    for ([_]bool{ true, false }) |down| {
        t.s.button(.left, down);
        t.frame();
    }
    // Both before `run`, the second after a build moved it
    try testing.expectEqual(0, x.clicks);
    try testing.expectEqual(2, t.p.said.items.len);
    t.frames(1);
    try testing.expectEqual(2, x.clicks);
    // Disabled buttons aren't clicked
    t.click(50, 156);
    t.frames(1);
    try testing.expectEqual(2, x.clicks);
    // Gone before it's handled
    x.first = true;
    t.p.changed();
    t.frames(2);
    t.click(280, 18);
    x.first = false;
    t.p.changed();
    t.frames(1);
    try testing.expect(!x.on);
}

const Long = struct {
    live: u32 = 0,
    builds: u32 = 0,
    rows: u32 = 0,
    working: ?Work = null,

    /// A promise with nobody's runtime.
    const Work = struct {
        done: bool = false,
        task: ?struct { self: ?*anyopaque, call: *const fn (self: ?*anyopaque) callconv(.c) void, drop: *const fn (self: ?*anyopaque) callconv(.c) void } = null,
        dropped: bool = false,

        pub fn settled(w: *Work) bool {
            return w.done;
        }

        pub fn take(_: *Work) Skry.Failure {
            return @fromBackingInt(0);
        }

        pub fn then(w: *Work, task: anytype, _: Skry.Queue) void {
            w.task = .{ .self = task.self, .call = task.table.?.call, .drop = task.table.?.drop.? };
        }

        pub fn cancel(_: *Work) bool {
            return false;
        }

        pub fn drop(w: *Work) void {
            w.dropped = true;
        }

        fn finish(w: *Work) void {
            w.done = true;
            w.task.?.call(w.task.?.self);
            w.task.?.drop(w.task.?.self);
        }
    };

    fn build(x: *Long, ui: Ui.View) void {
        x.builds += 1;
        ui.action("Load", .init(x, load));
        ui.live(100, .init(x, part));
        ui.list(1_000_000, 20, .init(x, row));
    }

    fn part(x: *Long, ui: Ui.View) void {
        x.live += 1;
        ui.text("Live");
    }

    fn row(x: *Long, ui: Ui.View, i: u64) void {
        x.rows += 1;
        _ = i;
        ui.text("Row");
    }

    fn load(x: *Long) Skry.Done {
        x.working = .{};
        return .from(&x.working.?);
    }
};

test "a live part's built by itself, and a list's rows as they're scrolled to" {
    var x: Long = .{};
    var t: Test = undefined;
    try t.init(&x, Long.build);
    defer t.deinit();
    t.frames(52);
    // Every 5 of 20 ms
    try testing.expect(x.live >= 8 and x.live <= 12);
    try testing.expectEqual(1, x.builds);
    const before = x.rows;
    const list = &t.p.tree.?.root.last.?.what.list;
    t.s.mouse(.{ .x = 100, .y = 100 });
    for (0..40) |_| {
        t.s.wheel(0, -5);
        t.frames(1);
    }
    t.frames(20);
    try testing.expect(list.span.from > 50 and list.span.to < 1000);
    try testing.expect(x.rows > before and x.rows < 2000);
    // Only visible rows are built
    const scrolled = list.span;
    t.frames(10);
    try testing.expectEqual(scrolled, list.span);
    // The same after a rebuild
    t.p.changed();
    t.frames(1);
    try testing.expectEqual(scrolled, t.p.tree.?.root.last.?.what.list.span);
}

test "a list starts at its row, and stays where it's scrolled to from there" {
    const At = struct {
        fn build(x: *@This(), ui: Ui.View) void {
            ui.listAt(1000, 20, 500, .init(x, row));
        }

        fn row(_: *@This(), ui: Ui.View, _: u64) void {
            ui.text("Row");
        }
    };
    var x: At = .{};
    var t: Test = undefined;
    try t.init(&x, At.build);
    defer t.deinit();
    t.frames(5);
    const span = t.p.tree.?.root.last.?.what.list.span;
    try testing.expect(span.from < 500 and span.to > 500 and span.from > 400 and span.to < 600);
    t.s.mouse(.{ .x = 100, .y = 100 });
    for (0..40) |_| {
        t.s.wheel(0, 5);
        t.frames(1);
    }
    t.p.changed();
    t.frames(20);
    try testing.expect(t.p.tree.?.root.last.?.what.list.span.from < span.from);
}

test "a button's busy till its work's done, even if the panel's gone by then" {
    var x: Long = .{};
    var t: Test = undefined;
    try t.init(&x, Long.build);
    t.click(30, 18);
    t.frames(2);
    try testing.expect(t.p.tree.?.root.first.?.what.action.busy);
    t.click(30, 18);
    t.frames(2);
    try testing.expectEqual(0, t.p.said.items.len);
    const rung = t.rung;
    x.working.?.finish();
    try testing.expectEqual(rung + 1, t.rung);
    t.frames(1);
    try testing.expect(x.working.?.dropped and !t.p.tree.?.root.first.?.what.action.busy);
    t.click(30, 18);
    t.frames(1);
    try testing.expect(t.p.busy.items.len == 1);
    t.deinit();
    x.working.?.finish();
}

test "folded, it stays so while it's closed" {
    const build = struct {
        fn f(_: *u32, ui: Ui.View) void {
            ui.section("One").text("In it");
        }
    }.f;
    var none: u32 = 0;
    var t: Test = undefined;
    try t.init(&none, build);
    defer t.deinit();
    t.frames(2);
    const tall = t.p.tree.?.root.at.h;
    t.click(50, 10);
    t.frames(20);
    const folded = t.p.tree.?.root.at.h;
    try testing.expect(folded < tall);
    t.p.setOpen(false);
    t.frames(5);
    t.p.setOpen(true);
    t.frames(2);
    try testing.expectEqual(folded, t.p.tree.?.root.at.h);
}

const Places = struct {
    pressed: u32 = 0,
    twice: u32 = 0,
    inner: u32 = 0,
    grabbed: bool = false,
    over: bool = false,

    fn build(t: *Places, ui: Ui.View) void {
        // Two to a line, so three lines
        const flow = ui.with(.{ .spacing = 0 }).flow();
        for (0..5) |_| flow.with(.{ .width = 140 }).canvas(10, .none);
        const place = ui.column();
        place.press(.init(t, press));
        place.doubled(.init(t, double));
        place.with(.{ .aspect = 6 }).canvas(0, .init(t, draw));
        place.with(.{ .width = 100 }).button("In it", .init(t, go));
    }

    fn press(t: *Places) void {
        t.pressed += 1;
    }

    fn double(t: *Places) void {
        t.twice += 1;
    }

    fn go(t: *Places) void {
        t.inner += 1;
    }

    fn draw(t: *Places, d: Ui.Draw, size: Vec2f) void {
        std.debug.assert(size.x == Test.width and size.y == Test.width / 6);
        t.over = d.hovered();
        t.grabbed = d.grabIn(1, .{ .x = 0, .y = 0 }, .{ .x = 20, .y = 50 }).hovered;
    }
};

test "a place is clicked as one, but for what's used in it" {
    var x: Places = .{};
    var t: Test = undefined;
    try t.init(&x, Places.build);
    defer t.deinit();
    t.frames(3);
    // On the flow, the canvas, its grab, the button
    t.click(150, 25);
    t.frames(2);
    try testing.expectEqual(0, x.pressed);
    try testing.expect(!x.over);
    t.click(150, 60);
    t.frames(2);
    try testing.expectEqual(1, x.pressed);
    try testing.expectEqual(0, x.twice);
    try testing.expect(x.over);
    t.click(150, 60);
    t.frames(2);
    try testing.expectEqual(2, x.pressed);
    try testing.expectEqual(1, x.twice);
    t.click(10, 60);
    t.frames(2);
    try testing.expect(x.grabbed);
    try testing.expectEqual(2, x.pressed);
    t.click(50, 110);
    t.frames(2);
    try testing.expectEqual(2, x.pressed);
    try testing.expectEqual(1, x.inner);
}

/// A button, a list scrolling in part of it, and a dialog after a click.
const Asks = struct {
    asking: bool = false,
    clicks: u32 = 0,
    closed: u32 = 0,
    last_row: u64 = 0,
    title: []const u8 = "Sure?",

    fn build(t: *Asks, ui: Ui.View) void {
        ui.with(.{ .width = 100 }).button("Ask", .init(t, ask));
        ui.scroll(60).list(1000, 20, .init(t, row));
        if (!t.asking) return;
        const d = ui.with(.{ .key = .from("sure"), .width = 200 }).dialog(t.title, .init(t, close));
        d.text("It can't be undone.");
    }

    fn row(t: *Asks, ui: Ui.View, i: u64) void {
        t.last_row = @max(t.last_row, i);
        ui.text("row");
    }

    fn ask(t: *Asks) void {
        t.clicks += 1;
        t.asking = true;
    }

    fn close(t: *Asks) void {
        t.closed += 1;
        t.asking = false;
    }
};

test "a dialog with no title stays till a click elsewhere" {
    var x: Asks = .{ .title = "" };
    var t: Test = undefined;
    try t.init(&x, Asks.build);
    defer t.deinit();
    t.frames(4);
    for (1..3) |n| {
        t.click(50, 18);
        t.frames(20);
        try testing.expect(x.asking);
        try testing.expectEqual(n - 1, x.closed);
        t.click(2, 2);
        t.frames(5);
        try testing.expect(!x.asking);
        try testing.expectEqual(n, x.closed);
    }
}

test "a dialog's over the rest till it's closed, and a list in what scrolls builds what's seen" {
    var x: Asks = .{};
    var t: Test = undefined;
    try t.init(&x, Asks.build);
    defer t.deinit();
    t.frames(4);
    // Default rows first, then the visible rows
    x.last_row = 0;
    t.at(50, 80);
    t.s.wheel(0, -40);
    t.frames(6);
    try testing.expect(x.last_row > 40 and x.last_row < 400);
    t.click(50, 18);
    t.frames(20);
    try testing.expectEqual(1, x.clicks);
    t.click(50, 18);
    t.frames(4);
    try testing.expectEqual(1, x.clicks);
    for ([_]bool{ true, false }) |down| {
        t.s.key(c.ImGuiKey_Escape, down);
        t.frame();
    }
    t.frames(4);
    try testing.expectEqual(1, x.closed);
    t.click(50, 18);
    t.frames(4);
    try testing.expectEqual(2, x.clicks);
}

/// A tree with a group and many rows, under a toolbar.
const Sorted = struct {
    keys: [1000]u64 = undefined,
    shapes: [1000]Ui.Shape = undefined,
    open: bool = true,
    by: Ui.Sort = .{ .column = 0 },
    picked: [8]u64 = undefined,
    count: usize = 0,
    opened: u64 = 0,
    shown: ?u64 = null,
    rows: u32 = 0,
    ran: u64 = 0,
    menu: u32 = 0,
    wanted: usize = 0,
    value: f64 = 5,

    fn build(x: *Sorted, ui: Ui.View) void {
        const all = ui.with(.{ .spacing = 0 }).column();
        const bar = all.toolbar();
        bar.with(.{ .width = 100 }).search("Filter", "", .init(x, search));
        const more = bar.with(.{ .width = 60 }).menu("More");
        more.command("First", &.{}, .init(x, first));
        more.line();
        more.command("Second", &.{}, .init(x, second));
        bar.with(.{ .width = 100 }).number("X", x.value, .{ .min = 0, .max = 100, .step = 1 }, .init(x, setValue));
        const count: usize = if (x.open) x.keys.len else 1;
        for (x.keys[0..count], x.shapes[0..count], 0..) |*key, *shape, i| {
            key.* = 100 + i;
            shape.* = .{ .depth = if (i == 0) 0 else 1, .folds = i == 0, .open = x.open };
        }
        const t = all.tableOf(&[_]Ui.Column{ .{ .title = .from("Name") }, .{ .title = .from("Size"), .down = true } }, @as([]const u64, x.keys[0..count]), .init(x, row));
        t.tree(@as([]const Ui.Shape, x.shapes[0..count]));
        t.sorted(x.by, .init(x, sort));
        t.picked(.init(x, pick));
        t.opened(.init(x, run));
        t.folded(.init(x, fold));
        if (x.shown) |key| t.show(&[_]u64{key});
    }

    fn row(x: *Sorted, ui: Ui.View, i: u64) void {
        x.rows += 1;
        ui.text("Thing");
        ui.with(.{ .width = 60 }).button("Go", .init(x, go));
        ui.command("Run", fixed("Delete").slice(), .init(&x.keys[@intCast(i)], struct {
            fn f(key: *u64) void {
                key.* += 5000;
            }
        }.f));
    }

    fn search(x: *Sorted, text: []const u8) void {
        x.wanted = text.len;
    }

    fn first(x: *Sorted) void {
        x.menu = 1;
    }

    fn second(x: *Sorted) void {
        x.menu = 2;
    }

    fn setValue(x: *Sorted, to: f64) void {
        x.value = to;
    }

    fn sort(x: *Sorted, by: Ui.Sort) void {
        x.by = by;
    }

    fn pick(x: *Sorted, keys: []const u64) void {
        x.count = keys.len;
        for (keys[0..@min(keys.len, x.picked.len)], 0..) |key, i| x.picked[i] = key;
    }

    fn run(x: *Sorted, key: u64) void {
        x.opened = key;
    }

    fn fold(x: *Sorted, key: u64, open: bool) void {
        std.debug.assert(key == 100);
        x.open = open;
    }

    fn go(x: *Sorted) void {
        x.ran += 1;
    }
};

/// The middle of row `i`, under a toolbar and the titles.
fn rowAt(i: f32) f32 {
    return 35 + 32 + 30 * i + 15;
}

test "a table in a section has what's left of the panel while that's open" {
    const Folding = struct {
        fn build(_: *@This(), ui: Ui.View) void {
            const in = ui.with(.{ .spacing = 0 }).column().section("Rows");
            _ = in.tableOf(&[_]Ui.Column{.{ .sorts = false }}, &[_]u64{1}, .init(@as(*u8, &spare), row));
            in.button("After", .init(@as(*u8, &spare), after));
        }

        var spare: u8 = 0;

        fn row(_: *u8, ui: Ui.View, _: u64) void {
            ui.text("One");
        }

        fn after(_: *u8) void {}
    };
    var x: Folding = .{};
    var t: Test = undefined;
    try t.init(&x, Folding.build);
    defer t.deinit();
    t.frames(3);
    const section = t.p.tree.?.root.first.?.first.?;
    try testing.expectEqual(Test.height, section.at.h);
    try testing.expect(section.first.?.at.h > 100);
    try testing.expectEqual(section.at.h, section.last.?.at.y + section.last.?.at.h);
    t.click(60, 12);
    t.frames(60);
    try testing.expect(t.p.tree.?.root.first.?.first.?.at.h < 60);
}

test "what scrolls is as tall as it can be with a table in it, and else as tall as its contents" {
    const Two = struct {
        fn build(_: *@This(), ui: Ui.View) void {
            const a = ui.scroll(90);
            a.text("Above");
            _ = a.tableOf(&[_]Ui.Column{.{ .sorts = false }}, &[_]u64{1}, .init(@as(*u8, &spare), row));
            ui.scroll(90).text("Alone");
        }

        var spare: u8 = 0;

        fn row(_: *u8, ui: Ui.View, _: u64) void {
            ui.text("One");
        }
    };
    var x: Two = .{};
    var t: Test = undefined;
    try t.init(&x, Two.build);
    defer t.deinit();
    t.frames(3);
    const first = t.p.tree.?.root.first.?;
    try testing.expectEqual(90, first.at.h);
    // In whole pixels
    try testing.expectApproxEqAbs(90, first.last.?.at.bottom(), 1);
    try testing.expect(first.next.?.at.h < 40);
}

test "a table's sorted, picked, opened and folded, with only what's seen built" {
    var x: Sorted = .{};
    var t: Test = undefined;
    try t.init(&x, Sorted.build);
    defer t.deinit();
    t.frames(4);
    // It fills the rest of the panel
    const table = t.p.tree.?.root.first.?.last.?;
    try testing.expectEqual(Test.height - 35, table.at.h);
    try testing.expect(x.rows < 100);

    t.click(250, 35 + 16);
    t.frames(2);
    try testing.expectEqual(Ui.Sort{ .column = 1, .down = true }, x.by);
    t.click(250, 35 + 16);
    t.frames(2);
    try testing.expectEqual(Ui.Sort{ .column = 1, .down = false }, x.by);

    t.click(80, rowAt(1));
    t.frames(1);
    try testing.expectEqualSlices(u64, &.{101}, x.picked[0..x.count]);
    t.s.key(c.ImGuiMod_Shift, true);
    t.click(80, rowAt(3));
    t.s.key(c.ImGuiMod_Shift, false);
    t.frames(2);
    try testing.expectEqualSlices(u64, &.{ 101, 102, 103 }, x.picked[0..x.count]);
    for ([_]bool{ true, false }) |down| {
        t.s.key(c.ImGuiKey_Enter, down);
        t.frames(1);
    }
    t.frames(1);
    try testing.expectEqual(103, x.opened);

    // Using a control in a row doesn't select the row
    t.click(170, rowAt(2));
    t.frames(1);
    try testing.expectEqual(1, x.ran);
    try testing.expectEqual(3, x.count);

    // Scrolled to, without reporting it
    x.shown = 600;
    t.p.changed();
    t.frames(6);
    const span = Tree.spanOf(t.p.tree.?.root.first.?.last.?);
    try testing.expect(span.from <= 500 and span.to > 500 and span.from > 400);
    try testing.expectEqual(3, x.count);
    t.s.mouse(.{ .x = 80, .y = rowAt(1) });
    t.frames(1);
    for (0..250) |_| {
        t.s.wheel(0, 10);
        t.frames(1);
    }
    t.frames(20);
    t.click(14, rowAt(0));
    t.frames(3);
    try testing.expect(!x.open);
}

test "what's picked pushing the rows down under a held button picks no more of them" {
    const Moving = struct {
        picked: usize = 0,
        pushed: bool = false,

        fn build(x: *@This(), ui: Ui.View) void {
            const in = ui.with(.{ .spacing = 0 }).column();
            if (x.pushed) for (0..3) |_| in.text("More");
            const table = in.with(.{ .key = .from("rows") }).tableOf(&[_]Ui.Column{.{ .sorts = false }}, &[_]u64{ 1, 2, 3, 4, 5, 6, 7, 8 }, .init(x, row));
            table.picked(.init(x, setPicked));
        }

        fn row(_: *@This(), ui: Ui.View, _: u64) void {
            ui.text("One");
        }

        fn setPicked(x: *@This(), keys: []const u64) void {
            x.picked = keys.len;
            x.pushed = true;
        }
    };
    var x: Moving = .{};
    var t: Test = undefined;
    try t.init(&x, Moving.build);
    defer t.deinit();
    t.frames(3);
    t.at(80, 150);
    t.s.button(.left, true);
    t.frames(6);
    try testing.expect(x.pushed);
    try testing.expectEqual(1, x.picked);
    t.s.mouse(.{ .x = 80, .y = 100 });
    t.frames(2);
    try testing.expect(x.picked > 1);
    t.s.button(.left, false);
    t.frames(2);
}

test "a table has what it's given picked, whoever picks it, and scrolls to it" {
    const Shared = struct {
        keys: [200]u64 = undefined,
        picks: []const u64 = &.{},
        room: [200]u64 = undefined,
        hovered: ?u64 = null,

        refuses: bool = false,

        fn build(x: *@This(), ui: Ui.View) void {
            for (&x.keys, 0..) |*key, i| key.* = i;
            const table = ui.with(.{ .key = .from("rows") }).tableOf(&[_]Ui.Column{.{ .sorts = false }}, @as([]const u64, &x.keys), .init(x, row));
            table.picks(x.picks);
            table.picked(.init(x, setPicked));
            table.hovered(.init(x, setHovered));
        }

        fn row(_: *@This(), ui: Ui.View, _: u64) void {
            ui.text("One");
        }

        fn setPicked(x: *@This(), keys: []const u64) void {
            if (x.refuses) return;
            @memcpy(x.room[0..keys.len], keys);
            x.picks = x.room[0..keys.len];
        }

        fn setHovered(x: *@This(), key: ?u64) void {
            x.hovered = key;
        }

        fn state(_: *@This(), t: *Test) *@import("tables.zig").State {
            const n = t.p.tree.?.root.first.?;
            return t.p.laid.states.get(n.id).?.table.?;
        }
    };
    var x: Shared = .{};
    var t: Test = undefined;
    try t.init(&x, Shared.build);
    defer t.deinit();
    t.frames(3);
    t.click(80, 100);
    t.frames(3);
    try testing.expectEqual(1, x.picks.len);
    const clicked = x.picks[0];
    try testing.expect(x.state(&t).table.picks.are(&.{clicked}));
    try testing.expectEqual(clicked, x.hovered);

    // Selected elsewhere, far down
    x.room[0] = 3;
    x.room[1] = 150;
    x.picks = x.room[0..2];
    t.p.changed();
    t.frames(6);
    try testing.expect(x.state(&t).table.picks.are(&.{ 3, 150 }));
    const span = Tree.spanOf(t.p.tree.?.root.first.?);
    try testing.expect(span.from <= 150 and span.to > 150);

    // Refused, a click doesn't select
    x.refuses = true;
    t.click(80, 100);
    t.frames(4);
    try testing.expect(x.state(&t).table.picks.are(&.{ 3, 150 }));
}

test "a click on a canvas in a row picks the row, unless it's on something to grab" {
    const Shared = struct {
        picked: ?u64 = null,
        grabs: bool = false,

        fn build(x: *@This(), ui: Ui.View) void {
            const table = ui.with(.{ .key = .from("rows"), .size = .big }).tableOf(&[_]Ui.Column{.{ .title = .from("Picture"), .sorts = false }}, @as([]const u64, &.{ 1, 2, 3 }), .init(x, row));
            table.picked(.init(x, setPicked));
        }

        fn row(x: *@This(), ui: Ui.View, _: u64) void {
            ui.with(.{ .key = .from("picture"), .tip = .from("A picture") }).canvas(30, .init(x, paint));
        }

        fn paint(x: *@This(), d: Ui.Draw, size: Vec2f) void {
            if (x.grabs) _ = d.grabIn(1, .{ .x = 0, .y = 0 }, size);
        }

        fn setPicked(x: *@This(), keys: []const u64) void {
            x.picked = if (keys.len > 0) keys[0] else null;
        }
    };
    var x: Shared = .{};
    var t: Test = undefined;
    try t.init(&x, Shared.build);
    defer t.deinit();
    t.frames(3);
    t.click(80, 50);
    t.frames(3);
    try testing.expectEqual(1, x.picked);

    x.grabs = true;
    t.click(80, 90);
    t.frames(3);
    try testing.expectEqual(1, x.picked);

    x.grabs = false;
    t.frames(2);
    t.click(80, 90);
    t.frames(3);
    try testing.expectEqual(2, x.picked);
}

/// More tools than fit on a line.
const Crowded = struct {
    fn build(x: *Crowded, ui: Ui.View) void {
        const all = ui.with(.{ .spacing = 0 }).column();
        const bar = all.toolbar();
        for (0..4) |_| bar.with(.{ .width = 150 }).button("Go", .init(x, nothing));
        bar.with(.{ .grow = 1 }).search("Search", "", .init(x, typed));
        all.text("Under");
    }

    fn nothing(_: *Crowded) void {}

    fn typed(_: *Crowded, _: []const u8) void {}
};

test "a toolbar carries on under itself once it's full, with all of it on the panel" {
    var x: Crowded = .{};
    var t: Test = undefined;
    try t.init(&x, Crowded.build);
    defer t.deinit();
    t.frames(3);
    const all = t.p.tree.?.root.first.?;
    const bar = all.first.?;
    const search = bar.last.?;
    try testing.expect(bar.at.h > 35);
    try testing.expect(search.at.y > bar.first.?.at.y);
    try testing.expect(search.at.w > 60);
    var it = bar.first;
    while (it) |n| : (it = n.next) {
        try testing.expect(n.at.x + n.at.w <= bar.at.w);
        try testing.expect(n.at.y + n.at.h <= bar.at.h);
    }
    try testing.expectEqual(bar.at.h, all.last.?.at.y);
}

test "a toolbar with nothing in it takes no room" {
    const Bare = struct {
        fn build(_: *@This(), ui: Ui.View) void {
            const all = ui.with(.{ .spacing = 0 }).column();
            _ = all.toolbar();
            all.text("Under it");
        }
    };
    var x: Bare = .{};
    var t: Test = undefined;
    try t.init(&x, Bare.build);
    defer t.deinit();
    t.frames(2);
    const all = t.p.tree.?.root.first.?;
    try testing.expectEqual(0, all.first.?.at.h);
    try testing.expectEqual(0, all.last.?.at.y);
}

test "a toolbar's menu, search and number" {
    var x: Sorted = .{};
    var t: Test = undefined;
    try t.init(&x, Sorted.build);
    defer t.deinit();
    t.click(60, 17);
    for ("ab") |letter| {
        t.s.char(letter);
        t.frames(2);
    }
    try testing.expect(x.wanted > 0);
    t.click(140, 17);
    t.frames(3);
    // The menu's second command, past the line
    t.click(150, 29 + 6 + 24 + 9 + 12);
    t.frames(3);
    try testing.expectEqual(2, x.menu);

    t.at(230, 17);
    t.s.button(.left, true);
    t.frames(1);
    for (1..5) |i| {
        t.s.mouse(.{ .x = 230 + 5 * @as(f32, @floatFromInt(i)), .y = 17 });
        t.frames(1);
    }
    t.s.button(.left, false);
    t.frames(2);
    try testing.expectEqual(20, x.value);
    // Typed after a click, not a drag
    write(&t, "7", c.ImGuiKey_Enter);
    try testing.expectEqual(20, x.value);
    t.click(230, 17);
    t.frames(3);
    write(&t, "40", c.ImGuiKey_Enter);
    try testing.expectEqual(40, x.value);
    t.s.key(c.ImGuiMod_Ctrl, true);
    t.click(230, 17);
    t.s.key(c.ImGuiMod_Ctrl, false);
    t.frames(3);
    write(&t, "400", c.ImGuiKey_Enter);
    try testing.expectEqual(100, x.value);
}

/// Steps every 4 pixels, with a button to type over.
const TypedOver = struct {
    value: f64 = 0,
    clicks: u32 = 0,
    text: [8]u8 = undefined,
    len: usize = 0,

    fn build(x: *TypedOver, ui: Ui.View) void {
        ui.with(.{ .width = 200 }).number("", x.value, .{ .step = 1, .speed = 0.25 }, .init(x, setValue));
        const place = ui.row();
        place.typed("12", .init(x, setText));
        place.with(.{ .grow = 1 }).button("Wave", .init(x, click));
    }

    fn setValue(x: *TypedOver, to: f64) void {
        x.value = to;
    }

    fn setText(x: *TypedOver, text: []const u8) void {
        @memcpy(x.text[0..text.len], text);
        x.len = text.len;
    }

    fn click(x: *TypedOver) void {
        x.clicks += 1;
    }
};

test "a slow drag adds up to a number's steps, and a button's typed over with Ctrl or Shift" {
    var x: TypedOver = .{};
    var t: Test = undefined;
    try t.init(&x, TypedOver.build);
    defer t.deinit();
    t.frames(2);
    t.at(100, 18);
    t.s.button(.left, true);
    t.frames(1);
    for (1..29) |i| {
        t.s.mouse(.{ .x = 100 + @as(f32, @floatFromInt(i)), .y = 18 });
        t.frames(2);
    }
    t.s.button(.left, false);
    t.frames(2);
    // From where the drag began
    try testing.expect(x.value == 5 or x.value == 6);

    const y = t.p.tree.?.root.first.?.next.?.at.y + 18;
    t.click(100, y);
    t.frames(3);
    try testing.expectEqual(1, x.clicks);
    t.s.key(c.ImGuiMod_Shift, true);
    t.click(100, y);
    t.s.key(c.ImGuiMod_Shift, false);
    t.frames(3);
    write(&t, "34", c.ImGuiKey_Enter);
    try testing.expectEqual(1, x.clicks);
    try testing.expectEqualStrings("34", x.text[0..x.len]);
    t.click(100, y);
    t.frames(3);
    try testing.expectEqual(2, x.clicks);
}

test "a row's commands are on its right click, or by their keys where the keyboard is" {
    var x: Sorted = .{};
    var t: Test = undefined;
    try t.init(&x, Sorted.build);
    defer t.deinit();
    t.click(80, rowAt(1));
    t.at(80, rowAt(3));
    const id = t.p.tree.?.root.first.?.last.?.what.table.part.?.root.first.?.next.?.id;
    for ([_]bool{ true, false }) |down| {
        t.s.key(c.ImGuiKey_Delete, down);
        t.frame();
    }
    const command = t.p.tree.?.find(id).?.last.?.id;
    const heard = for (t.p.said.items) |s| {
        if (s.what == .clicked) break s.id;
    } else 0;
    try testing.expectEqual(command, heard);
    for ([_]bool{ true, false }) |down| {
        t.s.button(.right, down);
        t.frame();
    }
    try testing.expectEqual(t.p.tree.?.root.first.?.last.?.what.table.part.?.root.first.?.next.?.next.?.next.?.id, t.p.laid.menu.?.id);
}

/// A value with parts.
const Valued = struct {
    x: f64 = 1,
    entity: i64 = 2,
    asked: u32 = 0,
    put: u32 = 0,

    fn build(v: *Valued, ui: Ui.View) void {
        const s = ui.with(.{ .size = .small, .folded = true }).section("Position");
        const corner = s.corner();
        corner.with(.{ .grow = 1 }).number("X", v.x, .{}, .init(v, setX));
        corner.with(.{ .tone = .quiet, .icon = .from("undo-2") }).button("", .init(v, back));
        s.named("Length").text("1");
        ui.named("Camera").with(.{ .grow = 1 }).find("", "Two", v.entity, .init(v, all), .init(v, setEntity));
    }

    fn setX(v: *Valued, x: f64) void {
        v.x = x;
    }

    fn back(v: *Valued) void {
        v.put += 1;
    }

    fn all(v: *Valued) skry.ConstSlice(Ui.Choice) {
        v.asked += 1;
        const choices = struct {
            const all: [2]Ui.Choice = .{ .{ .value = 1, .label = .from("One") }, .{ .value = 2, .label = .from("Two") } };
        };
        return .from(&choices.all);
    }

    fn setEntity(v: *Valued, to: i64) void {
        v.entity = to;
    }
};

test "a section's corner is used while it's folded, and what's found is asked for as it opens" {
    var v: Valued = .{};
    var t: Test = undefined;
    try t.init(&v, Valued.build);
    defer t.deinit();
    t.p.look = .small;
    t.p.changed();
    t.frames(3);
    const section = t.p.tree.?.root.first.?;
    try testing.expectEqual(24, section.at.h);
    const corner = section.corner.?;
    try testing.expectEqual(108, corner.at.x);
    const reset = corner.last.?.at;
    t.click(corner.at.x + reset.x + 5, 12);
    t.frames(2);
    try testing.expectEqual(1, v.put);
    t.click(20, 12);
    t.frames(40);
    try testing.expect(t.p.tree.?.root.first.?.at.h > 48);
    t.click(20, 12);
    t.frames(40);

    try testing.expectEqual(0, v.asked);
    t.click(200, 24 + 4 + 12);
    t.frames(3);
    try testing.expectEqual(1, v.asked);
    try testing.expectEqual(2, t.p.found.?.all.len);
    // Entering nothing changes nothing
    write(&t, "", c.ImGuiKey_Enter);
    try testing.expectEqual(2, v.entity);
    t.click(200, 24 + 4 + 12);
    t.frames(3);
    write(&t, "one", c.ImGuiKey_Enter);
    try testing.expectEqual(1, v.entity);
}

const Finds = struct {
    text: [16]u8 = undefined,
    len: usize = 0,
    count: u64 = 1000,
    at: u64 = 0,
    picked: ?Ui.FinderPick = null,

    fn build(x: *Finds, ui: Ui.View) void {
        ui.with(.{ .on = true }).finder("Search", x.text[0..x.len], .{ .count = x.count, .height = 20, .at = x.at, .seen = 4, .none = .from("None") }, .init(x, row), .init(x, typed), .init(x, moved), .init(x, pick));
    }

    fn row(_: *Finds, ui: Ui.View, _: u64) void {
        ui.text("Row");
    }

    fn typed(x: *Finds, text: []const u8) void {
        x.len = @min(text.len, x.text.len);
        @memcpy(x.text[0..x.len], text[0..x.len]);
        x.count = 3;
        x.at = 0;
    }

    fn moved(x: *Finds, at: u64) void {
        x.at = at;
    }

    fn pick(x: *Finds, one: Ui.FinderPick) void {
        x.picked = one;
    }
};

test "a finder's lit row is moved and picked while it's typed in, and any is with a click" {
    var x: Finds = .{};
    var t: Test = undefined;
    try t.init(&x, Finds.build);
    defer t.deinit();
    t.frames(4);
    const press = struct {
        fn key(on: *Test, one: c.ImGuiKey) void {
            for ([_]bool{ true, false }) |down| {
                on.s.key(one, down);
                on.frames(2);
            }
        }
    }.key;
    for (0..6) |_| press(&t, c.ImGuiKey_DownArrow);
    try testing.expectEqual(6, x.at);
    // Wraps to the last, and builds rows there
    for (0..7) |_| press(&t, c.ImGuiKey_UpArrow);
    try testing.expectEqual(999, x.at);
    t.frames(4);
    try testing.expectEqual(1000, t.p.tree.?.root.first.?.what.finder.span.to);

    write(&t, "ab", c.ImGuiKey_DownArrow);
    try testing.expectEqualStrings("ab", x.text[0..x.len]);
    try testing.expectEqual(1, x.at);
    press(&t, c.ImGuiKey_Enter);
    try testing.expectEqual(Ui.FinderPick{ .at = 1, .clicked = false, .ctrl = false }, x.picked.?);

    const at = t.p.tree.?.root.first.?.at;
    t.click(at.x + 40, at.y + 38 + 2 * 20 + 10);
    t.frames(2);
    try testing.expectEqual(Ui.FinderPick{ .at = 2, .clicked = true, .ctrl = false }, x.picked.?);

    // The keys still work after a click
    x.at = 0;
    t.p.changed();
    t.frames(4);
    press(&t, c.ImGuiKey_DownArrow);
    try testing.expectEqual(1, x.at);
}

/// Rows above a key and a log.
const Mixed = struct {
    keys: [3]u64 = .{ 1, 2, 3 },
    moved: ?struct { key: u64, to: u64, place: Ui.RowPlace } = null,
    now: [16]u8 = undefined,
    len: usize = 0,
    asked: u64 = 0,
    cleared: u32 = 0,

    fn build(x: *Mixed, ui: Ui.View) void {
        const all = ui.with(.{ .spacing = 0 }).column();
        const rows = all.tableOf(&[_]Ui.Column{.{ .title = .from("Name") }}, @as([]const u64, &x.keys), .init(x, row));
        rows.dragged(.init(x, dropped));
        all.chord("", x.now[0..x.len], .init(x, setKey));
        all.lines(1 << 16, "Nothing yet", .init(x, since), .init(x, clear));
    }

    fn row(_: *Mixed, ui: Ui.View, _: u64) void {
        ui.text("Thing");
    }

    fn dropped(x: *Mixed, key: u64, to: u64, place: Ui.RowPlace) void {
        x.moved = .{ .key = key, .to = to, .place = place };
    }

    fn setKey(x: *Mixed, now: []const u8) void {
        x.len = @min(now.len, x.now.len);
        @memcpy(x.now[0..x.len], now[0..x.len]);
    }

    fn clear(x: *Mixed) void {
        x.cleared += 1;
    }

    /// Outlives the call that returns it.
    const said = [_]Ui.Line{.{ .at = 0, .text = .from("Said") }};

    /// Three of them, a page each.
    fn since(x: *Mixed, from: u64) Ui.LinesPage {
        x.asked = from;
        if (from >= 3) return .{ .lines = .from(&[_]Ui.Line{}), .next = from };
        return .{ .lines = .from(&said), .next = from + 1 };
    }
};

test "a row's dragged after another, a key's typed, and lines are asked for from where they stopped" {
    var x: Mixed = .{};
    var t: Test = undefined;
    try t.init(&x, Mixed.build);
    defer t.deinit();
    t.frames(4);
    try testing.expectEqual(3, x.asked);
    const log = t.p.tree.?.root.first.?.last.?;
    try testing.expect(log.at.h >= 120);
    try testing.expectEqual(3, t.p.laid.states.get(log.id).?.lines.?.next);

    t.at(80, 32 + 15);
    t.s.button(.left, true);
    t.frames(2);
    for ([_]f32{ 60, 85, 32 + 60 + 26 }) |y| t.at(80, y);
    // Held until released
    var tables = t.p.laid.states.valueIterator();
    const held = while (tables.next()) |k| {
        if (k.*.table) |s| break s.table.pressed.get();
    } else "";
    try testing.expect(held.len > 0);
    t.s.button(.left, false);
    t.frames(3);
    const moved = x.moved.?;
    try testing.expectEqual(1, moved.key);
    try testing.expectEqual(3, moved.to);
    try testing.expectEqual(.after, moved.place);

    // Keys aren't recorded here, so type it
    const key = t.p.tree.?.root.first.?.first.?.next.?.at;
    t.click(key.x + 40, key.y + key.h / 2);
    t.frames(2);
    write(&t, "F8", c.ImGuiKey_Enter);
    try testing.expectEqualStrings("F8", x.now[0..x.len]);

    const said = t.p.tree.?.root.first.?.last.?.at;
    t.click(said.x + 30, said.y + 15);
    t.frames(2);
    try testing.expectEqual(1, x.cleared);
}

/// Docked, with a corner button and a table of no rows or three.
const Docked = struct {
    any: bool = true,
    pressed: u32 = 0,
    ran: u32 = 0,

    const keys = [_]u64{ 1, 2, 3 };

    fn build(x: *Docked, ui: Ui.View) void {
        ui.corner().button("Reset", .init(x, press));
        const t = ui.tableOf(&[_]Ui.Column{.{ .title = .from("Name"), .digits = 4 }}, @as([]const u64, if (x.any) &keys else &.{}), .init(x, row));
        t.empty("None yet");
        ui.command("Run", fixed("F5").slice(), .init(x, run));
    }

    fn row(_: *Docked, ui: Ui.View, _: u64) void {
        ui.with(.{ .tone = .soft }).text("Thing");
    }

    fn press(x: *Docked) void {
        x.pressed += 1;
    }

    fn run(x: *Docked) void {
        x.ran += 1;
    }
};

test "a panel's corner is along its top, or where it's docked, whose commands are then for its owner" {
    const Tools = @import("../widgets/Tools.zig");
    var x: Docked = .{};
    var t: Test = undefined;
    try t.init(&x, Docked.build);
    defer t.deinit();
    t.frames(3);
    t.click(Test.width - 30, 17);
    t.frames(2);
    try testing.expectEqual(1, x.pressed);
    for ([_]bool{ true, false }) |down| {
        t.s.key(c.ImGuiKey_F5, down);
        t.frames(1);
    }
    try testing.expectEqual(1, x.ran);

    t.p.docked = true;
    x.any = false;
    t.p.changed();
    const Commands = struct {
        fn list(ctx: *anyopaque, m: *@import("../widgets/Menu.zig")) void {
            const p: *Panel = @ptrCast(@alignCast(ctx));
            p.commands(m);
        }
    };
    const Menu = @import("../widgets/Menu.zig");
    for (0..6) |i| {
        t.p.run();
        t.s.mouse(.{ .x = Test.width - 30, .y = 190 });
        if (i == 3 or i == 4) t.s.button(.left, i == 3);
        if (i > 3) t.s.key(c.ImGuiKey_F5, i == 4);
        t.s.begin(Test.width, Test.height, 1, 0.02);
        defer t.s.end();
        c.ImGui_SetNextWindowPos(.{ .x = 0, .y = 0 }, c.ImGuiCond_Always);
        c.ImGui_SetNextWindowSize(.{ .x = Test.width, .y = Test.height }, c.ImGuiCond_Always);
        _ = c.ImGui_Begin("Test", null, c.ImGuiWindowFlags_NoDecoration);
        defer c.ImGui_End();
        const w = &t.s.ui;
        w.begin();
        var tools: Tools = .within(w, .{ .x = 0, .y = 170, .w = Test.width, .h = 30 });
        tools.end();
        t.p.corner(&tools);
        try testing.expect(i == 0 or tools.r.w < Test.width - 40);
        if (i == 5) {
            // Never wider than its space
            var few: Tools = .within(w, .{ .x = 0, .y = 170, .w = 20, .h = 30 });
            few.end();
            t.p.corner(&few);
            try testing.expectEqual(20, t.p.tree.?.root.corner.?.first.?.at.w);
        }
        t.p.show(w, .{ .x = 0, .y = 0, .w = Test.width, .h = 160 });
        Menu.hear(w, .{ .ctx = t.p, .func = Commands.list });
    }
    t.p.run();
    try testing.expectEqual(2, x.pressed);
    try testing.expectEqual(2, x.ran);
}

/// A number in its corner.
const Cornered = struct {
    value: f64 = 5,

    fn build(x: *Cornered, ui: Ui.View) void {
        ui.corner().with(.{ .width = 72 }).number("", x.value, .{ .max = 60 }, .init(x, set));
        ui.text("Under it");
    }

    fn set(x: *Cornered, to: f64) void {
        x.value = to;
    }
};

test "a number in a docked panel's corner is typed with a click or Ctrl click" {
    const Tools = @import("../widgets/Tools.zig");
    for ([_]bool{ false, true }) |with_ctrl| {
        var x: Cornered = .{};
        var t: Test = undefined;
        try t.init(&x, Cornered.build);
        defer t.deinit();
        t.p.docked = true;
        for (0..12) |i| {
            t.p.run();
            t.s.mouse(.{ .x = Test.width - 30, .y = 185 });
            if (with_ctrl) t.s.key(c.ImGuiMod_Ctrl, i == 3 or i == 4);
            if (i == 3 or i == 4) t.s.button(.left, i == 3);
            if (i == 8) c.ImGuiIO_AddInputCharactersUTF8(t.s.io, "12");
            if (i == 9 or i == 10) t.s.key(c.ImGuiKey_Enter, i == 9);
            t.s.begin(Test.width, Test.height, 1, 0.02);
            defer t.s.end();
            c.ImGui_SetNextWindowPos(.{ .x = 0, .y = 0 }, c.ImGuiCond_Always);
            c.ImGui_SetNextWindowSize(.{ .x = Test.width, .y = Test.height }, c.ImGuiCond_Always);
            _ = c.ImGui_Begin("Test", null, c.ImGuiWindowFlags_NoDecoration);
            defer c.ImGui_End();
            const w = &t.s.ui;
            w.begin();
            var tools: Tools = .within(w, .{ .x = 0, .y = 170, .w = Test.width, .h = 30 });
            tools.end();
            t.p.corner(&tools);
            t.p.show(w, .{ .x = 0, .y = 0, .w = Test.width, .h = 160 });
        }
        t.p.run();
        try testing.expectEqual(12, x.value);
    }
}

/// Two stacked tables, or a button that opens a sheet.
const Parted = struct {
    keys: [20]u64 = @splat(0),
    count: usize = 20,
    opens: bool = false,
    on: bool = false,
    text: usize = 0,
    beside: bool = false,

    fn build(x: *Parted, ui: Ui.View) void {
        for (&x.keys, 0..) |*key, i| key.* = i + 1;
        if (x.opens) {
            const in = ui.with(.{ .width = 80 }).popup("More", 160);
            in.with(.{ .on = true }).search("Find", "", .init(x, setText));
            in.toggle("On", x.on, .init(x, setOn));
            return;
        }
        const parts = if (x.beside) ui.sides(0.5) else ui.split(0.5);
        for ([_]usize{ x.count, x.keys.len }) |count| _ = parts.with(.{ .size = .small }).tableOf(&[_]Ui.Column{.{}}, @as([]const u64, x.keys[0..count]), .init(x, row));
    }

    fn row(_: *Parted, ui: Ui.View, _: u64) void {
        ui.text("Thing");
    }

    fn setText(x: *Parted, text: []const u8) void {
        x.text = text.len;
    }

    fn setOn(x: *Parted, on: bool) void {
        x.on = on;
    }
};

/// A big button joined to its menu, and one that isn't.
const Ways = struct {
    fn build(_: *Ways, ui: Ui.View) void {
        const both = ui.with(.{ .spacing = 2 }).row();
        both.with(.{ .size = .big, .tone = .main }).button("PLAY", .none);
        both.with(.{ .size = .big, .tone = .main, .icon = .from("chevron-down") }).menu("").command("Other", &.{}, .none);
        const apart = ui.row();
        apart.with(.{ .size = .big, .tone = .main }).button("PLAY", .none);
        apart.with(.{ .size = .big, .tone = .main, .icon = .from("chevron-down") }).menu("").command("Other", &.{}, .none);
    }
};

test "a big button and the menu right beside it are one" {
    var x: Ways = .{};
    var t: Test = undefined;
    try t.init(&x, Ways.build);
    defer t.deinit();
    t.frames(2);
    const both = t.p.tree.?.root.first.?;
    const play = both.first.?;
    try testing.expectEqual(play.next.?, play.joined.?);
    try testing.expectEqual(play, play.next.?.joined.?);
    try testing.expect(play.next.?.at.w < play.next.?.at.h);
    try testing.expectEqual(null, both.next.?.first.?.joined);
}

/// One can be dragged off.
const Torn = struct {
    picked: u32 = 0,
    taken: ?u32 = null,
    times: u32 = 0,

    fn build(x: *Torn, ui: Ui.View) void {
        Panel.addTabs(ui, &[_]skry.String{ .from("Hex"), .from("Sound") }, x.picked, .init(x, pick), .init(x, take));
    }

    fn pick(x: *Torn, to: u32) void {
        x.picked = to;
    }

    fn take(x: *Torn, one: u32) void {
        x.taken = one;
        x.times += 1;
    }
};

test "a tab that's dragged off is taken once, and one that's clicked is picked" {
    var x: Torn = .{};
    var t: Test = undefined;
    try t.init(&x, Torn.build);
    defer t.deinit();
    t.frames(2);
    const at = t.p.tree.?.root.first.?.at;
    const second = at.x + t.s.ui.tabsWidth(&.{"Hex"}) + 10;
    t.click(second, at.y + 10);
    t.frames(1);
    try testing.expectEqual(1, x.picked);
    try testing.expectEqual(0, x.times);
    t.s.button(.left, true);
    t.frames(1);
    t.s.mouse(.{ .x = second + 4, .y = at.y + 14 });
    t.frames(2);
    try testing.expectEqual(0, x.times);
    t.s.mouse(.{ .x = second, .y = at.y + 120 });
    t.frames(4);
    try testing.expectEqual(1, x.taken);
    try testing.expectEqual(1, x.times);
    t.s.button(.left, false);
    t.frames(2);
    try testing.expectEqual(1, x.times);
}

test "a small button that grows is clicked anywhere in its room" {
    var x: TypedOver = .{};
    var t: Test = undefined;
    try t.init(&x, TypedOver.build);
    defer t.deinit();
    t.p.look = .small;
    t.p.changed();
    t.frames(3);
    const row = t.p.tree.?.root.first.?.next.?;
    const wave = row.first.?.next.?.at;
    try testing.expect(wave.w > 200);
    t.click(row.at.x + wave.right() - 4, row.at.y + wave.y + 4);
    t.frames(1);
    try testing.expectEqual(1, x.clicks);
}

/// More than fits in a title bar.
const FullBar = struct {
    fn build(_: *FullBar, ui: Ui.View) void {
        const row = ui.with(.{ .spacing = 0 }).row();
        row.menu("File").command("Close", &.{}, .none);
        row.tabs(&[_]skry.String{ .from("Workspace"), .from("Explore") }, 0, .none);
        row.with(.{ .cut = true }).button("Search everything", .none);
        row.with(.{ .cut = true }).text("A game with a long name");
    }
};

const Tight = struct {
    fn build(_: *Tight, ui: Ui.View) void {
        const row = ui.row();
        const said = row.with(.{ .grow = 1, .cut = true }).column().row();
        said.with(.{ .cut = true }).text("a/path/that/is/much/longer/than/there/is/any/room/for/in/one/line");
        said.text("(14743)");
        row.text("15.33 s");
    }
};

test "only what may be cut short is, while that makes room for the rest" {
    var x: Tight = .{};
    var t: Test = undefined;
    try t.init(&x, Tight.build);
    defer t.deinit();
    t.frames(2);
    const row = t.p.tree.?.root.first.?;
    const said = row.first.?.first.?;
    const layout: Layout = .{ .l = &t.p.laid, .w = &t.s.ui };
    for ([_]*const Tree.Node{ said.first.?.next.?, row.first.?.next.? }) |whole| try testing.expectEqual(layout.natural(whole), whole.at.w);
    try testing.expect(said.first.?.at.w > 20);
    try testing.expectApproxEqAbs(row.at.w, row.first.?.next.?.at.right(), 0.1);
}

test "a full title bar cuts what may be cut short, and none of its tabs" {
    var x: FullBar = .{};
    var t: Test = undefined;
    try t.init(&x, FullBar.build);
    defer t.deinit();
    t.p.destroy();
    t.p = try .create(.{ .a = testing.allocator, .build = .init(&x, FullBar.build), .wake = .{ .ctx = &t, .func = Test.rang }, .look = .header });
    t.frames(2);
    const w = &t.s.ui;
    const file = t.p.tree.?.root.first.?.first.?;
    const tabs = file.next.?;
    const search = tabs.next.?;
    const name = search.next.?;
    try testing.expectEqual(w.headerTabsWidth(tabs.what.tabs.labels), tabs.at.w);
    try testing.expect(search.at.w < w.buttonWidth(false, .plain, "Search everything"));
    try testing.expect(name.at.right() <= Test.width + 1);
}

test "a split's divider is dragged as far as each part has room, put back, and no lower than the first needs" {
    var x: Parted = .{};
    var t: Test = undefined;
    try t.init(&x, Parted.build);
    defer t.deinit();
    t.frames(3);
    const high = struct {
        fn of(p: *Panel) [2]f32 {
            const first = p.tree.?.root.first.?.first.?;
            return .{ first.at.h, first.next.?.at.h };
        }
    }.of;
    try testing.expectEqual([2]f32{ 97, 96 }, high(t.p));
    t.at(100, 100);
    t.s.button(.left, true);
    t.frames(1);
    for ([_]f32{ 110, 150, 190 }) |y| {
        t.s.mouse(.{ .x = 100, .y = y });
        t.frames(2);
    }
    t.s.button(.left, false);
    t.frames(2);
    try testing.expectEqual([2]f32{ 113, 80 }, high(t.p));
    // Stays after a rebuild
    t.p.changed();
    t.frames(3);
    try testing.expectEqual([2]f32{ 113, 80 }, high(t.p));
    t.click(100, 116);
    t.click(100, 116);
    t.frames(3);
    try testing.expectEqual([2]f32{ 97, 96 }, high(t.p));
    x.count = 2;
    t.p.changed();
    t.frames(3);
    try testing.expectEqual([2]f32{ 44, 149 }, high(t.p));
}

test "parts beside each other have all the height, and their divider's dragged across" {
    var x: Parted = .{ .beside = true };
    var t: Test = undefined;
    try t.init(&x, Parted.build);
    defer t.deinit();
    t.frames(3);
    const first = t.p.tree.?.root.first.?.first.?;
    const second = first.next.?;
    try testing.expectEqual(first.at.h, second.at.h);
    try testing.expectEqual(first.at.y, second.at.y);
    try testing.expectApproxEqAbs(first.at.w, second.at.w, 1);
    const was = first.at.w;
    const both = was + second.at.w;
    const at = first.at.w + (second.at.x - first.at.w) / 2;
    t.at(at, 100);
    t.s.button(.left, true);
    t.frames(1);
    for ([_]f32{ 5, 10, 20 }) |by| {
        t.s.mouse(.{ .x = at + by, .y = 100 });
        t.frames(2);
    }
    t.s.button(.left, false);
    t.frames(2);
    const now = t.p.tree.?.root.first.?.first.?;
    try testing.expect(now.at.w > was);
    try testing.expectEqual(both, now.at.w + now.next.?.at.w);
}

test "a popup's sheet is used till there's a click elsewhere, and its search has the keyboard each time" {
    var x: Parted = .{ .opens = true };
    var t: Test = undefined;
    try t.init(&x, Parted.build);
    defer t.deinit();
    t.frames(3);
    t.s.char('a');
    t.frames(3);
    try testing.expectEqual(0, x.text);
    for (0..2) |_| {
        x.text = 0;
        t.click(40, 18);
        t.frames(6);
        t.s.char('b');
        t.frames(3);
        try testing.expect(x.text > 0);
        // Elsewhere, which only closes it
        t.click(280, 190);
        t.frames(4);
    }
    const was = x.on;
    t.click(40, 18);
    t.frames(6);
    const button = t.p.tree.?.root.first.?;
    const toggle = button.first.?.next.?;
    t.click(8 + toggle.at.right() - 12, button.at.bottom() + 4 + 8 + toggle.at.y + toggle.at.h / 2);
    t.frames(4);
    try testing.expect(x.on != was);
}

const Listed = struct {
    rows: u32 = 0,

    fn build(x: *Listed, ui: Ui.View) void {
        ui.with(.{ .width = 80 }).popup("More", 160).scroll(60).listAt(1000, 20, 500, .init(x, row));
    }

    fn row(x: *Listed, ui: Ui.View, _: u64) void {
        x.rows += 1;
        ui.text("Thing");
    }
};

test "a popup's list has no rows built until it's opened, nor once it's shut" {
    var x: Listed = .{};
    var t: Test = undefined;
    try t.init(&x, Listed.build);
    defer t.deinit();
    for (0..2) |_| {
        t.frames(4);
        x.rows = 0;
        t.p.changed();
        t.frames(2);
        try testing.expectEqual(0, x.rows);
        t.click(40, 18);
        t.frames(6);
        try testing.expect(x.rows > 0);
        x.rows = 0;
        t.p.changed();
        t.frames(2);
        try testing.expect(x.rows > 0);
        t.click(280, 190);
    }
}

/// A narrow panel with a search beside it.
const Beside = struct {
    open: bool = false,
    closed: u32 = 0,
    escaped: bool = false,
    behind: u32 = 0,
    text: usize = 0,
    picked: ?u64 = null,
    starred: ?u64 = null,

    fn build(x: *Beside, ui: Ui.View) void {
        ui.button("Behind", .init(x, press));
        const row = ui.column();
        row.button("Search", .init(x, toggle));
        if (!x.open) return;
        const in = row.aside(.{ .x = 150, .y = 180 }, .init(x, close));
        in.with(.{ .on = true }).finder("Find", "", .{ .count = 40, .height = 24, .seen = 0 }, .init(x, found), .init(x, setText), .none, .init(x, pick));
        in.text("Below it");
    }

    fn found(x: *Beside, ui: Ui.View, i: u64) void {
        _ = x;
        ui.with(.{ .grow = 1 }).text("Thing");
        const F = struct {
            fn star(at: *u64) void {
                star_of.?.starred = at.*;
            }
        };
        const S = struct {
            var at: [64]u64 = undefined;
        };
        if (i < S.at.len) {
            S.at[@intCast(i)] = i;
            ui.with(.{ .width = 40 }).button("S", .init(&S.at[@intCast(i)], F.star));
        }
    }

    threadlocal var star_of: ?*Beside = null;

    fn press(x: *Beside) void {
        x.behind += 1;
    }

    fn toggle(x: *Beside) void {
        x.open = !x.open;
    }

    fn close(x: *Beside, escaped: bool) void {
        x.escaped = escaped;
        x.closed += 1;
        x.open = false;
    }

    fn setText(x: *Beside, text: []const u8) void {
        x.text = text.len;
    }

    fn pick(x: *Beside, one: Ui.FinderPick) void {
        x.picked = one.at;
    }
};

test "an aside fills with its search, and Escape or a click away closes it" {
    var x: Beside = .{};
    Beside.star_of = &x;
    var t: Test = undefined;
    try t.init(&x, Beside.build);
    defer t.deinit();
    t.shown = .{ .x = 200, .y = 0, .w = 100, .h = Test.height };
    t.frames(3);
    t.click(230, 60);
    t.frames(20);
    try testing.expect(x.open);
    const row = t.p.tree.?.root.first.?.next.?;
    const aside = row.last.?;
    // 42 to 192 across and 10 to 190 down, less padding
    try testing.expectEqual(126, aside.at.w);
    try testing.expectEqual(156, aside.at.h);
    try testing.expectApproxEqAbs(aside.at.h, aside.last.?.at.bottom(), 1);
    t.s.char('a');
    t.frames(3);
    try testing.expectEqual(1, x.text);

    const top = 12 + 8 + controls.finder_top;
    t.click(70, top + 36);
    t.frames(3);
    try testing.expectEqual(1, x.picked.?);
    x.picked = null;
    t.click(150, top + 60);
    t.frames(3);
    try testing.expectEqual(2, x.starred.?);
    try testing.expectEqual(null, x.picked);

    // What's behind gets clicks too
    t.click(230, 18);
    t.frames(3);
    try testing.expectEqual(1, x.behind);
    try testing.expectEqual(1, x.closed);
    try testing.expect(!x.open and !x.escaped);

    // Its place toggles it
    for ([_]bool{ true, false, true }) |open| {
        t.click(230, 60);
        t.frames(20);
        try testing.expectEqual(open, x.open);
    }
    try testing.expectEqual(1, x.closed);

    for ([_]bool{ true, false }) |down| {
        t.s.key(c.ImGuiKey_Escape, down);
        t.frames(2);
    }
    try testing.expectEqual(2, x.closed);
    try testing.expect(!x.open and x.escaped);
}

/// Typed and run, like in a console.
const Typed = struct {
    e: *Editor,
    changes: u32 = 0,
    goes: u32 = 0,
    runs: u32 = 0,
    saves: u32 = 0,
    by: i32 = 0,
    asked: [16]u8 = undefined,
    suggestion: Suggestion = .{},

    /// Arrives later.
    const Suggestion = struct {
        len: usize = 0,
        done: bool = false,
        drops: u32 = 0,

        pub fn settled(x: *Suggestion) bool {
            return x.done;
        }

        pub fn take(_: *Suggestion, out: *skry.Slice(Ui.Completion)) Skry.Failure {
            const all = struct {
                var of = [_]Ui.Completion{ .{ .text = .from("thing.fifth") }, .{ .text = .from("thing.first"), .detail = .from("number"), .icon = .from("star") } };
            };
            out.* = .from(@as([]Ui.Completion, &all.of));
            return @fromBackingInt(0);
        }

        pub fn then(_: *Suggestion, task: anytype, _: Skry.Queue) void {
            task.table.?.drop.?(task.self);
        }

        pub fn cancel(x: *Suggestion) bool {
            x.drops += 1;
            return false;
        }

        pub fn drop(x: *Suggestion) void {
            x.drops += 1;
        }
    };

    fn build(x: *Typed, ui: Ui.View) void {
        const does = ui.with(.{ .on = true }).editor(.from(x.e), 100);
        does.changed(.init(x, changed));
        does.entered(.init(x, entered));
        does.stepped(.init(x, stepped));
        does.completes(.init(x, completes));
        ui.command("Save", fixed("Ctrl+S").slice(), .init(x, save));
        ui.command("All", fixed("Ctrl+A").slice(), .init(x, save));
    }

    fn changed(x: *Typed, goes_on: bool) void {
        x.changes += 1;
        x.goes += @intFromBool(goes_on);
    }

    /// Only runs with a semicolon at the end.
    fn entered(x: *Typed, text: []const u8) bool {
        if (!std.mem.endsWith(u8, text, ";")) return false;
        x.runs += 1;
        x.e.set("");
        return true;
    }

    fn stepped(x: *Typed, by: i32) void {
        x.by += by;
    }

    fn save(x: *Typed) void {
        x.saves += 1;
    }

    fn completes(x: *Typed, text: []const u8, caret: u32) Skry.Promise(skry.Slice(Ui.Completion)) {
        const word = text[0..caret];
        x.suggestion = .{ .len = @min(word.len, x.asked.len), .drops = x.suggestion.drops };
        @memcpy(x.asked[0..x.suggestion.len], word[0..x.suggestion.len]);
        return .from(&x.suggestion);
    }
};

fn pressKey(t: *Test, mod: c.ImGuiKey, key: c.ImGuiKey) void {
    for ([_]bool{ true, false }) |down| {
        if (mod != 0) t.s.key(mod, down);
        t.s.key(key, down);
        t.frames(2);
    }
}

fn typeIn(t: *Test, text: [:0]const u8) void {
    c.ImGuiIO_AddInputCharactersUTF8(t.s.io, text);
    t.frames(3);
}

test "an editor's typed in, asks what a word could be, and Enter is another line till it's whole" {
    var languages: @import("../code/Languages.zig") = try .init(testing.allocator);
    defer languages.deinit();
    var x: Typed = .{ .e = try .create(testing.allocator, &languages, .{ .language = .from("lua") }) };
    defer x.e.release();
    var t: Test = undefined;
    try t.init(&x, Typed.build);
    defer t.deinit();
    t.frames(4);
    const same = testing.expectEqualStrings;
    typeIn(&t, "f");
    typeIn(&t, "i");
    try same("fi", x.e.text().slice());
    try testing.expectEqual(1, x.goes);
    try testing.expect(t.s.undoes);
    try testing.expectEqual(2, x.changes);
    try same("fi", x.asked[0..x.suggestion.len]);
    // The first was cancelled
    try testing.expectEqual(1, x.suggestion.drops);
    try testing.expect(!x.e.code.completing.shown());
    x.suggestion.done = true;
    t.frames(2);
    try testing.expect(x.e.code.completing.shown());
    pressKey(&t, 0, c.ImGuiKey_Tab);
    try same("thing.fifth", x.e.text().slice());
    try testing.expect(!x.e.code.completing.shown());

    pressKey(&t, c.ImGuiMod_Ctrl, c.ImGuiKey_Space);
    x.suggestion.done = true;
    t.frames(2);
    pressKey(&t, 0, c.ImGuiKey_DownArrow);
    pressKey(&t, 0, c.ImGuiKey_Enter);
    try same("thing.first", x.e.text().slice());
    try testing.expectEqual(0, x.by);

    // The same when typing opened it
    typeIn(&t, "s");
    x.suggestion.done = true;
    t.frames(2);
    pressKey(&t, 0, c.ImGuiKey_DownArrow);
    try testing.expectEqual(1, x.e.code.completing.at);
    pressKey(&t, 0, c.ImGuiKey_Enter);
    try same("thing.first", x.e.text().slice());
    try testing.expectEqual(0, x.by);

    pressKey(&t, 0, c.ImGuiKey_Enter);
    try same("thing.first\n", x.e.text().slice());
    pressKey(&t, 0, c.ImGuiKey_UpArrow);
    pressKey(&t, 0, c.ImGuiKey_UpArrow);
    try testing.expectEqual(-1, x.by);
    pressKey(&t, 0, c.ImGuiKey_DownArrow);
    pressKey(&t, 0, c.ImGuiKey_DownArrow);
    try testing.expectEqual(0, x.by);
    typeIn(&t, ";");
    pressKey(&t, 0, c.ImGuiKey_Enter);
    try testing.expectEqual(1, x.runs);
    try same("", x.e.text().slice());

    // Shortcuts work unless the text box uses them
    pressKey(&t, c.ImGuiMod_Ctrl, c.ImGuiKey_S);
    pressKey(&t, c.ImGuiMod_Ctrl, c.ImGuiKey_A);
    try testing.expectEqual(1, x.saves);
}

test "marks and the caret stay on what they were on as text goes in before them" {
    var languages: @import("../code/Languages.zig") = try .init(testing.allocator);
    defer languages.deinit();
    const e: *Editor = try .create(testing.allocator, &languages, .{ .text = .from("one two") });
    defer e.release();
    e.mark(&[_]Ui.Mark{.{ .range = .{ .start = 4, .end = 7 }, .message = .from("Not there") }});
    e.select(.{ .start = 4, .end = 7 });
    e.replace(.{ .start = 0, .end = 3 }, "three");
    try testing.expectEqualStrings("three two", e.text().slice());
    try testing.expectEqual(Ui.TextRange{ .start = 6, .end = 9 }, e.selection());
    try testing.expectEqual(6, e.code.marks[0].start);
    try testing.expectEqual(9, e.code.marks[0].end);
    // Clamped to the end
    e.replace(.{ .start = 90, .end = 95 }, "!");
    try testing.expectEqualStrings("three two!", e.text().slice());
}

const Over = struct {
    given: [3]f64 = .{ 1, 2, 2 },
    under: u32 = 0,
    clicked: u32 = 0,

    fn build(x: *Over, ui: Ui.View) void {
        const all = ui.column();
        all.canvas(0, .init(x, draw));
        const tools = all.over(.topLeft);
        tools.with(.{ .width = 60 }).button("Go", .init(x, go));
        tools.with(.{ .width = 60 }).numbers("X", &x.given, .{ .speed = 1 }, .init(x, set));
    }

    fn draw(x: *Over, d: Ui.Draw, size: Vec2f) void {
        if (d.grabIn(1, .{}, size).pressed) x.under += 1;
    }

    fn go(x: *Over) void {
        x.clicked += 1;
    }

    fn set(x: *Over, to: []const f64) void {
        @memcpy(&x.given, to);
    }
};

test "what's over a canvas has the mouse there, and several numbers are dragged by as much and typed as one" {
    var x: Over = .{};
    var t: Test = undefined;
    try t.init(&x, Over.build);
    defer t.deinit();
    const left = 8 + 5 + 30;
    t.click(left, 8 + 5 + 12);
    t.frames(3);
    try testing.expectEqual(1, x.clicked);
    try testing.expectEqual(0, x.under);
    t.click(200, 150);
    t.frames(3);
    try testing.expectEqual(1, x.under);

    const number = 8 + 5 + 24 + 6 + 12;
    t.at(left, number);
    t.s.button(.left, true);
    t.frames(1);
    for ([_]f32{ 5, 7, 8 }) |by| {
        t.s.mouse(.{ .x = left + by, .y = number });
        t.frames(2);
    }
    t.s.button(.left, false);
    t.frames(2);
    try testing.expectEqual([3]f64{ 4, 5, 5 }, x.given);
    t.s.key(c.ImGuiMod_Ctrl, true);
    t.click(left, number);
    t.s.key(c.ImGuiMod_Ctrl, false);
    t.frames(3);
    // Already true for the first one
    write(&t, "4", c.ImGuiKey_Enter);
    try testing.expectEqual([3]f64{ 4, 4, 4 }, x.given);
}

const Colored = struct {
    given: [2]math.Color = .{ .fromSrgb(1, 0, 0), .fromSrgb(0, 1, 0) },
    is_hdr: bool = false,

    fn build(x: *Colored, ui: Ui.View) void {
        ui.with(.{ .width = 130 }).color("", &x.given, x.is_hdr, .init(x, set));
    }

    fn set(x: *Colored, to: []const math.Color) void {
        @memcpy(&x.given, to);
    }
};

test "a colour's typed for all of several, and picked from its swatch" {
    var x: Colored = .{};
    var t: Test = undefined;
    try t.init(&x, Colored.build);
    defer t.deinit();
    t.click(80, 8 + 18);
    t.frames(3);
    write(&t, "#0000ff", c.ImGuiKey_Enter);
    try testing.expectEqual([2]math.Color{ .fromSrgb(0, 0, 1), .fromSrgb(0, 0, 1) }, x.given);
    t.click(20, 8 + 18);
    t.frames(6);
    // The square's top left, which is white
    t.click(15, 47);
    t.frames(4);
    for (x.given) |one| for (one.toSrgb()) |part| try testing.expect(part > 0.95);
}

test "a picker's numbers stay while its colour's dragged" {
    var x: Colored = .{ .is_hdr = true };
    var t: Test = undefined;
    try t.init(&x, Colored.build);
    defer t.deinit();
    t.tall = 400;
    t.click(20, 8 + 18);
    t.frames(6);
    // The square, the hues, then the brightness
    for ([_][2]f32{ .{ 40, 100 }, .{ 40, 199 }, .{ 40, 265 } }) |from| {
        t.at(from[0], from[1]);
        const still = drawn();
        t.s.button(.left, true);
        for (0..6) |i| {
            t.s.mouse(.{ .x = from[0] + @as(f32, @floatFromInt(i)) * 5, .y = from[1] });
            t.frames(1);
            // Numbers are most of what's drawn, so they're still there
            try testing.expect(drawn() * 10 > still * 9);
        }
        t.s.button(.left, false);
        t.frames(3);
    }
}

/// Vertices in the last frame.
fn drawn() c_int {
    return c.ImGui_GetDrawData().*.TotalVtxCount;
}

test "an HDR colour's made brighter in its picker, and stays the same colour" {
    var x: Colored = .{ .is_hdr = true };
    var t: Test = undefined;
    try t.init(&x, Colored.build);
    defer t.deinit();
    t.tall = 400;
    t.click(80, 8 + 18);
    t.frames(3);
    write(&t, "#ff0000 2", c.ImGuiKey_Enter);
    for (x.given) |one| try testing.expectApproxEqAbs(2, one.r, 1e-3);
    t.click(20, 8 + 18);
    t.frames(6);
    // Near the right of the brightness bar
    t.click(120, 265);
    t.frames(4);
    try testing.expect(x.given[0].r > 8 and x.given[0].r < 64);
    try testing.expectEqual(0, x.given[1].g);
}

/// Two placed by `With.at`, nested, before a normal one.
const Put = struct {
    clicks: [2]u32 = @splat(0),

    fn build(x: *Put, ui: Ui.View) void {
        const group = ui.with(.{ .at = .from(math.Rect{ .x = 100, .y = 60, .width = 120, .height = 300 }) }).column();
        group.with(.{ .at = .from(math.Rect{ .x = 10, .y = 20, .width = 70, .height = 25 }) }).button("In", .init(x, in));
        _ = group.with(.{ .at = .from(math.Rect{ .x = 0, .y = 50, .width = 120, .height = 90 }) }).scroll(0);
        ui.with(.{ .width = 80 }).button("After", .init(x, after));
        _ = ui.with(.{ .width = 80 }).scroll(0);
    }

    fn in(x: *Put) void {
        x.clicks[0] += 1;
    }

    fn after(x: *Put) void {
        x.clicks[1] += 1;
    }
};

test "what's put exactly somewhere takes no room, is as big as it's said to be, and can be scrolled to" {
    var x: Put = .{};
    var t: Test = undefined;
    try t.init(&x, Put.build);
    defer t.deinit();
    t.frames(2);
    const root = &t.p.tree.?.root;
    const group = root.first.?;
    const button = Tree.laid(root.first).?;
    try testing.expectEqual(group.next, button);
    try testing.expectEqual(0, button.at.y);
    // Placed things don't affect what fills the rest
    try testing.expectEqual(360, root.last.?.at.bottom());
    try testing.expectEqual(100, group.at.x);
    try testing.expectEqual(300, group.at.h);
    try testing.expectEqual(360, root.at.h);
    try testing.expectEqual(25, group.first.?.at.h);
    try testing.expectEqual(90, group.last.?.at.h);
    const pad = t.p.padding;
    t.click(pad.x + 100 + 10 + 60, pad.y + 60 + 20 + 12);
    t.click(pad.x + 20, pad.y + 10);
    t.frames(2);
    try testing.expectEqual([2]u32{ 1, 1 }, x.clicks);
}

const Placed = struct {
    given: [2]math.Vec3d = .{ .init(1, 2, 3), .init(5, 2, 4) },

    fn build(x: *Placed, ui: Ui.View) void {
        ui.with(.{ .width = 210 }).vectors(&x.given, .{ .speed = 1 }, .init(x, set));
    }

    fn set(x: *Placed, to: []const math.Vec3d) void {
        @memcpy(&x.given, to);
    }
};

test "one axis of several places is dragged by as much on each, with the others as they were" {
    var x: Placed = .{};
    var t: Test = undefined;
    try t.init(&x, Placed.build);
    defer t.deinit();
    const left = 8 + 35;
    t.at(left, 8 + 12);
    t.s.button(.left, true);
    t.frames(1);
    for ([_]f32{ 5, 7, 8 }) |by| {
        t.s.mouse(.{ .x = left + by, .y = 8 + 12 });
        t.frames(2);
    }
    t.s.button(.left, false);
    t.frames(2);
    try testing.expectEqual([2]math.Vec3d{ .init(4, 2, 3), .init(8, 2, 4) }, x.given);
}

const Notes = struct {
    opened: std.ArrayList(u8) = .empty,

    const text =
        \\# Notes
        \\
        \\Some text
        \\running on.
        \\
        \\- a **bullet**
        \\
        \\https://example.com/a
        \\
        \\| A | B |
        \\|---|---|
        \\| [x](https://example.com/x) | y |
        \\
        \\```
        \\code
        \\```
        \\
        \\> A quote
        \\>
        \\> of two paragraphs
    ;

    fn build(n: *Notes, ui: Ui.View) void {
        ui.markdown(text, .init(n, open));
    }

    fn open(n: *Notes, url: []const u8) void {
        n.opened.clearRetainingCapacity();
        n.opened.appendSlice(testing.allocator, url) catch {};
    }
};

test "markdown's built from the view's controls, and its links opened" {
    var n: Notes = .{};
    defer n.opened.deinit(testing.allocator);
    var t: Test = undefined;
    try t.init(&n, Notes.build);
    defer t.deinit();
    t.frames(2);
    const all = t.p.tree.?.root.first.?;
    var kinds: std.ArrayList(std.meta.Tag(Tree.What)) = .empty;
    defer kinds.deinit(testing.allocator);
    var each = all.first;
    while (each) |one| : (each = one.next) try kinds.append(testing.allocator, one.what);
    try testing.expectEqualSlices(std.meta.Tag(Tree.What), &.{ .title, .text, .row, .link, .box, .box, .box }, kinds.items);
    const quote = all.last.?;
    try testing.expectEqualStrings("A quote", quote.first.?.what.text);
    try testing.expectEqualStrings("of two paragraphs", quote.last.?.what.text);
    const text = all.first.?.next.?;
    try testing.expectEqualStrings("Some text running on.", text.what.text);
    try testing.expectEqualStrings("a bullet", all.first.?.next.?.next.?.last.?.what.text);
    const link = text.next.?.next.?;
    t.click(link.at.x + 4, link.at.y + link.at.h / 2);
    t.frames(1);
    try testing.expectEqualStrings("https://example.com/a", n.opened.items);
}
