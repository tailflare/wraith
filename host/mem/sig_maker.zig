//! Makes the shortest unique signature for an address, or for code pointing to it. What changes between builds is `??`.

const std = @import("std");
const os = @import("lib_os");
const atomic = os.atomic;

const insn = @import("host_asm").insn;
const Atomic = @import("lib_os").atomic.Value;

const pattern = @import("pattern.zig");
const Sig = @import("Sig.zig");
const scans = @import("scans.zig");
const Memory = @import("Memory.zig");
const Module = @import("root.zig").Module;
const Range = @import("Range.zig");
const originals = @import("originals.zig");

pub const Options = struct {
    /// Shorter ones match by chance after an update.
    min_len: usize = 3,

    /// The minimum number of fixed bytes, as those make it unique.
    min_fixed: usize = 0,

    /// Longest it tries, since longer ones break sooner.
    max_len: usize = 256,

    /// Code pointing at it to try. Past that, the first ones found.
    max_refs: usize = 2000,

    /// On x86, also match code with the address in it, like `push offset text`. For finding uses, not signatures.
    immediates: bool = false,

    /// Which code it is, for an exe read from disk that isn't this process's kind.
    mode: insn.Mode = .native,

    cancel: ?Cancel = null,

    /// How many addresses were tried, to show progress.
    progress: ?*Atomic(u32) = null,
};

/// Asked now and then whether to give up.
pub const Cancel = struct {
    ctx: *const anyopaque,
    cancelled: *const fn (ctx: *const anyopaque) bool,
};

pub const Found = struct {
    /// Null bytes are wildcards.
    pattern: []const ?u8,

    /// Where it matches.
    at: usize,

    /// Empty when it's at the address itself.
    resolve: []const Sig.Step,

    /// The address and the code pointing at it.
    places: usize,
};

/// Past this many matches, scans again with a longer pattern instead of saving them.
const max_hits = 4096;

/// `code` is a module's code as it sits at `base`. Null if nothing unique fits.
pub fn make(arena: std.mem.Allocator, code: []const u8, base: usize, target: usize, options: Options) !?Found {
    const refs = try references(arena, code, base, target, options);
    var starts: std.ArrayList(usize) = .empty;
    if (target >= base and target - base < code.len) try starts.append(arena, target - base);
    for (refs) |r| try starts.append(arena, r - base);

    var counts: [256]u32 = @splat(0);
    for (code) |b| counts[b] +|= 1;
    var hits: std.ArrayList(usize) = .empty;
    var best: ?Found = null;
    const buf = try arena.alloc(?u8, options.max_len);
    for (starts.items) |start| {
        if (cancelled(options)) return error.Canceled;
        if (options.progress) |p| _ = p.fetchAdd(1, .monotonic);
        const limit = if (best) |b| b.pattern.len else options.max_len + 1;
        const len = try grow(arena, code, &counts, start, options, limit, buf, &hits) orelse continue;
        const direct = base + start == target;
        best = .{
            .pattern = try arena.dupe(?u8, buf[0..len]),
            .at = base + start,
            .resolve = if (direct) &.{} else &.{.rip},
            .places = starts.items.len,
        };
        // Nothing beats the shortest possible
        if (len == options.min_len) break;
    }
    return best;
}

/// Code that points at `target`, in order. Skips conditional branches, they're rarely wanted.
pub fn references(arena: std.mem.Allocator, code: []const u8, base: usize, target: usize, options: Options) ![]usize {
    var out: std.ArrayList(usize) = .empty;
    if (code.len < 5) return out.items;
    var q: usize = 1;
    while (q + 4 <= code.len) : (q += 1) {
        if (q % (1 << 16) == 0 and cancelled(options)) return error.Canceled;
        const field = std.mem.readInt(u32, code[q..][0..4], .little);
        const rel: usize = @bitCast(@as(isize, @as(i32, @bitCast(field))));
        const after = base + q + 4;
        // Immediates can sit after the field
        const hit = after +% rel == target or after + 1 +% rel == target or after + 2 +% rel == target or
            after + 4 +% rel == target or (options.mode == .x86 and field == target);
        if (!hit) continue;
        const start = startOf(code, base, q, target, options.immediates, options.mode) orelse continue;
        if (out.items.len > 0 and out.items[out.items.len - 1] == base + start) continue;
        try out.append(arena, base + start);
        if (out.items.len >= options.max_refs) break;
    }
    return out.items;
}

