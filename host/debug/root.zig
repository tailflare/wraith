pub const Watch = @import("Watch.zig");
pub const registers = @import("registers.zig");
pub const debugger = @import("debugger.zig");
pub const stops = @import("stops.zig");

test {
    _ = Watch;
    _ = registers;
    _ = debugger;
    _ = debugger.threads;
}
