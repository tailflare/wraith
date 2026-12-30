//! A unit from an embedded `.skb`, for reading types at run time.

const std = @import("std");
const lang = @import("skry_lang");
const dyn = @import("skry_dyn");
const sources = @import("sources");

const Unit = @This();

/// Null for one from `other`.
arena: ?std.heap.ArenaAllocator,

unit: lang.Unit,

/// Each of `skbs` as a unit, read once.
all: []const *const lang.Unit,

/// This platform's.
variant: usize,

/// The `.skb` of the API and Wraith's conversations, each after those it uses.
pub const skbs = sources.skbs;

/// The API's libraries, which every plugin uses.
pub const names = [_][]const u8{ "SkryRt", "Wraith.Math", "Wraith.Gpu", "Wraith.Ui", "Wraith" };

/// The API's `.skb`, as plugins built with it have it in their `deps`.
pub const wraith_skb = sources.wraith_skb;

pub const Error = error{ OutOfMemory, Unsupported };

/// The API's.
pub fn init(gpa: std.mem.Allocator) Error!Unit {
    return of(gpa, "Wraith");
}

/// Library `name`'s, one of `skbs`.
pub fn of(gpa: std.mem.Allocator, name: []const u8) Error!Unit {
    var arena: std.heap.ArenaAllocator = .init(gpa);
    errdefer arena.deinit();
    const a = arena.allocator();
    const all = try read(a, gpa);
    var u = try named(all, name);
    u.arena = arena;
    return u;
}

/// Library `name`'s, read with `u`, which has to outlast it.
pub fn other(u: *const Unit, name: []const u8) error{Unsupported}!Unit {
    return named(u.all, name);
}

fn named(all: []const *const lang.Unit, name: []const u8) error{Unsupported}!Unit {
    const unit = for (skbs, all) |l, u| {
        if (std.mem.eql(u8, l.name, name)) break u.*;
    } else unreachable;
    const variant = unit.variant(dyn.platform orelse return error.Unsupported, &.{}) orelse return error.Unsupported;
    return .{ .arena = null, .unit = unit, .all = all, .variant = variant };
}

/// Each of `skbs` as a unit, in `a`, an arena. What's only for reading is `temp`'s.
pub fn read(a: std.mem.Allocator, temp: std.mem.Allocator) error{OutOfMemory}![]const *const lang.Unit {
    var problem: []const u8 = "";
    return lang.skb.readAll(a, temp, &skbs, &problem) catch |err| switch (err) {
        error.OutOfMemory => error.OutOfMemory,
        // The build made them
        else => std.debug.panic("an embedded .skb can't be read: {s}", .{problem}),
    };
}

/// The API's libraries as units, for checking what uses them.
pub fn libraries(u: *const Unit, a: std.mem.Allocator) error{OutOfMemory}![]const lang.CheckLibrary {
    return librariesOf(a, u.all);
}

/// The API's libraries of `all`, from `read`.
pub fn librariesOf(a: std.mem.Allocator, all: []const *const lang.Unit) error{OutOfMemory}![]const lang.CheckLibrary {
    const out = try a.alloc(lang.CheckLibrary, names.len);
    for (names, out) |name, *o| o.* = .{ .name = name, .unit = for (skbs, all) |l, x| {
        if (std.mem.eql(u8, l.name, name)) break x;
    } else unreachable };
    return out;
}

/// `file` checked with the API, in `a`.
pub fn check(u: *const Unit, a: std.mem.Allocator, file: lang.CheckInput, diagnostics: *std.ArrayList(lang.CheckDiagnostic)) error{ OutOfMemory, CheckFailed }!lang.Unit {
    return lang.check(a, &.{file}, .{ .libraries = try u.libraries(a) }, diagnostics);
}

pub fn deinit(u: *Unit) void {
    if (u.arena) |*arena| arena.deinit();
}

/// Declaration `name`, which the unit has.
pub fn decl(u: *const Unit, name: []const u8) lang.Unit.DeclId {
    return u.unit.find(name).?;
}

/// The type declared as `name`.
pub fn typeOf(u: *const Unit, name: []const u8) lang.Unit.TypeId {
    return u.unit.decl(u.decl(name)).type.?;
}

/// Copies the value at `x`, of the type `name`, and everything it points to, into `a`.
pub fn copyOf(u: *const Unit, name: []const u8, x: anytype, a: std.mem.Allocator) dyn.copy.Error!dyn.copy.Copy {
    return dyn.copy.copy(a, .at(&u.unit, u.variant, u.typeOf(name), @ptrCast(@constCast(x))), .{});
}

/// As `copyOf`, each of `list`. All of it's `a`'s, for an arena.
pub fn copiesOf(u: *const Unit, name: []const u8, comptime T: type, list: []const T, a: std.mem.Allocator) dyn.copy.Error![]T {
    const out = try a.alloc(T, list.len);
    for (list, out) |*i, *o| {
        const copy = try u.copyOf(name, i, a);
        o.* = @as(*const T, @ptrCast(@alignCast(copy.value.ptr))).*;
    }
    return out;
}

const tests = struct {
    test "the API's traits are there" {
        var api = try init(std.testing.allocator);
        defer api.deinit();
        try std.testing.expect(api.unit.decl(api.decl("Wraith.PluginMain")).kind == .trait);
    }
};

test {
    _ = tests;
}
