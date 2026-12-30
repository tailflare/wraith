//! Method arguments and results as text, for `Types.call`. Works with any backend, on attached threads only.

const std = @import("std");
const rt = @import("skry_rt_zig");
const wraith = @import("wraith");
const t = @import("types.zig");
const look = @import("lookups.zig");
const values = @import("values.zig");
const skry = wraith.skry;
const Allocator = std.mem.Allocator;
const Error = values.Error;
const Value = values.Value;
const W = wraith.Wraith;

/// Over `R`, a `Runtime` of some backend.
pub fn Said(comptime R: type) type {
    return struct {
        /// Calls `m` of `c` with `args`, starting with the object if it needs one.
        pub fn call(r: *R, a: Allocator, c: *t.Class, m: *t.Method, args: []const skry.String) Error![]const u8 {
            const skip: usize = @intFromBool(takesObject(r, m));
            const count = skip + r.b.paramCount(m);
            if (args.len != count) return r.fail(error.Unsupported, "it takes {d}, not {d}", .{ count, args.len });
            const given = a.alloc(Value, count) catch return error.Failed;
            for (given, args, 0..) |*to, arg, i| {
                const text = std.mem.trim(u8, arg.slice(), " \t");
                to.* = if (i < skip) .{ .object = try place(r, text) } else try read(r, a, r.b.paramType(m, @intCast(i - skip)) orelse return error.Failed, text);
            }
            const got = try R.V.call(r, a, c, m, given);
            // A constructor returns the new object
            const is_made = std.mem.eql(u8, r.b.methodName(m), ".ctor");
            var out: std.Io.Writer.Allocating = .init(a);
            write(r, a, &out.writer, if (is_made) r.b.classType(c) else r.b.returnType(m), got) catch |err| switch (err) {
                error.WriteFailed, error.OutOfMemory => return error.Failed,
                else => |e| return e,
            };
            return out.written();
        }

        /// It's called on one, which a constructor makes itself.
        pub fn takesObject(r: *R, m: *t.Method) bool {
            return r.b.methodFlags(m) & t.method_static == 0 and !std.mem.eql(u8, r.b.methodName(m), ".ctor");
        }

        fn read(r: *R, a: Allocator, ty: *t.Type, text: []const u8) Error!Value {
            const form = values.formOf(&r.b, ty);
            if (form == .plain) {
                if (R.V.enumOf(r, ty)) |c| if (R.V.memberNamed(r, c, text)) |n| return .{ .integer = n };
                return plain(a, form.plain, text) orelse notOne(r, a, ty, text);
            }
            if (form == .nothing) return error.Failed;
            if (std.mem.eql(u8, text, "null")) return .none;
            if (form == .text) return .{ .text = .from(unquoted(a, text)) };
            if (form != .pointer and text.len > 0 and (text[0] == '{' or text[0] == '[')) {
                const json = std.json.parseFromSliceLeaky(std.json.Value, a, text, .{ .parse_numbers = false }) catch return r.fail(error.Unsupported, "{s} isn't valid JSON", .{text});
                return fromJson(r, a, ty, json);
            }
            if (form == .object and form.object == null) if (anything(a, text)) |x| return x;
            return .{ .object = try place(r, text) };
        }

        /// Fills a struct, array or new object from JSON. Objects are given by address.
        fn fromJson(r: *R, a: Allocator, ty: *t.Type, json: std.json.Value) Error!Value {
            const form = values.formOf(&r.b, ty);
            switch (json) {
                .null => return .none,
                .bool => |x| return read(r, a, ty, if (x) "true" else "false"),
                .integer, .float => unreachable,
                .number_string => |x| return read(r, a, ty, x),
                .string => |x| return if (form == .text or (form == .object and form.object == null)) .{ .text = .from(x) } else read(r, a, ty, x),
                .array => |items| {
                    const of = if (r.b.typeKind(ty) == .szarray) r.b.elementType(ty) else null;
                    const out = a.alloc(W.ManagedValue, items.items.len) catch return error.Failed;
                    for (items.items, out) |x, *to| to.* = .of(try fromJson(r, a, of orelse return notOne(r, a, ty, "a list"), x));
                    return .{ .list = .from(out) };
                },
                .object => |parts| {
                    const c = switch (form) {
                        .bytes => |c| c,
                        .object => |c| c,
                        else => null,
                    } orelse return notOne(r, a, ty, "{}");
                    const out = a.alloc(W.ManagedPart, parts.count()) catch return error.Failed;
                    for (parts.keys(), parts.values(), out) |name, x, *to| {
                        const f = look.findField(&r.b, c, name) orelse return r.fail(error.Unsupported, "no {s} in {s}", .{ name, r.b.className(c) });
                        if (look.isStatic(&r.b, f)) return r.fail(error.Unsupported, "{s} is static, not a field of each {s}", .{ name, r.b.className(c) });
                        to.* = .{ .name = .from(name), .value = .of(try fromJson(r, a, r.b.fieldType(f) orelse return error.Failed, x)) };
                    }
                    return .{ .fields = .from(out) };
                },
            }
        }

        fn notOne(r: *R, a: Allocator, ty: *t.Type, text: []const u8) Error {
            return r.fail(error.Unsupported, "{s} isn't a {s}", .{ if (text.len == 0) "nothing" else text, r.b.typeName(a, ty) catch return error.Failed });
        }

        fn place(r: *R, text: []const u8) Error!usize {
            if (text.len == 0) return r.fail(error.Unsupported, "it needs an object and its arguments", .{});
            return r.addresses.find(text, &.{}) catch |err| {
                const why = rt.explanation(r.runtime, err);
                return r.fail(error.NotFound, "{s}: {s}", .{ text, if (why.len > 0) why else @errorName(err) });
            };
        }

        fn memberOf(r: *R, c: *t.Class, value: i64) ?[]const u8 {
            var iter: ?*anyopaque = null;
            while (r.b.nextField(c, &iter)) |f| if (look.isLiteral(&r.b, f) and R.V.constOf(r, c, f) == value) return r.b.fieldName(f);
            return null;
        }

        const WriteError = Error || error{ WriteFailed, OutOfMemory };

        fn write(r: *R, a: Allocator, w: *std.Io.Writer, ty_: ?*t.Type, got: Value) WriteError!void {
            const ty = ty_ orelse return;
            switch (values.formOf(&r.b, ty)) {
                .nothing => {},
                .plain => |kind| try writePlain(r, w, ty, kind, got),
                .bytes => |c| switch (got) {
                    .object => |o| try writeFields(r, a, w, c, @ptrCast(r.b.unbox(@ptrFromInt(o)) orelse return error.Failed)),
                    else => try w.writeAll("null"),
                },
                .text, .object, .pointer => switch (got) {
                    .text => |x| try std.json.Stringify.encodeJsonString(x.slice(), .{}, w),
                    .object => |o| try writeObject(r, a, w, o),
                    else => try w.writeAll("null"),
                },
            }
        }

        fn writePlain(r: *R, w: *std.Io.Writer, ty: *t.Type, kind: t.ElementType, x: Value) WriteError!void {
            switch (x) {
                .flag => |b| try w.print("{}", .{b}),
                .number => |n| try w.print("{d}", .{n}),
                .integer => |n| {
                    if (R.V.enumOf(r, ty)) |c| if (memberOf(r, c, n)) |name| return w.writeAll(name);
                    switch (kind) {
                        .u8 => try w.print("{d}", .{@as(u64, @bitCast(n))}),
                        .u => try w.print("{d}", .{@as(usize, @bitCast(@as(isize, @truncate(n))))}),
                        .char => try w.print("'{u}'", .{std.math.cast(u21, n) orelse 0xfffd}),
                        else => try w.print("{d}", .{n}),
                    }
                },
                else => try w.writeAll("null"),
            }
        }

        fn writeObject(r: *R, a: Allocator, w: *std.Io.Writer, o: usize) WriteError!void {
            if (o == 0) return w.writeAll("null");
            try w.print("0x{X}", .{o});
            if (r.objectClass(a, o)) |c| try w.print(" {s}", .{try r.fullName(a, c)}) else |_| {}
        }

        /// Struct `c`'s, from where its bytes are.
        fn writeFields(r: *R, a: Allocator, w: *std.Io.Writer, c: *t.Class, at: [*]const u8) WriteError!void {
            try w.writeByte('{');
            var iter: ?*anyopaque = null;
            var any = false;
            while (r.b.nextField(c, &iter)) |f| {
                if (look.isStatic(&r.b, f)) continue;
                const ty = r.b.fieldType(f) orelse continue;
                if (any) try w.writeAll(", ");
                any = true;
                try w.print("\"{s}\": ", .{r.b.fieldName(f)});
                const from = at + (r.b.fieldOffset(f) - R.Backend.layout.header);
                switch (values.formOf(&r.b, ty)) {
                    .plain => |kind| {
                        var slot: u64 = 0;
                        const size = values.sizeOf(kind);
                        @memcpy(std.mem.asBytes(&slot)[0..size], from[0..size]);
                        try writePlain(r, w, ty, kind, values.plain(kind, &slot));
                    },
                    .bytes => |inner| try writeFields(r, a, w, inner, from),
                    .text => {
                        const o = std.mem.bytesToValue(usize, from[0..@sizeOf(usize)]);
                        if (o == 0) try w.writeAll("null") else try std.json.Stringify.encodeJsonString(try R.V.readText(r, a, @ptrFromInt(o)), .{}, w);
                    },
                    .object, .pointer => try writeObject(r, a, w, std.mem.bytesToValue(usize, from[0..@sizeOf(usize)])),
                    .nothing => {},
                }
            }
            try w.writeByte('}');
        }
    };
}

