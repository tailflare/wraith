//! The debugger section of an instruction's inspector: what it's about to do if a thread is stopped there, and its breakpoint.

const std = @import("std");
const lib_view = @import("lib_view");
const W = @import("wraith").Wraith;
const Debugging = @import("../../Debugging.zig");
const Facts = @import("../../places/Facts.zig");
const Uses = @import("../../places/Uses.zig");
const Shared = @import("../../Shared.zig");
const units = @import("../../units.zig");
const skry = @import("wraith").skry;

const Break = @This();

shared: *Shared,

/// How many hits the breakpoint here waits for, while it's being typed.
typing: ?usize = null,
typed: lib_view.Text = .{},

pub fn deinit(x: *Break) void {
    x.typed.deinit();
}

/// What `t`'s next instruction reads and writes, with the current values.
pub fn next(all: *const Facts, t: *const W.StoppedThread) !void {
    const shared = all.shared;
    const f = all.head("next", "About to");
    f.ui.corner().with(.{ .tone = .quiet }).text(.from("not run yet"));
    const found = shared.api.code().accesses(Debugging.ipOf(&t.cpu), &t.cpu).get() catch return f.note(.quiet, "Unknown.");
    // Reading it can ask more of the API
    const uses = try f.a.dupe(W.MemoryAccess, found.slice());
    if (uses.len == 0) return f.note(.quiet, "No memory access.");
    for (uses) |use| {
        const does = if (!use.writes) "Read" else if (use.reads) "Change" else "Write";
        f.to(does, Uses.named(shared, f.a, use.address), .{ .hex = .{ .address = use.address, .size = use.size } });
        const bytes = shared.api.memory().readAvailable(use.address, @min(use.size, 8), .live).slice();
        f.say("Now", .second, Uses.valueOf(shared, f.a, null, bytes));
    }
}

/// The breakpoint at `address`, if there is one.
pub fn build(x: *Break, all: *const Facts, address: usize) !void {
    const d = &x.shared.debugging;
    const b = d.pointAt(address) orelse return;
    const f = all.head("breakpoint", units.say(all.a, "Breakpoint {d}", .{b.id}));
    f.ui.corner().with(.{ .tip = .from("Enable") }).toggle(.from("On"), b.options.on, try lib_view.handlers.toggled(f.a, setOn, .{ x, address }));
    f.say("Hits", .second, units.count(f.a, b.hits));
    const every = f.room("Every");
    every.with(.{ .key = .from("every"), .width = 70 }).field(.empty, .from(if (x.typing == address) x.typed.get() else units.say(f.a, "{d}", .{b.options.every})), try lib_view.handlers.typed(f.a, type_, .{ x, address }), try lib_view.handlers.typed(f.a, setEvery, .{ x, address }), .init(x, done));
    every.with(.{ .tone = .quiet }).text(.from("hits"));
    try x.pick(&f, "Then", Debugging.stops, "mode", "stop", address, b.options.stop);
    try x.pick(&f, "Made with", Debugging.kinds, "kind", "kind", address, b.options.kind);
    if (d.problem.get().len > 0) f.note(.danger, d.problem.get());
}

fn type_(x: *Break, address: usize, text: []const u8) void {
    x.typing = address;
    x.typed.set(x.shared.a, text) catch {};
}

/// Without Enter, nothing changes.
fn done(x: *Break, _: bool) void {
    x.typing = null;
}

fn setOn(x: *Break, address: usize, on: bool) void {
    x.set(address, "on", on);
}

fn setEvery(x: *Break, address: usize, text: []const u8) void {
    const n = std.fmt.parseInt(u32, std.mem.trim(u8, text, " "), 10) catch return x.shared.debugging.say("Enter a number");
    x.set(address, "every", @max(n, 1));
}

fn set(x: *Break, address: usize, comptime option: []const u8, to: anytype) void {
    const d = &x.shared.debugging;
    var options = (d.pointAt(address) orelse return).options;
    @field(options, option) = to;
    d.set(address, options);
}

/// Its `option` is one of `all`, by its `field`.
fn pick(x: *Break, f: *const Facts, label: []const u8, comptime all: anytype, comptime field: []const u8, comptime option: []const u8, address: usize, has: anytype) !void {
    const labels = try f.a.alloc(skry.String, all.len);
    for (labels, all) |*to, one| to.* = .from(@as([]const u8, one.label));
    const at: u32 = for (all, 0..) |one, i| {
        if (@field(one, field) == has) break @intCast(i);
    } else 0;
    f.room(label).with(.{ .key = .from(option) }).choice(.empty, .from(@as([]const skry.String, labels)), at, try lib_view.handlers.picked(f.a, struct {
        fn picked(to: *Break, address_: usize, i: u32) void {
            to.set(address_, option, @field(all[i], field));
        }
    }.picked, .{ x, address }));
}
