//! What Zig plugins get besides generated code: Zig's own allocator and `std.Io` over the plugin's heap and tasks. Built-ins use it too.

pub const Heap = @import("heap.zig").Heap;
pub const Io = @import("io.zig").Io;
