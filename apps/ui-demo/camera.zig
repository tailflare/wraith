//! A plugin's panel, as `Wraith.Ui.View` describes it.

const std = @import("std");
const fixed = @import("lib_view").keys.fixed;
const kit = @import("lib_ui");
const math = @import("lib_math");
const Ui = kit.Ui;

const Spot = struct { name: []const u8, used: u32 };

var panel: *kit.Panel = undefined;
var a: std.mem.Allocator = undefined;
var on = true;
var fov: f64 = 75;
var speed: f64 = 1.5;
var lens: u32 = 1;
pub var tab: u32 = 0;
var asking = false;
var name: std.ArrayList(u8) = .empty;
var spots: std.ArrayList(*Spot) = .empty;
var ticks: u32 = 0;
var languages: kit.CodeEditor.Languages = undefined;
var editor: *kit.Editor = undefined;
var frames: u32 = 0;

pub fn open(gpa: std.mem.Allocator) !void {
    a = gpa;
    languages = try .init(a);
    editor = try .create(a, &languages, .{ .language = .from("lua"), .text = .from("-- What the player's in\nlocal car = Game.player().car\nif car then\n    print(car.spe, \"of\", car.most)\nend"), .numbers = true });
    editor.mark(&[_]Ui.Mark{.{ .range = .{ .start = 91, .end = 99 }, .message = .from("There's no such field") }});
    editor.select(.{ .start = 83, .end = 83 });
    for ([_][]const u8{ "Harbour wall", "Roof of the tower", "Under the bridge" }) |one| try save(one);
    panel = try .create(.{ .a = a, .build = .from(build), .wake = .{ .ctx = undefined, .func = struct {
        fn nothing(_: *anyopaque) void {}
    }.nothing } });
}

pub fn close() void {
    panel.destroy();
    editor.release();
    languages.deinit();
    for (spots.items) |s| drop(s);
    spots.deinit(a);
    name.deinit(a);
    a.free(keys);
}

/// Both its sides are this thread's here.
pub fn show(w: *kit.Widgets, r: kit.paint.Rect) void {
    // As Ctrl+Space does
    frames += 1;
    if (tab == 5 and frames == 10) editor.code.completing.ask();
    panel.run();
    panel.show(w, r.inset(20));
}

fn save(called: []const u8) !void {
    const s = try a.create(Spot);
    s.* = .{ .name = try a.dupe(u8, called), .used = 0 };
    try spots.append(a, s);
}

fn drop(s: *Spot) void {
    a.free(s.name);
    a.destroy(s);
}

fn build(ui: Ui.View) void {
    ui.with(.{ .icon = .from("camera") }).heading("Camera");
    ui.tabs(&[_]kit.String{ .from("SHOOT"), .from("LENS"), .from("LIST"), .from("TABLE"), .from("KEYS"), .from("CODE"), .from("MENU") }, tab, .from(setTab));
    switch (tab) {
        0 => shoot(ui),
        1 => finding(ui),
        2 => ui.list(1_000_000, 28, .from(row)),
        3 => table(ui),
        5 => code(ui),
        6 => ways(ui),
        else => keysAndLines(ui),
    }
}

/// A big button with other ways to do it.
fn ways(ui: Ui.View) void {
    const both = ui.with(.{ .spacing = 2 }).row();
    both.with(.{ .size = .big, .tone = .main }).button("PLAY", .none);
    const more = both.with(.{ .size = .big, .tone = .main, .icon = .from("chevron-down") }).menu("");
    more.with(.{ .icon = .from("shield-check") }).command("Play without third-party plugins", &.{}, .none);
    more.with(.{ .icon = .from("unplug") }).command("Play without plugins", &.{}, .none);
    more.with(.{ .icon = .from("gamepad-2") }).command("Play without Wraith", &.{}, .none);
}

fn code(ui: Ui.View) void {
    const does = ui.with(.{ .on = true }).editor(.from(editor), 0);
    does.completes(.from(struct {
        fn asks(_: []const u8, _: u32) Completions.Promise {
            return .from(&completions);
        }
    }.asks));
}

var completions: Completions = .{};

