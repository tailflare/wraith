//! A small C# game for the fake runtimes, `mono.zig` and `il2cpp.zig`. Like a real one, it panics on threads it doesn't know.

const std = @import("std");

pub const Word = usize;
pub const Name = [*:0]const u8;

pub const Image = struct { name: Name, classes: []const *Class };

/// `kind` is the metadata's type kind, and `class` its class.
pub const Type = struct { kind: u8, class: ?*Class = null, name: Name, by_ref: bool = false };

pub const Field = struct {
    name: Name,
    type: *Type,
    class: *Class,
    offset: u32,
    flags: u32 = 0,
    value: i32 = 0,
};

pub const Run = *const fn (this: ?*anyopaque, args: [*]const ?*anyopaque, thrown: *?*Object) ?*Object;

pub const Method = struct {
    name: Name,
    class: *Class,
    flags: u32 = 0,
    internal: bool = false,
    params: []const *Type = &.{},
    names: []const Name = &.{},
    gives: *Type = &void_type,

    /// First, like in IL2CPP
    code: ?*const anyopaque align(16) = null,
    run: ?Run = null,
};

comptime {
    std.debug.assert(@offsetOf(Method, "code") == 0);
}

pub const Shape = enum { object, value, enumeration };

pub const Class = struct {
    name: Name,

    /// Its own type, and the type of an array of it.
    type: ?*Type = null,
    element: ?*Class = null,
    array: ?*Class = null,
    namespace: Name = "",
    image: *Image,
    parent: ?*Class = null,
    outer: ?*Class = null,
    nested: []const *Class = &.{},
    fields: []const *Field = &.{},
    methods: []const *Method = &.{},
    shape: Shape = .object,
    size: i32 = 2 * @sizeOf(Word),
    base: ?*Type = null,
    statics: ?*anyopaque = null,
    vtable: ?*const anyopaque = null,

    /// Its static constructor has run.
    ready: bool = false,
};

pub const Object = extern struct { head: *const anyopaque, lock: Word = 0 };
pub const header = @sizeOf(Object);

pub const static = 0x10;
const virtual = 0x40;
pub const abstract = 0x400;
pub const literal = 0x40;

// Types

var void_type: Type = .{ .kind = 0x01, .name = "System.Void" };
var bool_type: Type = .{ .kind = 0x02, .class = &boolean, .name = "System.Boolean" };
var char_type: Type = .{ .kind = 0x03, .class = &char, .name = "System.Char" };
var int_type: Type = .{ .kind = 0x08, .class = &int32, .name = "System.Int32" };
var long_type: Type = .{ .kind = 0x0a, .class = &int64, .name = "System.Int64" };
var float_type: Type = .{ .kind = 0x0c, .class = &single, .name = "System.Single" };
var string_type: Type = .{ .kind = 0x0e, .class = &string, .name = "System.String" };
var object_type: Type = .{ .kind = 0x1c, .class = &object, .name = "System.Object" };
var player_type: Type = .{ .kind = 0x12, .class = &player, .name = "Game.Player" };
var players_type: Type = .{ .kind = 0x1d, .class = &players, .name = "Game.Player[]" };
var ints_type: Type = .{ .kind = 0x1d, .class = &ints, .name = "System.Int32[]" };
var strings_type: Type = .{ .kind = 0x1d, .class = &strings, .name = "System.String[]" };
var spots_type: Type = .{ .kind = 0x1d, .class = &spots, .name = "Game.Spot[]" };
var loot_type: Type = .{ .kind = 0x11, .class = &loot, .name = "Game.Loot" };
var order_type: Type = .{ .kind = 0x12, .class = &order, .name = "Game.Order" };
var kind_type: Type = .{ .kind = 0x11, .class = &kind, .name = "Game.Kind" };
var spot_type: Type = .{ .kind = 0x11, .class = &spot, .name = "Game.Spot" };

// mscorlib.dll

pub var corlib: Image = .{ .name = "mscorlib.dll", .classes = &.{ &module, &object, &string, &int32, &int64, &single, &double, &boolean, &exception, &runtime_type } };
var module: Class = .{ .name = "<Module>", .image = &corlib };
var object: Class = .{ .name = "Object", .namespace = "System", .image = &corlib };
/// Arrays of some of them.
var ints: Class = .{ .name = "Int32[]", .namespace = "System", .image = &corlib, .parent = &object, .element = &int32 };
var strings: Class = .{ .name = "String[]", .namespace = "System", .image = &corlib, .parent = &object, .element = &string };

