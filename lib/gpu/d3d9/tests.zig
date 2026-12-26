//! Tests a D3D9 game that resets, and how its draws are timed.

const std = @import("std");
const os = @import("lib_os");
const Game = @import("lib_devices").Game;
const root = @import("../root.zig");

const D = os.sys.Win32.Graphics.Direct3D9;
const testing = std.testing;
const a = testing.allocator;

test "a D3D9 game resets once what's ours is let go of" {
    var game: Game = try .create(.d3d9);
    defer game.destroy();
    const reader = try root.Device.create(a, game.handles());
    var why: root.Unsupported = .empty;
    try game.paint(.{ 0, 0, 1, 1 });
    const x = try reader.shareFrame(game.handles(), game.shown(root.Shown), &why);
    defer x.release();
    reader.release();
    try game.fit();
    try testing.expect(!x.wait(0));
}

test "D3D9 draws are timed" {
    var game: Game = try .create(.d3d9);
    defer game.destroy();
    var params: D.D3DDEVICE_CREATION_PARAMETERS = .{};
    _ = game.on.d3d9.device.GetCreationParameters(&params);
    if (params.DeviceType != .D3DDEVTYPE_HAL) return error.SkipZigTest;
    const device = try root.Device.create(a, game.handles());
    defer device.release();
    const clock: root.Clock = try .create(device);
    defer clock.destroy();
    try clock.d3d9.begin();
    const from = clock.d3d9.mark({}).?;
    try game.paint(.{ 0, 0, 1, 1 });
    const to = clock.d3d9.mark({}).?;
    const times = try clock.read(&.{ from, to });
    defer times.drop();
    try testing.expectEqual(null, clock.d3d9.mark({}));
    try testing.expect(times.wait(5000));
    const at = try times.get(a);
    defer a.free(at);
    try testing.expect(at[from] != 0 and at[to] >= at[from]);
}
