//! A runtime's classes as `Wraith.TypeSource`, alike with every other type there is.

const std = @import("std");
const rt = @import("skry_rt_zig");
const wraith = @import("wraith");
const t = @import("types.zig");
const look = @import("lookups.zig");
const said = @import("said.zig");
const values = @import("values.zig");
const W = wraith.Wraith;
const skry = wraith.skry;
const Allocator = std.mem.Allocator;
const Error = values.Error;

const word: u32 = @sizeOf(usize);

/// Over `R`, a `Runtime` of some backend.
pub fn Source(comptime R: type) type {
    return struct {
        r: *R,

        const Self = @This();
        const layout = R.Backend.layout;

        /// What a source's error is called, of each of a runtime's.
        fn Given(comptime T: type) type {
            return skry.Result(W.TypeError, T);
        }

        fn failed(s: *Self, err: Error) W.TypeError.Error {
            return switch (err) {
                error.NotFound => error.NotFound,
                error.Unsupported => error.Unsupported,
                error.Unreadable => error.Unreadable,
                error.Failed => error.Failed,
                // Why's by the error's name
                else => |e| rt.explain(s.r.runtime, error.Failed, "{t}: {s}", .{ e, rt.explanation(s.r.runtime, e) }),
            };
        }

        pub fn info(s: *Self) W.TypeSourceInfo {
            const of = s.r.info();
            return .{ .id = .from(@tagName(of.kind)), .title = of.label, .origin = .runtime };
        }

        pub fn list(s: *Self) Given(skry.ConstSlice(W.Declared)) {
            return .from(s.r.run(listWork, .{}) catch |err| s.failed(err));
        }

        fn listWork(r: *R, a: Allocator) Error!skry.ConstSlice(W.Declared) {
            var out: std.ArrayList(W.Declared) = .empty;
            for (r.b.assemblies(a) catch return error.Failed) |x| {
                const image = r.b.assemblyImage(x) orelse continue;
                for (0..r.b.classCount(image)) |i| {
                    const c = r.b.classAt(image, i) orelse continue;
                    // Every image has one, and it's never anything
                    if (std.mem.eql(u8, r.b.className(c), "<Module>")) continue;
                    out.append(a, .{
                        .name = .from(try r.fullName(a, c)),
                        .kind = kindOf(r, c),
                        .doc = .empty,
                        .file = .from(r.b.imageName(image)),
                        // That would initialize it, which shouldn't happen to every class at once
                        .size = .from(null),
                    }) catch return error.Failed;
                }
            }
            return .from(out.items);
        }

        fn kindOf(r: *R, c: *t.Class) W.DeclaredKind {
            return if (r.b.isEnum(c)) .enumeration else if (r.b.isValueType(c)) .structure else .object;
        }

        pub fn address(s: *Self, name: []const u8) Given(usize) {
            const got = s.r.address(name);
            return .from(got catch |err| s.failed(err));
        }

        pub fn call(s: *Self, name: []const u8, args: []const skry.String) Given(skry.String) {
            return .from(s.r.run(callWork, .{ name, args }) catch |err| s.failed(err));
        }

        fn callWork(r: *R, a: Allocator, name: []const u8, args: []const skry.String) Error!skry.String {
            const m = try r.member(name);
            const c = try r.classNamed(a, m.class);
            var all = look.methods(&r.b, c, m.name);
            const method = while (all.next()) |x| {
                if (look.takes(&r.b, a, x, m.params) catch return error.Failed) break x;
            } else return r.fail(error.NotFound, "can't find {s}", .{name});
            return .from(try said.Said(R).call(r, a, c, method, args));
        }

        pub fn outline(s: *Self, name: []const u8) Given(W.TypeOutline) {
            return .from(s.r.run(outlineWork, .{name}) catch |err| s.failed(err));
        }

        /// A class, or the one member of it `name` is, like `Game.Player:Heal(System.Int32)`.
        fn outlineWork(r: *R, a: Allocator, name: []const u8) Error!W.TypeOutline {
            const colon = std.mem.indexOfScalar(u8, name, ':');
            const class = name[0 .. colon orelse name.len];
            const c = try r.classNamed(a, class);
            var rows: std.ArrayList(W.TypeRow) = .empty;
            fieldRows(r, a, c, class, &rows) catch return error.Failed;
            methodRows(r, a, c, class, &rows) catch return error.Failed;
            const kind = kindOf(r, c);
            var out: W.TypeOutline = .{
                .name = .from(class),
                .kind = kind,
                .doc = .empty,
                .file = if (r.b.classImage(c)) |x| .from(r.b.imageName(x)) else .empty,
                .size = .from(if (r.b.isOpen(c)) null else sizeOf(r, c)),
                .base = .empty,
                .rows = .from(rows.items),
            };
            if (kind == .enumeration) {
                if (r.b.enumBase(c)) |base| out.base = .from(try shown(r, a, base));
            } else if (kind == .object) if (r.b.classParent(c)) |p| {
                const base = try r.fullName(a, p);
                // It's empty
                if (!std.mem.eql(u8, base, "System.Object")) out.base = .from(try opened(r, a, p, null));
            };
            if (colon == null) return out;
            for (rows.items) |x| if (std.mem.eql(u8, x.fullName.slice(), name)) {
                out.name = x.fullName;
                out.kind = if (x.kind == .function) .function else .variable;
                out.size = .from(null);
                out.base = .empty;
                out.rows = .from(a.dupe(W.TypeRow, &.{x}) catch return error.Failed);
                return out;
            };
            return r.fail(error.NotFound, "can't find {s}", .{name});
        }

        /// Bytes in one, not boxed if it's a value.
        fn sizeOf(r: *R, c: *t.Class) u32 {
            const all: u32 = @intCast(@max(r.b.instanceSize(c), 0));
            return if (r.b.isValueType(c)) all -| layout.header else all;
        }

        fn fieldRows(r: *R, a: Allocator, c: *t.Class, class: []const u8, rows: *std.ArrayList(W.TypeRow)) !void {
            const is_enum = r.b.isEnum(c);
            const is_value = r.b.isValueType(c);
            var iter: ?*anyopaque = null;
            while (r.b.nextField(c, &iter)) |f| {
                const name = r.b.fieldName(f);
                const is_static = look.isStatic(&r.b, f);
                // An enum's one field that isn't a member holds its value
                if (is_enum and !is_static) continue;
                var x = rowOf(if (is_enum) .member else if (is_static) .variable else .field, name);
                if (look.isLiteral(&r.b, f)) x.value = .from(R.V.constOf(r, c, f)) else if (is_static) x.fullName = .from(try std.fmt.allocPrint(a, "{s}:{s}", .{ class, name }));
                if (!is_enum) if (r.b.fieldType(f)) |ty| try hold(r, a, ty, &x);
                if (!is_static) x.offset = .from(if (is_value) r.b.fieldOffset(f) -| layout.header else r.b.fieldOffset(f));
                try rows.append(a, x);
            }
        }

        fn methodRows(r: *R, a: Allocator, c: *t.Class, class: []const u8, rows: *std.ArrayList(W.TypeRow)) !void {
            var iter: ?*anyopaque = null;
            while (r.b.nextMethod(c, &iter)) |m| {
                const count = r.b.paramCount(m);
                var params: std.ArrayList(W.TypeParam) = .empty;
                if (said.Said(R).takesObject(r, m)) try params.append(a, .{ .name = .from("this"), .type = .from(try short(a, class)), .holds = .structure, .opens = .from(class), .pointer = true });
                const names = try a.alloc(t.Name, count);
                const said_names = r.b.paramNames(m, names);
                var full: std.ArrayList(u8) = .empty;
                var signed: std.ArrayList(u8) = .empty;
                try full.print(a, "{s}:{s}(", .{ class, r.b.methodName(m) });
                try signed.append(a, '(');
                for (names, 0..) |n, i| {
                    const ty = r.b.paramType(m, @intCast(i));
                    const between = if (i > 0) ", " else "";
                    try full.print(a, "{s}{s}", .{ between, try r.b.typeName(a, ty) });
                    try signed.appendSlice(a, between);
                    if (said_names and t.span(n).len > 0) try signed.print(a, "{s}: ", .{t.span(n)});
                    const type_text = if (ty) |x| try shown(r, a, x) else "?";
                    try signed.appendSlice(a, type_text);
                    var param: W.TypeParam = .{ .name = .from(if (said_names) t.span(n) else ""), .type = .from(type_text), .holds = .other, .opens = .empty, .pointer = false };
                    if (ty) |x| try describe(r, a, x, &param);
                    try params.append(a, param);
                }
                try full.append(a, ')');
                try signed.print(a, ") {s}", .{if (r.b.returnType(m)) |x| try shown(r, a, x) else "void"});
                var x = rowOf(.function, r.b.methodName(m));
                x.fullName = .from(full.items);
                x.type = .from(signed.items);
                x.params = .from(params.items);
                if (r.b.returnType(m)) |gives| try describe(r, a, gives, &x);
                try rows.append(a, x);
            }
        }

        /// What one value of type `ty` is, which several aren't.
        fn describe(r: *R, a: Allocator, ty: *t.Type, to: anytype) Error!void {
            switch (r.b.typeKind(ty)) {
                .void, .string, .szarray, .array => return,
                else => {},
            }
            var one = rowOf(.field, "");
            _ = try holdOne(r, a, ty, &one);
            to.holds = one.holds;
            to.opens = one.opens;
            to.pointer = one.pointer;
        }

        fn rowOf(kind: W.TypeRowKind, name: []const u8) W.TypeRow {
            return .{ .kind = kind, .name = .from(name), .fullName = .empty, .doc = .empty, .type = .empty, .params = .empty, .offset = .from(null), .size = 0, .holds = .other, .opens = .empty, .pointer = false, .items = .from(null), .bit = 0, .bits = 0, .value = .from(null) };
        }

        /// What a field of type `ty` has.
        fn hold(r: *R, a: Allocator, ty: *t.Type, x: *W.TypeRow) Error!void {
            x.type = .from(try shown(r, a, ty));
            x.size = try holdOne(r, a, ty, x);
            if (r.b.isByRef(ty)) return;
            switch (r.b.typeKind(ty)) {
                // Its header, then how long it is, then its characters
                .string => {
                    x.holds = .character;
                    x.items = .from(@as(W.TypeItems, .{ .count = .of(.{ .behind = layout.header }), .pointed = true, .first = layout.header + 4, .stride = 2 }));
                },
                .szarray => {
                    const item = r.b.elementType(ty) orelse return;
                    const stride = try holdOne(r, a, item, x);
                    x.items = .from(@as(W.TypeItems, .{ .count = .of(.{ .behind = layout.count }), .pointed = true, .first = layout.first, .stride = stride }));
                },
                else => {},
            }
        }

        /// Says what one value of type `ty` is, giving how many bytes it takes.
        fn holdOne(r: *R, a: Allocator, ty: *t.Type, x: *W.TypeRow) Error!u32 {
            if (r.b.isByRef(ty)) return word;
            const kind = r.b.typeKind(ty);
            x.holds = switch (kind) {
                .boolean => .flag,
                .char => .character,
                .i1, .i2, .i4, .i8, .i => .signed,
                .u1, .u2, .u4, .u8, .u, .ptr, .fnptr => .unsigned,
                .r4, .r8 => .number,
                else => .other,
            };
            switch (kind) {
                .boolean, .i1, .u1 => return 1,
                .char, .i2, .u2 => return 2,
                .i4, .u4, .r4 => return 4,
                .i8, .u8, .r8 => return 8,
                .class, .object, .valuetype, .genericinst => {},
                else => return word,
            }
            const c = r.b.typeClass(ty) orelse return word;
            if (r.b.isEnum(c)) {
                const size = if (r.b.enumBase(c)) |base| try holdOne(r, a, base, x) else 4;
                x.opens = .from(try opened(r, a, c, ty));
                return size;
            }
            x.holds = .structure;
            x.opens = .from(try opened(r, a, c, ty));
            if (r.b.isValueType(c)) return sizeOf(r, c);
            x.pointer = true;
            return word;
        }

        /// The name `outline` finds `c` by. `ty` is how it's used.
        fn opened(r: *R, a: Allocator, c: *t.Class, ty: ?*t.Type) Error![]const u8 {
            const used = ty orelse r.b.classType(c) orelse return r.fullName(a, c);
            if (r.b.typeKind(used) != .genericinst) return r.fullName(a, c);
            // Nothing finds one by name, with its types given
            const name = r.b.typeName(a, used) catch return error.Failed;
            r.remember(name, c);
            return name;
        }

        /// `ty` in C# syntax.
        fn shown(r: *R, a: Allocator, ty: *t.Type) Error![]const u8 {
            return short(a, r.b.typeName(a, ty) catch return error.Failed) catch error.Failed;
        }
    };
}