pub var string: Class = .{ .type = &string_type, .array = &strings, .name = "String", .namespace = "System", .image = &corlib, .parent = &object };
var int32: Class = .{ .type = &int_type, .array = &ints, .name = "Int32", .namespace = "System", .image = &corlib, .parent = &object, .shape = .value, .size = header + 4 };
var single: Class = .{ .name = "Single", .namespace = "System", .image = &corlib, .parent = &object, .shape = .value, .size = header + 4 };
var int64: Class = .{ .type = &long_type, .name = "Int64", .namespace = "System", .image = &corlib, .parent = &object, .shape = .value, .size = header + 8 };
var double: Class = .{ .name = "Double", .namespace = "System", .image = &corlib, .parent = &object, .shape = .value, .size = header + 8 };
var boolean: Class = .{ .name = "Boolean", .namespace = "System", .image = &corlib, .parent = &object, .shape = .value, .size = header + 1 };
var char: Class = .{ .name = "Char", .namespace = "System", .image = &corlib, .parent = &object, .shape = .value, .size = header + 2 };
/// What a `System.Type` is.
var runtime_type: Class = .{ .name = "RuntimeType", .namespace = "System", .image = &corlib, .parent = &object };
var exception: Class = .{ .name = "Exception", .namespace = "System", .image = &corlib, .parent = &object, .size = @sizeOf(Exception), .methods = &.{&get_message} };
var get_message: Method = .{ .name = "get_Message", .class = &exception, .flags = virtual, .gives = &string_type, .run = struct {
    fn run(this: ?*anyopaque, _: [*]const ?*anyopaque, _: *?*Object) ?*Object {
        return @ptrCast(@as(*Exception, @ptrCast(@alignCast(this.?))).message);
    }
}.run };

const Exception = extern struct { head: Object, message: *String };
pub const String = extern struct { head: Object, length: i32 };

// Assembly-CSharp.dll

const Spot = extern struct { x: f32, y: f32 };

const Player = extern struct {
    head: Object,
    health: i32,
    speed: f32,
    name: ?*String,
    kind: i32,
    at: Spot,
    rivals: ?*Object = null,
};

const Statics = extern struct { count: i32, kills: i32, first: ?*Player };
var statics: Statics = .{ .count = 3, .kills = 7, .first = null };

pub var game: Image = .{ .name = "Assembly-CSharp.dll", .classes = &.{ &player, &stats, &boss, &kind, &spot, &loot, &order, &given, &thing, &time } };

var player: Class = .{
    .name = "Player",
    .namespace = "Game",
    .image = &game,
    .parent = &object,
    .size = @sizeOf(Player),
    .nested = &.{&stats},
    .type = &player_type,
    .array = &players,
    .statics = &statics,
    .fields = &.{ &player_count, &player_first, &player_most, &player_health, &player_speed, &player_name, &player_kind, &player_at, &player_rivals },
    .methods = &.{ &player_new, &player_spawn, &player_heal, &player_heal_by, &player_get_name, &player_fail, &player_move, &player_twice, &player_handle },
};
var player_count: Field = .{ .name = "count", .type = &int_type, .class = &player, .offset = @offsetOf(Statics, "count"), .flags = static };
var player_first: Field = .{ .name = "first", .type = &player_type, .class = &player, .offset = @offsetOf(Statics, "first"), .flags = static };
var player_most: Field = .{ .name = "Most", .type = &int_type, .class = &player, .offset = 0, .flags = static | literal, .value = 100 };
var player_health: Field = .{ .name = "health", .type = &int_type, .class = &player, .offset = @offsetOf(Player, "health") };
var player_speed: Field = .{ .name = "speed", .type = &float_type, .class = &player, .offset = @offsetOf(Player, "speed") };
var player_name: Field = .{ .name = "name", .type = &string_type, .class = &player, .offset = @offsetOf(Player, "name") };
var player_kind: Field = .{ .name = "kind", .type = &kind_type, .class = &player, .offset = @offsetOf(Player, "kind") };
var player_at: Field = .{ .name = "at", .type = &spot_type, .class = &player, .offset = @offsetOf(Player, "at") };

