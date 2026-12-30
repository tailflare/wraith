//! Finds code by text it uses, like an assert's function name, which survives updates better than bytes.

const std = @import("std");

const root = @import("root.zig");
const sig_maker = @import("sig_maker.zig");
const Memory = @import("Memory.zig");
const originals = @import("originals.zig");
const CodeSource = originals.CodeSource;

/// Some of a module's data, where it's loaded.
pub const Data = struct { bytes: []const u8, base: usize };

/// Finds `text` in `data` as a whole string, starting at `from`.
pub fn nextText(data: []const u8, text: []const u8, from: usize) ?usize {
    if (text.len == 0) return null;
    var at = from;
    while (std.mem.indexOfPos(u8, data, at, text)) |i| : (at = i + 1) {
        const end = i + text.len;
        if (end >= data.len or data[end] != 0) continue;
        if (i > 0 and isTextByte(data[i - 1])) continue;
        return i;
    }
    return null;
}

fn isTextByte(b: u8) bool {
    return (b >= 0x20 and b < 0x7F) or b >= 0x80;
}

/// Instructions in `code` that point to `text`, lowest first. Stops after `limit`.
pub fn find(arena: std.mem.Allocator, code: []const u8, code_base: usize, data: []const Data, text: []const u8, limit: usize) ![]usize {
    return findIn(arena, code, code_base, data, text, limit, .native);
}

/// `find` in code of either kind, like a 32-bit exe read from disk.
pub fn findIn(arena: std.mem.Allocator, code: []const u8, code_base: usize, data: []const Data, text: []const u8, limit: usize, mode: @import("host_asm").insn.Mode) ![]usize {
    var out: std.ArrayList(usize) = .empty;
    for (data) |d| {
        var at: usize = 0;
        while (nextText(d.bytes, text, at)) |i| : (at = i + 1) {
            for (try sig_maker.references(arena, code, code_base, d.base + i, .{ .max_refs = limit, .immediates = true, .mode = mode })) |r| {
                if (std.mem.indexOfScalar(usize, out.items, r) == null) try out.append(arena, r);
            }
            if (out.items.len >= limit) break;
        }
    }
    std.mem.sort(usize, out.items, {}, std.sort.asc(usize));
    return out.items;
}

/// Whether the instruction at `at` still points at `text` in one of `data`, to trust a cached one.
pub fn pointsAtText(code: []const u8, code_base: usize, at: usize, data: []const Data, text: []const u8) bool {
    if (at < code_base or at - code_base >= code.len) return false;
    for (data) |d| {
        var from: usize = 0;
        while (nextText(d.bytes, text, from)) |i| : (from = i + 1) {
            if (sig_maker.refersAt(code, code_base, at, d.base + i)) return true;
        }
    }
    return false;
}

/// `source`'s copy of the code from `start`, or null.
pub fn codeOf(start: usize, len: usize, source: CodeSource) ?[]const u8 {
    if (source != .live) return if (originals.find(source, start, len)) |p| p[0..len] else null;
    return Memory.local.direct(start, len);
}

/// The readable sections of the module holding `code_start`, but the code's own, in `arena`.
pub fn dataOf(arena: std.mem.Allocator, code_start: usize) ![]Data {
    const module = try root.Module.containing(code_start);
    var out: std.ArrayList(Data) = .empty;
    var sections = try module.sections();
    while (sections.next()) |s| {
        if (s.start <= code_start and code_start < s.start + s.len) continue;
        if (!root.isReadable(s.start, s.len)) continue;
        const bytes = Memory.local.direct(s.start, s.len) orelse continue;
        try out.append(arena, .{ .bytes = bytes, .base = s.start });
    }
    return out.items;
}

/// Every reference to `text` in `source`'s copy of the code from `start`, up to `limit`, in `arena`.
pub fn inCode(arena: std.mem.Allocator, start: usize, len: usize, source: CodeSource, text: []const u8, limit: usize) ![]usize {
    const code = codeOf(start, len, source) orelse return if (source == .live) error.Unreadable else error.NoOriginalCopy;
    return find(arena, code, start, try dataOf(arena, start), text, limit);
}

const tests = struct {
    const testing = std.testing;

    test "text as a string of its own" {
        const data = "xx\x00fdk::Manager::Load\x00Manager::Load\x00fdk::Manager::LoadLayout\x00";
        try testing.expectEqual(3, nextText(data, "fdk::Manager::Load", 0).?);
        // The tail of a longer one doesn't count, nor one that carries on
        try testing.expectEqual(null, nextText(data, "Load", 0));
        try testing.expectEqual(22, nextText(data, "Manager::Load", 0).?);
        try testing.expectEqual(null, nextText(data, "fdk::Manager::Lo", 0));
    }

    test "code found by the text it points at" {
        // Data, then code with a lea rax, [rip+rel] at 4 pointing at "hello"
        var data: [16]u8 = @splat(0);
        @memcpy(data[2..7], "hello");
        var code = [_]u8{ 0x90, 0x90, 0x90, 0x90, 0x48, 0x8D, 0x05, 0, 0, 0, 0, 0xC3 };
        const data_base: usize = 0x1000;
        const code_base: usize = 0x2000;
        if (@sizeOf(usize) == 8) {
            const rel: i32 = @intCast(@as(isize, @intCast(data_base + 2)) - @as(isize, @intCast(code_base + 11)));
            std.mem.writeInt(i32, code[7..11], rel, .little);
        } else {
            // x86 has no rip, so it's mov eax, [abs]
            code = .{ 0x90, 0x90, 0x90, 0x90, 0x90, 0xA1, 0, 0, 0, 0, 0xC3, 0x90 };
            std.mem.writeInt(u32, code[6..10], @intCast(data_base + 2), .little);
        }
        var arena: std.heap.ArenaAllocator = .init(testing.allocator);
        defer arena.deinit();
        const datas = [_]Data{.{ .bytes = &data, .base = data_base }};
        const got = try find(arena.allocator(), &code, code_base, &datas, "hello", 8);
        try testing.expectEqual(1, got.len);
        const at = got[0];
        try testing.expect(pointsAtText(&code, code_base, at, &datas, "hello"));
        try testing.expect(!pointsAtText(&code, code_base, at, &datas, "help"));
    }
};

test {
    _ = tests;
}
