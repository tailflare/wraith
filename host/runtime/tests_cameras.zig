//! Who has the game's camera, as plugins take, move and drop it.

const std = @import("std");
const testing = std.testing;
const Harness = @import("tests_plugins.zig").Harness;
const Tasks = @import("Tasks.zig");
const math = @import("lib_math");
const Vec3d = math.Vec3d;
const W = @import("wraith").Wraith;

const game = W.game_entity;

/// A game with two cameras, by their entities' numbers.
const Shots = struct {
    scene: W.Scene,
    ends: [2]W.EntityId = undefined,
    places: [2]W.Transform = @splat(.{ .position = .zero, .rotation = .identity, .scale = .one }),
    lenses: [2]W.Camera = @splat(std.mem.zeroes(W.Camera)),

    fn which(s: *const Shots, entity: W.EntityId) usize {
        return if (entity == s.ends[0]) 0 else 1;
    }

    fn read(s: *Shots, entity: W.EntityId, into: *W.Transform) bool {
        into.* = s.places[s.which(entity)];
        return true;
    }

    fn write(s: *Shots, entity: W.EntityId, value: W.Transform) W.SceneError.Error!void {
        s.places[s.which(entity)] = value;
    }

    fn readLens(s: *Shots, entity: W.EntityId, into: *W.Camera) bool {
        const i = s.which(entity);
        into.* = s.lenses[i];
        into.view = math.Mat4d.transform(s.places[i].position, s.places[i].rotation, .one).inverse() orelse return false;
        return true;
    }

    fn writeLens(s: *Shots, entity: W.EntityId, value: W.Camera) W.SceneError.Error!void {
        s.lenses[s.which(entity)] = value;
    }
};

