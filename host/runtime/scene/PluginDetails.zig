//! A plugin's `Wraith.Details`: what it adds.

const std = @import("std");
const wraith = @import("wraith");
const ByType = @import("../ByType.zig");
const Details = @import("Details.zig");
const PluginScene = @import("PluginScene.zig");
const Things = @import("../Things.zig");
const W = wraith.Wraith;
const Skry = wraith.Skry;
const skry = wraith.skry;

const PluginDetails = @This();

things: *Things,
scene: *PluginScene,

fn everyones(p: *PluginDetails) *Details {
    return &p.things.display.details;
}

/// The full name of `A`, one of its plugin's or an API's, or null, logged, if it's no `Audience`.
pub fn audienceOf(things: *Things, A: Skry.TypeId) ?[]const u8 {
    const name = A.name.slice();
    // None in tests
    const seen = things.phases.seen orelse return name;
    var why: []const u8 = "it isn't an Audience";
    if (ByType.declared(seen.unit, A, &why)) |d| {
        if (seen.unit.attribute(seen.unit.decl(d).attributes, "Wraith.Audience") != null) return name;
    } else |_| {}
    things.say("can't use {s} for details: {s}", .{ name, why });
    return null;
}

pub fn add(p: *PluginDetails, A: Skry.TypeId, T: Skry.TypeId, options: W.DetailsOptions, draw: Details.Draw) W.DetailsSection {
    const component = p.scene.nameOf(T) orelse {
        draw.drop();
        return .none;
    };
    return p.addNamed(A, .from(component), options, draw);
}

pub fn addNamed(p: *PluginDetails, A: Skry.TypeId, component: skry.String, options: W.DetailsOptions, draw: Details.Draw) W.DetailsSection {
    return p.addWhat(A, .{ .picks = .{ .component = component.slice(), .draw = draw } }, options);
}

pub fn addForAssets(p: *PluginDetails, A: Skry.TypeId, types: skry.ConstSlice(skry.String), options: W.DetailsOptions, draw: Details.DrawAsset) W.DetailsSection {
    return p.addWhat(A, .{ .asset = .{ .types = types.slice(), .draw = draw } }, options);
}

fn addWhat(p: *PluginDetails, A: Skry.TypeId, what: Details.What, options: W.DetailsOptions) W.DetailsSection {
    const audience = audienceOf(p.things, A) orelse {
        what.drop();
        return .none;
    };
    return .from(p.everyones().add(p.things, audience, what, options) catch |err| {
        if (err == error.OutOfMemory) p.scene.say("out of memory for {s} in the details", .{options.title.slice()});
        what.drop();
        return .none;
    });
}

pub fn addToggle(p: *PluginDetails, A: Skry.TypeId, T: Skry.TypeId, order: i32) Skry.Owned {
    return p.addToggleNamed(A, .from(p.scene.nameOf(T) orelse return .none), order);
}

pub fn addToggleNamed(p: *PluginDetails, A: Skry.TypeId, component: skry.String, order: i32) Skry.Owned {
    const audience = audienceOf(p.things, A) orelse return .none;
    return .from(p.everyones().addToggle(p.things, audience, component.slice(), order) catch |err| {
        if (err == error.OutOfMemory) p.scene.say("out of memory for a toggle", .{});
        return .none;
    });
}
