//! Input: who has the keyboard, mouse and controllers, what's held, the cursor and recent inputs. Recorded while the workbench is open.

const std = @import("std");
const Ring = @import("lib_memory").Ring;
const StringPool = @import("lib_memory").StringPool;
const wraith = @import("wraith");
const Shared = @import("../Shared.zig");
const units = @import("../units.zig");
const listing = @import("Rows.zig");
const described = @import("../Described.zig");
const Ui = @import("wraith_ui").Wraith.Ui;
const W = wraith.Wraith;
const Skry = wraith.Skry;
const skry = wraith.skry;

const Input = @This();

const io = @import("shared_builtin").io;

view: described.Described(Input),
shared: *Shared,
now: listing.Rows(Now),
inputs: listing.Rows(Heard),

/// Hearing every input while the workbench is open.
observer: Skry.Owned = .none,

/// For what follows, heard on the render thread.
lock: std.Io.Mutex = .init,

/// The last `recorded` inputs. Movement has its own list, as it would push the rest out.
pressed: Ring(Numbered),
moved: Ring(Numbered),
heard: usize = 0,
ids: StringPool,

/// Which are shown, of `shows`.
show: u32 = 0,

const shows = [_]skry.String{ .from("No movement"), .from("Movement"), .from("Everything") };

const recorded = 512;

/// An input and its number. `plugin`, an id in `ids`, is who got it.
const Numbered = struct { number: usize, event: W.InputEvent, plugin: []const u8 = "" };

/// The cursor's, the mouse's and controllers' axes.
fn isMovement(e: W.InputEvent) bool {
    return switch (e.what.get() orelse return false) {
        .axis, .cursor => true,
        else => false,
    };
}

const now_columns = [_]Ui.Column{
    .{ .title = .from("Name"), .part = 30, .sorts = false },
    .{ .title = .from("Value"), .part = 70, .sorts = false },
};

const Now = struct {
    key: u64,

    /// A heading for the rows after it, without a `value`.
    heading: bool = false,

    name: []const u8,
    value: []const u8 = "",

    /// It counts now, or it's the game's.
    active: bool = true,

    pub fn text(r: Now, column: usize, _: std.mem.Allocator) []const u8 {
        return if (column == 0) r.name else r.value;
    }

    pub fn tone(r: Now, column: usize) Ui.Tone {
        return if (r.heading) .second else if (column == 0) .quiet else if (r.active) .soft else .quiet;
    }

    /// Keeps their original order.
    pub fn order(_: Now, _: Now, _: usize) std.math.Order {
        return .eq;
    }
};

const input_columns = [_]Ui.Column{
    .{ .title = .from("When"), .part = 12, .digits = 7, .@"align" = .right, .sorts = false },
    .{ .title = .from("Kind"), .part = 12, .digits = 7, .sorts = false },
    .{ .title = .from("What"), .part = 30, .digits = 10, .sorts = false },
    .{ .title = .from("To"), .part = 24, .digits = 8, .sorts = false },
    .{ .title = .from("Source"), .part = 14, .digits = 8, .sorts = false },
    .{ .title = .from("Window"), .part = 10, .digits = 5, .sorts = false },
    .{ .title = .from("Notes"), .part = 12, .digits = 7, .sorts = false },
};

const Heard = struct {
    key: u64,
    when: []const u8,
    kind: []const u8,
    what: []const u8,
    to: []const u8,
    source: []const u8,
    window: []const u8,
    notes: []const u8,

    /// The game got it.
    game: bool,

    pub fn text(r: Heard, column: usize, _: std.mem.Allocator) []const u8 {
        return switch (column) {
            0 => r.when,
            1 => r.kind,
            2 => r.what,
            3 => r.to,
            4 => r.source,
            5 => r.window,
            else => r.notes,
        };
    }

    pub fn tone(r: Heard, column: usize) Ui.Tone {
        return switch (column) {
            0 => .quiet,
            1 => .second,
            2 => .plain,
            3 => if (r.game) .main else .soft,
            6 => .warning,
            else => .soft,
        };
    }

    /// The newest first, as they're added.
    pub fn order(_: Heard, _: Heard, _: usize) std.math.Order {
        return .eq;
    }
};

pub fn open(p: *Input, shared: *Shared) void {
    p.* = .{
        .view = undefined,
        .shared = shared,
        .now = .init(shared.a, shared.api.clipboard(), &now_columns, null),
        .inputs = .init(shared.a, shared.api.clipboard(), &input_columns, null),
        .pressed = Ring(Numbered).init(shared.a, recorded) catch .{ .items = &.{} },
        .ids = .init(shared.a),
        .moved = Ring(Numbered).init(shared.a, recorded) catch .{ .items = &.{} },
    };
    p.view.open(shared, p, .{ .key = .from("input"), .title = .from("Input"), .icon = .from("keyboard") });
}

