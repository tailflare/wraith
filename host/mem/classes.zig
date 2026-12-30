//! Finds a C++ class's table by the class's name, from MSVC's type information. That survives updates better than bytes.

const std = @import("std");
const Mode = @import("host_asm").insn.Mode;
const Data = @import("refs.zig").Data;

/// An image's data sections, where it's loaded.
pub const Image = struct {
    data: []const Data,

    /// What x64's type information counts from.
    base: usize,

    mode: Mode,

    fn pointerSize(i: Image) usize {
        return if (i.mode == .x64) 8 else 4;
    }

    fn at(i: Image, address: usize, comptime T: type) ?T {
        for (i.data) |d| {
            if (address < d.base or address - d.base + @sizeOf(T) > d.bytes.len) continue;
            return std.mem.readInt(T, d.bytes[address - d.base ..][0..@sizeOf(T)], .little);
        }
        return null;
    }

    fn pointerAt(i: Image, address: usize) ?usize {
        if (i.mode == .x86) return i.at(address, u32) orelse return null;
        return std.math.cast(usize, i.at(address, u64) orelse return null);
    }

    fn textAt(i: Image, address: usize) ?[]const u8 {
        for (i.data) |d| {
            if (address < d.base or address - d.base >= d.bytes.len) continue;
            const rest = d.bytes[address - d.base ..];
            return rest[0 .. std.mem.indexOfScalar(u8, rest, 0) orelse return null];
        }
        return null;
    }
};

/// A `RTTICompleteObjectLocator`'s start. x64's others are offsets from the image.
const Locator = struct {
    const signature = 0;
    const offset = 4;
    const descriptor = 12;
    const self = 20;
};

/// The tables of class `name`, like `ed9::Application`, or as MSVC writes it, like `.?AVApplication@ed9@@`. Not those of bases past its first.
pub fn find(arena: std.mem.Allocator, image: Image, name: []const u8) ![]const usize {
    var out: std.ArrayList(usize) = .empty;
    const kinds: []const []const u8 = if (std.mem.startsWith(u8, name, ".?A")) &.{name} else &.{ try mangled(arena, 'V', name), try mangled(arena, 'U', name) };
    for (kinds) |text| for (image.data) |d| {
        var from: usize = 0;
        while (std.mem.indexOfPos(u8, d.bytes, from, text)) |i| {
            from = i + 1;
            if (i + text.len >= d.bytes.len or d.bytes[i + text.len] != 0) continue;
            const descriptor = d.base + i - 2 * image.pointerSize();
            try tablesOf(arena, image, descriptor, &out);
        }
    };
    std.mem.sort(usize, out.items, {}, std.sort.asc(usize));
    return out.items;
}

fn tablesOf(arena: std.mem.Allocator, image: Image, descriptor: usize, out: *std.ArrayList(usize)) !void {
    const named = std.math.cast(u32, if (image.mode == .x64) descriptor -% image.base else descriptor) orelse return;
    for (image.data) |d| for (alignedIn(u32, d.bytes), 0..) |word, i| {
        if (std.mem.littleToNative(u32, word) != named or i * 4 < Locator.descriptor) continue;
        const locator = d.base + i * 4 - Locator.descriptor;
        if (!isMain(image, locator)) continue;
        switch (image.mode) {
            .x64 => try pointersTo(arena, u64, image, locator, out),
            .x86 => try pointersTo(arena, u32, image, locator, out),
        }
    };
}

/// The table follows a pointer to its locator.
fn pointersTo(arena: std.mem.Allocator, comptime Pointer: type, image: Image, locator: usize, out: *std.ArrayList(usize)) !void {
    for (image.data) |d| for (alignedIn(Pointer, d.bytes), 0..) |word, i| {
        if (std.mem.littleToNative(Pointer, word) == locator) try out.append(arena, d.base + (i + 1) * @sizeOf(Pointer));
    };
}

/// Whether there's a locator there, for the start of its object.
fn isMain(image: Image, locator: usize) bool {
    const signature = image.at(locator + Locator.signature, u32) orelse return false;
    if (image.at(locator + Locator.offset, u32) != 0) return false;
    if (image.mode == .x86) return signature == 0;
    return signature == 1 and image.at(locator + Locator.self, u32) == @as(u32, @truncate(locator -% image.base));
}

/// The class whose table `address` is, as `find` takes it, or null.
pub fn nameOf(arena: std.mem.Allocator, image: Image, address: usize) !?[]const u8 {
    const locator = image.pointerAt(address -% image.pointerSize()) orelse return null;
    if (!isMain(image, locator)) return null;
    const named: usize = image.at(locator + Locator.descriptor, u32) orelse return null;
    const descriptor = if (image.mode == .x64) image.base + named else named;
    const text = image.textAt(descriptor + 2 * image.pointerSize()) orelse return null;
    if (!std.mem.startsWith(u8, text, ".?A") or text.len < 5) return null;
    return try plain(arena, text);
}

pub const Slot = struct { class: []const u8, index: usize };

