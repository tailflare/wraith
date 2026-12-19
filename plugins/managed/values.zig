//! Converts values to and from the game's C#, and picks overloads. Works with any backend, on attached threads only.

const std = @import("std");
const W = @import("wraith").Wraith;
const t = @import("types.zig");
const look = @import("lookups.zig");

pub const Error = W.ManagedError.Error;
pub const Value = W.ManagedValue.Value;
const Kind = std.meta.Tag(Value);
const Allocator = std.mem.Allocator;

/// How a type's values are given.
const Form = union(enum) {
    /// A number or flag, stored at the given address.
    plain: t.ElementType,

    /// Where its bytes are.
    bytes: *t.Class,
    text,

    /// The object itself, null if any will do.
    object: ?*t.Class,

    /// A pointer.
    pointer,
    nothing,
};

pub fn formOf(b: anytype, ty: *t.Type) Form {
    const kind = b.typeKind(ty);
    const form: Form = switch (kind) {
        .void => return .nothing,
        .boolean, .char, .i1, .u1, .i2, .u2, .i4, .u4, .i8, .u8, .r4, .r8, .i, .u => .{ .plain = kind },
        .string => .text,
        .ptr, .fnptr, .byref => return .pointer,
        .valuetype, .genericinst, .class, .array, .szarray => blk: {
            const c = b.typeClass(ty) orelse break :blk .{ .object = null };
            if (b.isEnum(c)) break :blk .{ .plain = if (b.enumBase(c)) |base| b.typeKind(base) else .i4 };
            break :blk if (b.isValueType(c)) .{ .bytes = c } else .{ .object = c };
        },
        else => .{ .object = null },
    };
    // A number's, flag's or struct's takes where its bytes are, others' where the reference is
    return if (b.isByRef(ty) and (form == .text or form == .object)) .pointer else form;
}

/// A number or flag from its bytes at `at`.
pub fn plain(kind: t.ElementType, at: *const u64) Value {
    const bytes = std.mem.asBytes(at);
    return switch (kind) {
        .boolean => .{ .flag = bytes[0] != 0 },
        .i1 => .{ .integer = std.mem.bytesToValue(i8, bytes[0..1]) },
        .u1 => .{ .integer = bytes[0] },
        .i2 => .{ .integer = std.mem.bytesToValue(i16, bytes[0..2]) },
        .u2, .char => .{ .integer = std.mem.bytesToValue(u16, bytes[0..2]) },
        .i4 => .{ .integer = std.mem.bytesToValue(i32, bytes[0..4]) },
        .u4 => .{ .integer = std.mem.bytesToValue(u32, bytes[0..4]) },
        .i, .u => .{ .integer = std.mem.bytesToValue(isize, bytes[0..@sizeOf(isize)]) },
        .r4 => .{ .number = std.mem.bytesToValue(f32, bytes[0..4]) },
        .r8 => .{ .number = @bitCast(at.*) },
        else => .{ .integer = @bitCast(at.*) },
    };
}

pub fn sizeOf(kind: t.ElementType) usize {
    return switch (kind) {
        .boolean, .i1, .u1 => 1,
        .char, .i2, .u2 => 2,
        .i4, .u4, .r4 => 4,
        .i, .u => @sizeOf(usize),
        else => 8,
    };
}

/// Where an object given by its address is.
pub fn addressOf(x: Value) ?usize {
    return switch (x) {
        .object => |o| o,
        .integer => |n| @truncate(@as(u64, @bitCast(n))),
        else => null,
    };
}

/// A whole number, even if it was turned into a `number`.
fn wholeOf(x: Value) ?i64 {
    return switch (x) {
        .integer => |n| n,
        .number => |n| if (@trunc(n) == n and n >= -0x1p63 and n < 0x1p63) @intFromFloat(n) else null,
        else => null,
    };
}

/// The UTF-16 unit, if `text` is exactly one.
fn unitOf(text: []const u8) ?u16 {
    // Nothing longer is one
    if (text.len == 0 or text.len > 3) return null;
    var out: [3]u16 = undefined;
    const n = std.unicode.wtf8ToWtf16Le(&out, text) catch return null;
    return if (n == 1) out[0] else null;
}