pub fn close(p: *Input) void {
    p.setShown(false);
    p.view.close();
    p.pressed.deinit(p.shared.a);
    p.moved.deinit(p.shared.a);
    p.ids.deinit();
    p.now.deinit();
    p.inputs.deinit();
}

/// Inputs are heard while the workbench is open.
pub fn setShown(p: *Input, on: bool) void {
    if (on == (p.observer.table != null)) return;
    if (on) p.observer = p.shared.api.input().observe(.init(p, hear)) else {
        p.observer.drop();
        p.observer = .none;
    }
}

fn hear(p: *Input, e: W.InputEvent) void {
    p.lock.lockUncancelable(io);
    defer p.lock.unlock(io);
    (if (isMovement(e)) &p.moved else &p.pressed).add(.{ .number = p.heard, .event = e, .plugin = p.ids.intern(e.plugin.slice()) catch "" });
    p.heard += 1;
}

pub fn seen(p: *Input) void {
    p.setShown(true);
}

pub fn build(p: *Input, _: std.mem.Allocator, ui: Ui.View) !void {
    ui.live(described.often, .init(p, list));
    const corner = ui.corner();
    corner.button("Clear", .init(p, clear));
    corner.with(.{ .width = 124 }).choice("", @as([]const skry.String, &shows), p.show, .init(p, setShow));
    p.inputs.search(corner);
    p.inputs.copying(ui, p.shared.keys.panel.now.copy);
}

fn list(p: *Input, ui: Ui.View) void {
    p.now.restart();
    p.takeNow() catch {};
    p.inputs.restart();
    p.takeInputs() catch {};
    p.view.count(p.inputs.all.items.len);
    p.now.table(ui, "", .none) catch return;
    p.inputs.table(ui, "No input yet.", .none) catch {};
}

fn setShow(p: *Input, to: u32) void {
    p.show = to;
}

fn clear(p: *Input) void {
    p.lock.lockUncancelable(io);
    defer p.lock.unlock(io);
    p.pressed.clear();
    p.moved.clear();
}

fn takeNow(p: *Input) !void {
    const input = p.shared.api.input();
    const a = p.now.arena.allocator();
    // Copy them, as their text is only valid until the next call
    const holds = try a.dupe(W.InputHold, input.holds());
    for (holds) |*h| {
        h.plugin = .from(try p.now.text(p.shared.titles.of(h.plugin.slice())));
        h.chords = .from(try p.now.text(h.chords.slice()));
    }

    try p.heading("Now");
    const active = newest(holds, .mode);
    const mode: W.InputMode = if (active) |h| h.mode.get() orelse .{} else .{};
    try p.add("Mode", if (active) |h| h.plugin.slice() else "none, goes to the game", true);
    for ([_]W.InputDevice{ .keyboard, .mouse, .pad }) |device| {
        const holder = if (input.gameHas(device)) "Game" else if (active) |h| h.plugin.slice() else "a Wraith window";
        try p.add(switch (device) {
            .keyboard => "Keyboard",
            .mouse => "Mouse",
            else => "Controllers",
        }, holder, true);
    }
    try p.add("Cursor", if (mode.cursor) "shown" else "the game", true);
    try p.add("Mouse held", if (mode.holdMouse) "yes" else "no", true);
    try p.add("Game's mouse", if (newest(holds, .gameMouse)) |h| units.say(a, "{s}, from {s}", .{ @tagName(h.gameMouse.get() orelse .look), h.plugin.slice() }) else "look, the default", true);
    try p.add("Typing", if (input.isTyping()) "yes" else "no", true);
    var held: std.Io.Writer.Allocating = .init(a);
    for (input.allHeld()) |c| {
        if (held.written().len > 0) try held.writer.writeAll(", ");
        try held.writer.writeAll(input.chordText(.{ .control = c }));
    }
    try p.add("Held", held.written(), true);

    // Modes come oldest first
    try p.heading("Mode stack, newest first");
    var back = holds.len;
    while (back > 0) {
        back -= 1;
        const h = holds[back];
        if (h.kind != .mode) continue;
        try p.add(h.plugin.slice(), units.say(a, "{s}{s}", .{ try said(a, h.mode.get() orelse .{}), if (h.active) ", counts" else "" }), h.active);
    }
    try p.add("The game", if (active == null) "everything, counts" else "everything else", active == null);

    for (holds) |h| {
        if (h.kind != .mode) break;
    } else return;
    try p.heading("Plugin holds");
    for (holds) |h| if (h.kind != .mode) try p.add(switch (h.kind) {
        .context => "Bindings",
        .observer => "Observer",
        .gameMouse => if (h.gameMouse.get() == .point) "Game uses a pointer" else "Game uses mouse look",
        .padsWithheld => "Leaves controllers to the game",
        .rumbleStopped => "Stops vibration",
        // They're in the stack
        .mode, _ => "",
    }, switch (h.kind) {
        .context => units.say(a, "{s}{s}{s}: {s}", .{ h.plugin.slice(), if (h.ui) ", UI" else "", if (h.active) ", on" else ", off", h.chords.slice() }),
        else => h.plugin.slice(),
    }, h.active or h.kind == .observer);
}