/// Where the instruction holding a 4-byte field at `q` starts, if it points at `target`.
fn startOf(code: []const u8, base: usize, q: usize, target: usize, immediates: bool, mode: insn.Mode) ?usize {
    // `fild [x]` without its first byte is `add eax, x`
    if (immediates and mode == .x86) if (startOf(code, base, q, target, false, mode)) |s| return s;
    var back: usize = 1;
    while (back <= @min(q, insn.max_len - 4)) : (back += 1) {
        const s = q - back;
        if (!pointsAt(code, base, s, back, target, immediates, mode)) continue;
        // Take its prefixes too, like REX.W. Branches have none, so a byte before one isn't theirs
        const flow = (insn.layoutIn(code[s..@min(code.len, s + insn.max_len)], mode) catch unreachable).flow;
        if (flow == .call or flow == .jump) return s;
        var start = s;
        if (mode == .x64 and start > 0 and code[start - 1] & 0xF0 == 0x40 and pointsAt(code, base, start - 1, q - start + 1, target, immediates, mode)) start -= 1;
        while (start > 0 and isLegacyPrefix(code[start - 1]) and pointsAt(code, base, start - 1, q - start + 1, target, immediates, mode)) start -= 1;
        return start;
    }
    return null;
}

/// Whether the instruction at `start` points to `target`, or contains it on x86.
pub fn refersAt(code: []const u8, base: usize, start: usize, target: usize) bool {
    if (start < base or start - base >= code.len) return false;
    const s = start - base;
    for (1..insn.max_len - 3) |field| {
        if (pointsAt(code, base, s, field, target, true, .native)) return true;
    }
    return false;
}

fn pointsAt(code: []const u8, base: usize, s: usize, field_offset: usize, target: usize, immediates: bool, mode: insn.Mode) bool {
    const bytes = code[s..@min(code.len, s + insn.max_len)];
    const layout = insn.layoutIn(bytes, mode) catch return false;
    if (layout.flow == .conditional) return false;
    const has_field = for (layout.values()) |f| {
        if (f.offset == field_offset and f.size == 4) break true;
    } else false;
    if (!has_field) return false;
    // x86 code also has plain addresses, like `push offset text` or `mov eax, offset text`
    if (immediates and mode == .x86 and std.mem.readInt(u32, bytes[field_offset..][0..4], .little) == target) return true;
    const to = insn.toStaticAddressIn(bytes, base + s, mode) catch return false;
    return to == target;
}

fn isLegacyPrefix(b: u8) bool {
    return switch (b) {
        0x66, 0x67, 0xF0, 0xF2, 0xF3, 0x2E, 0x36, 0x3E, 0x26, 0x64, 0x65 => true,
        else => false,
    };
}

/// Adds instructions from `start` until the pattern is unique. Null at `limit`, a function's end or bad code.
fn grow(arena: std.mem.Allocator, code: []const u8, counts: *const [256]u32, start: usize, options: Options, limit: usize, buf: []?u8, hits: *std.ArrayList(usize)) !?usize {
    var n: usize = 0;
    var pos = start;
    var have_hits = false;
    while (true) {
        if (cancelled(options)) return error.Canceled;
        const bytes = code[pos..@min(code.len, pos + insn.max_len)];
        if (bytes.len == 0) return null;
        const layout = insn.layoutIn(bytes, options.mode) catch return null;
        if (layout.flow == .trap or n + layout.len > buf.len) return null;
        for (bytes[0..layout.len], 0..) |b, i| buf[n + i] = b;
        for (layout.values()) |f| @memset(buf[n + f.offset ..][0..f.size], null);
        n += layout.len;
        pos += layout.len;

        var len = n;
        while (len > 0 and buf[len - 1] == null) len -= 1;
        if (len >= limit) return null;
        if (len >= options.min_len and fixedIn(buf[0..len]) >= options.min_fixed) {
            const p = buf[0..len];
            if (have_hits) {
                var left: usize = 0;
                for (hits.items) |h| {
                    if (h + len <= code.len and pattern.matches(code[h..][0..len], p)) {
                        hits.items[left] = h;
                        left += 1;
                    }
                }
                hits.items.len = left;
            } else have_hits = try collect(arena, code, counts, p, hits);
            if (have_hits and hits.items.len == 1) return len;
        }
        if (layout.flow == .ret) return null;
    }
}

