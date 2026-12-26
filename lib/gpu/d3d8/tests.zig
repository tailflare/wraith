//! Tests a D3D8 game that resets.

const std = @import("std");
const builtin = @import("builtin");
const Game = @import("lib_devices").Game;
const root = @import("../root.zig");

const testing = std.testing;
const a = testing.allocator;

test "a D3D8 game resets once what's ours is let go of" {
    if (builtin.cpu.arch != .x86) return error.SkipZigTest;
    var game: Game = try .create(.d3d8);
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
