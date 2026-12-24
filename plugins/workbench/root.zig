//! Wraith's workbench: a window for exploring and changing the game, opened from the bar.

const std = @import("std");
const builtin = @import("shared_builtin");
const wraith = @import("wraith");
const Edits = @import("Edits.zig");
const Rendering = @import("Rendering.zig");
const Workbench = @import("Workbench.zig");
const W = wraith.Wraith;
const Skry = wraith.Skry;

pub const std_options: std.Options = .{ .log_level = .info, .logFn = builtin.logFn };
pub const panic = builtin.panic;

const Plugin = struct {
    api: W.Api = .none,
    heaps: Workbench.Heaps = undefined,

    /// Exists as long as the workbench, whose window may never be opened.
    project: Edits = undefined,
    workbench: ?*Workbench = null,

    pub fn start(p: *Plugin, given: W.Api) Skry.Promise(W.StartError) {
        p.api = given;
        p.heaps = .init(given);
        builtin.log_a = p.heaps.get(.main);
        builtin.log = given.log();
        builtin.tasks = .{ .tasks = given.tasks(), .heap = given.heap() };
        return .ready(given.runtime(), p.open());
    }

    fn open(p: *Plugin) W.StartError.Error!void {
        Rendering.save(p.api);
        p.project.open(p.heaps.get(.main), p.api) catch |err| {
            std.log.err("can't edit the project: {t}", .{err});
            return error.Failed;
        };
        p.workbench = Workbench.open(&p.heaps, p.api, &p.project) catch |err| {
            p.project.close();
            std.log.err("can't open the workbench: {t}", .{err});
            return error.Failed;
        };
    }

    pub fn stop(p: *Plugin) Skry.Done {
        if (p.workbench) |w| {
            w.close();
            p.project.close();
        }
        p.workbench = null;
        return .ready(p.api.runtime());
    }
};

var plugin: Plugin = .{};

comptime {
    W.entry.give(&plugin);
}

test {
    _ = Workbench;
}
