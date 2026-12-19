//! A checked Skry unit for this platform, from embedded `.skry`: Wraith's API, or others on top of it. For reading types at run time.

const std = @import("std");
const lang = @import("skry_lang");
const dyn = @import("skry_dyn");
const sources = @import("sources");

const Unit = @This();

arena: std.heap.ArenaAllocator,
unit: lang.Unit,

/// This platform's.
variant: usize,

/// Wraith's API and Skry's runtime, which it uses.
pub const libraries = [_]lang.library.Given{ sources.SkryRt, sources.Math, sources.Gpu, sources.Ui, sources.Wraith };

pub const Error = error{ OutOfMemory, Unsupported };

/// The API's.
pub fn init(gpa: std.mem.Allocator) Error!Unit {
    return of(gpa, &libraries);
}

/// The unit of `given`, which are parsed and checked, each after its dependencies.
pub fn of(gpa: std.mem.Allocator, given: []const lang.library.Given) Error!Unit {
    var arena: std.heap.ArenaAllocator = .init(gpa);
    errdefer arena.deinit();
    const a = arena.allocator();
    var diagnostics: std.ArrayList(lang.CheckDiagnostic) = .empty;
    const unit = check(a, given, null, &diagnostics) catch |err| switch (err) {
        error.OutOfMemory => return error.OutOfMemory,
        // The build checked them already
        error.CheckFailed => unreachable,
    };
    const variant = unit.variant(dyn.platform orelse return error.Unsupported, &.{}) orelse return error.Unsupported;
    return .{ .arena = arena, .unit = unit, .variant = variant };
}

/// The unit for `given`, with `file` added as its first file if there's one. Allocated in `a`.
pub fn check(a: std.mem.Allocator, given: []const lang.library.Given, file: ?lang.CheckInput, diagnostics: *std.ArrayList(lang.CheckDiagnostic)) error{ OutOfMemory, CheckFailed }!lang.Unit {
    const names = try a.alloc([]const u8, given.len);
    var inputs: std.ArrayList(lang.CheckInput) = .empty;
    if (file) |f| try inputs.append(a, f);
    for (given, names, 0..) |g, *name, i| {
        name.* = g.name;
        for (g.files.?.inputs) |in| try inputs.append(a, .{ .path = in.path, .source = in.source, .library = @intCast(i) });
    }
    return lang.check(a, inputs.items, .{ .libraries = names }, diagnostics);
}

pub fn deinit(u: *Unit) void {
    u.arena.deinit();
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

test "the API's traits are there" {
    var api = try init(std.testing.allocator);
    defer api.deinit();
    try std.testing.expect(api.unit.decl(api.decl("Wraith.PluginMain")).kind == .trait);
}