fn fixedIn(p: pattern.Pattern) usize {
    var n: usize = 0;
    for (p) |b| n += @intFromBool(b != null);
    return n;
}

/// Collects matches, searching for the rarest byte. False if there are too many.
fn collect(arena: std.mem.Allocator, code: []const u8, counts: *const [256]u32, p: pattern.Pattern, hits: *std.ArrayList(usize)) !bool {
    hits.clearRetainingCapacity();
    var anchor: usize = 0;
    for (p, 0..) |b, i| {
        const v = b orelse continue;
        if (p[anchor] == null or counts[v] < counts[p[anchor].?]) anchor = i;
    }
    const byte = p[anchor] orelse return false;
    var pos = anchor;
    while (std.mem.indexOfScalarPos(u8, code, pos, byte)) |hit| {
        pos = hit + 1;
        const i = hit - anchor;
        if (i + p.len > code.len) break;
        if (!pattern.matches(code[i..][0..p.len], p)) continue;
        if (hits.items.len == max_hits) return false;
        try hits.append(arena, i);
    }
    return true;
}

fn cancelled(options: Options) bool {
    const c = options.cancel orelse return false;
    return c.cancelled(c.ctx);
}

pub const Made = struct {
    sig: Sig,
    found: Found,
};

/// For this process. Scans the module's code as it was before any hooks, if there's a copy.
pub fn forAddress(arena: std.mem.Allocator, target: usize, options: Options) !?Made {
    const module = try Module.containing(target);
    const section = try os.module.codeAt(module.base, target) orelse return error.NoCode;
    const text: Range = .{ .start = section.start, .len = section.len };
    const code = originals.earliest(text.start, text.len) orelse
        Memory.local.direct(text.start, text.len) orelse return error.Unreadable;
    const found = try make(arena, code, text.start, target, options) orelse return null;

    const main = module.base == Module.main().base;
    const name = if (main) null else try module.name(arena) orelse return error.ModuleNotFound;
    return .{
        .sig = .{
            .pattern = try scans.formatAlloc(arena, found.pattern),
            .resolve = found.resolve,
            .module = name,
            .section = try arena.dupe(u8, section.name()),
        },
        .found = found,
    };
}

pub const format = scans.format;
pub const formatAlloc = scans.formatAlloc;

