//! The Inspector's call section: argument boxes, the thread to call on and the result. Remembered for each function. Tool thread only.

const std = @import("std");
const lib_view = @import("lib_view");
const Call = @import("Call.zig");
const Rows = @import("Rows.zig");
const blank = @import("blank.zig");
const instance = @import("instance.zig");
const keyOf = @import("../Rows.zig").keyOf;
const Shared = @import("../../Shared.zig");
const units = @import("../../units.zig");
const Facts = @import("../../places/Facts.zig");
const Inspector = @import("Inspector.zig");
const W = @import("wraith").Wraith;
const Ui = @import("wraith_ui").Wraith.Ui;
const skry = @import("wraith").skry;
const handlers = lib_view.handlers;

const Calls = @This();

shared: *Shared,

/// By their function's key.
all: std.hash_map.Auto(u64, *Call) = .empty,

/// A C# game's own code is mostly the window's, as engines' main one is.
place: Call.Place = .window,

/// The function being called, and its arguments.
now: ?*Call = null,
params: []const W.TypeParam = &.{},

/// What it takes and gave has this much at most, then scrolls.
const most_h = 260;

/// Any that are waiting are cancelled.
pub fn deinit(x: *Calls) void {
    var it = x.all.valueIterator();
    while (it.next()) |call| call.*.destroy();
    x.all.deinit(x.shared.a);
}

/// Selects the function `name`, called on the object at `this` if that isn't empty.
pub fn pick(x: *Calls, source: []const u8, name: []const u8, params: []const W.TypeParam, this: []const u8) void {
    x.now = x.of(source, name, params.len) catch null;
    x.params = params;
    const call = x.now orelse return;
    if (params.len > 0 and std.mem.eql(u8, params[0].name.slice(), "this")) call.on(this) catch {};
}

/// There's no function to call.
pub fn none(x: *Calls) void {
    x.now = null;
    x.params = &.{};
}

fn of(x: *Calls, source: []const u8, name: []const u8, count: usize) !*Call {
    const a = x.shared.a;
    const key = keyOf(.{ source, name });
    if (x.all.get(key)) |call| {
        if (call.args.len == count) return call;
        // It's declared differently now
        _ = x.all.remove(key);
        call.destroy();
    }
    const call = try Call.create(a, x.shared.api, source, name, count);
    errdefer call.destroy();
    try x.all.put(a, key, call);
    return call;
}

pub fn start(x: *Calls) void {
    if (x.now) |call| call.start(x.place);
}

/// `rows` has the types of its parameters.
pub fn build(x: *Calls, a: std.mem.Allocator, ui: Ui.View, rows: *Rows) !void {
    const call = x.now orelse return;
    const state = call.state();
    const all: Facts = .init(ui.with(.{ .key = .from("call"), .spacing = 4 }).scroll(most_h), a, x.shared, null);
    const f = all.head("parts", "Call");
    const tools = f.ui.corner();
    const called = [_]skry.String{ .from("Window thread (main)"), .from("Before the game updates"), .from("While the game draws"), .from("Wraith worker") };
    tools.with(.{ .key = .from("place"), .size = .small }).choice(.empty, .from(@as([]const skry.String, &called)), @backingInt(x.place), .init(x, setPlace));
    if (state == .waiting) {
        tools.with(.{ .key = .from("cancel"), .size = .small }).button(.from("Cancel"), .init(x, cancel));
    } else tools.with(.{ .key = .from("call"), .size = .small, .tone = .main, .enabled = state == .idle, .tip = .from("Wrong addresses can crash the game") }).button(.from("Call"), .init(x, start));
    for (call.args, x.params, 0..) |*arg, *p, i| try x.box(&f, arg, p, i, rows);
    switch (state) {
        .waiting => f.note(.quiet, "Waiting for the thread. It won't run while the game is paused"),
        .calling => f.note(.quiet, "Calling..."),
        else => if (call.said.get().len > 0) f.note(if (call.failed) .danger else .main, call.said.get()),
    }
}