/// Some that are there at once.
const Completions = struct {
    unused: u8 = 0,

    const Skry = @import("wraith_ui").Skry;
    const All = @import("wraith_ui").skry.Slice(Ui.Completion);
    const Promise = Skry.Promise(All);

    var all = [_]Ui.Completion{
        .{ .text = .from("car.speed"), .detail = .from("number"), .icon = .from("hash") },
        .{ .text = .from("car.speedLimit"), .detail = .from("number"), .icon = .from("hash") },
        .{ .text = .from("car.spend"), .detail = .from("function"), .icon = .from("zap") },
    };

    pub fn settled(_: *Completions) bool {
        return true;
    }

    pub fn take(_: *Completions, out: *All) Skry.Failure {
        out.* = .from(@as([]Ui.Completion, &all));
        return @fromBackingInt(0);
    }

    pub fn then(_: *Completions, task: anytype, _: Skry.Queue) void {
        task.table.?.drop.?(task.self);
    }

    pub fn cancel(_: *Completions) bool {
        return false;
    }

    pub fn drop(_: *Completions) void {}
};

const Key = struct { title: []const u8, now: []const u8 };
const bound = [_]Key{ .{ .title = "Overlay", .now = "Insert" }, .{ .title = "Screenshot", .now = "Ctrl+F12" }, .{ .title = "Free camera", .now = "" } };
const bound_keys = [_]u64{ 0, 1, 2 };

fn keysAndLines(ui: Ui.View) void {
    const t = ui.tableOf(&[_]Ui.Column{ .{ .title = .from("Tweak"), .part = 2 }, .{ .title = .from("Key") } }, @as([]const u64, &bound_keys), .from(struct {
        fn row(line: Ui.View, i: u64) void {
            const one = bound[@intCast(i)];
            line.with(.{ .cut = true }).text(one.title);
            line.chord("", one.now, .from(setName));
        }
    }.row));
    t.dragged(.from(struct {
        fn dropped(_: u64, _: u64, _: Ui.RowPlace) void {}
    }.dropped));
    ui.chord("Open the overlay", "Insert", .from(setName));
    ui.with(.{ .partly = true }).toggle("On for some", false, .from(setOn));
    ui.lines(1 << 20, "Nothing yet", .from(since), .none);
}

const said = [_]Ui.Line{
    .{ .at = 1765800000000, .from = .from("Camera"), .text = .from("Loaded") },
    .{ .at = 1765800001000, .from = .from("Camera"), .level = .warn, .text = .from("The game has no camera yet") },
    .{ .at = 1765800002000, .from = .from("Camera"), .level = .err, .text = .from("Can't save the spot") },
};

fn since(from: u64) Ui.LinesPage {
    return .{ .lines = .from(@as([]const Ui.Line, &said)[@min(@as(usize, @intCast(from)), said.len)..]), .next = said.len };
}

/// By an id each, as a game has them.
const followed = blk: {
    var all: [24]Ui.Choice = undefined;
    for (&all, 0..) |*to, i| to.* = .{ .value = 1000 + 17 * i, .label = .from(([_][]const u8{ "Red coupe", "Blue van", "Old bus", "Police car", "Taxi", "Ghost" })[i % 6]) };
    break :blk all;
};
var follow: i64 = 1017;

fn setFollow(to: i64) void {
    follow = to;
}

