//! Runs plugins written in Lua 5.5, through `shared_script`.

const script = @import("shared_script");

pub const panic = script.panic;

comptime {
    _ = script.Runner(@import("Engine.zig"));
}

test {
    _ = @import("Engine.zig");
}