/// A number, flag or character.
fn plain(a: Allocator, kind: t.ElementType, text: []const u8) ?Value {
    switch (kind) {
        .boolean => return if (std.mem.eql(u8, text, "true") or std.mem.eql(u8, text, "1")) .{ .flag = true } else if (std.mem.eql(u8, text, "false") or std.mem.eql(u8, text, "0")) .{ .flag = false } else null,
        .r4, .r8 => return .{ .number = std.fmt.parseFloat(f64, text) catch return null },
        .char => if (text.len > 2 and (isQuoted(text) or (text[0] == '\'' and text[text.len - 1] == '\''))) {
            const inside = if (isQuoted(text)) unquoted(a, text) else text[1 .. text.len - 1];
            const one = std.unicode.wtf8ToWtf16LeAlloc(a, inside) catch return null;
            return if (one.len == 1) .{ .integer = one[0] } else null;
        },
        else => {},
    }
    const n = std.fmt.parseInt(i128, text, 0) catch return null;
    const bits: u7 = @intCast(values.sizeOf(kind) * 8);
    const signed = switch (kind) {
        .i1, .i2, .i4, .i8, .i => true,
        else => false,
    };
    const most = (@as(i128, 1) << if (signed) bits - 1 else bits) - 1;
    if (n > most or n < if (signed) -most - 1 else 0) return null;
    return .{ .integer = @truncate(n) };
}

