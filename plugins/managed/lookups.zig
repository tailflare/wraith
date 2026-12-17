//! Classes and members by name, over any backend's functions. `b` is a `*const Mono` or another's.

const std = @import("std");
const t = @import("types.zig");

const Allocator = std.mem.Allocator;

/// A member, as written in a location.
pub const Member = struct {
    class: []const u8,
    name: []const u8,

    /// The contents of its brackets, if it has any.
    params: ?[]const u8,

    /// `Class::name`, the native function of an `extern` method.
    internal: bool,

    /// Null if it isn't one.
    pub fn parse(text: []const u8) ?Member {
        const colon = std.mem.indexOfScalar(u8, text, ':') orelse return null;
        const internal = std.mem.startsWith(u8, text[colon..], "::");
        var name = text[colon + @as(usize, if (internal) 2 else 1) ..];
        var params: ?[]const u8 = null;
        if (std.mem.indexOfScalar(u8, name, '(')) |open| {
            if (name[name.len - 1] != ')') return null;
            params = name[open + 1 .. name.len - 1];
            name = name[0..open];
        }
        if (colon == 0 or name.len == 0) return null;
        return .{ .class = text[0..colon], .name = name, .params = params, .internal = internal };
    }
};

/// Like `Game.Player`, or `Game.Player.Stats` for a nested one.
pub fn fullName(b: anytype, a: Allocator, c: *t.Class) error{OutOfMemory}![]const u8 {
    var chain: [16]*t.Class = undefined;
    var n: usize = 0;
    var here: ?*t.Class = c;
    while (here) |x| : (here = b.classOuter(x)) {
        if (n == chain.len) break;
        chain[n] = x;
        n += 1;
    }
    var out: std.ArrayList(u8) = .empty;
    const namespace = b.classNamespace(chain[n - 1]);
    if (namespace.len > 0) try out.print(a, "{s}.", .{namespace});
    while (n > 0) {
        n -= 1;
        try out.appendSlice(a, b.className(chain[n]));
        if (n > 0) try out.append(a, '.');
    }
    return out.items;
}

fn bare(name: []const u8) []const u8 {
    return if (std.ascii.endsWithIgnoreCase(name, ".dll")) name[0 .. name.len - 4] else name;
}

/// The image called `name`, like `Assembly-CSharp`, `.dll` or not.
pub fn findImage(b: anytype, a: Allocator, name: []const u8) error{OutOfMemory}!?*t.Image {
    for (try b.assemblies(a)) |x| {
        const image = b.assemblyImage(x) orelse continue;
        if (std.ascii.eqlIgnoreCase(bare(b.imageName(image)), bare(name))) return image;
    }
    return null;
}

/// Finds a class like `Game.Player` or `Game.Player.Stats` in the first image that has it. Tries the longest namespace first, then nested classes.
pub fn findClass(b: anytype, a: Allocator, name: []const u8) error{OutOfMemory}!?*t.Class {
    const all = try b.assemblies(a);
    var namespace: []const u8 = if (std.mem.lastIndexOfScalar(u8, name, '.')) |dot| name[0..dot] else "";
    while (true) {
        var parts = std.mem.splitScalar(u8, if (namespace.len > 0) name[namespace.len + 1 ..] else name, '.');
        const namespace_z = try a.dupeSentinel(u8, namespace, 0);
        const outer_z = try a.dupeSentinel(u8, parts.first(), 0);
        const rest = parts.rest();
        if (outer_z.len > 0) for (all) |x| {
            const outer = b.classFromName(b.assemblyImage(x) orelse continue, namespace_z, outer_z) orelse continue;
            if (nested(b, outer, rest)) |c| return c;
        };
        if (namespace.len == 0) return null;
        namespace = if (std.mem.lastIndexOfScalar(u8, namespace, '.')) |dot| namespace[0..dot] else "";
    }
}

/// The class at `path` in `outer`, itself if it's empty.
fn nested(b: anytype, outer: *t.Class, path: []const u8) ?*t.Class {
    if (path.len == 0) return outer;
    var here = outer;
    var parts = std.mem.splitScalar(u8, path, '.');
    while (parts.next()) |part| {
        var iter: ?*anyopaque = null;
        here = while (b.nextNested(here, &iter)) |c| {
            if (std.mem.eql(u8, b.className(c), part)) break c;
        } else return null;
    }
    return here;
}

pub fn isStatic(b: anytype, f: *t.Field) bool {
    return b.fieldFlags(f) & t.field_static != 0;
}

pub fn isLiteral(b: anytype, f: *t.Field) bool {
    return b.fieldFlags(f) & t.field_literal != 0;
}

