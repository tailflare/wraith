//! Reads and writes an address list entry's value, by its kind.

const std = @import("std");
const mem = @import("host_mem");
const W = @import("wraith").Wraith;
const values = mem.values;
const Entry = W.ListEntry;

pub const Error = error{ OutOfMemory, InvalidValue, TooLong };

pub fn sizeOf(e: Entry) usize {
    return values.sizeOf(e.kind) orelse if (e.length == 0) 32 else e.length;
}

fn inHex(e: Entry) bool {
    return e.hex and switch (e.kind) {
        .f32, .f64, .text, .utf16, .bytes => false,
        else => true,
    };
}

/// Shows `raw` as text, allocated with `a`. Strings stop at their 0.
pub fn show(a: std.mem.Allocator, e: Entry, raw: []const u8) error{OutOfMemory}![]const u8 {
    var room: [8]u8 = undefined;
    const bytes = values.turned(e.kind, e.bigEndian, raw, &room);
    if (inHex(e)) {
        var word: [8]u8 = @splat(0);
        @memcpy(word[0..bytes.len], bytes);
        return std.fmt.allocPrint(a, "0x{X}", .{std.mem.readInt(u64, &word, .little)});
    }
    const seen = switch (e.kind) {
        .text => bytes[0 .. std.mem.findScalar(u8, bytes, 0) orelse bytes.len],
        .utf16 => wide: {
            var n: usize = 0;
            while (n + 2 <= bytes.len and (bytes[n] != 0 or bytes[n + 1] != 0)) n += 2;
            break :wide bytes[0..n];
        },
        else => bytes,
    };
    return values.format(e.kind, seen, try a.alloc(u8, @max(512, bytes.len * 3)));
}

/// Parses `text` into bytes, allocated with `a`.
pub fn read(a: std.mem.Allocator, e: Entry, text: []const u8) Error![]const u8 {
    const t = std.mem.trim(u8, text, " \t");
    if (values.sizeOf(e.kind)) |size| {
        const word = try a.create([8]u8);
        const bits: u64 = switch (e.kind) {
            .f32 => @as(u32, @bitCast(@as(f32, @floatCast(try number(e.kind, t))))),
            .f64 => @bitCast(try number(e.kind, t)),
            else => @truncate(@as(u128, @bitCast(try whole(e, t)))),
        };
        std.mem.writeInt(u64, word, bits, .little);
        if (e.bigEndian) std.mem.reverse(u8, word[0..size]);
        return word[0..size];
    }
    const most = sizeOf(e);
    if (e.kind != .bytes and text.len == 0) return a.dupe(u8, (&[2]u8{ 0, 0 })[0..values.alignmentOf(e.kind)]);
    const all = values.parsePattern(a, e.kind, if (e.kind == .bytes) t else text) catch |err| return if (err == error.OutOfMemory) error.OutOfMemory else error.InvalidValue;
    if (all.len > most) return error.TooLong;
    // Text gets a 0 at the end if there's space
    const end = if (e.kind == .bytes) 0 else values.alignmentOf(e.kind);
    const out = try a.alloc(u8, if (all.len + end <= most) all.len + end else all.len);
    @memset(out, 0);
    for (all, out[0..all.len]) |b, *to| to.* = b orelse return error.InvalidValue;
    return out;
}

fn number(kind: values.Kind, text: []const u8) Error!f64 {
    return (values.parseOperand(kind, text) catch return error.InvalidValue).value;
}

fn whole(e: Entry, text: []const u8) Error!i128 {
    var buf: [32]u8 = undefined;
    // Values shown as hex are also typed as hex, with or without `0x`
    const plain = e.hex and !std.mem.startsWith(u8, text, "0x") and !std.mem.startsWith(u8, text, "-");
    const said = if (plain) std.fmt.bufPrint(&buf, "0x{s}", .{text}) catch return error.InvalidValue else text;
    return (values.parseOperand(e.kind, said) catch return error.InvalidValue).int;
}

const tests = struct {
    const testing = std.testing;

    test "values are shown and typed as their kind and length say" {
        var arena: std.heap.ArenaAllocator = .init(testing.allocator);
        defer arena.deinit();
        const a = arena.allocator();
        for ([_]struct { Entry, []const u8, []const u8, []const u8 }{
            .{ .{ .kind = .i32 }, "-5", "\xFB\xFF\xFF\xFF", "-5" },
            .{ .{ .kind = .u16, .hex = true }, "ff", "\xFF\x00", "0xFF" },
            .{ .{ .kind = .i8, .hex = true }, "-1", "\xFF", "0xFF" },
            .{ .{ .kind = .u32 }, "0x10", "\x10\x00\x00\x00", "16" },
            .{ .{ .kind = .f32, .hex = true }, "1.5", "\x00\x00\xC0\x3F", "1.5" },
            .{ .{ .kind = .i32, .bigEndian = true }, "-5", "\xFF\xFF\xFF\xFB", "-5" },
            .{ .{ .kind = .u16, .hex = true, .bigEndian = true }, "102", "\x01\x02", "0x102" },
            .{ .{ .kind = .f32, .bigEndian = true }, "1.5", "\x3F\xC0\x00\x00", "1.5" },
            .{ .{ .kind = .text, .bigEndian = true }, "hi", "hi\x00", "hi" },
            .{ .{ .kind = .text }, "hi", "hi\x00", "hi" },
            .{ .{ .kind = .text, .length = 2 }, "hi", "hi", "hi" },
            .{ .{ .kind = .text }, "", "\x00", "" },
            .{ .{ .kind = .utf16, .length = 6 }, "hi", "h\x00i\x00\x00\x00", "hi" },
            .{ .{ .kind = .bytes, .length = 2 }, "48 8B", "\x48\x8B", "48 8B" },
        }) |x| {
            const bytes = try read(a, x[0], x[1]);
            try testing.expectEqualSlices(u8, x[2], bytes);
            try testing.expectEqualStrings(x[3], try show(a, x[0], bytes));
        }
        for ([_]struct { Entry, []const u8, Error }{
            .{ .{ .kind = .i32 }, "nope", error.InvalidValue },
            .{ .{ .kind = .u8 }, "256", error.InvalidValue },
            .{ .{ .kind = .bytes }, "48 ??", error.InvalidValue },
            .{ .{ .kind = .bytes }, "", error.InvalidValue },
            .{ .{ .kind = .text, .length = 2 }, "hey", error.TooLong },
        }) |x| try testing.expectError(x[2], read(a, x[0], x[1]));
    }
};

test {
    _ = tests;
}
