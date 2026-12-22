//! `Wraith.Tweaks` for one plugin, with its `Tweak` structs.

const std = @import("std");
const dyn = @import("skry_dyn");
const lang = @import("skry_lang");
const rt = @import("skry_rt_zig");
const wraith = @import("wraith");
const Answers = @import("../game/Answers.zig");
const ByType = @import("../ByType.zig");
const Attachment = @import("Attachment.zig");
const Definition = @import("Definition.zig");
const Field = @import("../settings/Field.zig");
const Game = @import("../game/Game.zig");
const Things = @import("../Things.zig");
const ScriptFile = @import("../ScriptFile.zig");
const PluginSkry = @import("../PluginSkry.zig");
const Tweaks = @import("Tweaks.zig");
const Unit = lang.Unit;
const W = wraith.Wraith;
const Ui = @import("wraith_ui").Wraith.Ui;
const Skry = wraith.Skry;
const skry = wraith.skry;

const PluginTweaks = @This();

const Error = W.TweakError.Error;

game: *Game,
things: *Things,

/// The plugin its tweaks are of.
plugin: []const u8,

/// What its code sees, its plugin's.
checked: ?PluginSkry.Checked.Seen = null,
arena: std.heap.ArenaAllocator,

/// The plugin's objects for its handles.
handles: ByType.ByType(PluginTweaks, Handle) = .{},

/// Any type's, as every one has the same table.
const Switch = W.TweakSwitch(Skry.AnyValue);

/// What a `TweakSwitch`'s data pointer is.
pub const Handle = struct {
    of: *PluginTweaks,

    /// As in `Definition`.
    id: []const u8,

    /// Its struct's, in full.
    name: []const u8,
    type: Unit.TypeId,
    fields: []const Definition.HandleField,

    pub fn make(p: *PluginTweaks, T: Skry.TypeId, why: *[]const u8) ByType.Error!Handle {
        const a = p.arena.allocator();
        const seen, const t = try ByType.typeIn(p.checked, T, why);
        const u = seen.unit;
        const d = u.decl(u.resolved(t).decl);
        const file = &u.files[d.source.file];
        if (file.library != null) return ByType.failed(why, "it belongs to another plugin");
        const x = try Definition.Handle.of(a, u, seen.variant, d) orelse return ByType.failed(why, "it isn't a Tweak");
        const key = try (ScriptFile.Place{ .plugin = p.plugin, .path = file.path }).keyIn(a);
        return .{ .of = p, .id = try Definition.idOf(a, key, d.name), .name = d.name, .type = x.type, .fields = x.fields };
    }

    fn given(self: ?*anyopaque) *Handle {
        return @ptrCast(@alignCast(self));
    }

    const table: Switch.Table = .{ .attach = attachOne, .setChoices = choicesOf };

    /// For what can't be had.
    const nothing: Switch.Table = .{ .attach = attachNone, .setChoices = choicesOfNone };

    fn attachNone(_: ?*anyopaque, _: Attachment.Typed) callconv(.c) Skry.Owned {
        return .none;
    }

    fn choicesOfNone(_: ?*anyopaque, _: skry.String, _: skry.ConstSlice(skry.String)) callconv(.c) void {}

    fn attachOne(self: ?*anyopaque, code: Attachment.Typed) callconv(.c) Skry.Owned {
        const h = given(self);
        if (code.table == null) return .none;
        return h.of.attached(h.id, .{ .typed = .{ .code = code, .handle = h } });
    }

    fn choicesOf(self: ?*anyopaque, name: skry.String, choices: skry.ConstSlice(skry.String)) callconv(.c) void {
        given(self).setChoices(name.slice(), choices.slice());
    }

    fn setChoices(h: *Handle, name: []const u8, choices: []const skry.String) void {
        const field = for (h.fields) |*f| {
            if (std.mem.eql(u8, f.field.name, name)) break &f.field;
        } else return h.of.say("{s} has no field {s} to add choices to", .{ h.id, name });
        if (!field.whole and field.values.len == 0) return h.of.say("{s}'s {s} isn't a whole number, so it can't have choices", .{ h.id, name });
        h.of.tweaks().setChoices(h.id, name, choices) catch h.of.say("out of memory for {s}'s choices", .{h.id});
    }

    /// Its values as the player has them, in `a`.
    pub fn values(h: *Handle, a: std.mem.Allocator) !*const Skry.AnyValue {
        const checked = &h.of.checked.?;
        const made = try dyn.fill.make(a, checked.unit, checked.variant, h.type);
        for (h.fields) |*x| try h.of.tweaks().fill(a, h.id, &x.field, made.field(x.index) catch continue);
        return @ptrCast(made.ptr);
    }
};