/// Over runtime `R`, which checks objects and says why things fail.
pub fn Values(comptime R: type) type {
    return struct {
        /// The overload that fits `args` best, or the one with `params` if given. An instance method's object comes first.
        /// The best of `class`'s methods for `args`. `only` says whether it's the one taking that many, so the values don't matter.
        pub fn pick(r: *R, a: Allocator, class: *t.Class, member: look.Member, args: []const Value, only_one: *bool) Error!*t.Method {
            const b = &r.b;
            const making = std.mem.eql(u8, member.name, ".ctor");
            var best: ?*t.Method = null;
            var best_fit: usize = 0;
            var named = false;

            // If only one takes this many arguments, its error is more useful
            var only: ?*t.Method = null;
            var counted: usize = 0;
            var all = look.methods(b, class, member.name);
            while (all.next()) |m| {
                named = true;
                if (!(look.takes(b, a, m, member.params) catch return error.Failed)) continue;
                const skip: usize = if (making or b.methodFlags(m) & t.method_static != 0) 0 else 1;
                if (args.len != skip + b.paramCount(m)) continue;
                if (skip == 1 and addressOf(args[0]) == null) continue;
                only = m;
                counted += 1;
                const fit = try fitOf(r, a, m, args[skip..]) orelse continue;
                if (best == null or fit > best_fit) {
                    best = m;
                    best_fit = fit;
                }
            }
            only_one.* = counted == 1;
            // Calling it says what doesn't fit
            if (best orelse if (counted == 1) only else null) |m| return m;
            const full = try r.fullName(a, class);
            return if (named) r.fail(error.NotFound, "no {s}:{s} takes these arguments, {d} with the object for instance methods", .{ full, member.name, args.len }) else r.fail(error.NotFound, "no {s}:{s}", .{ full, member.name });
        }

        /// How well it takes `args`, or null if it doesn't.
        fn fitOf(r: *R, a: Allocator, m: *t.Method, args: []const Value) Error!?usize {
            var sum: usize = 1;
            for (args, 0..) |arg, i| {
                const ty = r.b.paramType(m, @intCast(i)) orelse return null;
                sum += try fits(r, a, ty, arg) orelse return null;
            }
            return sum;
        }

        /// 2 if `arg` is exactly a `ty`, 1 if it can be converted.
        fn fits(r: *R, a: Allocator, ty: *t.Type, arg: Value) Error!?usize {
            return switch (formOf(&r.b, ty)) {
                .plain => |kind| if (arg == .text) blk: {
                    if (enumOf(r, ty)) |c| break :blk if (memberNamed(r, c, arg.text.slice()) != null) 2 else null;
                    break :blk if (kind == .char and unitOf(arg.text.slice()) != null) 1 else null;
                } else switch (kind) {
                    .boolean => if (arg == .flag) 2 else if (arg == .integer) 1 else null,
                    .r4, .r8 => if (arg == .number) 2 else if (arg == .integer) 1 else null,
                    // `IntPtr`, which an address is too
                    .i, .u => if (addressOf(arg) != null) 2 else null,
                    .i4 => if (arg == .integer) 2 else if (wholeOf(arg) != null) 1 else null,
                    else => if (wholeOf(arg) != null) 1 else null,
                },
                .bytes => |c| if (addressOf(arg) != null) 1 else fitsFields(r, a, c, arg),
                .pointer => if (addressOf(arg) != null or arg == .none) 1 else null,
                .text => switch (arg) {
                    .text => 2,
                    .none => 1,
                    else => if (addressOf(arg)) |o| if (o == 0 or r.isText(a, o)) 1 else null else null,
                },
                .object => |wanted| switch (arg) {
                    .none => 1,
                    .list => fitsList(r, a, ty, arg),
                    // Judged by its contents
                    .fields => if (wanted) |c| if (makerOf(r, c) != null) fitsFields(r, a, c, arg) else null else null,
                    // Boxed, or text, which is an object too
                    .flag, .number, .text => if (wanted == null) 1 else null,
                    .object, .integer => blk: {
                        const o = addressOf(arg).?;
                        if (o == 0) break :blk 1;
                        const c = r.objectClass(a, o) catch break :blk if (arg == .integer and wanted == null) 1 else null;
                        const to = wanted orelse break :blk 1;
                        break :blk if (c == to) 2 else if (r.b.isAssignable(to, c)) 1 else null;
                    },
                },
                .nothing => null,
            };
        }

        /// 1 if `ty` is an array that can hold the contents of `arg`.
        fn fitsList(r: *R, a: Allocator, ty: *t.Type, arg: Value) Error!?usize {
            if (arg != .list or r.b.typeKind(ty) != .szarray) return null;
            const of = r.b.elementType(ty) orelse return null;
            for (arg.list.slice()) |x| if (try fits(r, a, of, x.get() orelse return null) == null) return null;
            return 1;
        }

        /// 1 if `c` has a field for each part of `arg`.
        fn fitsFields(r: *R, a: Allocator, c: *t.Class, arg: Value) Error!?usize {
            if (arg != .fields) return null;
            for (arg.fields.slice()) |p| {
                const f = fieldNamed(r, c, p.name.slice()) orelse return null;
                if (try fits(r, a, r.b.fieldType(f) orelse return null, p.value.get() orelse return null) == null) return null;
            }
            return 1;
        }

        /// Not a static.
        fn fieldNamed(r: *R, c: *t.Class, name: []const u8) ?*t.Field {
            const f = look.findField(&r.b, c, name) orelse return null;
            return if (look.isStatic(&r.b, f)) null else f;
        }

        /// The constructor of `c` that takes nothing.
        fn makerOf(r: *R, c: *t.Class) ?*t.Method {
            if (r.b.isOpen(c)) return null;
            var iter: ?*anyopaque = null;
            // Not a base's, which makes only its part
            while (r.b.nextMethod(c, &iter)) |m| if (r.b.paramCount(m) == 0 and std.mem.eql(u8, r.b.methodName(m), ".ctor")) return m;
            return null;
        }

        pub fn enumOf(r: *R, ty: *t.Type) ?*t.Class {
            const c = r.b.typeClass(ty) orelse return null;
            return if (r.b.isEnum(c)) c else null;
        }

        pub fn memberNamed(r: *R, c: *t.Class, name: []const u8) ?i64 {
            var iter: ?*anyopaque = null;
            while (r.b.nextField(c, &iter)) |f| if (look.isLiteral(&r.b, f) and std.mem.eql(u8, r.b.fieldName(f), name)) return constOf(r, c, f);
            return null;
        }

        /// Why `arg` doesn't fit `ty`: the part of it that doesn't.
        fn misfit(r: *R, a: Allocator, ty: *t.Type, arg: Value) Error {
            const form = formOf(&r.b, ty);
            if (arg == .text) if (enumOf(r, ty)) |c| return r.fail(error.Unsupported, "no {s} in {s}", .{ arg.text.slice(), try r.fullName(a, c) });
            if (arg == .list and r.b.typeKind(ty) == .szarray) if (r.b.elementType(ty)) |of| {
                for (arg.list.slice()) |x| {
                    const item = x.get() orelse continue;
                    if (try fits(r, a, of, item) == null) return misfit(r, a, of, item);
                }
            };
            if (arg == .fields) if (switch (form) {
                .bytes => |c| c,
                .object => |c| c,
                else => null,
            }) |c| {
                if (form == .object and makerOf(r, c) == null) return r.fail(error.Unsupported, "{s} has no constructor without arguments", .{try r.fullName(a, c)});
                for (arg.fields.slice()) |p| {
                    const f = fieldNamed(r, c, p.name.slice()) orelse return r.fail(error.Unsupported, "no {s} in {s}", .{ p.name.slice(), try r.fullName(a, c) });
                    const of = r.b.fieldType(f) orelse return error.Failed;
                    const value = p.value.get() orelse continue;
                    if (try fits(r, a, of, value) == null) return misfit(r, a, of, value);
                }
            };
            const name = r.b.typeName(a, ty) catch return error.Failed;
            switch (arg) {
                .none => return r.fail(error.Unsupported, "null isn't a {s}", .{name}),
                .flag => |x| return r.fail(error.Unsupported, "{} isn't a {s}", .{ x, name }),
                .number => |x| return r.fail(error.Unsupported, "{d} isn't a {s}", .{ x, name }),
                .text => |x| return r.fail(error.Unsupported, "\"{s}\" isn't a {s}", .{ x.slice(), name }),
                .list => return r.fail(error.Unsupported, "a list isn't a {s}", .{name}),
                .fields => return r.fail(error.Unsupported, "fields aren't a {s}", .{name}),
                .integer, .object => {
                    const o = addressOf(arg).?;
                    if (form != .object and form != .text) return r.fail(error.Unsupported, "0x{x} isn't a {s}", .{ o, name });
                    return r.fail(error.Unsupported, "0x{x} is a {s}, not a {s}", .{ o, try r.fullName(a, try r.objectClass(a, o)), name });
                },
            }
        }

        /// Builds arguments and values to set. Holds each new object until `end`, as the garbage collector can't see ones inside others.
        const Making = struct {
            r: *R,
            a: Allocator,
            held: std.ArrayList(usize) = .empty,

            fn end(x: *Making) void {
                for (x.held.items) |h| x.r.b.freeHandle(h);
            }

            fn hold(x: *Making, made: ?*t.Object) Error!*t.Object {
                const o = made orelse return error.Failed;
                x.held.ensureUnusedCapacity(x.a, 1) catch return error.Failed;
                const h = x.r.b.pin(o);
                if (h == 0) return error.Failed;
                x.held.appendAssumeCapacity(h);
                return o;
            }

            /// What to pass for `arg`: a pointer to `slot` or its bytes for a value, else the object.
            fn given(x: *Making, ty: *t.Type, arg: Value, slot: *u64) Error!?*anyopaque {
                const r = x.r;
                const b = &r.b;
                if (try fits(r, x.a, ty, arg) == null) return misfit(r, x.a, ty, arg);
                slot.* = 0;
                switch (formOf(b, ty)) {
                    .plain => |kind| {
                        slot.* = switch (kind) {
                            .r4, .r8 => blk: {
                                const n: f64 = if (arg == .number) arg.number else @floatFromInt(arg.integer);
                                break :blk if (kind == .r8) @bitCast(n) else @as(u32, @bitCast(@as(f32, @floatCast(n))));
                            },
                            .boolean => @intFromBool(if (arg == .flag) arg.flag else arg.integer != 0),
                            // Little-endian, so a smaller number is in the first bytes
                            else => switch (arg) {
                                .object => |o| o,
                                .text => |n| @bitCast(if (enumOf(r, ty)) |c| memberNamed(r, c, n.slice()).? else @as(i64, unitOf(n.slice()).?)),
                                else => @bitCast(wholeOf(arg).?),
                            },
                        };
                        return slot;
                    },
                    .bytes => |c| {
                        if (addressOf(arg)) |at| return try bytesOf(r, x.a, c, at);
                        const made = try x.hold(b.newObject(c));
                        try x.fill(c, made, arg.fields.slice());
                        return b.unbox(made);
                    },
                    .text, .object => |_, form| switch (arg) {
                        .none => return null,
                        .text => |n| return try x.hold(@ptrCast(b.newString(n.slice()))),
                        .list => return try x.array(ty, arg.list.slice()),
                        .fields => {
                            const c = formOf(b, ty).object.?;
                            const made = try x.hold(b.newObject(c));
                            var thrown: ?*t.Object = null;
                            _ = b.invoke(makerOf(r, c).?, made, null, &thrown);
                            if (thrown) |e| return r.fail(error.Threw, "{s}", .{describe(r, x.a, e)});
                            try x.fill(c, made, arg.fields.slice());
                            return made;
                        },
                        .flag => |n| return try x.box("System.Boolean", @intFromBool(n), 1),
                        .number => |n| return try x.box("System.Double", @bitCast(n), 8),
                        .integer, .object => {
                            const o = addressOf(arg).?;
                            // A number for any object is boxed, unless it's a live object
                            const is_number = form == .object and arg == .integer and formOf(b, ty).object == null and std.meta.isError(r.objectClass(x.a, o));
                            if (!is_number) return @ptrFromInt(o);
                            return if (std.math.cast(i32, arg.integer)) |n| try x.box("System.Int32", @as(u32, @bitCast(n)), 4) else try x.box("System.Int64", @bitCast(arg.integer), 8);
                        },
                    },
                    .pointer => return if (arg == .none) null else @ptrFromInt(addressOf(arg).?),
                    .nothing => return error.Failed,
                }
            }

            /// Sets the fields of `o`, a `c` or one boxed.
            fn fill(x: *Making, c: *t.Class, o: *t.Object, parts: []const W.ManagedPart) Error!void {
                const b = &x.r.b;
                for (parts) |p| {
                    const f = fieldNamed(x.r, c, p.name.slice()).?;
                    var slot: u64 = undefined;
                    const to = try x.given(b.fieldType(f) orelse return error.Failed, p.value.get().?, &slot);
                    if (!b.setValue(o, f, to)) return x.r.fail(error.Unsupported, "can't set {s}", .{p.name.slice()});
                }
            }

            fn array(x: *Making, ty: *t.Type, items: []const W.ManagedValue) Error!*t.Object {
                const b = &x.r.b;
                const of = b.elementType(ty) orelse return error.Failed;
                const c = b.typeClass(of) orelse return error.Failed;
                const made = try x.hold(b.newArray(c, items.len));
                const form = formOf(b, of);
                const first = @as([*]u8, @ptrCast(made)) + R.Backend.layout.first;
                for (items, 0..) |item, i| {
                    var slot: u64 = undefined;
                    const from = try x.given(of, item.get().?, &slot);
                    if (form == .plain) {
                        const size = sizeOf(form.plain);
                        @memcpy(first[i * size ..][0..size], std.mem.asBytes(&slot)[0..size]);
                    } else if (!b.setItem(made, i, c, from)) return error.Failed;
                }
                return made;
            }

            fn box(x: *Making, class: []const u8, bits: u64, size: usize) Error!*t.Object {
                const made = try x.hold(x.r.b.newObject(try x.r.classNamed(x.a, class)));
                @memcpy(@as([*]u8, @ptrCast(x.r.b.unbox(made) orelse return error.Failed))[0..size], std.mem.asBytes(&bits)[0..size]);
                return made;
            }
        };

        /// Where a struct `c`'s bytes are, given that or it boxed.
        fn bytesOf(r: *R, a: Allocator, c: *t.Class, address: usize) Error!*anyopaque {
            if (r.objectClass(a, address)) |boxed| {
                if (boxed == c) return r.b.unbox(@ptrFromInt(address)) orelse error.Failed;
            } else |_| {}
            const size: usize = @intCast(@max(1, r.b.instanceSize(c) - @as(i32, R.Backend.layout.header)));
            if (address == 0 or !r.memory.isReadable(address, size)) return r.fail(error.Unreadable, "no {s} at 0x{x}", .{ r.b.className(c), address });
            return @ptrFromInt(address);
        }

        /// What a call gave, boxed if it's a value.
        fn fromResult(r: *R, a: Allocator, ty: ?*t.Type, result: ?*t.Object) Error!Value {
            const form = formOf(&r.b, ty orelse return .none);
            const o = result orelse return .none;
            switch (form) {
                .nothing => return .none,
                .plain => |kind| {
                    var slot: u64 = 0;
                    const at: [*]const u8 = @ptrCast(r.b.unbox(o) orelse return error.Failed);
                    const size = sizeOf(kind);
                    @memcpy(std.mem.asBytes(&slot)[0..size], at[0..size]);
                    return plain(kind, &slot);
                },
                .text => return .{ .text = .from(try readText(r, a, o)) },
                .bytes, .object, .pointer => return .{ .object = @intFromPtr(o) },
            }
        }

        pub fn readText(r: *R, a: Allocator, o: *t.Object) Error![]const u8 {
            return std.unicode.wtf16LeToWtf8Alloc(a, r.b.stringChars(@ptrCast(o))) catch error.Failed;
        }

        /// A const's value or an enum member's, if it's a whole number.
        pub fn constOf(r: *R, c: *t.Class, f: *t.Field) ?i64 {
            const kind = switch (formOf(&r.b, r.b.fieldType(f) orelse return null)) {
                .plain => |kind| kind,
                else => return null,
            };
            var slot: u64 = 0;
            if (!r.b.staticValue(c, f, &slot)) return null;
            return switch (plain(kind, &slot)) {
                .integer => |n| n,
                .flag => |x| @intFromBool(x),
                else => null,
            };
        }

        /// Calls `m` of `class` with `args` that already fit.
        pub fn call(r: *R, a: Allocator, class: *t.Class, m: *t.Method, args: []const Value) Error!Value {
            const b = &r.b;
            const flags = b.methodFlags(m);
            if (std.mem.eql(u8, b.methodName(m), ".ctor")) {
                if (b.isOpen(class)) return r.fail(error.Unsupported, "it needs type arguments", .{});
                const made = b.newObject(class) orelse return error.Failed;
                _ = try run(r, a, m, if (b.isValueType(class)) b.unbox(made) else made, args);
                return .{ .object = @intFromPtr(made) };
            }
            const of = b.methodClass(m) orelse class;
            if (b.isOpen(of)) return r.fail(error.Unsupported, "it needs type arguments", .{});
            if (flags & t.method_static != 0) return fromResult(r, a, b.returnType(m), try run(r, a, m, null, args));
            const address = addressOf(args[0]).?;
            if (b.isValueType(of)) return fromResult(r, a, b.returnType(m), try run(r, a, m, try bytesOf(r, a, of, address), args[1..]));

            const c = try r.objectClass(a, address);
            if (!b.isAssignable(of, c)) return r.fail(error.Unreadable, "0x{x} is a {s}", .{ address, try r.fullName(a, c) });
            const object: *t.Object = @ptrFromInt(address);
            const real = if (flags & t.method_virtual != 0) b.virtualMethod(object, m) orelse m else m;
            if (b.methodFlags(real) & t.method_abstract != 0) return r.fail(error.Unsupported, "it's abstract", .{});
            // A struct's override is called on the value in its box
            const in_box = if (b.methodClass(real)) |x| b.isValueType(x) else false;
            return fromResult(r, a, b.returnType(real), try run(r, a, real, if (in_box) b.unbox(object) else object, args[1..]));
        }

        fn run(r: *R, a: Allocator, m: *t.Method, this: ?*anyopaque, args: []const Value) Error!?*t.Object {
            // The GC finds objects on the stack, so keep them there
            var slots: [16]u64 = undefined;
            var pointers: [16]?*anyopaque = undefined;
            if (args.len > pointers.len) return r.fail(error.Unsupported, "it takes more than {d}", .{pointers.len});
            var making: Making = .{ .r = r, .a = a };
            defer making.end();
            for (args, 0..) |arg, i| pointers[i] = try making.given(r.b.paramType(m, @intCast(i)) orelse return error.Failed, arg, &slots[i]);
            var thrown: ?*t.Object = null;
            const result = r.b.invoke(m, this, &pointers, &thrown);
            if (thrown) |e| return r.fail(error.Threw, "{s}", .{describe(r, a, e)});
            return result;
        }

        /// `Type: Message`, from the exception's own `Message`.
        fn describe(r: *R, a: Allocator, e: *t.Object) []const u8 {
            const b = &r.b;
            const c = b.objectClass(e) orelse return "it threw an exception";
            const name = r.fullName(a, c) catch return "it threw an exception";
            var all = look.methods(b, c, "get_Message");
            const getter = all.next() orelse return name;
            var again: ?*t.Object = null;
            const message = b.invoke(b.virtualMethod(e, getter) orelse getter, e, null, &again) orelse return name;
            if (again != null) return name;
            return std.fmt.allocPrint(a, "{s}: {s}", .{ name, readText(r, a, message) catch return name }) catch name;
        }

        fn instanceField(r: *R, a: Allocator, address: usize, name: []const u8) Error!*t.Field {
            const c = try r.objectClass(a, address);
            const f = look.findField(&r.b, c, name) orelse return r.fail(error.NotFound, "no {s} in {s}", .{ name, try r.fullName(a, c) });
            if (look.isStatic(&r.b, f)) return r.fail(error.NotFound, "{s} is static", .{name});
            return f;
        }

        pub fn get(r: *R, a: Allocator, address: usize, name: []const u8) Error!Value {
            const f = try instanceField(r, a, address, name);
            const form = formOf(&r.b, r.b.fieldType(f) orelse return error.Failed);
            if (form == .bytes) return .{ .object = address + r.b.fieldOffset(f) };
            var slot: u64 = 0;
            r.b.getValue(@ptrFromInt(address), f, &slot);
            return held(r, a, form, slot);
        }

        /// What a field of `form` has, from its bytes.
        fn held(r: *R, a: Allocator, form: Form, slot: u64) Error!Value {
            if (form == .plain) return plain(form.plain, &slot);
            const at: usize = @truncate(slot);
            if (at == 0) return .none;
            return if (form == .text) .{ .text = .from(try readText(r, a, @ptrFromInt(at))) } else .{ .object = at };
        }

        pub fn set(r: *R, a: Allocator, address: usize, name: []const u8, value: Value) Error!void {
            const f = try instanceField(r, a, address, name);
            var slot: u64 = undefined;
            var making: Making = .{ .r = r, .a = a };
            defer making.end();
            const to = try making.given(r.b.fieldType(f) orelse return error.Failed, value, &slot);
            if (!r.b.setValue(@ptrFromInt(address), f, to)) return r.fail(error.Unsupported, "can't set {s}", .{name});
        }

        /// Static or const `f`'s, a struct's by where it is, at `place`.
        pub fn getStatic(r: *R, a: Allocator, class: *t.Class, f: *t.Field, place: ?usize) Error!Value {
            const form = formOf(&r.b, r.b.fieldType(f) orelse return error.Failed);
            if (form == .bytes) return .{ .object = place orelse return r.fail(error.Unsupported, "it's a struct, so it has no address", .{}) };
            var slot: u64 = 0;
            if (!r.b.staticValue(r.b.fieldParent(f) orelse class, f, &slot)) return error.Failed;
            return held(r, a, form, slot);
        }

        pub fn setStatic(r: *R, a: Allocator, class: *t.Class, f: *t.Field, value: Value) Error!void {
            var slot: u64 = undefined;
            var making: Making = .{ .r = r, .a = a };
            defer making.end();
            const to = try making.given(r.b.fieldType(f) orelse return error.Failed, value, &slot);
            if (!r.b.setStaticValue(r.b.fieldParent(f) orelse class, f, to)) return r.fail(error.Unsupported, "can't set {s}", .{r.b.fieldName(f)});
        }
    };
}

test "numbers and flags read from their bytes" {
    const T = struct {
        fn expect(wanted: Value, kind: t.ElementType, bits: u64) !void {
            try std.testing.expectEqual(wanted, plain(kind, &bits));
        }
    };
    try T.expect(.{ .integer = -5 }, .i4, @as(u32, @bitCast(@as(i32, -5))));
    try T.expect(.{ .flag = true }, .boolean, 1);
    try T.expect(.{ .number = 0.5 }, .r4, @as(u32, @bitCast(@as(f32, 0.5))));
    try T.expect(.{ .number = 0.25 }, .r8, @bitCast(@as(f64, 0.25)));
}

test "what's a whole number, and what's one character" {
    const expect = std.testing.expectEqual;
    try expect(5, wholeOf(.{ .number = 5 }));
    try expect(null, wholeOf(.{ .number = 5.5 }));
    try expect(null, wholeOf(.{ .number = std.math.nan(f64) }));
    try expect('x', unitOf("x"));
    try expect(0x20ac, unitOf("\u{20ac}"));
    for ([_][]const u8{ "", "xy", "\u{1f600}" }) |text| try expect(null, unitOf(text));
}
