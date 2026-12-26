//! Records each API the game uses, once its DLL has loaded.

const std = @import("std");
const os = @import("lib_os");
const has_d3d8 = @import("lib_gpu").has_d3d8;
const D3D8 = @import("root.zig").D3D8;
const D3D9 = @import("root.zig").D3D9;
const D3D10 = @import("root.zig").D3D10;
const D3D11 = @import("root.zig").D3D11;
const D3D12 = @import("d3d12/D3D12.zig");
const OpenGL = @import("opengl/Recorder.zig");
const Vulkan = @import("vulkan/Vulkan.zig");
const W = @import("wraith").Wraith;

const Observer = @This();

const log = std.log.scoped(.render);

a: std.mem.Allocator,
d3d8: if (has_d3d8) D3D8 else void,
d3d9: D3D9,
d3d10: D3D10,
d3d11: D3D11,
d3d12: D3D12,
opengl: OpenGL,
vulkan: Vulkan,

/// Null if they can't be watched. What's made is then only known from its first frame.
loads: ?*os.Loads,

/// For what follows, and held as recording goes on or off.
var lock: os.sync.Mutex = .{};

var is_on = true;
var current: ?*Observer = null;

const apis = (if (has_d3d8) [_][]const u8{"d3d8"} else [_][]const u8{}) ++ [_][]const u8{ "d3d9", "d3d10", "d3d11", "d3d12", "opengl", "vulkan" };

const loadable = (if (has_d3d8) [_]os.Loads.Dll{.{ .name = "d3d8.dll", .ready = loaded("d3d8") }} else [_]os.Loads.Dll{}) ++ [_]os.Loads.Dll{
    .{ .name = "d3d9.dll", .ready = loaded("d3d9") },
    .{ .name = "d3d10.dll", .ready = loaded("d3d10") },
    .{ .name = "d3d10_1.dll", .ready = loaded("d3d10") },
    .{ .name = "d3d11.dll", .ready = loaded("d3d11") },
    .{ .name = "d3d12.dll", .ready = loaded("d3d12") },
    .{ .name = "opengl32.dll", .ready = loaded("opengl") },
    .{ .name = "vulkan-1.dll", .ready = loaded("vulkan") },
};

pub fn create(a: std.mem.Allocator) error{OutOfMemory}!*Observer {
    const o = try a.create(Observer);
    o.* = .{ .a = a, .d3d8 = if (has_d3d8) .init(a) else {}, .d3d9 = .init(a), .d3d10 = .init(a), .d3d11 = .init(a), .d3d12 = .init(a), .opengl = .init(a), .vulkan = .init(a), .loads = null };
    {
        lock.lock();
        defer lock.unlock();
        current = o;
    }
    o.loads = os.Loads.create(a, o, &loadable) catch |err| no: {
        log.warn("can't tell when the game's graphics DLLs load: {t}", .{err});
        break :no null;
    };
    return o;
}

/// False if a call never left a hook, and then it's left as it is.
pub fn destroy(o: *Observer) bool {
    if (o.loads) |l| l.destroy();
    o.loads = null;
    {
        lock.lock();
        defer lock.unlock();
        current = null;
    }
    var is_clear = true;
    inline for (apis) |api| if (!@field(o, api).close()) {
        is_clear = false;
    };
    if (!is_clear) return false;
    o.a.destroy(o);
    return true;
}

/// What's made while it's off isn't known after. Any thread.
pub fn setOn(on: bool) void {
    lock.lock();
    defer lock.unlock();
    if (on == is_on) return;
    is_on = on;
    const o = current orelse return;
    inline for (apis) |api| if (on) @field(o, api).enter() else @field(o, api).leave();
}

fn loaded(comptime api: []const u8) fn (*anyopaque, usize) void {
    return struct {
        fn ready(ctx: *anyopaque, base: usize) void {
            const o: *Observer = @ptrCast(@alignCast(ctx));
            const its = &@field(o, api);
            its.find(base);
            lock.lock();
            defer lock.unlock();
            if (is_on) its.enter();
        }
    }.ready;
}

/// Each frame, `size` big, on the thread that shows it.
pub fn step(o: *Observer, device: W.Device, size: [2]u32) void {
    switch (device.get() orelse return) {
        .d3d8 => |d| if (has_d3d8) o.d3d8.step(@ptrFromInt(d.device)),
        .d3d9 => |d| o.d3d9.step(@ptrFromInt(d.device)),
        .d3d10 => |d| o.d3d10.step(@ptrFromInt(d.device), @ptrFromInt(d.device)),
        .d3d11 => |d| o.d3d11.step(@ptrFromInt(d.device), @ptrFromInt(d.context)),
        .d3d12 => |d| o.d3d12.step(@ptrFromInt(d.device), @ptrFromInt(d.queue)),
        .vulkan => |handles| {
            o.vulkan.showing(handles, size);
            o.vulkan.step(handles);
        },
        .opengl => |d| o.opengl.step(d.context),
    }
}
