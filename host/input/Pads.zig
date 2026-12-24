//! Controllers, read on their own thread. Uses the first of XInput, GameInput and Windows.Gaming.Input that exists.

const Pads = @This();

const std = @import("std");
const os = @import("lib_os");
const input = @import("root.zig");
const xinput = @import("xinput.zig");
const GameInput = @import("GameInput.zig");
const Gaming = @import("GamingInput.zig");

const Atomic = os.atomic.Value;
const Router = input.Router;
const W = input.W;
const Ui = @import("wraith_ui").Wraith.Ui;
const log = std.log.scoped(.input);

/// A controller's state, from any API.
pub const Pad = struct {
    /// A bit per `PadButton`.
    buttons: u32 = 0,

    leftX: f32 = 0,
    leftY: f32 = 0,
    rightX: f32 = 0,
    rightY: f32 = 0,
    leftTrigger: f32 = 0,
    rightTrigger: f32 = 0,

    pub fn has(p: Pad, b: Ui.PadButton) bool {
        return p.buttons & input.padBitOf(b) != 0;
    }

    pub fn axis(p: Pad, a: Ui.PadAxis) f32 {
        return switch (a) {
            .leftX => p.leftX,
            .leftY => p.leftY,
            .rightX => p.rightX,
            .rightY => p.rightY,
            .leftTrigger => p.leftTrigger,
            .rightTrigger => p.rightTrigger,
            _ => 0,
        };
    }
};

/// Reads every pad into `out` by slot, or null if there's none. On the poll thread.
pub const Source = struct {
    ctx: *anyopaque,
    read: *const fn (ctx: *anyopaque, out: *[input.max_pads]?Pad) void,
    deinit: *const fn (ctx: *anyopaque) void,
    which: W.InputSource,
};

const poll_ms = 8;

allocator: std.mem.Allocator,
router: *Router,
source: Source,
thread: os.thread.Thread = undefined,
stopping: Atomic(bool) = .init(false),

/// What each slot last was, to route changes. Poll thread only.
last: [input.max_pads]?Pad = @splat(null),

/// A copy of `last` for any thread.
seen_lock: os.sync.Mutex = .{},

seen: [input.max_pads]?Pad = @splat(null),

pub fn start(allocator: std.mem.Allocator, router: *Router) !*Pads {
    const self = try allocator.create(Pads);
    errdefer allocator.destroy(self);
    self.* = .{ .allocator = allocator, .router = router, .source = try findSource(allocator) };
    errdefer self.source.deinit(self.source.ctx);
    self.thread = try os.thread.spawn("Wraith gamepads", self, run);
    return self;
}

pub fn stop(self: *Pads) void {
    self.stopping.store(true, .release);
    self.thread.join();
    self.source.deinit(self.source.ctx);
    self.allocator.destroy(self);
}

fn findSource(allocator: std.mem.Allocator) !Source {
    if (XInputSource.create(allocator)) |s| return s else |_| {}
    if (GameInput.source(allocator)) |s| return s else |_| {}
    return Gaming.source(allocator) catch error.NoControllerApi;
}

fn run(self: *Pads) void {
    // Our reads go past the gates
    input.bypass.begin();
    defer input.bypass.end();
    while (!self.stopping.load(.acquire)) {
        var now: [input.max_pads]?Pad = @splat(null);
        self.source.read(self.source.ctx, &now);
        for (now, 0..) |pad, slot| self.update(@intCast(slot), pad);
        os.thread.sleepMs(poll_ms);
    }
}

/// Routes the changes in `slot`. A disconnected controller releases everything it held.
pub fn update(self: *Pads, slot: u8, pad: ?Pad) void {
    const was = self.last[slot] orelse Pad{};
    const is = pad orelse Pad{};
    self.last[slot] = pad;
    {
        self.seen_lock.lock();
        defer self.seen_lock.unlock();
        self.seen[slot] = pad;
    }
    const origin: input.Origin = .{ .time = @truncate(os.time.ticks()), .source = self.source.which };
    const changed = was.buttons ^ is.buttons;
    if (changed != 0) for (input.members(Ui.PadButton)) |b| {
        if (changed & input.padBitOf(b) != 0) _ = self.router.press(origin, .padButton(slot, b), is.has(b), false);
    };
    for (input.members(Ui.PadAxis)) |a| {
        if (was.axis(a) != is.axis(a)) _ = self.router.axis(origin, .padAxis(slot, a), is.axis(a));
    }
}

/// The last reading of pad `slot`, or with null, the strongest of all. Null with none connected. Any thread.
pub fn axes(self: *Pads, slot: ?u8) ?W.PadAxes {
    self.seen_lock.lock();
    defer self.seen_lock.unlock();
    if (slot) |one| {
        const p = (if (one < input.max_pads) self.seen[one] else null) orelse return null;
        return .{ .leftX = p.leftX, .leftY = p.leftY, .rightX = p.rightX, .rightY = p.rightY, .leftTrigger = p.leftTrigger, .rightTrigger = p.rightTrigger };
    }
    var out: ?W.PadAxes = null;
    for (self.seen) |seen| if (seen) |p| {
        var o = out orelse W.PadAxes{ .leftX = 0, .leftY = 0, .rightX = 0, .rightY = 0, .leftTrigger = 0, .rightTrigger = 0 };
        inline for (.{ "leftX", "leftY", "rightX", "rightY", "leftTrigger", "rightTrigger" }) |name| {
            if (@abs(@field(p, name)) > @abs(@field(o, name))) @field(o, name) = @field(p, name);
        }
        out = o;
    };
    return out;
}