/// Call when none of its plugin's code runs, before it's unloaded.
pub fn deinit(p: *PluginTweaks) void {
    const a = p.game.a;
    var it = p.handles.all.valueIterator();
    while (it.next()) |h| if (h.*) |x| p.tweaks().forgetChoices(x.id);
    p.handles.deinit(a);
    p.arena.deinit();
}

fn tweaks(p: *PluginTweaks) *Tweaks {
    return &p.game.player.tweaks;
}

pub fn say(p: *PluginTweaks, comptime fmt: []const u8, args: anytype) void {
    p.game.log.print(.err, p.game.owner.id, fmt, args);
}

/// Uses `code` for the tweak `id` until the result is dropped.
fn attached(p: *PluginTweaks, id: []const u8, code: Attachment.Code) Skry.Owned {
    return Attachment.create(p.things, p.tweaks(), id, code) catch |err| {
        if (err == error.OutOfMemory) p.say("out of memory to attach to {s}", .{id});
        return .none;
    };
}

// `Wraith.Tweaks`

pub fn of(p: *PluginTweaks, T: Skry.TypeId) Switch {
    return if (p.handles.get(p.game.a, p, T)) |h| .{ .self = h, .table = &Handle.table } else .{ .self = p, .table = &Handle.nothing };
}

pub fn list(p: *PluginTweaks) skry.ConstSlice(W.TweakInfo) {
    const a = Answers.fresh() catch return .empty;
    return .from(p.tweaks().list(a) catch return .empty);
}

pub fn setOn(p: *PluginTweaks, id: []const u8, on: bool) W.TweakError {
    return .from(p.said(id, "", p.tweaks().setOn(id, on, .{ .who = p, .name = if (p.things.title.len > 0) p.things.title else p.things.id }), "runs once, so run it"));
}

pub fn isOn(p: *PluginTweaks, id: []const u8) bool {
    return p.tweaks().isOn(id);
}

pub fn run(p: *PluginTweaks, id: []const u8) W.TweakError {
    return .from(p.said(id, "", p.tweaks().run(id), "isn't one that runs once, so turn it on or off"));
}

pub fn press(p: *PluginTweaks, id: []const u8) W.TweakError {
    return .from(p.said(id, "", p.tweaks().press(id), "can't be pressed"));
}

pub fn allOff(p: *PluginTweaks) void {
    p.tweaks().allOff(null);
}

pub fn set(p: *PluginTweaks, id: []const u8, name: []const u8, value: W.SettingValue) W.TweakError {
    return .from(p.said(id, name, p.tweaks().set(id, name, value), "can't have that value"));
}

pub fn reset(p: *PluginTweaks, id: []const u8, name: []const u8) W.TweakError {
    return .from(p.said(id, name, p.tweaks().set(id, name, null), "can't be reset"));
}

pub fn setKey(p: *PluginTweaks, id: []const u8, key: ?Ui.Chord) W.TweakError {
    return .from(p.said(id, "", p.tweaks().setKey(id, if (key) |c| .{ .chord = c } else .none), "can't have that key"));
}

pub fn resetKey(p: *PluginTweaks, id: []const u8) W.TweakError {
    return .from(p.said(id, "", p.tweaks().setKey(id, .default), "can't have that key"));
}

pub fn move(p: *PluginTweaks, id: []const u8, before: []const u8) W.TweakError {
    return .from(p.said(id, "", p.tweaks().move(id, before), "isn't in the same group as the one it should go before"));
}

pub fn setAtLaunch(p: *PluginTweaks, id: []const u8, on: bool) W.TweakError {
    return .from(p.said(id, "", p.tweaks().setAtLaunch(id, on), "runs once, so it can't be on"));
}

/// What it turned on goes off.
pub fn close(p: *PluginTweaks) void {
    p.tweaks().turnOffBy(p);
}

pub fn attach(p: *PluginTweaks, id: []const u8, code: Attachment.Any) Skry.Owned {
    return if (code.table == null) .none else p.attached(id, .{ .any = code });
}

pub fn changes(p: *PluginTweaks) u32 {
    return p.tweaks().changesNow();
}

/// Its error, explained.
fn said(p: *PluginTweaks, id: []const u8, name: []const u8, result: Tweaks.Error!void, comptime wrong: []const u8) Error!void {
    const runtime = p.game.runtime;
    result catch |err| return switch (err) {
        error.OutOfMemory => rt.explain(runtime, error.Failed, "out of memory", .{}),
        error.NotFound => if (name.len > 0)
            rt.explain(runtime, error.NotFound, "no {s} in {s}", .{ name, id })
        else
            rt.explain(runtime, error.NotFound, "no tweak {s}", .{id}),
        error.Invalid => rt.explain(runtime, error.Invalid, "{s} " ++ wrong, .{if (name.len > 0) name else id}),
    };
}
