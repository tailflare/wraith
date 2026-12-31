//! Who has the game's camera, as plugins take, move and drop it.

const std = @import("std");
const testing = std.testing;
const atomic = @import("lib_atomic");
const Harness = @import("tests_plugins.zig").Harness;
const Tasks = @import("Tasks.zig");
const LivePicture = @import("graphics/LivePicture.zig");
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

/// As it's drawn that big.
fn lookAt(live: W.LivePicture, width: u32, height: u32) void {
    const p: *LivePicture = @ptrCast(@alignCast(live.self.?));
    p.setCamera(p.wanted(), .{ .width = width, .height = height });
}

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

        // It's the game's until it's moved, starts where the camera is, and goes where it's put
        const first = cameras.control("First");
        s.frame();
        try testing.expect(first.view() == null and !first.isActive());
        first.fly(true);
        s.frame();
        try testing.expect(first.view().?.position.approxEql(.init(1, 2, 3), 1e-9));
        try testing.expect(first.isActive() and first.camera() == null);
        try testing.expectEqual(W.FlyFrom.game, first.flying().?);
        first.fly(false);
        s.frame();
        try testing.expect(first.isActive() and first.flying() == null);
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
        try testing.expect(cameras.active() == null and !first.isActive());
        shots.places[1].position = .init(100, 0, 0);
        pushed = scene.pushActiveCamera(shots.ends[1]);
        for (0..3) |_| s.frame();
        try testing.expect(shots.places[1].position.approxEql(.init(5, 5, 5), 1e-9));

        // The newest has it, and the first carries on from where that left it
        const second = cameras.control("Second");
        second.fly(true);
        s.frame();
        try testing.expect(!first.isActive() and second.isActive());
        try testing.expect(second.view().?.position.approxEql(.init(5, 5, 5), 1e-9));
        second.set(.{ .position = .init(7, 0, 0), .angles = .zero, .fov = .none });
        s.frame();
        second.drop();
        s.frame();
        try testing.expect(first.view().?.position.approxEql(.init(7, 0, 0), 1e-9));

        // Each has a camera of its own at once
        const third = cameras.control("Third");
        third.choose(shots.ends[0]);
        third.set(.{ .position = .init(3, 3, 3), .angles = .zero, .fov = .from(1) });
        for (0..2) |_| s.frame();
        try testing.expect(first.isActive() and third.isActive());
        try testing.expectEqual(shots.ends[0], third.camera().?);
        try testing.expect(shots.places[0].position.approxEql(.init(3, 3, 3), 1e-9));
        try testing.expect(shots.places[1].position.approxEql(.init(7, 0, 0), 1e-9));
        third.drop();
        s.frame();
        shots.places[0].position = .init(1, 2, 3);
        s.frame();
        try testing.expect(shots.places[0].position.approxEql(.init(1, 2, 3), 1e-9));

        try s.stepsOfRest(&shots, first);

        // The camera's let go with it
        first.set(.{ .position = .init(9, 0, 0), .angles = .zero, .fov = .from(1) });
        s.frame();
        first.drop();
        s.frame();
        shots.places[1].position = .init(100, 0, 0);
        s.frame();
        try testing.expect(shots.places[1].position.approxEql(.init(100, 0, 0), 1e-9));
        try s.stepsOfMade();
        try s.stepsOfPictures(shots.ends);
        try s.stepsOfClearing(&shots);
    }

    /// As the plugin with the cameras stops, what was done to them is undone while it can still write that.
    fn stepsOfClearing(s: *Steps, shots: *Shots) !void {
        const scene = s.api.scene();
        const history = s.api.history();
        const plugin = s.h.plugins.named("example.shots").?.plugin.?;
        scene.clear();
        for (0..2) |_| s.frame();
        shots.places = .{ .{ .position = .init(1, 2, 3), .rotation = .identity, .scale = .one }, .{ .position = .init(100, 0, 0), .rotation = .identity, .scale = .one } };
        s.frame();
        // Nothing's done to it
        try plugin.clearScene();
        const places = scene.components(W.Transform);
        // Only what's read can be told to have an edit
        {
            const view = scene.view();
            defer view.drop();
            _ = places.read(view, shots.ends[0]);
        }
        s.frame();
        var to = shots.places[0];
        to.position = .init(4, 5, 6);
        try places.set(shots.ends[0], to);
        try places.hold(shots.ends[0], .pinned);
        history.step("Move");
        const control = s.api.cameras().control("Seen");
        defer control.drop();
        control.choose(shots.ends[1]);
        control.set(.{ .position = .init(7, 0, 0), .angles = .zero, .fov = .from(1) });
        for (0..3) |_| s.frame();
        try testing.expect(shots.places[0].position.approxEql(to.position, 1e-9));
        try testing.expect(shots.places[1].position.approxEql(.init(7, 0, 0), 1e-9));
        var frames: Frames = .{ .steps = s };
        const thread = try std.Thread.spawn(.{}, Frames.run, .{&frames});
        const cleared = plugin.clearScene();
        frames.is_over.store(true, .release);
        thread.join();
        try cleared;
        try testing.expect(shots.places[0].position.approxEql(.init(1, 2, 3), 1e-9));
        try testing.expect(shots.places[1].position.approxEql(.init(100, 0, 0), 1e-9));
        try testing.expect(!control.isActive());
        try testing.expectEqual(0, history.steps().len);
    }

    /// The game's, on a thread of its own.
    const Frames = struct {
        steps: *Steps,
        is_over: atomic.Value(bool) = .init(false),

        fn run(f: *Frames) void {
            while (!f.is_over.load(.acquire)) {
                f.steps.frame();
                testing.io.sleep(.fromMilliseconds(5), .awake) catch return;
            }
        }
    };

    /// It goes there and orbits smoothly, and lets go once it's said where it was left.
    fn stepsOfRest(s: *Steps, shots: *Shots, control: W.CameraControl) !void {
        const Heard = struct {
            count: usize = 0,
            last: W.CameraRest = undefined,

            fn hear(x: *@This(), rest: W.CameraRest) void {
                x.count += 1;
                x.last = rest;
            }

            fn wait(x: *@This(), all: *Steps, count: usize) !void {
                for (0..500) |_| {
                    all.frame();
                    if (x.count >= count) return;
                    try testing.io.sleep(.fromMilliseconds(10), .awake);
                }
                return error.NeverAtRest;
            }
        };
        control.letGo();
        s.frame();
        shots.places[1].position = .init(100, 0, 0);
        s.frame();
        try testing.expect(!control.isActive() and shots.places[1].position.approxEql(.init(100, 0, 0), 1e-9));
        var heard: Heard = .{};
        control.rests(.init(&heard, Heard.hear));
        // One that never moved isn't said to have
        control.fly(true);
        s.frame();
        control.fly(false);
        for (0..2) |_| s.frame();
        try testing.expect(heard.count == 0 and !control.isActive());

        control.goTo(.{ .position = .init(110, 0, 0), .angles = .zero });
        s.frame();
        try testing.expect(control.isActive() and control.target().?.position.approxEql(.init(110, 0, 0), 1e-9));
        try heard.wait(s, 1);
        try testing.expectEqual(shots.ends[1], heard.last.camera);
        try testing.expect(heard.last.from.position.approxEql(.init(100, 0, 0), 1e-9));
        try testing.expect(heard.last.drawn.place.position.approxEql(.init(110, 0, 0), 1e-3));
        s.frame();
        try testing.expect(!control.isActive());

        shots.places[1].position = .init(100, 0, 0);
        const middle: Vec3d = .init(100, 0, 10);
        control.orbit(.{ .at = middle, .distance = .from(4) });
        try heard.wait(s, 2);
        try testing.expectApproxEqAbs(4, middle.distance(heard.last.drawn.place.position), 1e-3);
        try testing.expectApproxEqAbs(4, control.orbiting().?.distance.get().?, 1e-9);

        // It turns from where it is, and orbits no more
        const from = heard.last.drawn.place.position;
        shots.places[1].position = from;
        control.face(from.add(.init(10, 0, 0)));
        try testing.expect(control.orbiting() == null);
        try heard.wait(s, 3);
        try testing.expect(heard.last.drawn.place.position.approxEql(from, 1e-3));
        try testing.expect(heard.last.drawn.place.rotation.rotate(.init(0, 0, 1)).approxEql(.init(1, 0, 0), 1e-2));

        // Choosing another leaves the one before where it is
        shots.places[1].position = .init(100, 0, 0);
        s.frame();
        control.set(.{ .position = .init(50, 0, 0), .angles = .zero, .fov = .from(1) });
        control.fly(true);
        for (0..2) |_| s.frame();
        shots.places[0].position = .init(1, 2, 3);
        control.choose(shots.ends[0]);
        s.frame();
        try testing.expectEqual(4, heard.count);
        try testing.expectEqual(shots.ends[1], heard.last.camera);
        s.frame();
        try testing.expect(control.view().?.position.approxEql(.init(1, 2, 3), 1e-9));
        control.choose(null);
        control.letGo();
        control.rests(.none);
        s.frame();
    }

    /// A picture's drawn by the newest plugin that draws them, only while it's shown.
    fn stepsOfPictures(s: *Steps, ends: [2]W.EntityId) !void {
        const cameras = s.api.cameras();
        const live = s.api.graphics().live("camera");
        defer live.drop();
        const control = cameras.control("Seen");
        defer control.drop();
        live.setControl(control);
        try testing.expect(!cameras.canShow());
        const drawer = cameras.drawPictures();
        try testing.expect(cameras.canShow());
        try testing.expectEqual(0, drawer.wanted().len);
        control.choose(ends[0]);
        lookAt(live, 320, 200);
        try testing.expect(live.size() == null);
        const one = drawer.wanted()[0];
        try testing.expectEqual(ends[0], one.camera);
        try testing.expectEqual(320, one.size.width);
        const pictures = &s.h.display.graphics.cameras;
        drawer.drew(one, 0x1234, std.mem.zeroes(W.Camera), true);
        try testing.expect(pictures.drawnIn(0x1234).?.is_up);
        // Its picture was of another
        control.choose(ends[1]);
        lookAt(live, 320, 200);
        try testing.expect(pictures.drawnIn(0x1234) == null);
        drawer.drew(one, 0x1234, std.mem.zeroes(W.Camera), true);
        try testing.expect(pictures.drawnIn(0x1234) == null);
        // Left out, its texture isn't read any more, though what it showed stays
        drawer.drew(drawer.wanted()[0], 0x5678, std.mem.zeroes(W.Camera), true);
        try testing.expectEqual(0x5678, pictures.show(pictures.all.items[0]).?);
        try testing.io.sleep(.fromMilliseconds(300), .awake);
        try testing.expectEqual(0, drawer.wanted().len);
        try testing.expectEqual(null, pictures.show(pictures.all.items[0]));
        try testing.expect(pictures.drawnIn(0x5678) != null);
        live.setControl(.none);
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
        try testing.expectEqual(made, s.api.cameras().active().?);
        // It goes along with what it looks at, flown or parked
        const by: Vec3d = .init(0, 100, -5);
        const before = places.raw(made).?;
        control.set(.{ .position = .init(1, 2, 3), .angles = .zero, .fov = .from(1) });
        s.frame();
        s.api.cameras().moved(by);
        s.frame();
        try testing.expect(control.view().?.position.approxEql(Vec3d.init(1, 2, 3).add(by), 1e-9));
        control.letGo();
        s.frame();
        try testing.expect(places.raw(made).?.position.approxEql(before.position.add(by), 1e-9));
        // Only what's read can be told to have an edit
        {
            const view = scene.view();
            defer view.drop();
            _ = places.read(view, made);
        }
        s.frame();
        try places.set(made, before);
        try places.hold(made, .pinned);
        s.frame();
        s.api.cameras().moved(by);
        for (0..2) |_| s.frame();
        try testing.expect(places.raw(made).?.position.approxEql(before.position.add(by), 1e-9));
        try testing.expectEqual(W.Held.pinned, places.held(made));
        try places.letGo(made);
        s.frame();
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