var player_rivals: Field = .{ .name = "rivals", .type = &players_type, .class = &player, .offset = @offsetOf(Player, "rivals") };

/// `Player[]`.
var spots: Class = .{ .name = "Spot[]", .namespace = "Game", .image = &game, .parent = &object, .element = &spot };
var players: Class = .{ .name = "Player[]", .namespace = "Game", .image = &game, .parent = &object, .element = &player };

var player_new: Method = .{ .name = ".ctor", .class = &player, .params = &.{&string_type}, .names = &.{"name"}, .run = struct {
    fn run(this: ?*anyopaque, args: [*]const ?*anyopaque, _: *?*Object) ?*Object {
        of(Player, this).name = @ptrCast(@alignCast(args[0]));
        return null;
    }
}.run };
var player_spawn: Method = .{ .name = "Spawn", .class = &player, .flags = static, .params = &.{&int_type}, .names = &.{"health"}, .gives = &player_type, .run = struct {
    fn run(_: ?*anyopaque, args: [*]const ?*anyopaque, _: *?*Object) ?*Object {
        const p = make(Player, &player);
        p.health = of(i32, args[0]).*;
        return &p.head;
    }
}.run };
/// A GC handle on it, the game's.
var player_handle: Method = .{ .name = "Handle", .class = &player, .flags = static, .params = &.{&player_type}, .names = &.{"of"}, .gives = &long_type, .run = struct {
    fn run(_: ?*anyopaque, args: [*]const ?*anyopaque, _: *?*Object) ?*Object {
        return boxed(i64, &int64, hold(of(Object, args[0]), true));
    }
}.run };
var player_heal: Method = .{
    .name = "Heal",
    .class = &player,
    .params = &.{&float_type},
    .names = &.{"amount"},
    .gives = &int_type,
    .code = &heal,
    .run = struct {
        fn run(this: ?*anyopaque, args: [*]const ?*anyopaque, _: *?*Object) ?*Object {
            // Through its code, so a hook on it's called
            const code: *const volatile *const fn (*Player, f32) callconv(.c) i32 = &heal_code;
            return boxed(i32, &int32, code.*(of(Player, this), of(f32, args[0]).*));
        }
    }.run,
};
var player_heal_by: Method = .{ .name = "Heal", .class = &player, .params = &.{ &int_type, &string_type }, .names = &.{ "amount", "by" }, .gives = &string_type, .run = struct {
    fn run(this: ?*anyopaque, args: [*]const ?*anyopaque, _: *?*Object) ?*Object {
        of(Player, this).health += of(i32, args[0]).*;
        return @ptrCast(@alignCast(args[1]));
    }
}.run };
var player_get_name: Method = .{ .name = "get_Name", .class = &player, .flags = virtual, .gives = &string_type, .run = struct {
    fn run(this: ?*anyopaque, _: [*]const ?*anyopaque, _: *?*Object) ?*Object {
        return @ptrCast(of(Player, this).name);
    }
}.run };
var player_fail: Method = .{ .name = "Fail", .class = &player, .run = struct {
    fn run(_: ?*anyopaque, _: [*]const ?*anyopaque, thrown: *?*Object) ?*Object {
        const e = make(Exception, &exception);
        e.message = text("out of mana");
        thrown.* = &e.head;
        return null;
    }
}.run };
var player_move: Method = .{ .name = "Move", .class = &player, .params = &.{&spot_type}, .names = &.{"to"}, .gives = &spot_type, .run = struct {
    fn run(this: ?*anyopaque, args: [*]const ?*anyopaque, _: *?*Object) ?*Object {
        const p = of(Player, this);
        defer p.at = of(Spot, args[0]).*;
        return boxed(Spot, &spot, p.at);
    }
}.run };
var player_twice: Method = .{ .name = "Twice", .class = &player, .flags = static, .params = &.{&player_type}, .names = &.{"of"}, .gives = &int_type, .run = struct {
    fn run(_: ?*anyopaque, args: [*]const ?*anyopaque, _: *?*Object) ?*Object {
        return boxed(i32, &int32, 2 * of(Player, args[0]).health);
    }
}.run };

