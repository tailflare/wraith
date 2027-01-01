//! What the shared parts of a tool use. One per tool, on its thread only.

const std = @import("std");
const lib_view = @import("lib_view");
const rt = @import("skry_rt_zig");
const skry = @import("wraith_ui").skry;
const Facts = @import("Facts.zig");
const Player = @import("assets/Player.zig");
const Texture = @import("assets/Texture.zig");
const Ui = @import("wraith_ui").Wraith.Ui;
const W = @import("wraith").Wraith;

const Common = @This();

a: std.mem.Allocator,
api: W.Api,
tool: W.Tool,
keys: Keys = .{},
player: Player,

/// Opens a clicked address. Null in a tool that can't show one.
goes: ?Facts.Goes = null,

/// The frame the tool is stopped on. Null if it can't stop.
stopped: ?Stopped = null,

/// The last closed asset's picture, shown until the next one is ready.
spare: ?*Texture = null,

/// Open textures upside down, like the last one.
flips_textures: bool = false,

/// Open textures without tone mapping, like the last one.
clips_textures: bool = false,

/// The player's shortcuts, if the tool has settings for them.
pub const Keys = struct {
    copy: skry.ConstSlice(Ui.Chord) = lib_view.keys.fixed("Ctrl+C"),
    copy_address: skry.ConstSlice(Ui.Chord) = lib_view.keys.fixed("Ctrl+Shift+C"),
};

pub const Stopped = struct {
    ctx: *anyopaque,

    /// Null once it isn't frame `number` any more.
    func: *const fn (ctx: *anyopaque, number: u32) ?W.DrawnFrame,
};

pub fn init(a: std.mem.Allocator, api: W.Api, tool: W.Tool) Common {
    return .{ .a = a, .api = api, .tool = tool, .player = .{ .api = api } };
}

pub fn deinit(c: *Common) void {
    c.dropSpare();
    c.player.deinit();
}

/// Call each frame, before building anything.
pub fn follow(c: *Common) void {
    c.dropSpare();
    c.player.follow();
}

/// Call when the tool is hidden.
pub fn hide(c: *Common) void {
    c.player.pause();
}

/// Give it back with `giveTexture`.
pub fn takeTexture(c: *Common) error{OutOfMemory}!*Texture {
    if (c.spare) |t| {
        c.spare = null;
        return t;
    }
    const t = try c.a.create(Texture);
    t.* = .init(c);
    return t;
}

pub fn giveTexture(c: *Common, t: *Texture) void {
    c.dropSpare();
    c.spare = t;
}

fn dropSpare(c: *Common) void {
    const t = c.spare orelse return;
    c.spare = null;
    t.deinit();
    c.a.destroy(t);
}

/// Why the last call failed with `err`, valid until the next call.
pub fn why(c: *const Common, err: anyerror) []const u8 {
    return whyFrom(c.api, err);
}

pub fn whyFrom(api: W.Api, err: anyerror) []const u8 {
    const said = rt.explanation(api.runtime(), err);
    return if (said.len > 0) said else switch (err) {
        error.OutOfMemory => "out of memory",
        else => @errorName(err),
    };
}

pub fn world(c: *const Common) W.World {
    const scene = c.api.scene();
    const v = scene.view();
    if (v.table == null) return .{};
    defer v.drop();
    return if (scene.components(W.World).read(v, W.game_entity)) |x| x.* else .{};
}

/// On failure the clipboard doesn't change.
pub fn copy(c: *const Common, text: []const u8) void {
    c.api.clipboard().setText(text) catch {};
}
