//! Detects a game's engine, anti-cheat, exes and arch from its files. The rules are in `rules.zig`.

pub const rules = @import("rules.zig");
pub const Folder = @import("Folder.zig");
pub const engine = @import("engine.zig");
pub const anticheat = @import("anticheat.zig");
pub const exes = @import("exes.zig");
pub const arch = @import("arch.zig");
pub const hints = @import("hints.zig");

test {
    _ = Folder;
    _ = engine;
    _ = anticheat;
    _ = exes;
    _ = arch;
    _ = hints;
}