var heal_code: *const fn (*Player, f32) callconv(.c) i32 = &heal;

fn heal(this: *Player, amount: f32) callconv(.c) i32 {
    this.health += @intFromFloat(amount);
    return this.health;
}

var stats: Class = .{ .name = "Stats", .image = &game, .parent = &object, .outer = &player, .statics = &statics, .fields = &.{&stats_kills} };
var stats_kills: Field = .{ .name = "kills", .type = &int_type, .class = &stats, .offset = @offsetOf(Statics, "kills"), .flags = static };

var boss: Class = .{ .name = "Boss", .namespace = "Game", .image = &game, .parent = &player, .size = @sizeOf(Player), .methods = &.{ &boss_new, &boss_get_name } };
var boss_new: Method = .{ .name = ".ctor", .class = &boss, .run = struct {
    fn run(this: ?*anyopaque, _: [*]const ?*anyopaque, _: *?*Object) ?*Object {
        of(Player, this).health = 1000;
        return null;
    }
}.run };
var boss_get_name: Method = .{ .name = "get_Name", .class = &boss, .flags = virtual, .gives = &string_type, .run = struct {
    fn run(_: ?*anyopaque, _: [*]const ?*anyopaque, _: *?*Object) ?*Object {
        return @ptrCast(text("the boss"));
    }
}.run };

var kind: Class = .{ .name = "Kind", .namespace = "Game", .image = &game, .parent = &object, .shape = .enumeration, .size = header + 4, .base = &int_type, .fields = &.{ &kind_walker, &kind_flyer } };
var kind_walker: Field = .{ .name = "Walker", .type = &kind_type, .class = &kind, .offset = 0, .flags = static | literal, .value = 1 };
var kind_flyer: Field = .{ .name = "Flyer", .type = &kind_type, .class = &kind, .offset = 0, .flags = static | literal, .value = 2 };

var spot: Class = .{ .type = &spot_type, .array = &spots, .name = "Spot", .namespace = "Game", .image = &game, .parent = &object, .shape = .value, .size = header + @sizeOf(Spot), .fields = &.{ &spot_x, &spot_y }, .methods = &.{&spot_sum} };
var spot_x: Field = .{ .name = "x", .type = &float_type, .class = &spot, .offset = header };
var spot_y: Field = .{ .name = "y", .type = &float_type, .class = &spot, .offset = header + 4 };
var spot_sum: Method = .{ .name = "Sum", .class = &spot, .gives = &float_type, .run = struct {
    fn run(this: ?*anyopaque, _: [*]const ?*anyopaque, _: *?*Object) ?*Object {
        const s = of(Spot, this);
        return boxed(f32, &single, s.x + s.y);
    }
}.run };

const Loot = extern struct { name: ?*String, kind: i32, to: Spot, counts: ?*Object };

/// A struct with objects in it.
var loot: Class = .{ .name = "Loot", .namespace = "Game", .image = &game, .parent = &object, .shape = .value, .size = header + @sizeOf(Loot), .fields = &.{ &loot_name, &loot_kind, &loot_to, &loot_counts } };
var loot_name: Field = .{ .name = "name", .type = &string_type, .class = &loot, .offset = header + @offsetOf(Loot, "name") };
var loot_kind: Field = .{ .name = "kind", .type = &kind_type, .class = &loot, .offset = header + @offsetOf(Loot, "kind") };
var loot_to: Field = .{ .name = "to", .type = &spot_type, .class = &loot, .offset = header + @offsetOf(Loot, "to") };
var loot_counts: Field = .{ .name = "counts", .type = &ints_type, .class = &loot, .offset = header + @offsetOf(Loot, "counts") };

const Order = extern struct { head: Object, amount: i32, note: ?*String };

/// An object with a constructor that takes nothing.
var order: Class = .{ .name = "Order", .namespace = "Game", .image = &game, .parent = &object, .size = @sizeOf(Order), .fields = &.{ &order_amount, &order_note }, .methods = &.{&order_new} };
var order_amount: Field = .{ .name = "amount", .type = &int_type, .class = &order, .offset = @offsetOf(Order, "amount") };
var order_note: Field = .{ .name = "note", .type = &string_type, .class = &order, .offset = @offsetOf(Order, "note") };
var order_new: Method = .{ .name = ".ctor", .class = &order, .run = struct {
    fn run(this: ?*anyopaque, _: [*]const ?*anyopaque, _: *?*Object) ?*Object {
        of(Order, this).amount = 5;
        return null;
    }
}.run };

