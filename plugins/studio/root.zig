//! Studio, for setting up scenes: the camera, posing and more. Its changes go on the game's entities, and the game's plugin applies them.

const std = @import("std");
const builtin = @import("shared_builtin");
const wraith = @import("wraith");
const Camera = @import("Camera.zig");
const Mover = @import("Mover.zig");
const Flights = @import("plugins_shared").Flights;
const Handles = @import("plugins_shared").Handles;
const Marks = @import("plugins_shared").Marks;
const Speed = @import("Speed.zig");
const Steps = @import("plugins_shared").Steps;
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
        p.mover = .{ .api = given, .flights = .{ .a = a, .api = given, .title = "Studio", .steps = &p.steps, .selection = given.scene().selection() } };
        p.steps = .{ .a = a, .api = given };
        p.camera = .{ .a = a, .api = given, .flights = &p.mover.flights, .steps = &p.steps, .marks = &p.marks };
        p.speed = .init(a, given, &p.steps);
        p.marks = .init(a, given);
        p.marks.unsafe.store(.none, .release);
        p.marks.not_drawn.store(false, .release);
        p.marks.circled = .{ .ctx = &p.mover.flights, .func = Flights.circled };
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
        p.settings.drop();
        p.settings = .none;
        p.steps.deinit();
        if (p.window) |w| w.destroy();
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
    _ = Window;
}
