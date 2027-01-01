//! Wraith's own plugin, for what the host does through the API, like the overlay.

const std = @import("std");
const Plugin = @import("Plugin.zig");
const PluginSkry = @import("PluginSkry.zig");
const Tasks = @import("Tasks.zig");
const Cameras = @import("scene/Cameras.zig");
const WorkedOutBounds = @import("scene/WorkedOutBounds.zig");

const HostPlugin = @This();

/// From `start` till `stop`.
plugin: ?*Plugin = null,

cameras: Cameras = .{},
bounds: WorkedOutBounds = .{},

/// Before any other plugin's loaded.
pub fn start(h: *HostPlugin, host: Plugin.Host) !void {
    h.plugin = try load(host);
    h.plugin.?.lifetime.tasks.runHere(h, struct {
        fn run(x: *HostPlugin) void {
            defer Tasks.letGo();
            const p = x.plugin.?;
            x.cameras.start(p.lifetime.things.api, p.host.scene);
            p.host.scene.controls.start(p.lifetime.things.api, &p.lifetime.things.display.graphics.cameras);
            p.host.scene.rigs.start(p.lifetime.things.api);
            x.bounds.start(p.lifetime.things.api.scene());
        }
    }.run);
}

fn load(host: Plugin.Host) !*Plugin {
    const a = host.a;
    var why: []const u8 = "";
    defer a.free(why);
    errdefer if (why.len > 0) host.log.write(.err, "wraith", why);
    var skry: PluginSkry = .{ .id = "", .api = host.api, .bridges = host.bridges, .targets = null };
    defer skry.deinit();
    const sources = try skry.read(host.fibers.io(), &.{}, null, a, &why);
    defer sources.unref();
    const checked = try sources.check(null);
    defer checked.unref();
    return Plugin.load(host, .{ .id = "", .title = "Wraith", .code = .none, .checked = checked, .problem = .{ a, &why } });
}

/// After every other plugin and the overlay. In a task, or on a thread that can block.
pub fn stop(h: *HostPlugin) void {
    const p = h.plugin orelse return;
    p.lifetime.tasks.runHere(h, struct {
        fn run(x: *HostPlugin) void {
            defer Tasks.letGo();
            x.plugin.?.host.scene.controls.stop();
            x.bounds.stop();
            x.plugin.?.host.scene.rigs.stop();
            x.cameras.stop();
        }
    }.run);
    p.unload();
    h.plugin = null;
}
