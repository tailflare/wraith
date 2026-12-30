//! What a function takes and gives as text, for `Types.call`.

const std = @import("std");
const dyn = @import("skry_dyn");
const os = @import("lib_os");
const mem = @import("host_mem");
const Names = @import("../game/Names.zig");
const Value = dyn.Value;
const Allocator = std.mem.Allocator;

/// Where location text is looked for.
pub const Places = struct { names: *Names, owner: *const Names.Owner };

/// `OutOfMemory` aside, `why` says more.
pub const Error = error{ OutOfMemory, Unsupported };

/// Parses `text` into zeroed `x`. Anything it points to is in `a`.
pub fn read(a: Allocator, x: Value, text: []const u8, places: Places, why: *Names.Problem) Error!void {
    readInto(a, x, std.mem.trim(u8, text, " \t"), places, why) catch |err| switch (err) {
        error.OutOfMemory => |e| return e,
        else => {
            if (why.message().len == 0) why.print("{s} isn't {s}", .{ if (text.len == 0) "nothing" else text, kindName(x) });
            return error.Unsupported;
        },
    };
}

fn readInto(a: Allocator, x: Value, text: []const u8, places: Places, why: *Names.Problem) !void {
    const none = std.mem.eql(u8, text, "null");
    switch (x.kind()) {
        .bool => try x.setBool(if (std.mem.eql(u8, text, "true") or std.mem.eql(u8, text, "1")) true else if (std.mem.eql(u8, text, "false") or std.mem.eql(u8, text, "0")) false else return error.WrongKind),
        .int => try x.setInt(try std.fmt.parseInt(i128, text, 0)),
        .float => try x.setFloat(try std.fmt.parseFloat(f64, text)),
        .@"enum", .error_set => x.setMember(text) catch try x.setInt(try std.fmt.parseInt(i128, text, 0)),
        .string, .cstring, .osstring => if (!none) try dyn.fill.text(a, x, try unquoted(a, text)),
        .optional => if (none) try x.setNone() else try readInto(a, try x.setSome(), text, places, why),
        .thin => try readInto(a, try x.inner(), text, places, why),
        .pointer => if (!none) try x.setAddress(try pointed(a, x, text, places, why)),
        .@"struct", .@"union", .bitfield, .array, .slice => {
            var problem: dyn.json.Problem = .{};
            dyn.json.readInto(a, x, text, &problem) catch |err| {
                if (err == error.OutOfMemory) return err;
                if (problem.path.len > 0) why.print("{s} is wrong in the JSON", .{problem.path}) else why.print("{s} isn't {s}, written as JSON", .{ text, kindName(x) });
                return err;
            };
        },
        else => return error.WrongKind,
    }
}

fn pointed(a: Allocator, x: Value, text: []const u8, places: Places, why: *Names.Problem) !u64 {
    if (isQuoted(text)) switch (charOf(x, true)) {
        .none => {},
        .narrow => return @intFromPtr((try a.dupeSentinel(u8, try unquoted(a, text), 0)).ptr),
        .wide => return @intFromPtr((try std.unicode.wtf8ToWtf16LeAllocZ(a, try unquoted(a, text))).ptr),
    };
    return try places.names.eval(places.owner, text, &.{}, why);
}

const Char = enum { none, narrow, wide };

/// The character type that pointer `x` points to, if it's text. With `loose`, numbers of the same size count too.
fn charOf(x: Value, loose: bool) Char {
    const u = x.unit;
    return switch (u.resolved(u.resolved(x.type).pointer.child)) {
        .utf8 => .narrow,
        .utf16 => .wide,
        .int => |i| if (!loose) .none else switch (i.bits) {
            8 => .narrow,
            16 => .wide,
            else => .none,
        },
        else => .none,
    };
}

fn isQuoted(text: []const u8) bool {
    return text.len >= 2 and text[0] == '"' and text[text.len - 1] == '"';
}

/// The text inside its JSON quotes, or the text itself.
fn unquoted(a: Allocator, text: []const u8) ![]const u8 {
    if (!isQuoted(text)) return text;
    return std.json.parseFromSliceLeaky([]const u8, a, text, .{ .allocate = .alloc_always }) catch |err| if (err == error.OutOfMemory) error.OutOfMemory else text[1 .. text.len - 1];
}

fn kindName(x: Value) []const u8 {
    if (x.decl()) |d| return x.unit.decl(d).name;
    return switch (x.kind()) {
        .bool => "true or false",
        .int => "a number in range",
        .float => "a number",
        .pointer => "an address in the game",
        .optional => "null or a value",
        .array, .slice => "a list",
        else => "something text can give",
    };
}

/// What the game gave, its texts read into `a` on the way. Nothing it points to is trusted to be there.
pub fn write(a: Allocator, w: *std.Io.Writer, x: Value, names: *Names) error{ WriteFailed, OutOfMemory }!void {
    writeValue(a, w, x, names) catch |err| switch (err) {
        error.WriteFailed, error.OutOfMemory => |e| return e,
        else => try w.writeByte('?'),
    };
}