fn shoot(ui: Ui.View) void {
    ui.toggle("Free camera", on, .from(setOn));
    ui.with(.{ .enabled = on }).slider("Field of view", fov, .{ .min = 40, .max = 140, .unit = .from("°") }, .from(setFov));
    ui.with(.{ .enabled = on }).slider("Speed", speed, .{ .min = 0, .max = 4, .step = 0.25, .unit = .from("x") }, .from(setSpeed));
    ui.choice("Lens", &[_]kit.String{ .from("Wide"), .from("Standard"), .from("Telephoto") }, lens, .from(setLens));
    ui.pick("Follow", &followed, follow, .from(setFollow));

    const saved = ui.section("Saved spots");
    for (spots.items) |spot| {
        const one = saved.with(.{ .key = .from(spot.name) }).card().row();
        one.text(spot.name);
        if (spot.used > 0) {
            var buf: [16]u8 = undefined;
            one.with(.{ .tone = .main }).tag(std.fmt.bufPrint(&buf, "USED {d}", .{spot.used}) catch unreachable);
        }
        one.gap();
        one.button("Go", .init(spot, go));
        one.with(.{ .tone = .danger, .icon = .from("trash"), .tip = .from("Forget it") }).button("", .init(spot, forget));
        one.command("Go there", fixed("Enter").slice(), .init(spot, go));
        one.with(.{ .tone = .danger }).command("Forget it", fixed("Delete").slice(), .init(spot, forget));
    }

    const add = ui.row();
    add.with(.{ .grow = 1 }).field("Name", name.items, .from(setName), .none, .none);
    add.with(.{ .tone = .main, .enabled = name.items.len > 0 }).button("Save spot", .from(saveSpot));
    add.with(.{ .tone = .danger, .enabled = spots.items.len > 0 }).button("Forget all", .from(askToForget));
    if (asking) sure(ui);

    ui.live(500, .from(struct {
        fn live(part: Ui.View) void {
            ticks += 1;
            var buf: [32]u8 = undefined;
            part.with(.{ .tone = .quiet }).text(std.fmt.bufPrint(&buf, "Built {d} times by itself", .{ticks}) catch unreachable);
        }
    }.live));
    const notes = ui.grid(170);
    for ([_][]const u8{ "It wraps, as it's longer than its room.", "Short.", "As many to a line as fit." }) |text| notes.card().text(text);
    ui.canvas(60, .from(wave));
}

/// As many as a big game has files.
const files = 416_000;

var keys: []u64 = &.{};
var by: Ui.Sort = .{ .column = 0 };
var picked: usize = 0;
var small = false;
var position: [3]f64 = .{ 102.4, 18, -44.1 };

fn table(ui: Ui.View) void {
    if (keys.len == 0) {
        keys = a.alloc(u64, files) catch return;
        for (keys, 0..) |*key, i| key.* = i;
    }
    const all = ui.with(.{ .spacing = 0 }).column();
    const bar = all.toolbar();
    bar.with(.{ .icon = .from("plus"), .tone = .main }).button("Add", .from(nothing));
    const shown = bar.with(.{ .icon = .from("ellipsis"), .tip = .from("What's shown") }).popup("", 220);
    shown.with(.{ .on = true }).search("Search", name.items, .from(setName));
    shown.toggle("Small", small, .from(setSmall));
    const more = bar.menu("More");
    more.command("Copy", fixed("Ctrl+C").slice(), .from(nothing));
    more.line();
    more.with(.{ .tone = .danger }).command("Remove", fixed("Delete").slice(), .from(nothing));
    for (&position, [_][]const u8{ "X", "Y", "Z" }, [_]Ui.Tone{ .danger, .second, .main }) |*of, axis, tone| bar.with(.{ .tone = tone, .width = 74 }).number(axis, of.*, .{}, .init(of, struct {
        fn set(to: *f64, value: f64) void {
            to.* = value;
        }
    }.set));
    bar.gap();
    bar.search("Search", name.items, .from(setName));
    const parts = all.split(0.4);
    _ = parts.with(.{ .size = .small }).tableOf(&[_]Ui.Column{.{}}, keys[0..40], .from(file));
    const t = parts.with(.{ .size = if (small) .small else .usual }).tableOf(&[_]Ui.Column{ .{ .title = .from("Name"), .part = 3 }, .{ .title = .from("Size"), .@"align" = .right, .down = true }, .{ .title = .from("Seen"), .@"align" = .center } }, keys, .from(file));
    t.sorted(by, .from(sort));
    t.picked(.from(pick));
    var buf: [48]u8 = undefined;
    all.with(.{ .size = .small, .tone = .quiet }).text(std.fmt.bufPrint(&buf, "{d} files, {d} picked", .{ keys.len, picked }) catch unreachable);
}

var lit: u64 = 1;

