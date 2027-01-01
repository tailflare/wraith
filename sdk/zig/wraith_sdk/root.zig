//! What Zig plugins get besides generated code. `start` sets up all but `Heap` and `Io`.

const std = @import("std");
const W = @import("wraith").Wraith;

pub const Heap = @import("heap.zig").Heap;
pub const Io = @import("io.zig").Io;
pub const hooks = @import("hooks.zig");
pub const InGame = @import("in_game.zig").InGame;
pub const log = @import("log.zig");
pub const reading = @import("reading.zig");

/// Set by `start`.
pub var api: W.Api = .none;

/// Set by `start`.
pub var scene: W.Scene = .none;

var heap: Heap = .{ .heap = .none };
var tasks: Io = .{ .tasks = .none, .heap = .none };

pub const allocator = heap.allocator();

/// The plugin's tasks, as Zig's `std.Io`, so its locks suspend tasks.
pub const io = tasks.io();

/// Call first in the plugin's `start`.
pub fn start(given: W.Api) void {
    api = given;
    scene = given.scene();
    heap = .{ .heap = given.heap() };
    tasks = .{ .tasks = given.tasks(), .heap = given.heap() };
}

/// For the plugin's root, so crash reports have panic messages.
pub const panic = std.debug.FullPanic(panicked);

fn panicked(message: []const u8, _: ?usize) noreturn {
    if (api.table != null) api.panic(message);
    @trap();
}

/// Drops and clears `x` if set. Dropping a hook waits for calls in it.
pub fn drop(x: anytype) void {
    x.drop();
    x.* = .none;
}
