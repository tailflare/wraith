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
    in_phases: u32 = 0,

    pub fn start(f: *Fake, wraith: W.Api) V.Promise(W.StartError) {
        f.wraith = wraith;
        wraith.log().write(.info, "started");
        if (std.mem.endsWith(u8, wraith.id(), ".stuck")) {
            _ = wraith.tasks().sleep(-1);
            return .none;
        }
        _ = wraith.graphics().render(.from(&drawing));
        _ = wraith.phases().after(W.DrawUi, .init(f, draw));
        if (!f.bind()) wraith.log().write(.err, "couldn't bind F8");
        const group = wraith.tasks().group();
        if (group.table == null) return .none;
        defer group.drop();
        if (!group.start(.init(f, work)) or !group.wait()) return .none;
        return .from(&started);
    }

    /// A task: waits, then uses some memory, timed.
    fn work(f: *Fake) void {
        const scope = f.wraith.scope("work");
        const entered = scope.enter();
        defer scope.leave(entered);
        const heap = f.wraith.heap();
        const memory = heap.alloc(64, 16, 0) orelse return;
        defer heap.free(memory, 64, 16, 0);
        if (!f.wraith.tasks().sleep(1_000_000)) return;
        const changed = f.found() and f.saves() and f.opened() and (f.change() catch false);
        f.wraith.log().write(.info, if (changed) "worked" else "couldn't change code");
    }

    /// Leaves its context and bindings for unloading to clean up.
    fn bind(f: *Fake) bool {
        const input = f.wraith.input();
        const context = input.context(false);
        _ = context.bindKey(Example.Look, "key", .{}, .init(f, heard)) catch return false;
        context.enable(true);
        return true;
    }

    fn heard(f: *Fake, event: W.InputEvent) void {
        const control = switch (event.what.get() orelse return) {
            .press => |c| c.get() orelse return,
            else => return,
        };
        f.wraith.log().write(.info, if (control == .key and control.key == .f8 and event.to == .binding) "pressed" else "pressed wrong");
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

    /// Has work run in two phases of a frame, then carries on on its worker.
    fn hop(f: *Fake) void {
        const tasks = f.wraith.tasks();
        f.in_phases = 0;
        tasks.within(W.DrawUi, .before, .init(f, inPhase)) catch return f.wraith.log().write(.err, "couldn't enter");
        tasks.within(W.Present, .after, .init(f, inPhase)) catch return;
        f.wraith.log().write(.info, if (f.in_phases == 2 and tasks.isOnWorker()) "hopped" else "hopped wrong");
    }

    fn inPhase(f: *Fake) void {
        if (f.wraith.phases().isOn(W.Render) and !f.wraith.tasks().isOnWorker()) f.in_phases += 1;
    }

    /// On the game's frames, once for each device, then hops from one with none.
    fn draw(f: *Fake) void {
        if (drawing.drew) {
            if (f.hopped or f.wraith.graphics().frame() != null) return;
            f.hopped = true;
            _ = f.wraith.tasks().spawn(.init(f, hop));
            return;
        }
        drawing.drew = true;
        const frame = f.wraith.graphics().frame();
        const right = f.wraith.phases().isOn(W.Render) and frame != null and known(frame.?);
        f.wraith.log().write(.info, if (right) "drew" else "drew wrong");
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
        f.wraith.addresses().add("Example.named", "kernel32.dll!GetCurrentProcessId");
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
        const at = try code.alloc(64, 0);
        try f.wraith.memory().write(at, try code.assemble("mov eax, 1\nret", at));
        const function: *const Get = @ptrFromInt(at);
        const written: *u8 = @ptrFromInt(at);
        const patch = try code.patchAsm(written, "mov eax, 2", .{ .expect = .from("mov eax, 1") });
        if (function() != 2) return false;
        patch.drop();

        const hooks = f.wraith.hooks();
        const mid = try hooks.mid(written, .init(f, writtenDetour), .{ .replace = 5 });
        defer mid.drop();
        try hooks.add(Get, function, .init(&hooked, getDetour), &hooked, .{});
        const right = function() == 42;
        hooked.hook.drop();
        // One's left for its unloading to take out
        try hooks.add(Get, function, .init(&left, getDetour), &left, .{});
        return right;
    }

    /// In place of `mov eax, 1`.
    fn writtenDetour(_: *Fake, cpu: *W.Cpu) void {
        if (@hasField(W.Cpu, "rax")) cpu.rax = 40 else cpu.eax = 40;
    }

    pub fn stop(f: *Fake) V.Done {
        f.wraith.log().write(.info, "stopped");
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
        fake.wraith.log().write(.info, if (Fake.known(frame)) "attached" else "attached wrong");
    }

    pub fn resizing(_: *Drawing) void {}

    pub fn detach(_: *Drawing) void {
        fake.wraith.log().write(.info, "detached");
    }

    pub fn drop(_: *Drawing) void {}
};

var drawing: Drawing = .{};

const Get = Example.Get;
var hooked: W.Detour(Get) = undefined;
var left: W.Detour(Get) = undefined;

/// A detour given its hook.
fn getDetour(d: *W.Detour(Get)) u32 {
    return d.original() + 2;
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

comptime {
    W.entry.give(&fake);
}