fn finding(ui: Ui.View) void {
    ui.with(.{ .on = true }).finder("Search by name", name.items, .{ .count = 40, .height = 42, .at = lit, .seen = 6 }, .from(found), .from(setName), .from(light), .from(struct {
        fn picked(_: Ui.FinderPick) void {}
    }.picked));
    ui.text("What's after it.");
}

fn light(at: u64) void {
    lit = at;
}

fn found(ui: Ui.View, i: u64) void {
    var buf: [32]u8 = undefined;
    ui.with(.{ .icon = .from("box"), .tone = .quiet, .width = 24 }).text("");
    const in = ui.with(.{ .grow = 1, .spacing = 1 }).column();
    in.text(std.fmt.bufPrint(&buf, "Component {d}", .{i}) catch unreachable);
    in.with(.{ .size = .small, .tone = .quiet, .cut = true }).text("What it's for, in a few words");
}

fn file(ui: Ui.View, i: u64) void {
    var buf: [64]u8 = undefined;
    ui.with(.{ .icon = .from("file") }).text(std.fmt.bufPrint(&buf, "model/pl/pl{d:0>6}.mesh", .{keys[@intCast(i)]}) catch unreachable);
    ui.with(.{ .tone = .quiet }).text(std.fmt.bufPrint(&buf, "{d}", .{(keys[@intCast(i)] * 37) % 9001}) catch unreachable);
    ui.toggle("", keys[@intCast(i)] % 3 == 0, .none);
}

fn sort(to: Ui.Sort) void {
    by = to;
    std.mem.sort(u64, keys, {}, struct {
        fn less(_: void, x: u64, y: u64) bool {
            const l = if (by.column == 0) x else (x * 37) % 9001;
            const m = if (by.column == 0) y else (y * 37) % 9001;
            return if (by.down) l > m else l < m;
        }
    }.less);
}

fn pick(which: []const u64) void {
    picked = which.len;
}

fn setSmall(to: bool) void {
    small = to;
}

fn nothing() void {}

fn sure(ui: Ui.View) void {
    const d = ui.with(.{ .tone = .danger, .icon = .from("triangle-alert"), .width = 460, .spacing = 16 }).dialog("FORGET THEM ALL", .from(dontForget));
    d.with(.{ .size = .big }).heading("Every saved spot goes");
    d.text("There's no getting them back.");
    const listed = d.box().scroll(70);
    for (spots.items) |s| listed.with(.{ .size = .small }).text(s.name);
    const ends = d.row();
    ends.gap();
    ends.button("Keep them", .from(dontForget));
    ends.with(.{ .tone = .danger }).button("Forget", .from(forgetAll));
}

fn row(ui: Ui.View, i: u64) void {
    var buf: [32]u8 = undefined;
    ui.text(std.fmt.bufPrint(&buf, "Entity {d}", .{i}) catch unreachable);
}

fn wave(d: Ui.Draw, size: math.Vec2f) void {
    var points: [64]math.Vec2f = undefined;
    for (&points, 0..) |*p, i| {
        const x = @as(f32, @floatFromInt(i)) / (points.len - 1);
        p.* = .{ .x = x * size.x, .y = size.y * (0.5 - 0.4 * @sin(x * 12)) };
    }
    d.path(&points, d.colors().accent, 1.5, false);
}

fn askToForget() void {
    asking = true;
}

fn dontForget() void {
    asking = false;
}

fn forgetAll() void {
    asking = false;
    for (spots.items) |s| drop(s);
    spots.clearRetainingCapacity();
}

fn setTab(to: u32) void {
    tab = to;
}

fn setOn(to: bool) void {
    on = to;
}

fn setFov(to: f64) void {
    fov = to;
}

fn setSpeed(to: f64) void {
    speed = to;
}

fn setLens(to: u32) void {
    lens = to;
}

fn setName(to: []const u8) void {
    name.clearRetainingCapacity();
    name.appendSlice(a, to) catch {};
}

fn saveSpot() void {
    save(name.items) catch return;
    name.clearRetainingCapacity();
}

fn go(s: *Spot) void {
    s.used += 1;
}

fn forget(s: *Spot) void {
    const i = std.mem.findScalar(*Spot, spots.items, s) orelse return;
    _ = spots.orderedRemove(i);
    drop(s);
}