/// A field of `c`'s or one it inherits, its own first so one hiding a base's wins.
pub fn findField(b: anytype, c: *t.Class, name: []const u8) ?*t.Field {
    var here: ?*t.Class = c;
    while (here) |class| : (here = b.classParent(class)) {
        var iter: ?*anyopaque = null;
        while (b.nextField(class, &iter)) |f| if (std.mem.eql(u8, b.fieldName(f), name)) return f;
    }
    return null;
}

/// Every method called `name`, a class's own before its base's.
pub fn Methods(comptime B: type) type {
    return struct {
        b: B,
        class: ?*t.Class,
        name: []const u8,
        iter: ?*anyopaque = null,

        pub fn next(m: *@This()) ?*t.Method {
            while (m.class) |c| {
                while (m.b.nextMethod(c, &m.iter)) |method| if (std.mem.eql(u8, m.b.methodName(method), m.name)) return method;
                m.iter = null;
                // Its bases' constructors don't make one
                m.class = if (std.mem.eql(u8, m.name, ".ctor")) null else m.b.classParent(c);
            }
            return null;
        }
    };
}

pub fn methods(b: anytype, class: *t.Class, name: []const u8) Methods(@TypeOf(b)) {
    return .{ .b = b, .class = class, .name = name };
}

/// Whether it takes `params`, like `System.Int32, System.String`. Anything if it's null.
pub fn takes(b: anytype, a: Allocator, method: *t.Method, params: ?[]const u8) error{OutOfMemory}!bool {
    var types: Types = .{ .text = params orelse return true };
    for (0..b.paramCount(method)) |i| {
        const wanted = types.next() orelse return false;
        if (!sameType(wanted, try b.typeName(a, b.paramType(method, @intCast(i))))) return false;
    }
    return types.next() == null;
}

/// Each of `A, B<C, D>`.
const Types = struct {
    text: []const u8,

    fn next(x: *Types) ?[]const u8 {
        x.text = std.mem.trimStart(u8, x.text, " ");
        if (x.text.len == 0) return null;
        var depth: usize = 0;
        const end = for (x.text, 0..) |ch, i| switch (ch) {
            '<', '[' => depth += 1,
            '>', ']' => depth -|= 1,
            ',' => if (depth == 0) break i,
            else => {},
        } else x.text.len;
        defer x.text = x.text[@min(end + 1, x.text.len)..];
        return x.text[0..end];
    }
};

/// Whatever's between their parts, as runtimes differ on spaces and on what a class in another has.
fn sameType(a: []const u8, b: []const u8) bool {
    var i: usize = 0;
    var j: usize = 0;
    while (true) {
        while (i < a.len and a[i] == ' ') i += 1;
        while (j < b.len and b[j] == ' ') j += 1;
        if (i == a.len or j == b.len) return i == a.len and j == b.len;
        if (dotted(a[i]) != dotted(b[j])) return false;
        i += 1;
        j += 1;
    }
}

fn dotted(ch: u8) u8 {
    return if (ch == '/' or ch == '+') '.' else ch;
}

test "members as location text has them" {
    const plain = Member.parse("Game.Player:Heal").?;
    try std.testing.expectEqualStrings("Game.Player", plain.class);
    try std.testing.expectEqualStrings("Heal", plain.name);
    try std.testing.expectEqual(null, plain.params);
    const one = Member.parse("Game.Player:.ctor(System.Int32)").?;
    try std.testing.expectEqualStrings(".ctor", one.name);
    try std.testing.expectEqualStrings("System.Int32", one.params.?);
    const internal = Member.parse("UnityEngine.Time::get_deltaTime").?;
    try std.testing.expect(internal.internal);
    try std.testing.expectEqualStrings("get_deltaTime", internal.name);
    for ([_][]const u8{ "Game.Player", ":Heal", "Player:", "Player:Heal(x" }) |bad| try std.testing.expectEqual(null, Member.parse(bad));
}

test "types are the same however they're written" {
    var types: Types = .{ .text = "System.Int32, Dictionary<A,B>, C[,]" };
    try std.testing.expectEqualStrings("System.Int32", types.next().?);
    try std.testing.expect(sameType("Dictionary<A, B>", types.next().?));
    try std.testing.expectEqualStrings("C[,]", types.next().?);
    try std.testing.expectEqual(null, types.next());
    try std.testing.expect(sameType("Game.Player.Stats", "Game.Player/Stats"));
    try std.testing.expect(!sameType("Game.Player", "Game.Players"));
}

test "image names match with or without .dll" {
    try std.testing.expectEqualStrings("Assembly-CSharp", bare("Assembly-CSharp.dll"));
    try std.testing.expectEqualStrings("Assembly-CSharp", bare("Assembly-CSharp"));
}
