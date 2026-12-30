//! Follows calls and jumps, nearest first, for an instruction touching an offset.

const std = @import("std");
const W = @import("wraith").Wraith;
const insn = @import("insn.zig");

/// Instructions read of one function before it's given up on.
const most_instructions = 4096;

/// Further than one function's read. A branch past it goes to a part the compiler put elsewhere.
const far = most_instructions * 16;

pub const Found = W.FoundAccess;

/// `source.read(at, buf)` gives what's readable at `at`, up to `buf.len`.
pub fn findAccess(a: std.mem.Allocator, source: anytype, start: usize, search: W.AccessSearch, mode: insn.Mode) error{OutOfMemory}!?Found {
    // `function` is where the one it's part of starts, and `end` where that ends, if it was put elsewhere
    const Next = struct { at: usize, depth: u32, function: usize, end: usize = 0 };
    var queue: std.ArrayList(Next) = .empty;
    defer queue.deinit(a);
    var seen: std.AutoHashMapUnmanaged(usize, void) = .empty;
    defer seen.deinit(a);
    try queue.append(a, .{ .at = start, .depth = 0, .function = start });
    try seen.put(a, start, {});
    var i: usize = 0;
    while (i < queue.items.len and i < search.most) : (i += 1) {
        const function = queue.items[i];
        const parts = queue.items.len;
        // Past the furthest forward branch, a ret or jump ends it
        var furthest = function.at;
        var at = function.at;
        var chunk: Chunk = .{};
        var loaded: ?insn.Step.Load = null;
        for (0..most_instructions) |_| {
            const there = chunk.at(source, at);
            if (there.len == 0) break;
            const step = insn.stepIn(there, at, search, mode) catch break;
            if (step.touches) return .{ .address = at, .function = function.function, .depth = function.depth };
            if (step.loaded) |l| loaded = l;
            const slot = step.slot orelse if (step.register != null and loaded != null and loaded.?.register == step.register.?) loaded.?.slot else null;
            const target = step.branch orelse if (slot) |n| slotIn(source, search.vtable, n, mode) else null;
            switch (step.flow) {
                .call => if (target) |t| try follow(a, &queue, &seen, t, function.depth + 1),
                .conditional => if (target) |t| {
                    if (t > at and t - at < far) furthest = @max(furthest, t) else if (@max(t, at) - @min(t, at) >= far and function.end == 0 and !(try seen.getOrPut(a, t)).found_existing)
                        try queue.append(a, .{ .at = t, .depth = function.depth, .function = function.function });
                },
                .jump => {
                    // Outside what's seen of this function, it's a tail call
                    if (target) |t| if ((t < function.at or t > @max(furthest, at)) and !(t >= function.function and t < function.end)) try follow(a, &queue, &seen, t, function.depth);
                    if (at >= furthest) break;
                },
                .ret, .trap => if (at >= furthest) break,
                else => {},
            }
            at += step.len;
        }
        for (queue.items[parts..]) |*x| if (x.function == function.function and x.at != x.function) {
            x.end = at;
        };
    }
    return null;
}

/// Code read a page at a time, as reading's slow next to decoding.
const Chunk = struct {
    buf: [4096]u8 = undefined,
    start: usize = 0,
    len: usize = 0,

    /// What's readable at `address`, up to an instruction's most.
    fn at(c: *Chunk, source: anytype, address: usize) []const u8 {
        if (address < c.start or address + 16 > c.start + c.len) {
            c.start = address;
            c.len = source.read(address, &c.buf).len;
        }
        if (address >= c.start + c.len) return &.{};
        const from = address - c.start;
        return c.buf[from..@min(c.len, from + 16)];
    }
};

/// What a vtable's slot points to, if there's a vtable.
fn slotIn(source: anytype, vtable: usize, slot: u32, mode: insn.Mode) ?usize {
    if (vtable == 0) return null;
    var buf: [8]u8 = undefined;
    const size: usize = if (mode == .x64) 8 else 4;
    const got = source.read(vtable + slot, buf[0..size]);
    if (got.len != size) return null;
    const p: usize = if (size == 8) @intCast(std.mem.readInt(u64, buf[0..8], .little)) else std.mem.readInt(u32, buf[0..4], .little);
    return if (p == 0) null else p;
}

fn follow(a: std.mem.Allocator, queue: anytype, seen: *std.AutoHashMapUnmanaged(usize, void), at: usize, depth: u32) error{OutOfMemory}!void {
    if ((try seen.getOrPut(a, at)).found_existing) return;
    try queue.append(a, .{ .at = at, .depth = depth, .function = at });
}

