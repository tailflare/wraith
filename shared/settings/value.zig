//! Controls for changing a setting or tweak value, except keys and entities.

const std = @import("std");
const copied = @import("lib_memory").copied;
const handlers = @import("lib_view").handlers;
const wraith = @import("wraith");
const Ui = @import("wraith_ui").Wraith.Ui;
const W = wraith.Wraith;
const skry = wraith.skry;

/// Calls `set` with `args` and the new value. `a` must last as long as the panel.
pub fn describe(a: std.mem.Allocator, ui: Ui.View, label: skry.String, v: *const W.SettingInfo, comptime set: anytype, args: anytype) error{OutOfMemory}!void {
    const To = struct {
        fn toggled(with: @TypeOf(args), on: bool) void {
            @call(.auto, set, with ++ .{W.SettingValue.of(.{ .toggle = on })});
        }

        fn ticked(with: @TypeOf(args), to: W.SettingValue, _: bool) void {
            @call(.auto, set, with ++ .{to});
        }

        fn picked(with: @TypeOf(args), n: u32) void {
            @call(.auto, set, with ++ .{W.SettingValue.of(.{ .choice = n })});
        }

        fn typed(with: @TypeOf(args), text: []const u8) void {
            @call(.auto, set, with ++ .{W.SettingValue.of(.{ .text = .from(text) })});
        }

        fn numbered(with: @TypeOf(args), to: f64) void {
            @call(.auto, set, with ++ .{W.SettingValue.of(.{ .number = to })});
        }
    };
    const now = v.value.get() orelse return;
    if (v.start.get()) |start| {
        const row = ui.with(.{ .spacing = 4 }).row();
        const box = row.with(.{ .key = .from("box"), .size = .small });
        if (now == .none) {
            box.toggle(label.slice(), false, try handlers.toggled(a, To.ticked, .{ args, start }));
            return row.with(.{ .key = .from("nothing"), .tone = .quiet, .grow = 1 }).text(if (v.nothing.len > 0) v.nothing.slice() else "None");
        }
        box.toggle("", true, try handlers.toggled(a, To.ticked, .{ args, W.SettingValue.of(.none) }));
        var is = v.*;
        is.start = .none;
        return describe(a, row.with(.{ .key = .from("value"), .grow = 1 }).column(), label, &is, set, args);
    }
    switch (now) {
        .toggle => |on| ui.toggle(label.slice(), on, try handlers.toggled(a, To.toggled, .{args})),
        .choice => |n| ui.choice(label.slice(), v.choices.slice(), n, try handlers.picked(a, To.picked, .{args})),
        .text => |t| ui.field(label.slice(), t.slice(), try handlers.typed(a, To.typed, .{args}), .none, .none),
        .number => |n| {
            var range: Ui.Range = .{ .step = v.step.get() orelse if (v.whole) 1 else 0, .unit = v.unit };
            if (v.min.get()) |min| if (v.max.get()) |max| {
                range.min = min;
                range.max = max;
            };
            const look = v.control.get() orelse .slider;
            if (look == .stepper) return ui.stepper(label.slice(), n, range, try handlers.numbered(a, To.numbered, .{args}));
            if (look == .slider and range.max > range.min) return ui.slider(label.slice(), n, range, try handlers.slid(a, To.numbered, .{args}));
            ui.number(label.slice(), n, range, try handlers.numbered(a, To.numbered, .{args}));
        },
        .keys, .entity, .none => {},
    }
}

/// A button to pick a path with, if `v` is one. `set` is called in a task, with copies of `args`. `gpa` outlives the pick.
pub fn browse(a: std.mem.Allocator, gpa: std.mem.Allocator, ui: Ui.View, api: W.Api, tag: []const u8, v: *const W.SettingInfo, comptime set: anytype, args: anytype) !void {
    const path = v.path.get() orelse return;
    const Ask = struct {
        arena: std.heap.ArenaAllocator,
        api: W.Api,
        options: W.PathOptions,
        args: @TypeOf(args),

        const Ask = @This();

        fn start(from: std.mem.Allocator, to: W.Api, options: W.PathOptions, with: @TypeOf(args)) void {
            const x = from.create(Ask) catch return;
            x.* = .{ .arena = .init(from), .api = to, .options = undefined, .args = undefined };
            x.options = copied(x.arena.allocator(), options) catch return x.drop();
            x.args = copied(x.arena.allocator(), with) catch return x.drop();
            _ = to.tasks().spawn(.owned(x, run, drop));
        }

        fn run(x: *Ask) void {
            const picked = x.api.files().pickPath(x.options) catch return;
            // A null one is empty here
            if (picked.len == 0) return;
            @call(.auto, set, x.args ++ .{W.SettingValue.of(.{ .text = .from(picked) })});
        }

        fn drop(x: *Ask) void {
            const from = x.arena.child_allocator;
            x.arena.deinit();
            from.destroy(x);
        }
    };
    const kinds = try a.alloc(W.FileKind, @intFromBool(v.extensions.len > 0));
    for (kinds) |*k| k.* = .{ .extensions = .from(v.extensions.slice()) };
    const now: skry.String = switch (v.value.get() orelse return) {
        .text => |t| t,
        else => return,
    };
    const options: W.PathOptions = .{ .what = if (path == .folder) .folder else .open, .title = v.label, .kinds = .from(kinds), .start = now, .tag = .from(tag) };
    ui.with(.{ .key = .from("browse"), .tone = .quiet, .icon = .from("folder"), .tip = .from("Browse") }).button("", try handlers.press(a, Ask.start, .{ gpa, api, try copied(a, options), args }));
}

/// For `browse`, a tweak's value. In a task.
pub fn setTweak(api: W.Api, id: skry.String, name: skry.String, to: W.SettingValue) void {
    api.tweaks().set(id.slice(), name.slice(), to) catch |err| std.log.warn("can't change {s}: {t}", .{ name.slice(), err });
}
