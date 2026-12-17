//! Makes a device and swap chain for each graphics API, to find method addresses, for tests and for the fake game.

pub const d3d8 = @import("d3d8.zig");
pub const d3d9 = @import("d3d9.zig");
pub const d3d10 = @import("d3d10.zig");
pub const d3d11 = @import("d3d11.zig");
pub const d3d12 = @import("d3d12.zig");
pub const opengl = @import("opengl.zig");
pub const vulkan = @import("vulkan.zig");
pub const Game = @import("Game.zig");

test {
    _ = d3d8;
    _ = d3d9;
    _ = d3d10;
    _ = d3d11;
    _ = d3d12;
    _ = opengl;
    _ = vulkan;
    _ = Game;
}