/// A box for `arg`, or a choice if it's one of a few.
fn box(x: *Calls, f: *const Facts, arg: *Call.Arg, p: *const W.TypeParam, i: usize, rows: *Rows) !void {
    const a = f.a;
    // The object it's called on is the one that's shown
    const is_this = std.mem.eql(u8, p.name.slice(), "this");
    if (!arg.begun and !is_this) {
        var out: std.Io.Writer.Allocating = .init(a);
        if (try blank.write(rows, &out.writer, p)) {
            if (arg.text.get().len == 0) try arg.text.set(x.shared.a, out.written());
            arg.begun = true;
        }
    }
    const row = f.room(if (p.name.slice().len > 0) p.name.slice() else units.say(a, "{d}", .{i + 1}));
    row.with(.{ .key = .from("type"), .tone = .quiet, .width = 90, .cut = true }).text(p.type);
    const ui = row.with(.{ .key = .from("is"), .grow = 1, .size = .small });
    const now = arg.text.get();
    if (!p.pointer) switch (p.holds) {
        .flag => return ui.choice(.empty, .from(&[_]skry.String{ .from("false"), .from("true") }), if (std.mem.eql(u8, now, "true")) 1 else 0, try handlers.picked(a, setFlag, .{ x, i })),
        .signed, .unsigned => if (p.opens.len > 0) {
            const all = try rows.choices(p.opens.slice(), a);
            const value = for (all) |one| {
                if (std.mem.eql(u8, one.label.slice(), now)) break one.value;
            } else std.fmt.parseInt(i64, now, 0) catch 0;
            if (all.len > 0) return ui.find(.empty, .from(now), value, try handlers.offered(a, given, .{all}), try handlers.found(a, setNamed, .{ x, i, all }));
        },
        else => {},
    };
    ui.field(.empty, .from(now), try handlers.typed(a, setArg, .{ x, i }), try handlers.typed(a, entered, .{ x, i }), .none);
    // The call that gets this object isn't offered, as that would be one more to wait for
    const it = if (p.pointer and !is_this and p.opens.len > 0) instance.of(rows, rows.source, p.opens.slice()) else null;
    if (it) |one| if (!one.called) row.with(.{ .key = .from("instance"), .size = .small, .tip = .from(units.say(a, "Value of {s}", .{one.full})) }).button(.from("Instance"), try handlers.press(a, setArg, .{ x, i, @as([]const u8, try one.location(a)) }));
}

fn given(all: []const Ui.Choice) []const Ui.Choice {
    return all;
}

fn setPlace(x: *Calls, to: u32) void {
    x.place = @fromBackingInt(@intCast(to));
}

fn setArg(x: *Calls, i: usize, to: []const u8) void {
    const call = x.now orelse return;
    if (i < call.args.len) call.args[i].text.set(x.shared.a, to) catch {};
}

fn setFlag(x: *Calls, i: usize, to: u32) void {
    x.setArg(i, if (to == 1) "true" else "false");
}

fn setNamed(x: *Calls, i: usize, all: []const Ui.Choice, to: i64) void {
    for (all) |one| if (one.value == to) return x.setArg(i, one.label.slice());
    var buf: [24]u8 = undefined;
    x.setArg(i, std.fmt.bufPrint(&buf, "{d}", .{to}) catch unreachable);
}

fn entered(x: *Calls, i: usize, to: []const u8) void {
    x.setArg(i, to);
    x.start();
}

pub fn cancel(x: *Calls) void {
    if (x.now) |call| call.cancel();
}

pub fn copyGave(x: *Calls) void {
    if (x.now) |call| x.shared.copy(call.said.get());
}

pub fn offers(x: *Calls, a: std.mem.Allocator, all: *std.ArrayList(Inspector.Offer)) !void {
    const call = x.now orelse return;
    const state = call.state();
    try all.append(a, if (state == .waiting) .{ .does = .cancel, .label = "Cancel the call" } else .{ .does = .call, .label = "Call with these values", .enabled = state == .idle });
    try all.append(a, .{ .does = .copy_gave, .label = "Copy result", .enabled = call.said.get().len > 0 });
}
