//! A test plugin using only its generated code. Logs when it starts, draws and stops, and from a task. Never starts if its id ends in `stuck`.

const std = @import("std");
const W = @import("wraith").Wraith;
const V = @import("wraith").Skry;
const R = @import("skryrt").SkryRt;
const Example = @import("wraith_tests_plugins").Example;

const Fake = struct {
    wraith: W.Api = .none,
    heard_look: std.atomic.Value(bool) = .init(false),
    hopped: bool = false,

    pub fn apiLevel(_: *Fake) u32 {
        return W.api_level;
    }

    pub fn start(f: *Fake, wraith: W.Api) V.Promise(W.StartError) {
        f.wraith = wraith;
        wraith.log().write(.info, .from("started"));
        if (std.mem.endsWith(u8, wraith.id().slice(), ".stuck")) {
            _ = wraith.tasks().sleep(-1);
            return .none;
        }
        _ = wraith.graphics().render(.from(&drawing));
        _ = wraith.phases().after(W.DrawUi, .init(f, draw));
        if (!f.bind()) wraith.log().write(.err, .from("couldn't bind F8"));
        const group = wraith.tasks().group();
        if (group.table == null) return .none;
        defer group.drop();
        if (!group.start(.init(f, work)) or !group.wait()) return .none;
        return .from(&started);
    }

    /// A task: waits, then uses some memory, timed.
    fn work(f: *Fake) void {
        const scope = f.wraith.scope(.from("work"));
        const entered = scope.enter();
        defer scope.leave(entered);
        const heap = f.wraith.heap();
        const memory = heap.alloc(64, 16) orelse return;
        defer heap.free(memory, 64, 16);
        if (!f.wraith.tasks().sleep(1_000_000)) return;
        const changed = f.found() and f.saves() and f.opened() and (f.change() catch false);
        f.wraith.log().write(.info, .from(if (changed) "worked" else "couldn't change code"));
    }

    /// Leaves its context and bindings for unloading to clean up.
    fn bind(f: *Fake) bool {
        const input = f.wraith.input();
        const context = input.context(false);
        _ = context.bindKey(.from("Example.Look.key"), .{}, .init(f, heard)).get() catch return false;
        context.enable(true);
        return true;
    }

    fn heard(f: *Fake, event: W.InputEvent) void {
        const control = switch (event.what.get() orelse return) {
            .press => |c| c.get() orelse return,
            else => return,
        };
        f.wraith.log().write(.info, .from(if (control == .key and control.key == .f8 and event.to == .binding) "pressed" else "pressed wrong"));
    }

    /// A window, hidden. One's left for its unloading to end.
    fn opened(f: *Fake) bool {
        const windows = f.wraith.windows();
        const shape: W.WindowShape = .{ .rect = .{ .width = 300, .height = 200 }, .decorated = false };
        _ = windows.create(shape);
        const window = windows.create(shape);
        if (window.table == null) return false;
        defer window.drop();
        return window.rect().width == 300 and windows.monitors().len != 0;
    }

    /// Moves with its task: to two phases of a frame, then back to a worker.
    fn hop(f: *Fake) void {
        const phases = f.wraith.phases();
        const tasks = f.wraith.tasks();
        tasks.toPhase(W.DrawUi, .before).check() catch return f.wraith.log().write(.err, .from("couldn't enter"));
        const before = phases.isOn(W.Render) and !tasks.isOnWorker();
        tasks.toPhase(W.Present, .after).check() catch return;
        const after = phases.isOn(W.Render);
        tasks.toWorker().check() catch return;
        f.wraith.log().write(.info, .from(if (before and after and tasks.isOnWorker()) "hopped" else "hopped wrong"));
    }

    /// On the game's frames, once for each device, then hops from one with none.
    fn draw(f: *Fake) void {
        if (drawing.drew) {
            if (f.hopped or f.wraith.graphics().frame().get() != null) return;
            f.hopped = true;
            _ = f.wraith.tasks().spawn(.init(f, hop));
            return;
        }
        drawing.drew = true;
        const frame = f.wraith.graphics().frame().get();
        const right = f.wraith.phases().isOn(W.Render) and frame != null and known(frame.?);
        f.wraith.log().write(.info, .from(if (right) "drew" else "drew wrong"));
    }

    /// D3D11's, or Vulkan's with the swapchain the tests give it.
    fn known(frame: W.Frame) bool {
        return switch (frame.device.get() orelse return false) {
            .d3d11 => frame.size.width != 0,
            .vulkan => |v| v.swapchain == 7 << 32 and v.copyable,
            else => false,
        };
    }

    /// Tests that `At` locations are found, by name too, or missing. Same for the game's C#.
    fn found(f: *Fake) bool {
        f.wraith.addresses().add(.from("Example.named"), .from("kernel32.dll!GetCurrentProcessId"));
        if (Example.heal(null, 1).@"error" != .NotRunning) return false;
        return Example.process() != 0 and Example.again() == Example.process() and Example.nowhere() == null;
    }

    /// Tests that settings start with their defaults, then change and notify. Resets them, as other plugins depend on it.
    fn saves(f: *Fake) bool {
        const look = f.wraith.settings().of(Example.Look);
        var now = look.get();
        if (now.scale != 1.5 or !std.mem.eql(u8, now.title.slice(), "first")) return false;
        f.heard_look = .init(false);
        if (look.changed(.init(f, lookChanged)).table == null) return false;
        defer {
            now.scale = 1.5;
            now.title = .from("first");
            look.set(now);
        }
        now.scale = 2.5;
        now.title = .from("second");
        look.set(now);
        for (0..5000) |_| {
            if (f.heard_look.load(.acquire)) return look.get().scale == 2.5;
            _ = f.wraith.tasks().sleep(1_000_000);
        }
        return false;
    }

    fn lookChanged(f: *Fake, now: Example.Look) void {
        f.heard_look.store(now.scale == 2.5 and std.mem.eql(u8, now.title.slice(), "second"), .release);
    }

    /// Writes a function, then patches and hooks it.
    fn change(f: *Fake) !bool {
        const code = f.wraith.code();
        const at = try code.alloc(64, 0).get();
        try f.wraith.memory().write(at, try code.assemble(.from("mov eax, 1\nret"), at).get()).check();
        const function: *const fn () callconv(.c) u32 = @ptrFromInt(at);
        const patch = try code.patch(at, .from("mov eax, 2"), .{ .expect = .from("mov eax, 1") }).get();
        if (function() != 2) return false;
        patch.drop();

        const hooks = f.wraith.hooks();
        const mid = try hooks.mid(at, .init(f, forty), .{ .replace = 5 }).get();
        defer mid.drop();
        const hook = try hooks.add(at, @intFromPtr(&twoMore), .{ .original = &original }).get();
        defer hook.drop();
        // One's left for its unloading to take out
        _ = try hooks.add(at, @intFromPtr(&twoMore), .{ .original = &original_last }).get();
        return function() == 42;
    }

    /// In place of `mov eax, 1`.
    fn forty(_: *Fake, cpu: *W.Cpu) void {
        if (@hasField(W.Cpu, "rax")) cpu.rax = 40 else cpu.eax = 40;
    }

    pub fn stop(f: *Fake) V.Done {
        f.wraith.log().write(.info, .from("stopped"));
        var resolver: R.Resolver = .none;
        const done = f.wraith.runtime().done(&resolver);
        if (done.table == null) return done;
        const none: u8 = 0;
        resolver.resolve(&none);
        return done;
    }
};

