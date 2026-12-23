//! Studio, for setting up scenes: the camera, posing and more. Its changes go on the game's entities, and the game's plugin applies them.

const std = @import("std");
const builtin = @import("shared_builtin");
const wraith = @import("wraith");
const rt = @import("skry_rt_zig");
const Camera = @import("Camera.zig");
const Mover = @import("Mover.zig");
const Handles = @import("Handles.zig");
const Marks = @import("Marks.zig");
const Speed = @import("Speed.zig");
const Steps = @import("Steps.zig");
const Window = @import("Window.zig");
const W = wraith.Wraith;
const Skry = wraith.Skry;

pub const std_options: std.Options = .{ .log_level = .info, .logFn = builtin.logFn };
pub const panic = builtin.panic;

const Plugin = struct {
    wraith: W.Api = .none,
    heaps: builtin.Heaps(enum { main }) = undefined,
    mover: Mover = undefined,
    steps: Steps = undefined,
    marks: Marks = undefined,
    handles: Handles = undefined,

    camera: Camera = undefined,
    speed: Speed = undefined,
    window: ?*Window = null,
    settings: Skry.Owned = .none,

    pub fn start(p: *Plugin, given: W.Api) Skry.Promise(W.StartError) {
        p.wraith = given;
        p.heaps = .init(given);
        builtin.log_a = p.heaps.get(.main);
        builtin.log = given.log();
        builtin.tasks = .{ .tasks = given.tasks(), .heap = given.heap() };
        const a = p.heaps.get(.main);
        p.mover = .{ .api = given };
        p.steps = .{ .a = a, .api = given };
        p.camera = .{ .a = a, .api = given, .mover = &p.mover, .steps = &p.steps, .marks = &p.marks };
        p.speed = .init(a, given, &p.steps);
        p.marks = .{ .a = a, .api = given, .picker = .none, .mover = &p.mover };
        p.handles = .init(a, given, &p.marks);
        const result: W.StartError.Error!void = if (p.open()) {} else |err| failed: {
            std.log.err("can't start: {t}", .{err});
            p.close();
            break :failed error.Failed;
        };
        return .ready(given.runtime(), result);
    }

    fn open(p: *Plugin) !void {
        p.window = try .create(p.heaps.get(.main), p.wraith, &p.mover, &p.camera, &p.speed, &p.steps, &p.marks, &p.handles);
        p.mover.picker = p.wraith.scene().picker();
        p.marks.picker = p.mover.picker;
        p.marks.open();
        p.handles.open();
        p.settings = p.wraith.settings().changed(.init(p, settingsChanged));
        if (p.settings.table == null) return error.Closing;
        try p.mover.start();
        try p.window.?.open();
    }

    fn settingsChanged(p: *Plugin) void {
        if (p.window) |w| _ = w.settings.fetchAdd(1, .acq_rel);
    }

    pub fn stop(p: *Plugin) Skry.Done {
        p.close();
        return .ready(p.wraith.runtime());
    }

    fn close(p: *Plugin) void {
        if (p.window) |w| w.close();
        p.mover.stop();
        p.handles.close();
        p.marks.close();
        if (p.settings.table != null) p.settings.drop();
        p.settings = .none;
        p.steps.deinit();
        if (p.window) |w| w.destroy();
        if (p.mover.picker.table != null) p.mover.picker.drop();
        p.mover.picker = .none;
        p.window = null;
    }
};

var studio: Plugin = .{};

comptime {
    W.entry.give(&studio);
}

test {
    _ = Camera;
    _ = Mover;
    _ = @import("Orbit.zig");
    _ = Handles;
    _ = @import("Ik.zig");
    _ = Window;
    _ = @import("pose.zig");
}
