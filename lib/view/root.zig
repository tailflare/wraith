//! Helpers for building panels with `Wraith.Ui.View`, for plugins too. Draws nothing.

pub const handlers = @import("handlers.zig");
pub const parts = @import("parts.zig");
pub const names = @import("names.zig");
pub const numbers = @import("numbers.zig");
pub const ranking = @import("ranking.zig");
pub const keys = @import("keys.zig");
pub const wrap = @import("wrap.zig");
pub const Picks = @import("Picks.zig");
pub const Text = @import("Text.zig");
pub const Tree = @import("tree.zig").Tree;
pub const answered = @import("answered.zig").answered;
pub const Licenses = @import("licenses.zig").Licenses;

test {
    _ = handlers;
    _ = parts;
    _ = names;
    _ = numbers;
    _ = ranking;
    _ = keys;
    _ = wrap;
    _ = Picks;
    _ = Text;
    _ = @import("tree.zig");
    _ = @import("answered.zig");
    _ = @import("licenses.zig");
}