/// Returns its arguments, for checking.
var given: Class = .{ .name = "Given", .namespace = "Game", .image = &game, .parent = &object, .methods = &.{ &given_total, &given_join, &given_last, &given_loot, &given_order, &given_any, &given_letter } };
var given_total: Method = .{ .name = "Total", .class = &given, .flags = static, .params = &.{&ints_type}, .names = &.{"counts"}, .gives = &int_type, .run = struct {
    fn run(_: ?*anyopaque, args: [*]const ?*anyopaque, _: *?*Object) ?*Object {
        return boxed(i32, &int32, total(args[0]));
    }
}.run };
var given_join: Method = .{ .name = "Join", .class = &given, .flags = static, .params = &.{&strings_type}, .names = &.{"words"}, .gives = &string_type, .run = struct {
    fn run(_: ?*anyopaque, args: [*]const ?*anyopaque, _: *?*Object) ?*Object {
        var buf: [128]u8 = undefined;
        var out: std.Io.Writer = .fixed(&buf);
        for (itemsOf(?*String, args[0]), 0..) |s, i| out.print("{s}{s}", .{ if (i > 0) " " else "", said(s) }) catch unreachable;
        return @ptrCast(text(out.buffered()));
    }
}.run };
var given_last: Method = .{ .name = "Last", .class = &given, .flags = static, .params = &.{&spots_type}, .names = &.{"spots"}, .gives = &float_type, .run = struct {
    fn run(_: ?*anyopaque, args: [*]const ?*anyopaque, _: *?*Object) ?*Object {
        const all = itemsOf(Spot, args[0]);
        return boxed(f32, &single, all[all.len - 1].y);
    }
}.run };
var given_loot: Method = .{ .name = "Loot", .class = &given, .flags = static, .params = &.{&loot_type}, .names = &.{"loot"}, .gives = &string_type, .run = struct {
    fn run(_: ?*anyopaque, args: [*]const ?*anyopaque, _: *?*Object) ?*Object {
        const l = of(Loot, args[0]);
        var buf: [128]u8 = undefined;
        return @ptrCast(text(std.fmt.bufPrint(&buf, "{s} {d} {d} {d}", .{ said(l.name), l.kind, l.to.y, if (l.counts) |c| total(c) else -1 }) catch unreachable));
    }
}.run };
var given_order: Method = .{ .name = "Order", .class = &given, .flags = static, .params = &.{&order_type}, .names = &.{"order"}, .gives = &string_type, .run = struct {
    fn run(_: ?*anyopaque, args: [*]const ?*anyopaque, _: *?*Object) ?*Object {
        const o = of(Order, args[0]);
        var buf: [128]u8 = undefined;
        return @ptrCast(text(std.fmt.bufPrint(&buf, "{d} {s}", .{ o.amount, said(o.note) }) catch unreachable));
    }
}.run };
var given_any: Method = .{ .name = "Any", .class = &given, .flags = static, .params = &.{&object_type}, .names = &.{"any"}, .gives = &string_type, .run = struct {
    fn run(_: ?*anyopaque, args: [*]const ?*anyopaque, _: *?*Object) ?*Object {
        const o: *Object = @ptrCast(@alignCast(args[0] orelse return @ptrCast(text("null"))));
        return @ptrCast(text(std.mem.span(@import("root").classOf(o).name)));
    }
}.run };
var given_letter: Method = .{ .name = "Letter", .class = &given, .flags = static, .params = &.{&char_type}, .names = &.{"letter"}, .gives = &int_type, .run = struct {
    fn run(_: ?*anyopaque, args: [*]const ?*anyopaque, _: *?*Object) ?*Object {
        return boxed(i32, &int32, of(u16, args[0]).*);
    }
}.run };

const Array = extern struct { head: Object, bounds: ?*anyopaque = null, length: Word };

