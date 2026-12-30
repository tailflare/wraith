//! Completions for Wraith's objects and the game's code, from types alone, so nothing runs.

const std = @import("std");
const lang = @import("skry_lang");
const script = @import("root.zig");
const sdk = @import("sdk.zig");

const Allocator = std.mem.Allocator;
const Unit = lang.Unit;
const DeclId = Unit.DeclId;

pub fn Names(comptime S: type, comptime L: type) type {
    return struct {
        /// What a script's value is, when it's one of these.
        pub const Known = union(enum) {
            /// An object of a trait.
            trait: DeclId,

            space: []const u8,

            /// A struct or trait itself.
            type: DeclId,

            /// Memory viewed as a struct.
            view: DeclId,
        };

        pub const Name = struct {
            name: []const u8,
            kind: enum { function, static, constant, @"struct", trait, namespace, field },
        };

        /// What `key` is in `of`. Null if its type doesn't say, like a function's.
        pub fn into(cx: *S.Call, of: Known, key: []const u8) error{OutOfMemory}!?Known {
            const core = cx.core;
            const u = core.unit;
            switch (of) {
                .trait => return null,
                .view => |d| return typed(core, for (try fieldsOf(cx.scratch, core, d)) |f| {
                    if (std.mem.eql(u8, f.name, key)) break f.type;
                } else return null),
                .space, .type => {},
            }
            const full = try std.fmt.allocPrint(cx.scratch, "{s}.{s}", .{ spaceOf(core, of), key });
            if (core.names.get(full)) |d| switch (u.decl(d).kind) {
                .static => |s| return typed(core, s.type),
                .function, .constant => return null,
                .alias => |t| switch (u.resolved(t)) {
                    .decl => |to| if (core.isType(to)) return .{ .type = to },
                    else => {},
                },
                else => if (core.isType(d)) return .{ .type = d },
            };
            return if (core.spaces.getKey(full)) |same| .{ .space = same } else null;
        }

        /// A value of type `t`.
        fn typed(core: *const S.Core, t: Unit.TypeId) ?Known {
            const u = core.unit;
            return switch (u.resolved(t)) {
                .optional => |child| typed(core, child),
                .pointer => |p| switch (u.resolved(p.child)) {
                    .decl => |d| if (core.isViewed(d)) .{ .view = d } else null,
                    else => null,
                },
                .decl => |d| if (core.isLaidOut(d)) .{ .view = d } else if (u.decl(d).kind == .trait) .{ .trait = d } else null,
                else => null,
            };
        }

        fn spaceOf(core: *const S.Core, of: Known) []const u8 {
            return switch (of) {
                .space => |name| name,
                inline else => |d| core.unit.decl(d).name,
            };
        }

        /// Every name in `of`, in `cx`'s scratch memory. Fields in layout order, then the rest.
        pub fn all(cx: *S.Call, of: Known) error{OutOfMemory}![]const Name {
            const core = cx.core;
            const a = cx.scratch;
            var out: std.ArrayList(Name) = .empty;
            switch (of) {
                .view => |d| {
                    for (try fieldsOf(a, core, d)) |f| try out.append(a, .{ .name = f.name, .kind = .field });
                    return out.items;
                },
                .trait => |d| for (try script.methodsOf(a, core.unit, d, core.variant)) |m| {
                    if (L.methodName(core, m)) |name| try out.append(a, .{ .name = name, .kind = .function });
                },
                .space, .type => {
                    const space = spaceOf(core, of);
                    var decls = core.names.iterator();
                    while (decls.next()) |e| {
                        const name = within(space, e.key_ptr.*) orelse continue;
                        try out.append(a, .{ .name = name, .kind = kindOf(core, e.value_ptr.*) orelse continue });
                    }
                    var spaces = core.spaces.keyIterator();
                    while (spaces.next()) |n| {
                        const name = within(space, n.*) orelse continue;
                        // A type's namespace is the type
                        const same = core.names.get(n.*);
                        if (same != null and kindOf(core, same.?) != null) continue;
                        try out.append(a, .{ .name = name, .kind = .namespace });
                    }
                    if (of == .type) try addInherited(a, core, of.type, &out);
                    if (of == .type and core.isViewed(of.type)) try out.append(a, .{ .name = "at", .kind = .function });
                },
            }
            std.mem.sort(Name, out.items, {}, inOrder);
            return out.items;
        }

        /// The functions of `d`'s bases, without those it has its own of.
        fn addInherited(a: Allocator, core: *const S.Core, d: DeclId, out: *std.ArrayList(Name)) error{OutOfMemory}!void {
            const u = core.unit;
            var at = u.baseOf(d);
            while (at) |t| : (at = u.baseOf(t)) for (u.decls, 0..) |x, i| {
                const m: DeclId = @fromBackingInt(@intCast(i));
                if (x.owner == null or x.owner.? != t or !u.isMember(m) or sdk.isOfField(u, m)) continue;
                const name = within(u.decl(t).name, x.name) orelse continue;
                for (out.items) |had| {
                    if (std.mem.eql(u8, had.name, name)) break;
                } else try out.append(a, .{ .name = name, .kind = .function });
            };
        }

        fn kindOf(core: *const S.Core, d: DeclId) ?@FieldType(Name, "kind") {
            const u = core.unit;
            if (sdk.isOfField(u, d)) return null;
            return switch (u.decl(d).kind) {
                .function => .function,
                .static => .static,
                .constant => .constant,
                .alias => |t| switch (u.resolved(t)) {
                    .decl => |to| kindOf(core, to),
                    else => null,
                },
                else => if (!core.isType(d)) null else if (u.decl(d).kind == .trait) .trait else .@"struct",
            };
        }

        const Field = struct { name: []const u8, type: Unit.TypeId };

        /// The fields of `d`, after its bases'.
        fn fieldsOf(a: Allocator, core: *const S.Core, d: DeclId) error{OutOfMemory}![]const Field {
            var out: std.ArrayList(Field) = .empty;
            try addFields(a, core, d, &out);
            return out.items;
        }

        fn addFields(a: Allocator, core: *const S.Core, d: DeclId, out: *std.ArrayList(Field)) error{OutOfMemory}!void {
            const x = core.unit.decl(d);
            const c = switch (x.kind) {
                .@"struct", .@"union" => |c| c,
                .@"opaque" => {
                    for (try sdk.fieldsOfOpaque(a, core.unit, d)) |f| try out.append(a, .{ .name = f.name, .type = f.type });
                    return;
                },
                else => return,
            };
            if (x.kind == .@"struct") if (c.base) |b| try addFields(a, core, core.unit.resolved(b).decl, out);
            for (x.layout[core.variant].?.fields) |p| {
                const f = c.fields[p.field];
                if (f.only.contains(core.variant)) try out.append(a, .{ .name = f.name, .type = f.type orelse continue });
            }
        }

        fn inOrder(_: void, x: Name, y: Name) bool {
            return std.mem.lessThan(u8, x.name, y.name);
        }
    };
}

/// `full`'s last name, if it's right in `space`.
fn within(space: []const u8, full: []const u8) ?[]const u8 {
    if (full.len <= space.len + 1 or full[space.len] != '.' or !std.mem.startsWith(u8, full, space)) return null;
    const name = full[space.len + 1 ..];
    return if (std.mem.indexOfScalar(u8, name, '.') == null) name else null;
}

const tests = struct {
    test within {
        try std.testing.expectEqualStrings("Mob", within("Game", "Game.Mob").?);
        for ([_][]const u8{ "Game", "Game.Mob.at", "Games.Mob", "Other.Mob" }) |n| try std.testing.expectEqual(null, within("Game", n));
    }
};

test {
    _ = tests;
}