const tests = struct {
    const testing = std.testing;

    /// Code at `base`, as the tests lay it out.
    const Bytes = struct {
        base: usize,
        code: []const u8,

        pub fn read(b: Bytes, at: usize, buf: []u8) []const u8 {
            if (at < b.base or at >= b.base + b.code.len) return buf[0..0];
            const from = b.code[at - b.base ..];
            const n = @min(buf.len, from.len);
            @memcpy(buf[0..n], from[0..n]);
            return buf[0..n];
        }
    };

    test "a store two calls down" {
        // 0x1000: call 0x1010; ret
        // 0x1010: mov rax, [rcx+0x10]; call 0x1020; ret
        // 0x1020: movss [rcx+0x2d8], xmm1; ret
        var code: [0x30]u8 = @splat(0xCC);
        code[0x00..6].* = .{ 0xE8, 0x0B, 0, 0, 0, 0xC3 };
        code[0x10..0x1A].* = .{ 0x48, 0x8B, 0x41, 0x10, 0xE8, 0x07, 0, 0, 0, 0xC3 };
        code[0x20..0x29].* = .{ 0xF3, 0x0F, 0x11, 0x89, 0xD8, 0x02, 0, 0, 0xC3 };
        const b: Bytes = .{ .base = 0x1000, .code = &code };
        const found = (try findAccess(testing.allocator, b, 0x1000, .{ .offset = 0x2d8, .size = 4 }, .x64)).?;
        try testing.expectEqual(0x1020, found.address);
        try testing.expectEqual(0x1020, found.function);
        try testing.expectEqual(2, found.depth);
        // A read of it isn't a write, and another offset isn't it
        try testing.expect(try findAccess(testing.allocator, b, 0x1000, .{ .offset = 0x10 }, .x64) == null);
        try testing.expectEqual(0x1010, (try findAccess(testing.allocator, b, 0x1000, .{ .offset = 0x10, .reads = true, .writes = false }, .x64)).?.address);
    }

    test "past an early ret, and not on the stack" {
        // 0x1000: test ecx, ecx; je 0x100b; mov [rsp+0x20], eax; ret
        // 0x100b: mov [rdx+0x20], eax; ret
        const code = [_]u8{ 0x85, 0xC9, 0x74, 0x07, 0x89, 0x44, 0x24, 0x20, 0xC3, 0xCC, 0xCC, 0x89, 0x42, 0x20, 0xC3 };
        const b: Bytes = .{ .base = 0x1000, .code = &code };
        const found = (try findAccess(testing.allocator, b, 0x1000, .{ .offset = 0x20 }, .x64)).?;
        try testing.expectEqual(0x100b, found.address);
        try testing.expectEqual(0, found.depth);
    }

    test "a virtual call through the vtable given" {
        // 0x1000: mov rax, [rcx]; call [rax+0x10]; ret
        // 0x1010: mov [rcx+0x40], eax; ret
        // 0x1020: the vtable, its slot 0x10 at 0x1030
        var code: [0x38]u8 = @splat(0xCC);
        code[0x00..7].* = .{ 0x48, 0x8B, 0x01, 0xFF, 0x50, 0x10, 0xC3 };
        code[0x10..0x14].* = .{ 0x89, 0x41, 0x40, 0xC3 };
        std.mem.writeInt(u64, code[0x30..0x38], 0x1010, .little);
        const b: Bytes = .{ .base = 0x1000, .code = &code };
        try testing.expect(try findAccess(testing.allocator, b, 0x1000, .{ .offset = 0x40 }, .x64) == null);
        const found = (try findAccess(testing.allocator, b, 0x1000, .{ .offset = 0x40, .vtable = 0x1020 }, .x64)).?;
        try testing.expectEqual(0x1010, found.function);
        try testing.expectEqual(1, found.depth);
    }

    test "a virtual call through a register" {
        // 0x1000: mov eax, [ecx]; mov eax, [eax+0x10]; call eax; ret
        // 0x1010: mov [ecx+0x40], eax; ret
        // 0x1020: the vtable, its slot 0x10 at 0x1030
        var code: [0x34]u8 = @splat(0xCC);
        code[0x00..8].* = .{ 0x8B, 0x01, 0x8B, 0x40, 0x10, 0xFF, 0xD0, 0xC3 };
        code[0x10..0x14].* = .{ 0x89, 0x41, 0x40, 0xC3 };
        std.mem.writeInt(u32, code[0x30..0x34], 0x1010, .little);
        const b: Bytes = .{ .base = 0x1000, .code = &code };
        const found = (try findAccess(testing.allocator, b, 0x1000, .{ .offset = 0x40, .vtable = 0x1020 }, .x86)).?;
        try testing.expectEqual(0x1010, found.function);
        try testing.expectEqual(1, found.depth);
    }

    test "a tail jump keeps the depth" {
        // 0x1000: jmp 0x1010
        // 0x1010: mov [rcx+0x40], eax; ret
        var code: [0x20]u8 = @splat(0xCC);
        code[0x00..5].* = .{ 0xE9, 0x0B, 0, 0, 0 };
        code[0x10..0x14].* = .{ 0x89, 0x41, 0x40, 0xC3 };
        const b: Bytes = .{ .base = 0x1000, .code = &code };
        const found = (try findAccess(testing.allocator, b, 0x1000, .{ .offset = 0x40 }, .x64)).?;
        try testing.expectEqual(0x1010, found.function);
        try testing.expectEqual(0, found.depth);
    }

    test "a part put far away doesn't run into the functions between" {
        // 0x1000: test ecx, ecx; je 0x21000; ret
        // 0x1009: mov [rcx+0x40], eax; ret
        // 0x21000: mov [rcx+0x50], eax; jmp 0x1008
        const code = try testing.allocator.alloc(u8, 0x20010);
        defer testing.allocator.free(code);
        @memset(code, 0xCC);
        code[0x00..9].* = .{ 0x85, 0xC9, 0x0F, 0x84, 0xF8, 0xFF, 0x01, 0, 0xC3 };
        code[0x09..0x0D].* = .{ 0x89, 0x41, 0x40, 0xC3 };
        code[0x20000..0x20008].* = .{ 0x89, 0x41, 0x50, 0xE9, 0x00, 0x00, 0xFE, 0xFF };
        const b: Bytes = .{ .base = 0x1000, .code = code };
        try testing.expect(try findAccess(testing.allocator, b, 0x1000, .{ .offset = 0x40 }, .x64) == null);
        const found = (try findAccess(testing.allocator, b, 0x1000, .{ .offset = 0x50 }, .x64)).?;
        try testing.expectEqual(0x21000, found.address);
        try testing.expectEqual(0x1000, found.function);
    }
};

test {
    _ = tests;
}