fn itemsOf(comptime T: type, array: ?*anyopaque) []T {
    const a = of(Array, array);
    return @as([*]T, @ptrCast(@alignCast(@as([*]u8, @ptrCast(a)) + @sizeOf(Array))))[0..a.length];
}

fn total(array: ?*anyopaque) i32 {
    var sum: i32 = 0;
    for (itemsOf(i32, array)) |n| sum += n;
    return sum;
}

/// ASCII, which all of it is.
fn said(s: ?*String) []const u8 {
    const from = s orelse return "null";
    const out = std.heap.page_allocator.alloc(u8, @intCast(from.length)) catch unreachable;
    for (out, chars(from)) |*to, c| to.* = @intCast(c);
    return out;
}

var thing: Class = .{ .name = "Thing", .namespace = "Game", .image = &game, .parent = &object, .methods = &.{&thing_think} };
var thing_think: Method = .{ .name = "Think", .class = &thing, .flags = virtual | abstract };

var time: Class = .{ .name = "Time", .namespace = "UnityEngine", .image = &game, .parent = &object, .methods = &.{ &get_delta_time, &set_layer, &get_frame_count } };
pub var get_delta_time: Method = .{ .name = "get_deltaTime", .class = &time, .flags = static, .internal = true, .gives = &float_type, .code = &deltaTime };

pub var set_layer: Method = .{ .name = "setLayer", .class = &time, .flags = static, .internal = true, .params = &.{ &int_type, &float_type }, .names = &.{ "layer", "scale" }, .code = &setLayer };

fn setLayer(_: i32, _: f32) callconv(.c) void {}

pub var get_frame_count: Method = .{ .name = "get_frameCount", .class = &time, .flags = static, .internal = true, .gives = &int_type, .code = &frameCount };

fn frameCount() callconv(.c) usize {
    return 12;
}

fn deltaTime() callconv(.c) f32 {
    return 0.25;
}

// Objects, never freed

pub fn of(comptime T: type, p: ?*anyopaque) *T {
    return @ptrCast(@alignCast(p.?));
}

pub fn room(c: *Class, size: usize) *Object {
    const bytes = std.heap.page_allocator.alignedAlloc(u8, .@"16", size) catch unreachable;
    @memset(bytes, 0);
    const o: *Object = @ptrCast(bytes.ptr);
    o.* = .{ .head = @import("root").headOf(c) };
    return o;
}

fn make(comptime T: type, c: *Class) *T {
    return @ptrCast(@alignCast(room(c, @sizeOf(T))));
}

/// Of `n` `c`s.
pub fn arrayOf(c: *Class, n: usize) *Object {
    known();
    const o = room(c.array.?, @sizeOf(Array) + n * sizeIn(c));
    of(Array, o).length = n;
    return o;
}

pub fn sizeIn(c: *Class) usize {
    return if (c.shape == .object) @sizeOf(Word) else @intCast(c.size - header);
}

fn boxed(comptime T: type, c: *Class, value: T) *Object {
    const o = room(c, header + @sizeOf(T));
    of(T, unbox(o)).* = value;
    return o;
}

pub fn text(x: []const u8) *String {
    const s: *String = @ptrCast(room(&string, @sizeOf(String) + 2 * x.len + 2));
    s.length = @intCast(std.unicode.wtf8ToWtf16Le(chars(s)[0..x.len], x) catch unreachable);
    return s;
}

/// Its `System.Type`, a new one each time.
pub fn typeObject(_: *Type) *Object {
    known();
    return room(&runtime_type, header);
}

pub fn unbox(o: *Object) *anyopaque {
    return @as([*]u8, @ptrCast(o)) + header;
}

// What runtimes do

pub threadlocal var here: bool = false;

/// Registered threads and held objects that aren't released yet, for tests to check.
export var fake_threads: i32 = 0;
export var fake_held: i32 = 0;

pub fn known() void {
    if (!here) @panic("a thread it doesn't know called it");
}

pub fn attach() void {
    if (here) @panic("it's told of twice");
    here = true;
    _ = @atomicRmw(i32, &fake_threads, .Add, 1, .monotonic);
}

pub fn detach() void {
    known();
    here = false;
    _ = @atomicRmw(i32, &fake_threads, .Sub, 1, .monotonic);
}