/// Parses text where any object is allowed: a quoted string, a bool, a number, or an object's address.
fn anything(a: Allocator, text: []const u8) ?Value {
    if (isQuoted(text)) return .{ .text = .from(unquoted(a, text)) };
    if (std.mem.eql(u8, text, "true") or std.mem.eql(u8, text, "false")) return .{ .flag = text[0] == 't' };
    if (std.fmt.parseInt(i64, text, 10)) |n| return .{ .integer = n } else |_| {}
    if (text.len == 0 or std.mem.startsWith(u8, text, "0x") or std.ascii.isAlphabetic(text[0])) return null;
    return .{ .number = std.fmt.parseFloat(f64, text) catch return null };
}

fn isQuoted(text: []const u8) bool {
    return text.len >= 2 and text[0] == '"' and text[text.len - 1] == '"';
}

/// The text inside its JSON quotes, or the text itself.
fn unquoted(a: Allocator, text: []const u8) []const u8 {
    if (!isQuoted(text)) return text;
    return std.json.parseFromSliceLeaky([]const u8, a, text, .{ .allocate = .alloc_always }) catch text[1 .. text.len - 1];
}

const tests = struct {
    test "numbers, flags and characters from text" {
        var arena: std.heap.ArenaAllocator = .init(std.testing.allocator);
        defer arena.deinit();
        const a = arena.allocator();
        const expect = std.testing.expectEqual;
        try expect(Value{ .integer = -128 }, plain(a, .i1, "-128").?);
        try expect(null, plain(a, .i1, "128"));
        try expect(Value{ .integer = 255 }, plain(a, .u1, "0xff").?);
        try expect(null, plain(a, .u4, "-1"));
        try expect(Value{ .integer = -1 }, plain(a, .u8, "0xffffffffffffffff").?);
        try expect(Value{ .integer = std.math.minInt(i64) }, plain(a, .i8, "-9223372036854775808").?);
        try expect(Value{ .number = 2 }, plain(a, .r4, "2").?);
        try expect(Value{ .flag = true }, plain(a, .boolean, "true").?);
        try expect(Value{ .integer = 'x' }, plain(a, .char, "'x'").?);
        try expect(null, plain(a, .char, "\"xy\""));
        try expect(null, plain(a, .i4, ""));
        try expect(Value{ .number = -1.5 }, anything(a, "-1.5").?);
        try expect(Value{ .integer = 7 }, anything(a, "7").?);
        for ([_][]const u8{ "", "0x40", "nan", "Game.Player:first" }) |text| try expect(null, anything(a, text));
    }
};

test {
    _ = tests;
}