fn writeValue(a: Allocator, w: *std.Io.Writer, x: Value, names: *Names) !void {
    switch (x.kind()) {
        .void => {},
        .bool => try w.print("{}", .{try x.boolean()}),
        .int => try w.print("{d}", .{try x.int()}),
        .float => try w.print("{d}", .{try x.decimal()}),
        .@"enum", .error_set => if (try x.member()) |m| try w.writeAll(m) else try w.print("{d}", .{try x.int()}),
        .string => try writeText(a, w, x.word(0), x.word(x.wordSize()), .narrow),
        .cstring => try writeText(a, w, x.word(0), null, .narrow),
        .osstring => try writeText(a, w, x.word(0), null, if (x.unit.variants[x.variant].platform.os() == .windows) .wide else .narrow),
        .optional => if (try x.some()) |v| try writeValue(a, w, v, names) else try w.writeAll("null"),
        .thin => try writeValue(a, w, try x.inner(), names),
        .pointer => {
            const at = try x.address();
            if (at == 0) return w.writeAll("null");
            try w.print("0x{X}", .{at});
            const char = charOf(x, false);
            if (char != .none) {
                try w.writeByte(' ');
                try writeText(a, w, at, null, char);
            } else if (try names.nameOf(a, @intCast(at))) |n| {
                defer a.free(n);
                try w.print(" {s}", .{n});
            }
        },
        .array => {
            try w.writeByte('[');
            for (0..@intCast(try x.len())) |i| {
                if (i > 0) try w.writeAll(", ");
                try write(a, w, try x.element(i), names);
            }
            try w.writeByte(']');
        },
        .slice => try w.print("{d} at 0x{X}", .{ x.word(x.wordSize()), x.word(0) }),
        .@"struct", .bitfield => {
            try w.writeByte('{');
            var any = false;
            try writeFields(a, w, x, names, &any);
            try w.writeByte('}');
        },
        else => return error.WrongKind,
    }
}

fn writeFields(a: Allocator, w: *std.Io.Writer, x: Value, names: *Names, any: *bool) !void {
    const is_bits = x.kind() == .bitfield;
    if (!is_bits) if (try x.base()) |b| try writeFields(a, w, b, names, any);
    for (try x.fields(), 0..) |f, i| {
        if (!f.only.contains(x.variant)) continue;
        if (any.*) try w.writeAll(", ");
        any.* = true;
        try w.print("\"{s}\": ", .{f.name});
        if (!is_bits) {
            try write(a, w, try x.field(@intCast(i)), names);
            continue;
        }
        const n = try x.bits(@intCast(i));
        if (f.type != null and x.unit.resolved(f.type.?) == .bool) try w.print("{}", .{n != 0}) else try w.print("{d}", .{n});
    }
}

/// Writes the text at `at` in quotes, up to `len` or its zero, as far as it can be read.
fn writeText(a: Allocator, w: *std.Io.Writer, at: u64, len: ?u64, char: Char) !void {
    if (at == 0) return w.writeAll("null");
    const bytes = try textAt(a, at, len, if (char == .wide) 2 else 1);
    defer a.free(bytes);
    if (char != .wide) return std.json.Stringify.encodeJsonString(bytes, .{}, w);
    const units = try a.alloc(u16, bytes.len / 2);
    defer a.free(units);
    @memcpy(std.mem.sliceAsBytes(units), bytes);
    const text = try std.unicode.wtf16LeToWtf8Alloc(a, units);
    defer a.free(text);
    try std.json.Stringify.encodeJsonString(text, .{}, w);
}

/// `len` characters of `size` bytes, or up to a zero.
fn textAt(a: Allocator, at: u64, len: ?u64, size: usize) ![]u8 {
    const page = os.memory.page_size;
    const most: u64 = if (len) |n| n *| size else std.math.maxInt(u64);
    var out: std.ArrayList(u8) = .empty;
    errdefer out.deinit(a);
    var looked: usize = 0;
    while (out.items.len < most) {
        // A page at a time, as the next may not be readable
        const from = std.math.cast(usize, at +% out.items.len) orelse break;
        const n: usize = @intCast(@min(page - from % page, most - out.items.len));
        mem.Memory.local.read(from, try out.addManyAsSlice(a, n)) catch {
            out.items.len -= n;
            break;
        };
        if (len == null) while (looked + size <= out.items.len) : (looked += size) if (std.mem.allEqual(u8, out.items[looked..][0..size], 0)) {
            out.items.len = looked;
            return out.toOwnedSlice(a);
        };
    }
    out.items.len -= out.items.len % size;
    return out.toOwnedSlice(a);
}