const words = std.StaticStringMap([]const u8).initComptime(.{
    .{ "System.Boolean", "bool" },  .{ "System.Char", "char" },     .{ "System.SByte", "sbyte" },  .{ "System.Byte", "byte" },
    .{ "System.Int16", "short" },   .{ "System.UInt16", "ushort" }, .{ "System.Int32", "int" },    .{ "System.UInt32", "uint" },
    .{ "System.Int64", "long" },    .{ "System.UInt64", "ulong" },  .{ "System.Single", "float" }, .{ "System.Double", "double" },
    .{ "System.String", "string" }, .{ "System.Object", "object" }, .{ "System.Void", "void" },    .{ "System.Decimal", "decimal" },
    .{ "System.IntPtr", "nint" },   .{ "System.UIntPtr", "nuint" },
});

/// `text` with C#'s own words for its types, like `List<int>` for `List<System.Int32>`.
fn short(a: Allocator, text: []const u8) error{OutOfMemory}![]const u8 {
    var out: std.ArrayList(u8) = .empty;
    var i: usize = 0;
    while (i < text.len) {
        const start = i;
        while (i < text.len and (std.ascii.isAlphanumeric(text[i]) or std.mem.indexOfScalar(u8, "._`+/", text[i]) != null)) i += 1;
        if (i == start) {
            try out.append(a, text[i]);
            i += 1;
        } else try out.appendSlice(a, words.get(text[start..i]) orelse text[start..i]);
    }
    return out.items;
}

const tests = struct {
    test short {
        var arena: std.heap.ArenaAllocator = .init(std.testing.allocator);
        defer arena.deinit();
        for ([_][2][]const u8{
            .{ "System.Int32", "int" },
            .{ "System.Collections.Generic.Dictionary<System.String, Game.Item[]>", "System.Collections.Generic.Dictionary<string, Game.Item[]>" },
            .{ "System.Single&", "float&" },
            .{ "System.Int32Converter", "System.Int32Converter" },
        }) |x| try std.testing.expectEqualStrings(x[1], try short(arena.allocator(), x[0]));
    }
};

test {
    _ = tests;
}
