//! Along the top of the debugger's panels: why the last thing asked of it wasn't done.

const std = @import("std");
const Debugging = @import("../../Debugging.zig");
const Ui = @import("wraith_ui").Wraith.Ui;

/// Whether the debugger changed in more than hit counts and times, since the last call.
pub const Seeing = struct {
    changes: u32 = 0,
    said: u64 = 0,

    pub fn isNew(s: *Seeing, d: *const Debugging) bool {
        const was = s.*;
        s.* = .{ .changes = d.changes, .said = std.hash.Wyhash.hash(0, d.problem.get()) };
        return !std.meta.eql(was, s.*);
    }
};

/// Where it's described.
pub fn build(d: *const Debugging, ui: Ui.View) void {
    const said = d.problem.get();
    if (said.len > 0) ui.with(.{ .padding = 4 }).row().with(.{ .grow = 1, .tone = .danger, .size = .small }).text(.from(said));
}
