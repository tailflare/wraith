//! `Wraith.Tweaks` for one plugin, with its `Tweak` and `Action` structs.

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
const Action = W.TweakAction(Skry.AnyValue);

/// The attached function, by kind.
pub const Function = union(enum) {
    tweak: @typeInfo(@TypeOf(Switch.attach)).@"fn".param_types[1].?,
    action: @typeInfo(@TypeOf(Action.attach)).@"fn".param_types[1].?,

    pub fn drop(f: Function) void {
        switch (f) {
            inline else => |x| x.drop(),
        }
    }
};

/// What a `TweakSwitch`'s or `TweakAction`'s data pointer is.
pub const Handle = struct {
    of: *PluginTweaks,
    kind: W.TweakKind,

    /// As in `Definition`.
    id: []const u8,
    type: Unit.TypeId,
    fields: []const Definition.HandleField,

    pub fn make(p: *PluginTweaks, T: Skry.TypeId, why: *[]const u8) ByType.Error!Handle {
        const a = p.arena.allocator();
        const seen, const t = try ByType.typeIn(p.checked, T, why);
        const u = seen.unit;
        const d = u.decl(u.resolved(t).decl);
        const file = &u.files[d.source.file];
        if (file.library != null) return ByType.failed(why, "it belongs to another plugin");
        const x = try Definition.Handle.of(a, u, seen.variant, d) orelse return ByType.failed(why, "it isn't a Tweak or Action");
        const key = try (ScriptFile.Place{ .plugin = p.plugin, .path = file.path }).keyIn(a);
        return .{ .of = p, .kind = x.kind, .id = try Definition.idOf(a, key, d.name), .type = x.type, .fields = x.fields };
    }

    fn given(self: ?*anyopaque) *Handle {
        return @ptrCast(@alignCast(self));
    }

    /// The table for `T`, with `kind`'s functions.
    fn Table(comptime T: type, comptime kind: std.meta.Tag(Function)) type {
        return struct {
            const table: T.Table = .{ .attach = attachOne, .setChoices = choicesOf };

            /// For what can't be had.
            const nothing: T.Table = .{ .attach = attachNone, .setChoices = choicesOfNone };

            fn attachNone(_: ?*anyopaque, f: @FieldType(Function, @tagName(kind))) callconv(.c) Skry.Owned {
                f.drop();
                return .none;
            }

            fn choicesOfNone(_: ?*anyopaque, _: skry.String, _: skry.ConstSlice(skry.String)) callconv(.c) void {}

            fn attachOne(self: ?*anyopaque, f: @FieldType(Function, @tagName(kind))) callconv(.c) Skry.Owned {
                const h = given(self);
                return h.of.attached(h.id, .{ .typed = .{ .function = @unionInit(Function, @tagName(kind), f), .handle = h } });
            }

            fn choicesOf(self: ?*anyopaque, name: skry.String, choices: skry.ConstSlice(skry.String)) callconv(.c) void {
                given(self).setChoices(name.slice(), choices.slice());
            }
        };
    }

    fn setChoices(h: *Handle, name: []const u8, choices: []const skry.String) void {
        const field = for (h.fields) |*f| {
            if (std.mem.eql(u8, f.field.name, name)) break &f.field;
        } else return h.of.say("{s} has no field {s} to add choices to", .{ h.id, name });
        if (!field.whole and field.values.len == 0) return h.of.say("{s}'s {s} isn't a whole number, so it can't have choices", .{ h.id, name });
        h.of.tweaks().setChoices(h.id, name, choices) catch h.of.say("out of memory for {s}'s choices", .{h.id});
    }

    /// Calls `f` with its values as the player has them.
    pub fn call(h: *Handle, f: Function, c: *Attachment.Call) anyerror!void {
        const a = c.arena.allocator();
        const checked = &h.of.checked.?;
        const values = try dyn.fill.make(a, checked.unit, checked.variant, h.type);
        for (h.fields) |*x| try h.of.tweaks().fill(a, h.id, &x.field, values.field(x.index) catch continue);
        const it: *const Skry.AnyValue = @ptrCast(values.ptr);
        try switch (f) {
            .tweak => |x| x.table.?.call(x.self, c.on, it).check(),
            .action => |x| x.table.?.call(x.self, it).check(),
        };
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

/// Calls `heard` for the tweak `id` until the result is dropped.
fn attached(p: *PluginTweaks, id: []const u8, heard: Attachment.Heard) Skry.Owned {
    return Attachment.create(p.things, p.tweaks(), id, heard) catch |err| {
        if (err == error.OutOfMemory) p.say("out of memory to attach to {s}", .{id});
        heard.drop();
        return .none;
    };
}

// `Wraith.Tweaks`

pub fn of(p: *PluginTweaks, T: Skry.TypeId) Switch {
    const tables = Handle.Table(Switch, .tweak);
    return if (p.handleOf(T, .tweak)) |h| .{ .self = h, .table = &tables.table } else .{ .self = p, .table = &tables.nothing };
}

pub fn action(p: *PluginTweaks, T: Skry.TypeId) Action {
    const tables = Handle.Table(Action, .action);
    return if (p.handleOf(T, .action)) |h| .{ .self = h, .table = &tables.table } else .{ .self = p, .table = &tables.nothing };
}

fn handleOf(p: *PluginTweaks, T: Skry.TypeId, kind: W.TweakKind) ?*Handle {
    const h = p.handles.get(p.game.a, p, T) orelse return null;
    if (h.kind == kind) return h;
    p.say("{s} is {s}", .{ T.name.slice(), if (kind == .tweak) "an Action, so use action" else "a Tweak, so use of" });
    return null;
}

pub fn list(p: *PluginTweaks) skry.ConstSlice(W.TweakInfo) {
    const a = Answers.fresh() catch return .empty;
    return .from(p.tweaks().list(a) catch return .empty);
}

pub fn setOn(p: *PluginTweaks, id: skry.String, on: bool) W.TweakError {
    return .from(p.said(id, "", p.tweaks().setOn(id.slice(), on), "is an action, so run it"));
}

pub fn isOn(p: *PluginTweaks, id: skry.String) bool {
    return p.tweaks().isOn(id.slice());
}

pub fn run(p: *PluginTweaks, id: skry.String) W.TweakError {
    return .from(p.said(id, "", p.tweaks().run(id.slice()), "is a tweak, so turn it on or off"));
}

pub fn press(p: *PluginTweaks, id: skry.String) W.TweakError {
    return .from(p.said(id, "", p.tweaks().press(id.slice()), "can't be pressed"));
}

pub fn allOff(p: *PluginTweaks) void {
    p.tweaks().allOff(null) catch p.say("out of memory to turn the tweaks off", .{});
}

pub fn set(p: *PluginTweaks, id: skry.String, name: skry.String, value: W.SettingValue) W.TweakError {
    return .from(p.said(id, name.slice(), p.tweaks().set(id.slice(), name.slice(), value), "can't have that value"));
}

pub fn reset(p: *PluginTweaks, id: skry.String, name: skry.String) W.TweakError {
    return .from(p.said(id, name.slice(), p.tweaks().set(id.slice(), name.slice(), null), "can't be reset"));
}

pub fn setKey(p: *PluginTweaks, id: skry.String, key: skry.Opt(Ui.Chord)) W.TweakError {
    return .from(p.said(id, "", p.tweaks().setKey(id.slice(), if (key.get()) |c| .{ .chord = c } else .none), "can't have that key"));
}

pub fn resetKey(p: *PluginTweaks, id: skry.String) W.TweakError {
    return .from(p.said(id, "", p.tweaks().setKey(id.slice(), .default), "can't have that key"));
}

pub fn move(p: *PluginTweaks, id: skry.String, before: skry.String) W.TweakError {
    return .from(p.said(id, "", p.tweaks().move(id.slice(), before.slice()), "isn't in the same group as the one it should go before"));
}

pub fn attach(p: *PluginTweaks, id: skry.String, heard: Attachment.Any) Skry.Owned {
    return p.attached(id.slice(), .{ .any = heard });
}

pub fn changes(p: *PluginTweaks) u32 {
    return p.tweaks().changes.load(.acquire);
}

/// Its error, explained.
fn said(p: *PluginTweaks, id: skry.String, name: []const u8, result: Tweaks.Error!void, comptime wrong: []const u8) Error!void {
    const runtime = p.game.runtime;
    result catch |err| return switch (err) {
        error.OutOfMemory => rt.explain(runtime, error.Failed, "out of memory", .{}),
        error.NotFound => if (name.len > 0)
            rt.explain(runtime, error.NotFound, "no {s} in {s}", .{ name, id.slice() })
        else
            rt.explain(runtime, error.NotFound, "no tweak {s}", .{id.slice()}),
        error.Invalid => rt.explain(runtime, error.Invalid, "{s} " ++ wrong, .{if (name.len > 0) name else id.slice()}),
    };
}
