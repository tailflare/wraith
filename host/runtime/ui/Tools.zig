//! `Wraith.Tools`: plugins' tools, each a `Docked`.

const Things = @import("../Things.zig");
const Docked = @import("Docked.zig");
const W = @import("wraith").Wraith;

/// A plugin's `Things`, as its `Wraith.Tools`.
pub const Api = opaque {
    pub fn add(x: *Api, options: W.ToolOptions, frame: Docked.Frame) W.Tool {
        const things: *Things = @ptrCast(@alignCast(x));
        return .from(Docked.create(things, options, frame) orelse return .none);
    }
};
