//! `Wraith.Tools`: a plugin's tools, each a `Docked`, and what it adds to every tool.

const std = @import("std");
const Added = @import("Added.zig");
const Docked = @import("Docked.zig");
const PluginScene = @import("../scene/PluginScene.zig");
const Things = @import("../Things.zig");
const Withheld = @import("Withheld.zig");
const wraith = @import("wraith");
const rt = @import("skry_rt_zig");
const W = wraith.Wraith;
const Skry = wraith.Skry;
const skry = wraith.skry;

const Tools = @This();

things: *Things,

/// Null in tests.
scene: ?*PluginScene = null,

pub fn add(x: *Tools, options: W.ToolOptions, frame: Docked.Frame) W.Tool {
    return .from(Docked.create(x.things, x.scene, options, frame) orelse return .none);
}

pub fn focus(x: *Tools, plugin: []const u8, key: []const u8) W.ToolError.Error!void {
    const runtime = x.things.tasks.runtime;
    const t = x.things.display.providers.find(.tool, plugin, key) orelse return rt.explain(runtime, error.NotThere, "{s} isn't loaded, or has no tool called {s}", .{ plugin, key });
    defer t.unref();
    const a = x.things.display.overlay.a;
    if (x.things.display.withheld.find(a, plugin, key) catch null) |found| {
        defer if (found.why) |why| a.free(why);
        return rt.explain(runtime, error.Withheld, "{s}", .{found.why orelse "A plugin keeps it closed"});
    }
    t.as(Docked).focus();
}

pub fn withhold(x: *Tools, plugin: []const u8, key: []const u8, why: ?[]const u8) Skry.Owned {
    return Withheld.add(x.things, plugin, key, why);
}

pub fn isWithheld(x: *Tools, plugin: []const u8, key: []const u8) bool {
    return x.things.display.withheld.has(plugin, key);
}

pub fn addPanel(x: *Tools, options: W.ToolPanelOptions, open: Added.OpenPanel) Skry.Owned {
    return x.put(.{ .panel = .{ .options = options, .open = open } }, .{ .title = options.title, .tools = options.tools });
}

pub fn addView(x: *Tools, T: Skry.TypeId, options: W.ToolViewOptions, open: Added.OpenEntity) Skry.Owned {
    const component = if (x.scene) |s| s.nameOf(T) else null;
    return x.addViewNamed(component orelse {
        open.drop();
        return .none;
    }, options, open);
}

pub fn addViewNamed(x: *Tools, component: []const u8, options: W.ToolViewOptions, open: Added.OpenEntity) Skry.Owned {
    return x.put(.{ .entity = .{ .component = component, .open = open } }, options);
}

pub fn addAssetView(x: *Tools, types: []const skry.String, options: W.ToolViewOptions, open: Added.OpenAsset) Skry.Owned {
    return x.put(.{ .asset = .{ .types = types, .open = open } }, options);
}

pub fn addSubjectView(x: *Tools, kind: []const u8, options: W.ToolViewOptions, open: Added.OpenNamed) Skry.Owned {
    return x.put(.{ .named = .{ .kind = kind, .open = open } }, options);
}

fn put(x: *Tools, what: Added.What, options: W.ToolViewOptions) Skry.Owned {
    return .from(x.things.display.added.add(x.things, what, options) catch |err| {
        if (err == error.OutOfMemory) x.things.say("out of memory to add {s} to tools", .{options.title.slice()});
        what.drop();
        return .none;
    });
}

pub fn openDocument(x: *Tools, subject: W.Subject) bool {
    const tool = x.things.display.added.lastUsed() orelse return false;
    defer tool.thing.unref();
    return tool.tryOpenDocument(subject);
}
