//! Kinds of values, as they're shown and chosen.

const std = @import("std");
const W = @import("wraith").Wraith;

pub const Kind = struct { is: W.ValueKind, label: []const u8, hint: [:0]const u8 = "100, -1 or 0x64" };

pub const all = [_]Kind{
    .{ .is = .i8, .label = "i8" },
    .{ .is = .u8, .label = "u8" },
    .{ .is = .i16, .label = "i16" },
    .{ .is = .u16, .label = "u16" },
    .{ .is = .i32, .label = "i32" },
    .{ .is = .u32, .label = "u32" },
    .{ .is = .i64, .label = "i64" },
    .{ .is = .u64, .label = "u64" },
    .{ .is = .f32, .label = "f32", .hint = "1.5 finds 1.46 to 1.54" },
    .{ .is = .f64, .label = "f64", .hint = "1.5 finds 1.46 to 1.54" },
    .{ .is = .text, .label = "text", .hint = "Text" },
    .{ .is = .utf16, .label = "UTF-16", .hint = "Text" },
    .{ .is = .bytes, .label = "bytes", .hint = "48 8B ?? 05" },
};

pub fn of(is: W.ValueKind) *const Kind {
    return &all[at(is)];
}

pub fn at(is: W.ValueKind) usize {
    return for (all, 0..) |k, i| {
        if (k.is == is) break i;
    } else 0;
}

pub fn isNumber(kind: W.ValueKind) bool {
    return switch (kind) {
        .text, .utf16, .bytes => false,
        else => true,
    };
}

pub fn isWhole(kind: W.ValueKind) bool {
    return isNumber(kind) and kind != .f32 and kind != .f64;
}

/// Whether its bytes can be the other way round.
pub fn hasOrder(kind: W.ValueKind) bool {
    return isNumber(kind) and kind != .i8 and kind != .u8;
}

/// The label of each.
pub const labels: [all.len][]const u8 = labels: {
    var out: [all.len][]const u8 = undefined;
    for (all, &out) |k, *label| label.* = k.label;
    break :labels out;
};

/// The label of `kind`, saying so if it's `big` endian.
pub fn labelOf(kind: W.ValueKind, big: bool) []const u8 {
    return if (big and hasOrder(kind)) big_labels[at(kind)] else of(kind).label;
}

const big_labels: [all.len][]const u8 = labels: {
    var out: [all.len][]const u8 = undefined;
    for (all, &out) |k, *label| label.* = k.label ++ " BE";
    break :labels out;
};

/// The one called `label`, as it can be typed.
pub fn called(label: []const u8) ?W.ValueKind {
    const t = std.mem.trim(u8, label, " ");
    return for (all) |k| {
        if (std.ascii.eqlIgnoreCase(k.label, t)) break k.is;
    } else null;
}

/// What `size` bytes most likely are.
pub fn ofSize(size: usize) W.ValueKind {
    return switch (size) {
        1 => .u8,
        2 => .u16,
        4 => .i32,
        8 => .u64,
        else => .bytes,
    };
}

pub fn sizeOf(e: *const W.ListEntry) usize {
    return switch (e.kind) {
        .i8, .u8 => 1,
        .i16, .u16 => 2,
        .i32, .u32, .f32 => 4,
        .i64, .u64, .f64 => 8,
        else => lengthOf(e),
    };
}

/// Of text and bytes.
pub fn lengthOf(e: *const W.ListEntry) u32 {
    return if (e.length == 0) 32 else e.length;
}

const tests = struct {
    test labelOf {
        try std.testing.expectEqualStrings("i32 BE", labelOf(.i32, true));
        try std.testing.expectEqualStrings("u8", labelOf(.u8, true));
    }
};

test {
    _ = tests;
}