const Drawing = struct {
    drew: bool = false,

    pub fn attach(d: *Drawing, frame: W.Frame) void {
        d.drew = false;
        fake.wraith.log().write(.info, .from(if (Fake.known(frame)) "attached" else "attached wrong"));
    }

    pub fn resizing(_: *Drawing) void {}

    pub fn detach(_: *Drawing) void {
        fake.wraith.log().write(.info, .from("detached"));
    }

    pub fn drop(_: *Drawing) void {}
};

var drawing: Drawing = .{};
var original: usize = 0;
var original_last: usize = 0;

fn twoMore() callconv(.c) u32 {
    return @as(*const fn () callconv(.c) u32, @ptrFromInt(original))() + 2;
}

/// Done already, with no error.
const Started = struct {
    pub fn settled(_: *Started) bool {
        return true;
    }

    pub fn take(_: *Started, out: *W.StartError) V.Failure {
        out.* = @fromBackingInt(@intCast(0));
        return @fromBackingInt(@intCast(0));
    }

    pub fn then(_: *Started, task: anytype, _: V.Queue) void {
        task.call(.{});
        task.drop();
    }

    pub fn cancel(_: *Started) bool {
        return true;
    }

    pub fn drop(_: *Started) void {}
};

var fake: Fake = .{};
var started: Started = .{};

export fn wraith_plugin() callconv(.c) W.PluginMain {
    return .from(&fake);
}

comptime {
    const entry: W.Entry = &wraith_plugin;
    _ = entry;
}
