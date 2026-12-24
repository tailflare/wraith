//! The plugin's log, formatted.

const std = @import("std");
const rt = @import("skry_rt_zig");
const sdk = @import("root.zig");
const W = @import("wraith").Wraith;

pub fn write(level: W.Level, comptime format: []const u8, args: anytype) void {
    const text = std.fmt.allocPrint(sdk.allocator, format, args) catch return;
    defer sdk.allocator.free(text);
    sdk.api.log().write(level, text);
}

/// Why a call of Wraith's failed, else the error's name.
pub fn explain(err: anyerror) []const u8 {
    const said = rt.explanation(sdk.api.runtime(), err);
    return if (said.len > 0) said else @errorName(err);
}