const tests = struct {
    const testing = std.testing;

    // Operand values are wildcards, so only opcodes and registers tell these apart
    const base: usize = 0x1000_0000;

    fn code() [64]u8 {
        var c: [64]u8 = @splat(0xCC);
        const parts = [_][]const u8{
            // 0: mov eax, 1 ; ret  (common, matches below too)
            &.{ 0xB8, 0x01, 0x00, 0x00, 0x00, 0xC3 },
            // 6: call 0x20 ; ret
            &.{ 0xE8, 0x15, 0x00, 0x00, 0x00, 0xC3 },
            // 12: mov eax, 2 ; ret
            &.{ 0xB8, 0x02, 0x00, 0x00, 0x00, 0xC3 },
        };
        var at: usize = 0;
        for (parts) |p| {
            @memcpy(c[at..][0..p.len], p);
            at += p.len;
        }
        // 32: the target, shaped like the first, so only the call to it is unique
        @memcpy(c[32..][0..6], &[_]u8{ 0xB8, 0x05, 0x00, 0x00, 0x00, 0xC3 });
        return c;
    }

    test "finds the call to code that isn't unique" {
        var arena: std.heap.ArenaAllocator = .init(testing.allocator);
        defer arena.deinit();
        const c = code();
        const target = base + 32;
        const refs = try references(arena.allocator(), &c, base, target, .{});
        try testing.expectEqualSlices(usize, &.{base + 6}, refs);

        const found = (try make(arena.allocator(), &c, base, target, .{})).?;
        var buf: [64]u8 = undefined;
        try testing.expectEqualStrings("E8 ?? ?? ?? ?? C3", format(found.pattern, &buf));
        try testing.expectEqual(base + 6, found.at);
        try testing.expectEqualSlices(Sig.Step, &.{.rip}, found.resolve);
        try testing.expectEqual(2, found.places);
    }

    test "the address itself when it's unique" {
        var arena: std.heap.ArenaAllocator = .init(testing.allocator);
        defer arena.deinit();
        var c = code();
        // xor eax, eax ; ret at the target
        @memcpy(c[32..][0..3], &[_]u8{ 0x31, 0xC0, 0xC3 });
        const found = (try make(arena.allocator(), &c, base, base + 32, .{ .min_len = 2 })).?;
        var buf: [64]u8 = undefined;
        try testing.expectEqualStrings("31 C0", format(found.pattern, &buf));
        try testing.expectEqual(0, found.resolve.len);
    }

    test "grows past wildcards for enough fixed bytes" {
        var arena: std.heap.ArenaAllocator = .init(testing.allocator);
        defer arena.deinit();
        var c = code();
        // mov eax, 5 ; mov ecx, 7 ; ret, unique at B8 and B9 alone
        @memcpy(c[32..][0..11], &[_]u8{ 0xB8, 0x05, 0x00, 0x00, 0x00, 0xB9, 0x07, 0x00, 0x00, 0x00, 0xC3 });
        var buf: [64]u8 = undefined;
        const short = (try make(arena.allocator(), &c, base, base + 32, .{})).?;
        try testing.expectEqualStrings("B8 ?? ?? ?? ?? B9", format(short.pattern, &buf));
        // The call to it has only E8 and C3 before its ret, so it's the target that grows
        const found = (try make(arena.allocator(), &c, base, base + 32, .{ .min_fixed = 3 })).?;
        try testing.expectEqualStrings("B8 ?? ?? ?? ?? B9 ?? ?? ?? ?? C3", format(found.pattern, &buf));
        try testing.expectEqual(0, found.resolve.len);
    }

    test "an x86 instruction that reads the address, not the one a byte into it" {
        const loads = [_]u8{ 0x90, 0xDB, 0x05, 0x00, 0x20, 0x00, 0x00, 0x90, 0x68, 0x00, 0x20, 0x00, 0x00, 0x90 };
        var arena: std.heap.ArenaAllocator = .init(testing.allocator);
        defer arena.deinit();
        const got = try references(arena.allocator(), &loads, 0x1000, 0x2000, .{ .immediates = true, .mode = .x86 });
        try testing.expectEqualSlices(usize, &.{ 0x1001, 0x1008 }, got);
    }

    test "nothing unique" {
        var arena: std.heap.ArenaAllocator = .init(testing.allocator);
        defer arena.deinit();
        const c = code();
        // The first mov, nothing calls it and it matches the others
        try testing.expectEqual(null, try make(arena.allocator(), &c, base, base, .{}));
    }

    test "this process" {
        var arena: std.heap.ArenaAllocator = .init(testing.allocator);
        defer arena.deinit();
        const target = @intFromPtr(&uniqueCode);
        const made = (try forAddress(arena.allocator(), target, .{})).?;
        // Found where it says, and the sig gets back to it
        try testing.expectEqual(target, try made.sig.locate("made").unwrap());
    }

    /// Never called.
    fn uniqueCode() callconv(.naked) void {
        asm volatile (
            \\.intel_syntax noprefix
            \\xor eax, eax
            \\mov ecx, 0x51611A7E
            \\imul ecx, ecx, 0x2B
            \\ret
            \\.att_syntax prefix
        );
    }
};

test {
    _ = tests;
}