/// What a mode takes and does, like `keyboard, mouse, cursor`.
fn said(a: std.mem.Allocator, mode: W.InputMode) ![]const u8 {
    var out: std.Io.Writer.Allocating = .init(a);
    for ([_]struct { bool, []const u8 }{
        .{ mode.takes.keyboard, "keyboard" },
        .{ mode.takes.mouse, "mouse" },
        .{ mode.takes.pads, "controllers" },
        .{ mode.cursor, "cursor" },
        .{ mode.holdMouse, "mouse held" },
    }) |part| if (part[0]) {
        if (out.written().len > 0) try out.writer.writeAll(", ");
        try out.writer.writeAll(part[1]);
    };
    return if (out.written().len > 0) out.written() else "nothing";
}

/// The one of `kind` that counts.
fn newest(holds: []const W.InputHold, kind: W.InputHoldKind) ?W.InputHold {
    for (holds) |h| if (h.kind == kind and h.active) return h;
    return null;
}

fn heading(p: *Input, name: []const u8) !void {
    try p.now.add(.{ .key = p.now.all.items.len, .heading = true, .name = name });
}

fn add(p: *Input, name: []const u8, value: []const u8, active: bool) !void {
    try p.now.add(.{ .key = p.now.all.items.len, .name = name, .value = value, .active = active });
}

fn takeInputs(p: *Input) !void {
    const a = p.inputs.arena.allocator();
    const copy = try a.alloc(Numbered, p.pressed.items.len + p.moved.items.len);
    const count = count: {
        p.lock.lockUncancelable(io);
        defer p.lock.unlock(io);
        break :count merge(copy, if (p.show != 1) &p.pressed else null, if (p.show != 0) &p.moved else null);
    };
    if (count == 0) return;
    const last = copy[0].event.time;
    const input = p.shared.api.input();
    for (copy[0..count], 0..) |one, back| {
        const e = one.event;
        const what = e.what.get() orelse continue;
        try p.inputs.add(.{
            .key = one.number,
            .when = if (back == 0) "now" else units.say(a, "-{d:.3}s", .{@as(f64, @floatFromInt(last -% e.time)) / 1000}),
            .kind = @tagName(what),
            .what = switch (what) {
                .press, .repeat, .release => |c| try p.inputs.text(input.chordText(.{ .control = c })),
                .axis => |x| units.say(a, "{s} {d:.3}", .{ input.chordText(.{ .control = x.control }), x.value }),
                .text => |code| units.say(a, "U+{X:0>4} {u}", .{ code, std.math.cast(u21, code) orelse std.unicode.replacement_character }),
                .cursor => |c| units.say(a, "{d}, {d}", .{ c.at.x, c.at.y }),
                .focusLost => "",
            },
            .source = @tagName(e.source),
            .window = if (e.window == 0) "" else if (e.ours) "Wraith" else "Game",
            .to = switch (e.to) {
                .game => "Game",
                .window => "a Wraith window",
                .mode => units.say(a, "{s}, its mode", .{p.shared.titles.of(one.plugin)}),
                .binding => units.say(a, "{s}, a binding", .{p.shared.titles.of(one.plugin)}),
                else => "nobody",
            },
            .notes = if (e.synthetic) "simulated" else "",
            .game = e.to == .game,
        });
    }
}

/// Merges both, newest first. Returns how many.
fn merge(into: []Numbered, a: ?*const Ring(Numbered), b: ?*const Ring(Numbered)) usize {
    var from = [_]usize{ 0, 0 };
    for (into, 0..) |*to, n| {
        const x = if (a) |r| r.newest(from[0]) else null;
        const y = if (b) |r| r.newest(from[1]) else null;
        const second = if (x) |one| (if (y) |other| other.number > one.number else false) else true;
        to.* = ((if (second) y else x) orelse return n).*;
        from[@intFromBool(second)] += 1;
    }
    return into.len;
}

const tests = struct {
    test "movement never pushes out the rest, and they're in order together" {
        var rings: [2][4]Numbered = undefined;
        var pressed: Ring(Numbered) = .{ .items = &rings[0] };
        var moved: Ring(Numbered) = .{ .items = &rings[1] };
        for (0..20) |i| (if (i == 1 or i == 18) &pressed else &moved).add(.{ .number = i, .event = undefined });
        var into: [8]Numbered = undefined;
        const n = merge(&into, &pressed, &moved);
        try std.testing.expectEqual(6, n);
        for (into[0..n], [_]usize{ 19, 18, 17, 16, 15, 1 }) |one, number| try std.testing.expectEqual(number, one.number);
        try std.testing.expectEqual(2, merge(&into, &pressed, null));
    }
};

test {
    _ = tests;
}
