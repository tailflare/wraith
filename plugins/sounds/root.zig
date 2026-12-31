//! Lists and opens what games of any engine have from audio middleware: Wwise, FMOD and CRI's.

const std = @import("std");
const builtin = @import("shared_builtin");
const wraith = @import("wraith");
const Cri = @import("Cri.zig");
const Fmod = @import("Fmod.zig");
const Loose = @import("Loose.zig");
const Wwise = @import("Wwise.zig");
const W = wraith.Wraith;
const Skry = wraith.Skry;

pub const std_options: std.Options = .{ .log_level = .info, .logFn = builtin.logFn };
pub const panic = builtin.panic;

const Plugin = struct {
    api: W.Api = .none,
    heaps: builtin.Heaps(enum { main }) = undefined,
    loose: Loose = undefined,
    wwise: Wwise = undefined,
    cri: Cri = undefined,
    fmod: Fmod = undefined,

    pub fn start(p: *Plugin, given: W.Api) Skry.Promise(W.StartError) {
        p.api = given;
        p.heaps = .init(given);
        const a = p.heaps.get(.main);
        builtin.log_a = a;
        builtin.log = given.log();
        builtin.tasks = .{ .tasks = given.tasks(), .heap = given.heap() };
        p.loose = .{ .a = a, .api = given };
        p.wwise = .{ .o = .{ .a = a, .api = given }, .loose = &p.loose };
        p.cri = .{ .o = p.wwise.o };
        p.fmod = .{ .o = p.wwise.o };
        p.wwise.start();
        p.cri.start();
        p.fmod.start();
        p.loose.start();
        return .ready(given.runtime(), {});
    }

    pub fn stop(p: *Plugin) Skry.Done {
        // What opens sounds waits for the listing
        p.loose.cancel();
        p.wwise.stop();
        p.cri.stop();
        p.fmod.stop();
        p.loose.stop();
        return .ready(p.api.runtime());
    }
};

var plugin: Plugin = .{};

comptime {
    W.entry.give(&plugin);
}

test {
    _ = Cri;
    _ = Fmod;
    _ = Loose;
    _ = Wwise;
}