/// XInput's four slots. Asking about an empty one is slow, so they're asked once a second.
const XInputSource = struct {
    allocator: std.mem.Allocator,
    get: xinput.GetState,
    connected: [xinput.slots]bool = @splat(false),
    next_scan_ms: u64 = 0,

    const rescan_ms = 1000;

    fn create(allocator: std.mem.Allocator) !Source {
        const get = xinput.find() orelse return error.NoXInput;
        const self = try allocator.create(XInputSource);
        self.* = .{ .allocator = allocator, .get = get };
        return .{ .ctx = self, .read = read, .deinit = deinit, .which = .xinput };
    }

    fn deinit(ctx: *anyopaque) void {
        const self: *XInputSource = @ptrCast(@alignCast(ctx));
        self.allocator.destroy(self);
    }

    fn read(ctx: *anyopaque, out: *[input.max_pads]?Pad) void {
        const self: *XInputSource = @ptrCast(@alignCast(ctx));
        const now = os.time.ticks();
        const rescan = now >= self.next_scan_ms;
        if (rescan) self.next_scan_ms = now + rescan_ms;
        for (&self.connected, 0..) |*connected, slot| {
            if (!connected.* and !rescan) continue;
            var state: xinput.State = .{};
            connected.* = self.get(@intCast(slot), &state) == xinput.success;
            if (connected.*) out[slot] = xinput.padOf(state.Gamepad);
        }
    }
};

const tests = struct {
    const testing = std.testing;

    const Log = struct {
        events: [16]Router.Event = undefined,
        len: usize = 0,

        fn add(ctx: *anyopaque, e: *const Router.Event) void {
            const self: *Log = @ptrCast(@alignCast(ctx));
            self.events[self.len] = e.*;
            self.len += 1;
        }
    };

    fn none(_: *anyopaque) void {}
    fn nothing(_: *anyopaque, _: *[input.max_pads]?Pad) void {}

    test "changes are routed, and a pad gone lets go" {
        var log_: Log = .{};
        var router: Router = .{ .sink = .{ .ctx = &log_, .func = Log.add } };
        var pads: Pads = .{ .allocator = testing.allocator, .router = &router, .source = .{ .ctx = undefined, .read = nothing, .deinit = none, .which = .xinput } };
        const pad: Pad = .{ .buttons = input.padBitOf(.a), .leftX = 0.5 };
        pads.update(1, pad);
        pads.update(1, pad);
        try testing.expectEqual(2, log_.len);
        try testing.expectEqual(input.Control.padButton(1, .a), input.Control.of(log_.events[0].input.what.get().?.press).?);
        try testing.expectEqual(.xinput, log_.events[0].input.source);
        try testing.expectEqual(input.Control.padAxis(1, .leftX), input.Control.of(log_.events[1].input.what.get().?.axis.control).?);
        try testing.expect(router.isHeld(.padButton(1, .a)));
        pads.update(1, null);
        try testing.expectEqual(4, log_.len);
        try testing.expect(log_.events[2].input.what.get().? == .release);
        try testing.expectEqual(0, log_.events[3].input.what.get().?.axis.value);
    }

    test "axes are one pad's, or the furthest from rest of all" {
        var log_: Log = .{};
        var router: Router = .{ .sink = .{ .ctx = &log_, .func = Log.add } };
        var pads: Pads = .{ .allocator = testing.allocator, .router = &router, .source = .{ .ctx = undefined, .read = nothing, .deinit = none, .which = .xinput } };
        try testing.expect(pads.axes(null) == null);
        pads.update(0, .{ .leftX = 0.25, .rightTrigger = 1 });
        pads.update(2, .{ .leftX = -0.5, .leftY = 0.1 });
        const all = pads.axes(null).?;
        try testing.expectEqual(-0.5, all.leftX);
        try testing.expectEqual(0.1, all.leftY);
        try testing.expectEqual(1, all.rightTrigger);
        try testing.expectEqual(0.25, pads.axes(0).?.leftX);
        try testing.expect(pads.axes(1) == null);
    }

    test "polls without a controller" {
        const s = XInputSource.create(testing.allocator) catch return error.SkipZigTest;
        defer s.deinit(s.ctx);
        var out: [input.max_pads]?Pad = @splat(null);
        s.read(s.ctx, &out);
        const self: *XInputSource = @ptrCast(@alignCast(s.ctx));
        // Only a rescan asks empty slots
        const before = self.next_scan_ms;
        s.read(s.ctx, &out);
        try testing.expectEqual(before, self.next_scan_ms);
    }
};

test {
    _ = tests;
}