const Steps = struct {
    h: *Harness,
    api: W.Api,
    result: anyerror!void = {},

    /// The game's update, then its frame.
    fn frame(s: *Steps) void {
        s.begin();
        s.end();
    }

    fn begin(s: *Steps) void {
        const phases = &s.h.display.graphics.phases;
        phases.begin(phases.phaseOf(W.Update));
    }

    fn end(s: *Steps) void {
        const phases = &s.h.display.graphics.phases;
        phases.end(phases.phaseOf(W.Update));
    }

    fn run(s: *Steps) void {
        defer Tasks.letGo();
        s.result = s.steps() catch |err| failed: {
            // It'd be lost on the way back from the task
            if (@errorReturnTrace()) |trace| std.debug.dumpErrorReturnTrace(trace);
            break :failed err;
        };
    }

    fn steps(s: *Steps) !void {
        const scene = s.api.scene();
        var shots: Shots = .{ .scene = scene };
        shots.places[0].position = .init(1, 2, 3);
        shots.places[1].position = .init(100, 0, 0);
        for (&shots.lenses) |*x| x.fov = 1;
        const places = scene.components(W.Transform);
        const lenses = scene.components(W.Camera);
        const placed = places.map(.init(&shots, Shots.read));
        if (placed.table == null) return error.NotMapped;
        try placed.apply(W.Update, .after, .init(&shots, Shots.write));
        try placed.rollback(W.Update, .before, .init(&shots, Shots.write));
        defer placed.drop();
        const lensed = lenses.map(.init(&shots, Shots.readLens));
        if (lensed.table == null) return error.NotMapped;
        try lensed.apply(W.Update, .after, .init(&shots, Shots.writeLens));
        try lensed.rollback(W.Update, .before, .init(&shots, Shots.writeLens));
        defer lensed.drop();
        for (&shots.ends, 1..) |*e, i| {
            e.* = scene.addEntity(.of(.{ .number = i }));
            try places.add(e.*, .{});
            try lenses.add(e.*, .{});
        }
        const cameras = s.api.cameras();
        var pushed = scene.pushActiveCamera(shots.ends[0]);
        s.frame();
        try testing.expectEqual(shots.ends[0], cameras.active().?);
        try testing.expect(cameras.canMove());

        // It starts where the camera is, and goes where it's put
        const first = cameras.control("First");
        s.frame();
        try testing.expect(first.view().?.position.approxEql(.init(1, 2, 3), 1e-9));
        try testing.expectEqual(shots.ends[0], first.camera().?);
        first.set(.{ .position = .init(5, 5, 5), .angles = .zero, .fov = .from(0.5) });
        s.frame();
        try testing.expect(shots.places[0].position.approxEql(.init(5, 5, 5), 1e-9));
        try testing.expectEqual(0.5, shots.lenses[0].fov);

        // Over the next camera too, with the last one the game's again
        shots.places[0].position = .init(1, 2, 3);
        pushed.drop();
        pushed = scene.pushActiveCamera(shots.ends[1]);
        defer pushed.drop();
        // Found, then driven once the game's is known
        for (0..3) |_| s.frame();
        try testing.expect(shots.places[1].position.approxEql(.init(5, 5, 5), 1e-9));
        shots.places[0].position = .init(1, 2, 3);
        s.frame();
        try testing.expect(shots.places[0].position.approxEql(.init(1, 2, 3), 1e-9));

        // It goes on once there's one again
        pushed.drop();
        for (0..2) |_| s.frame();
        try testing.expect(cameras.active() == null and first.camera() == null);
        shots.places[1].position = .init(100, 0, 0);
        pushed = scene.pushActiveCamera(shots.ends[1]);
        for (0..3) |_| s.frame();
        try testing.expect(shots.places[1].position.approxEql(.init(5, 5, 5), 1e-9));

        // The newest has it, and the first carries on from where that left it
        const second = cameras.control("Second");
        try testing.expect(!first.isActive() and second.isActive());
        s.frame();
        try testing.expect(second.view().?.position.approxEql(.init(5, 5, 5), 1e-9));
        try testing.expect(first.camera() == null);
        second.set(.{ .position = .init(7, 0, 0), .angles = .zero, .fov = .none });
        s.frame();
        second.drop();
        s.frame();
        try testing.expect(first.view().?.position.approxEql(.init(7, 0, 0), 1e-9));

        // A flight's steered, stays where it's dropped, and a dropped control's camera is let go
        const flight = first.fly(.calls);
        var at: f64 = 7;
        flight.steer(.init(&at, struct {
            fn along(x: *f64, _: W.FlightInput) ?W.CameraView {
                x.* += 1;
                return .{ .position = .init(x.*, 0, 0), .angles = .zero, .fov = .from(1) };
            }
        }.along));
        s.frame();
        s.frame();
        try testing.expect(first.view().?.position.approxEql(.init(9, 0, 0), 1e-9));
        flight.steer(.none);
        flight.drop();
        s.frame();
        try testing.expect(shots.places[1].position.approxEql(.init(9, 0, 0), 1e-9));

        // It moves the one it chose from where that is, and the active one's the game's
        first.choose(shots.ends[0]);
        shots.places[0].position = .init(1, 2, 3);
        shots.places[1].position = .init(100, 0, 0);
        for (0..3) |_| s.frame();
        try testing.expectEqual(shots.ends[0], first.camera().?);
        try testing.expect(first.view().?.position.approxEql(.init(1, 2, 3), 1e-9));
        try testing.expect(shots.places[1].position.approxEql(.init(100, 0, 0), 1e-9));
        first.set(.{ .position = .init(3, 3, 3), .angles = .zero, .fov = .from(1) });
        s.frame();
        try testing.expect(shots.places[0].position.approxEql(.init(3, 3, 3), 1e-9));
        first.drop();
        s.frame();
        shots.places[1].position = .init(100, 0, 0);
        s.frame();
        try testing.expect(shots.places[1].position.approxEql(.init(100, 0, 0), 1e-9));
        try s.stepsOfMade();
        try s.stepsOfPictures(shots.ends);
    }

    /// A picture's drawn by the newest plugin that draws them, only while it's shown.
    fn stepsOfPictures(s: *Steps, ends: [2]W.EntityId) !void {
        const cameras = s.api.cameras();
        const live = s.api.graphics().live("camera");
        defer live.drop();
        try testing.expect(!cameras.canShow());
        const drawer = cameras.drawPictures();
        try testing.expect(cameras.canShow());
        try testing.expectEqual(0, drawer.wanted().len);
        live.setCamera(ends[0], .{ .width = 320, .height = 200 });
        try testing.expect(live.size() == null);
        const one = drawer.wanted()[0];
        try testing.expectEqual(ends[0], one.camera);
        try testing.expectEqual(320, one.size.width);
        const pictures = &s.h.display.graphics.cameras;
        drawer.drew(one, 0x1234, std.mem.zeroes(W.Camera), true);
        try testing.expect(pictures.drawnIn(0x1234).?.is_up);
        // Its picture was of another
        live.setCamera(ends[1], .{ .width = 320, .height = 200 });
        try testing.expect(pictures.drawnIn(0x1234) == null);
        drawer.drew(one, 0x1234, std.mem.zeroes(W.Camera), true);
        try testing.expect(pictures.drawnIn(0x1234) == null);
        try testing.io.sleep(.fromMilliseconds(300), .awake);
        try testing.expectEqual(0, drawer.wanted().len);
        live.setCamera(null, .{ .width = 320, .height = 200 });
        drawer.drop();
        try testing.expect(!cameras.canShow());
    }

    /// The game draws from one Wraith made during its update, and the scene's read after it.
    fn stepsOfMade(s: *Steps) !void {
        const scene = s.api.scene();
        const places = scene.components(W.Transform);
        const lenses = scene.components(W.Camera);
        const wanted = [_]W.NewCamera{.{ .key = 7, .name = .from("Mine") }};
        try scene.components(W.AddedCameras).set(game, .{ .cameras = .from(&wanted) });
        const made = for (0..200) |_| {
            s.frame();
            const view = scene.view();
            defer view.drop();
            const all = view.having(W.AddedCamera);
            if (all.len > 0) break all[0];
            try testing.io.sleep(.fromMilliseconds(10), .awake);
        } else return error.NotMade;
        try scene.components(W.ActiveCameraOverride).set(game, .{ .camera = made });
        const control = s.api.cameras().control("Mine");
        defer control.drop();
        for (0..3) |_| s.frame();
        try testing.expectEqual(made, control.camera().?);
        // Only what was asked for lately is read
        {
            const view = scene.view();
            defer view.drop();
            _ = places.read(view, made);
            _ = lenses.read(view, made);
        }
        for (1..4) |i| {
            const to: Vec3d = .init(@floatFromInt(i * 10), 0, 0);
            control.set(.{ .position = to, .angles = .zero, .fov = .from(1) });
            s.begin();
            const drawn = places.raw(made).?.position;
            s.end();
            try testing.expect(drawn.approxEql(to, 1e-9));
            const view = scene.view();
            defer view.drop();
            try testing.expect(places.read(view, made).?.position.approxEql(drawn, 1e-9));
            const eye = lenses.read(view, made).?.view.inverse().?.getTranslation();
            try testing.expect(eye.approxEql(drawn, 1e-6));
        }
    }
};

test "the newest to take the camera has it, over whichever is the game's, and it goes back in turn" {
    var h: Harness = undefined;
    try h.init(2);
    defer h.deinit();
    errdefer h.show();
    try h.plugins.read(testing.io, try h.folder("shots", "example.shots", "title: \"Shots\"", "tests/plugins/skry"), .{});
    try h.host_plugin.start(h.plugins.host);
    defer h.host_plugin.stop();
    try h.plugins.start();
    h.plugins.idle();
    h.scene.beat_ns = 0;
    const lifetime = &h.plugins.named("example.shots").?.plugin.?.lifetime;
    var s: Steps = .{ .h = &h, .api = lifetime.things.api };
    lifetime.tasks.runHere(&s, Steps.run);
    h.plugins.stop();
    h.plugins.idle();
    try s.result;
}
