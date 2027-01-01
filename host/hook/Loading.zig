//! Holds a thread that just loaded a DLL until our hooks are in it.
const os = @import("lib_os");
const Heard = @import("Method.zig").Heard;

const Loading = @This();

const Load = fn (path: ?[*:0]const u16, flags: ?*u32, name: *const anyopaque, module: *?*anyopaque) callconv(.winapi) i32;
const Within = fn () callconv(.winapi) u8;

/// `LdrLoadDll`, which every other way to load a DLL calls.
const Loads = Heard("loading", *const Within, Load, loaded);

pub fn start() !Loading {
    const ntdll = os.module.findBase("ntdll.dll") orelse return error.NotFound;
    const within = os.module.findExport(ntdll, "RtlIsThreadWithinLoaderCallout") orelse return error.NotFound;
    const load = os.module.findExport(ntdll, "LdrLoadDll") orelse return error.NotFound;
    _ = try Loads.add(@ptrFromInt(within), load, .{ .by = .{ .name = "Wraith" }, .direct = true });
    return .{};
}

/// Call once nobody watches DLL loads. False if a call is still in the hook.
pub fn stop(_: Loading) bool {
    return Loads.remove();
}

fn loaded(within: *const Within, _: anytype, _: i32) void {
    // Reporting a load needs the loader lock, which this thread holds in a `DllMain`
    if (os.thread.isOurs() or within() != 0) return;
    os.Loads.settle();
}

const tests = struct {
    const std = @import("std");

    test "a DLL's told of before whoever loads it carries on" {
        const testing = std.testing;
        const name = for ([_][]const u8{ "mscms.dll", "hid.dll", "winmm.dll", "xinput9_1_0.dll" }) |n| {
            if (os.module.findBase(n) == null) break n;
        } else return error.SkipZigTest;
        var told: os.atomic.Value(bool) = .init(false);
        const loads = try os.Loads.create(testing.allocator, &told, &.{.{ .name = name, .ready = struct {
            fn ready(ctx: *anyopaque, _: usize) void {
                os.thread.sleepMs(50);
                @as(*os.atomic.Value(bool), @ptrCast(@alignCast(ctx))).store(true, .release);
            }
        }.ready }});
        const l = try start();
        defer if (!l.stop() or !@import("root.zig").deinit()) @panic("a call never left a hook");
        defer loads.destroy();
        const dll = try os.Library.open(testing.allocator, name);
        defer dll.close();
        try testing.expect(told.load(.acquire));
    }
};

test {
    _ = tests;
}