const tests = struct {
    const lang = @import("skry_lang");
    const Unit = lang.Unit;

    const testing = std.testing;

    test "arguments and results as text" {
        var arena: std.heap.ArenaAllocator = .init(testing.allocator);
        defer arena.deinit();
        const a = arena.allocator();
        var diagnostics: std.ArrayList(lang.CheckDiagnostic) = .empty;
        const u = try lang.check(a, &.{.{ .path = "game.skry", .source =
            \\namespace Game;
            \\enum Side: u8 { left, right = 5 }
            \\bitfield Flags: u32 { alive: bool, level: u8: 7 }
            \\struct Spot { x: f32, y: f32 }
            \\struct Player { health: i32, side: Side, flags: Flags, at: Spot, next: ?*Player }
            \\const flag: bool = true;
            \\[Export("game.dll")] fn all(on: bool, small: u8, part: f32, side: Side, spot: Spot, name: string, title: cstring, path: osstring, letters: *utf8, maybe: ?i32, player: ?*Player, three: [3]i16) Player;
        }}, .{}, &diagnostics);
        const variant = u.variant(dyn.platform.?, &.{}).?;
        const f = u.decl(u.find("Game.all").?).kind.function;
        var names: Names = undefined;
        try names.init(testing.allocator);
        defer names.deinit();
        const owner: Names.Owner = .{ .id = "test" };
        const places: Places = .{ .names = &names, .owner = &owner };

        const Case = struct { []const u8, []const u8, []const u8 };
        for ([_]Case{
            .{ "on", "true", "true" },
            .{ "small", " 0xff ", "255" },
            .{ "part", "1.5", "1.5" },
            .{ "side", "right", "right" },
            .{ "side", "3", "3" },
            .{ "spot", "{\"x\": 1, \"y\": -2.5}", "{\"x\": 1, \"y\": -2.5}" },
            .{ "name", "plain", "\"plain\"" },
            .{ "name", "\"a \\\"b\\\"\"", "\"a \\\"b\\\"\"" },
            .{ "title", "null", "null" },
            .{ "title", "\"\"", "\"\"" },
            .{ "path", "héllo", "\"héllo\"" },
            .{ "maybe", "null", "null" },
            .{ "maybe", "7", "7" },
            .{ "player", "null", "null" },
            .{ "player", "0x10", "0x10" },
            .{ "three", "[1, 2, 3]", "[1, 2, 3]" },
        }) |case| {
            errdefer std.debug.print("{s}: {s}\n", .{ case[0], case[1] });
            const x = try dyn.fill.make(a, &u, variant, typeNamed(f, case[0]));
            var why: Names.Problem = .init(a);
            try read(a, x, case[1], places, &why);
            var out: std.Io.Writer.Allocating = .init(a);
            try write(a, &out.writer, x, &names);
            try testing.expectEqualStrings(case[2], out.written());
        }
        // All of it, over more than a page
        const long: [10_000]u8 = @splat('x');
        for ([_][]const u8{ "name", "title", "path" }) |name| {
            const x = try dyn.fill.make(a, &u, variant, typeNamed(f, name));
            var why: Names.Problem = .init(a);
            try read(a, x, &long, places, &why);
            var said: std.Io.Writer.Allocating = .init(a);
            try write(a, &said.writer, x, &names);
            try testing.expectEqualStrings("\"" ++ long ++ "\"", said.written());
        }

        const letters = try dyn.fill.make(a, &u, variant, typeNamed(f, "letters"));
        var none: Names.Problem = .init(a);
        try read(a, letters, "\"abc\"", places, &none);
        var out: std.Io.Writer.Allocating = .init(a);
        try write(a, &out.writer, letters, &names);
        try testing.expect(std.mem.endsWith(u8, out.written(), " \"abc\""));

        // Invalid ones are reported
        for ([_][2][]const u8{ .{ "on", "maybe" }, .{ "small", "256" }, .{ "part", "x" }, .{ "side", "up" }, .{ "spot", "{\"z\": 1}" }, .{ "player", "nowhere" }, .{ "three", "[1]" } }) |case| {
            errdefer std.debug.print("{s}: {s}\n", .{ case[0], case[1] });
            var why: Names.Problem = .init(a);
            const x = try dyn.fill.make(a, &u, variant, typeNamed(f, case[0]));
            try testing.expectError(error.Unsupported, read(a, x, case[1], places, &why));
            try testing.expect(why.message().len > 0);
        }

        // A whole struct, with nothing there to point to
        const player = try dyn.fill.make(a, &u, variant, f.signature.ret);
        try (try (try player.get("next")).setSome()).setAddress(0x10);
        try (try player.get("flags")).setBits(0, 1);
        out = .init(a);
        try write(a, &out.writer, player, &names);
        try testing.expectEqualStrings(
            \\{"health": 0, "side": left, "flags": {"alive": true, "level": 0}, "at": {"x": 0, "y": 0}, "next": 0x10}
        , out.written());
    }

    fn typeNamed(f: Unit.Function, name: []const u8) Unit.TypeId {
        for (f.signature.params) |p| if (std.mem.eql(u8, p.name, name)) return p.type;
        unreachable;
    }
};

test {
    _ = tests;
}