/// Adds a few players, so there's something to look at.
export fn fake_start() void {
    here = true;
    defer here = false;
    const Players = extern struct { head: Object, bounds: ?*anyopaque, length: Word, items: [2]?*Player };
    const names = [_][]const u8{ "Robin", "Ash", "Sam" };
    var all: [names.len]*Player = undefined;
    for (&all, names, 0..) |*p, name, i| {
        p.* = make(Player, &player);
        p.*.health = 100 - @as(i32, @intCast(i)) * 27;
        p.*.speed = 4.5;
        p.*.name = text(name);
        p.*.kind = if (i == 1) 2 else 1;
        p.*.at = .{ .x = 12.5, .y = @floatFromInt(i) };
    }
    const rivals = make(Players, &players);
    rivals.length = 2;
    rivals.items = .{ all[1], all[2] };
    all[0].rivals = &rivals.head;
    statics.first = all[0];
}

/// Null if it doesn't exist.
pub fn classNamed(x: *Image, namespace: Name, name: Name) ?*Class {
    known();
    for (x.classes) |c| if (c.outer == null and same(c.namespace, namespace) and same(c.name, name)) return c;
    return null;
}

pub fn same(a: Name, b: Name) bool {
    return std.mem.eql(u8, std.mem.span(a), std.mem.span(b));
}

/// The next of `all`, counted in `iter`.
pub fn next(comptime T: type, all: []const *T, iter: *usize) ?*T {
    known();
    if (iter.* == all.len) return null;
    defer iter.* += 1;
    return all[iter.*];
}

pub fn isAssignable(to: *Class, c: *Class) bool {
    var at: ?*Class = c;
    while (at) |x| : (at = x.parent) if (x == to) return true;
    return false;
}

/// Where a static is, or a const's value.
pub fn staticBytes(f: *Field) []const u8 {
    known();
    return if (f.flags & literal != 0) std.mem.asBytes(&f.value) else bytesOf(f.class.statics.?, f);
}

pub fn bytesOf(base: *anyopaque, f: *Field) []u8 {
    const size: usize = if (f.type.class.?.shape != .object) @intCast(f.type.class.?.size - header) else @sizeOf(Word);
    return (@as([*]u8, @ptrCast(base)) + f.offset)[0..size];
}

/// A value's given by where it is, an object as itself.
pub fn put(to: []u8, f: *Field, value: ?[*]u8) void {
    const at: [*]const u8 = if (f.type.class.?.shape != .object) value.? else @ptrCast(&value);
    @memcpy(to, at[0..to.len]);
}

/// `c`'s override of `m`.
pub fn overrideOf(c: *Class, m: *Method) ?*Method {
    known();
    var at: ?*Class = c;
    while (at) |x| : (at = x.parent) for (x.methods) |o| if (same(o.name, m.name)) return o;
    return null;
}

pub fn chars(s: *String) [*]u16 {
    return @ptrCast(@alignCast(@as([*]u8, @ptrCast(s)) + @offsetOf(String, "length") + 4));
}

pub fn invoke(m: *Method, this: ?*anyopaque, args: [*]const ?*anyopaque, thrown: ?*?*Object) ?*Object {
    known();
    var e: ?*Object = null;
    const result = m.run.?(this, args, &e);
    if (thrown) |t| t.* = e;
    return if (e == null) result else null;
}

var held: [64]?*Object = @splat(null);

/// A handle on `o`, from 1, or 0 if full.
pub fn hold(o: *Object, pinned: bool) u32 {
    known();
    if (!pinned) @panic("it isn't pinned");
    for (&held, 1..) |*h, i| if (@cmpxchgStrong(?*Object, h, null, o, .acq_rel, .monotonic) == null) {
        _ = @atomicRmw(i32, &fake_held, .Add, 1, .monotonic);
        return @intCast(i);
    };
    return 0;
}

pub fn heldBy(h: usize) ?*Object {
    return @atomicLoad(?*Object, &held[h - 1], .acquire);
}

pub fn letGo(h: usize) void {
    known();
    @atomicStore(?*Object, &held[h - 1], null, .release);
    _ = @atomicRmw(i32, &fake_held, .Sub, 1, .monotonic);
}
