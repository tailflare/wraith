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
pub const Licenses = @import("licenses.zig").Licenses;
pub const about = @import("about.zig");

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
    _ = @import("licenses.zig");
    _ = about;
}