/// Each class table that has `function`, and where.
pub fn slotsOf(arena: std.mem.Allocator, image: Image, function: usize) ![]const Slot {
    var out: std.ArrayList(Slot) = .empty;
    const size = image.pointerSize();
    var pointers: std.ArrayList(usize) = .empty;
    switch (image.mode) {
        .x64 => try pointersTo(arena, u64, image, function, &pointers),
        .x86 => try pointersTo(arena, u32, image, function, &pointers),
    }
    for (pointers.items) |after| {
        var table = after - size;
        var index: usize = 0;
        while (index < max_slots) : ({
            index += 1;
            table -= size;
        }) {
            if (try nameOf(arena, image, table)) |class| {
                try out.append(arena, .{ .class = class, .index = index });
                break;
            }
            if ((image.pointerAt(table - size) orelse 0) == 0) break;
        }
    }
    return out.items;
}

/// How far back a table's start is looked for. More than any class has.
const max_slots = 4096;

fn alignedIn(comptime T: type, bytes: []const u8) []align(1) const T {
    return std.mem.bytesAsSlice(T, bytes[0 .. bytes.len - bytes.len % @sizeOf(T)]);
}

/// `ed9::Application` as `.?AVApplication@ed9@@`.
fn mangled(arena: std.mem.Allocator, kind: u8, name: []const u8) ![]const u8 {
    var out: std.ArrayList(u8) = .empty;
    try out.print(arena, ".?A{c}", .{kind});
    var parts = std.mem.splitBackwardsSequence(u8, name, "::");
    while (parts.next()) |part| try out.print(arena, "{s}@", .{part});
    try out.append(arena, '@');
    return out.items;
}

/// The other way, or `text` itself for what isn't only names, like a template's.
fn plain(arena: std.mem.Allocator, text: []const u8) ![]const u8 {
    const names = std.mem.cutSuffix(u8, text[4..], "@@") orelse return text;
    if (std.mem.indexOfAny(u8, names, "?$") != null) return text;
    var out: std.ArrayList(u8) = .empty;
    var parts = std.mem.splitBackwardsScalar(u8, names, '@');
    while (parts.next()) |part| {
        if (part.len == 0) return text;
        if (out.items.len > 0) try out.appendSlice(arena, "::");
        try out.appendSlice(arena, part);
    }
    return out.items;
}

const tests = struct {
    const testing = std.testing;

    test "names as MSVC writes them, and back" {
        var arena: std.heap.ArenaAllocator = .init(testing.allocator);
        defer arena.deinit();
        const a = arena.allocator();
        for ([_][2][]const u8{ .{ "ed9::Application", ".?AVApplication@ed9@@" }, .{ "App", ".?AVApp@@" }, .{ "a::b::C", ".?AVC@b@a@@" } }) |x| {
            try testing.expectEqualStrings(x[1], try mangled(a, 'V', x[0]));
            try testing.expectEqualStrings(x[0], try plain(a, x[1]));
        }
        try testing.expectEqualStrings(".?AV?$List@H@@", try plain(a, ".?AV?$List@H@@"));
    }

    /// An image with class `a::B`'s table of two functions at 0x100, and a second base's.
    fn Fake(comptime mode: Mode) type {
        return struct {
            const Pointer = if (mode == .x64) u64 else u32;
            const size = @sizeOf(Pointer);
            const base = 0x40_0000;

            fn make(bytes: *[0x200]u8) void {
                @memset(bytes, 0);
                const text = ".?AVB@a@@";
                @memcpy(bytes[0x10 + 2 * size ..][0..text.len], text);
                for ([_]usize{ 0x40, 0x60 }, [_]u32{ 0, 8 }, [_]usize{ 0x100, 0x140 }) |locator, offset, table| {
                    put(u32, bytes, locator, @intFromBool(mode == .x64));
                    put(u32, bytes, locator + 4, offset);
                    put(u32, bytes, locator + 12, if (mode == .x64) 0x10 else base + 0x10);
                    if (mode == .x64) put(u32, bytes, locator + 20, @intCast(locator));
                    put(Pointer, bytes, table - size, @intCast(base + locator));
                    put(Pointer, bytes, table, 0x50_0000);
                    put(Pointer, bytes, table + size, @intCast(0x50_0000 + table));
                }
            }

            fn put(comptime T: type, bytes: *[0x200]u8, at: usize, value: T) void {
                std.mem.writeInt(T, bytes[at..][0..@sizeOf(T)], value, .little);
            }
        };
    }

    test "a class's table by its name, its name from the table, and what's in it" {
        inline for (.{ .x64, .x86 }) |mode| {
            const F = Fake(mode);
            var bytes: [0x200]u8 = undefined;
            F.make(&bytes);
            var arena: std.heap.ArenaAllocator = .init(testing.allocator);
            defer arena.deinit();
            const a = arena.allocator();
            const image: Image = .{ .data = &.{.{ .bytes = &bytes, .base = F.base }}, .base = F.base, .mode = mode };
            try testing.expectEqualSlices(usize, &.{F.base + 0x100}, try find(a, image, "a::B"));
            try testing.expectEqualSlices(usize, &.{F.base + 0x100}, try find(a, image, ".?AVB@a@@"));
            try testing.expectEqual(0, (try find(a, image, "B")).len);
            try testing.expectEqualStrings("a::B", (try nameOf(a, image, F.base + 0x100)).?);
            try testing.expectEqual(null, try nameOf(a, image, F.base + 0x100 + F.size));
            const slots = try slotsOf(a, image, 0x50_0100);
            try testing.expectEqual(1, slots.len);
            try testing.expectEqualStrings("a::B", slots[0].class);
            try testing.expectEqual(1, slots[0].index);
        }
    }
};

test {
    _ = tests;
}
