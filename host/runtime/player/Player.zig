//! The player's project, address list and choices for a game.

const std = @import("std");
const Fibers = @import("host_fibers").Fibers;
const Names = @import("../game/Names.zig");
const Log = @import("shared_log");

pub const Project = @import("Project.zig");
pub const Chosen = @import("Chosen.zig");
pub const AddressList = @import("AddressList.zig");
pub const Targets = @import("Targets.zig");
pub const Problems = @import("Problems.zig");
pub const Tweaks = @import("../tweaks/Tweaks.zig");

const Player = @This();

project: Project,
chosen: Chosen,
list: AddressList,
targets: Targets,
problems: Problems,
tweaks: Tweaks,

/// In memory only until `begin`. Don't move it until `deinit`.
pub fn init(p: *Player, a: std.mem.Allocator, fibers: *Fibers, log: *Log, names: *Names) void {
    p.project = .{ .a = a, .fibers = fibers, .log = log };
    p.chosen = .{ .a = a, .fibers = fibers, .log = log };
    p.list.init(a, &p.project, names, log);
    p.targets = .init(a, &p.project, &p.chosen, log);
    p.problems = .init(a);
    p.tweaks = .init(&p.chosen, log);
    p.project.listeners[1] = .{ .ctx = &p.targets, .changed = struct {
        fn changed(ctx: *anyopaque, path: ?[]const u8) void {
            const t: *Targets = @ptrCast(@alignCast(ctx));
            t.changed(path);
        }
    }.changed };
    p.chosen.listeners.set(.games, .{ .ctx = &p.targets, .changed = struct {
        fn changed(ctx: *anyopaque) void {
            const t: *Targets = @ptrCast(@alignCast(ctx));
            t.changed(null);
        }
    }.changed });
    p.chosen.listeners.set(.tweaks, .{ .ctx = &p.tweaks, .changed = struct {
        fn changed(ctx: *anyopaque) void {
            const t: *Tweaks = @ptrCast(@alignCast(ctx));
            t.changed();
        }
    }.changed });
}

pub fn deinit(p: *Player) void {
    p.list.deinit();
    p.project.listeners[1] = null;
    p.chosen.listeners = .initFill(null);
    p.tweaks.deinit();
    p.targets.deinit();
    p.problems.deinit();
    p.chosen.deinit();
    p.project.deinit();
}

/// A player with everything it needs, for tests.
pub const Harness = struct {
    fibers: Fibers,
    log: Log,
    names: Names,
    player: Player,

    pub fn init(h: *Harness) !void {
        const a = std.testing.allocator;
        try h.fibers.init(a, .{ .workers = 2, .stack = 1 << 20 });
        h.log = .init(a);
        try h.names.init(a);
        h.player.init(a, &h.fibers, &h.log, &h.names);
    }

    pub fn deinit(h: *Harness) void {
        h.player.deinit();
        h.names.deinit();
        h.fibers.deinit();
        h.log.deinit();
    }
};

test {
    _ = Project;
    _ = @import("Manifest.zig");
    _ = @import("ProjectApi.zig");
    _ = @import("Syntax.zig");
    _ = @import("Tree.zig");
    _ = @import("entry.zig");
    _ = Chosen;
    _ = AddressList;
    _ = Targets;
    _ = Tweaks;
    _ = @import("../tweaks/PluginTweaks.zig");
    _ = @import("../tweaks/Attachment.zig");
    _ = @import("TargetsApi.zig");
    _ = @import("ListApi.zig");
}
