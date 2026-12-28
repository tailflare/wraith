//! Hooks on functions, pointers and code, and patches. Detours have the function's type, and run as tasks by default.

pub const Hook = @import("Hook.zig");
pub const Patch = @import("Patch.zig");
pub const Method = @import("Method.zig").Method;
pub const Heard = @import("Method.zig").Heard;
pub const Loading = @import("Loading.zig");
pub const Around = @import("Method.zig").Around;
pub const Group = @import("Group.zig").Group;
pub const registry = @import("registry.zig");

/// What runs detours as tasks.
pub const Runner = @import("gate.zig").Runner;

pub const setRunner = @import("gate.zig").setRunner;

/// Where the call a direct detour is on goes back to. 0 outside one.
pub fn getCaller() usize {
    return @import("gate.zig").caller;
}

/// Destroys every hook left, putting their targets back.
pub const deinit = registry.deinit;

test {
    _ = @import("returns.zig");
    _ = @import("handing.zig");
    _ = @import("Loading.zig");
    _ = @import("Method.zig");
    _ = @import("tests.zig");
    _ = @import("context_tests.zig");
    _ = @import("patch_tests.zig");
}
