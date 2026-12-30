//! `Wraith.Memory`: the game's memory through `host_mem.probe`. Hides the debugger's `int3`s and keeps them on writes.

const std = @import("std");
const os = @import("lib_os");
const mem = @import("host_mem");
const debugger = @import("host_debug").debugger;
const wraith = @import("wraith");
const rt = @import("skry_rt_zig");
const Answers = @import("Answers.zig");
const Game = @import("Game.zig");
const parks = @import("../parks.zig");
const W = wraith.Wraith;
const skry = wraith.skry;
const probe = mem.probe;
const Error = W.MemoryError.Error;

/// A plugin's `Game`, as its memory.
pub const Memory = opaque {
    pub const readU8 = reader(u8);
    pub const readU16 = reader(u16);
    pub const readU32 = reader(u32);
    pub const readU64 = reader(u64);
    pub const readI8 = reader(i8);
    pub const readI16 = reader(i16);
    pub const readI32 = reader(i32);
    pub const readI64 = reader(i64);
    pub const readF32 = reader(f32);
    pub const readF64 = reader(f64);
    pub const readPointer = reader(usize);

    pub const writeU8 = writer(u8);
    pub const writeU16 = writer(u16);
    pub const writeU32 = writer(u32);
    pub const writeU64 = writer(u64);
    pub const writeI8 = writer(i8);
    pub const writeI16 = writer(i16);
    pub const writeI32 = writer(i32);
    pub const writeI64 = writer(i64);
    pub const writeF32 = writer(f32);
    pub const writeF64 = writer(f64);
    pub const writePointer = writer(usize);

    pub fn read(m: *Memory, address: usize, into: []u8) W.MemoryError {
        return .from(m.got(address, into));
    }

    pub fn write(m: *Memory, address: usize, bytes: []const u8) W.MemoryError {
        return .from(m.put(address, bytes));
    }

    pub fn readText(m: *Memory, address: usize, most: u32) skry.Result(W.MemoryError, skry.String) {
        return .from(m.text(address, most));
    }

    pub fn readText16(m: *Memory, address: usize, most: u32) skry.Result(W.MemoryError, skry.String) {
        return .from(m.text16(address, most));
    }

    pub fn decode(m: *Memory, bytes: []const u8, encoding: W.TextEncoding) W.MemoryError.Error!skry.String {
        const text_ = std.mem.sliceTo(bytes, 0);
        const page = pageOf(encoding) orelse return .from((try m.answers()).dupe(u8, text_) catch return m.fail(error.Unreadable, "out of memory", .{}));
        const out = os.codepage.decode(try m.answers(), text_, page) catch return m.fail(error.Unreadable, "out of memory", .{});
        return .from(out orelse return m.fail(error.Unreadable, "Windows doesn't have {t}", .{encoding}));
    }

    pub fn encode(m: *Memory, value: []const u8, encoding: W.TextEncoding) W.MemoryError.Error!skry.ConstSlice(u8) {
        const page = pageOf(encoding) orelse return .from((try m.answers()).dupe(u8, value) catch return m.fail(error.Unwritable, "out of memory", .{}));
        const out = os.codepage.encode(try m.answers(), value, page) catch return m.fail(error.Unwritable, "out of memory", .{});
        return .from(out orelse return m.fail(error.Unwritable, "{t} can't write all of {s}", .{ encoding, value }));
    }

    pub fn writeText(m: *Memory, address: usize, value: []const u8) W.MemoryError {
        const t = value;
        return .from(if (m.put(address, t)) m.put(address + t.len, &.{0}) else |err| err);
    }

    pub fn writeText16(m: *Memory, address: usize, value: []const u8) W.MemoryError {
        const a = Answers.fresh() catch return .from(m.fail(error.Unwritable, "out of memory", .{}));
        const wide = std.unicode.utf8ToUtf16LeAllocZ(a, value) catch return .from(m.fail(error.Unwritable, "invalid UTF-8", .{}));
        return .from(m.put(address, std.mem.sliceAsBytes(wide[0 .. wide.len + 1])));
    }

    pub fn readAvailable(_: *Memory, address: usize, size: u32, source: W.CodeSource) skry.ConstSlice(u8) {
        const a = Answers.fresh() catch return .from(&.{});
        // No more than is there, as `size` can be anything
        const out = a.alloc(u8, extent(source, address, size)) catch return .from(&.{});
        return .from(out[0..available(source, address, out)]);
    }

    pub fn isReadable(_: *Memory, address: usize, size: usize) bool {
        return mem.isReadable(address, size);
    }

    pub fn follow(m: *Memory, start: usize, offsets: []const isize) W.MemoryError.Error!usize {
        var at = start;
        for (offsets) |offset| {
            const pointer = probe.load(usize, at) orelse return m.fail(error.Unreadable, "can't read the pointer at 0x{x}", .{at});
            at = pointer +% @as(usize, @bitCast(offset));
        }
        return at;
    }

    pub fn regionAt(m: *Memory, address: usize) skry.Result(W.MemoryError, W.MemoryRegion) {
        const found = os.memory.regionAt(address) orelse return .from(m.fail(error.Unreadable, "nothing at 0x{x}", .{address}));
        const a = Answers.fresh() catch return .from(m.fail(error.NotFound, "out of memory", .{}));
        return .from(regionOf(a, found));
    }

    pub fn regions(m: *Memory, module_name: []const u8, all: bool) W.MemoryError.Error![]const W.MemoryRegion {
        return m.regionsOf(module_name, all);
    }

    pub fn freeRanges(_: *Memory) skry.ConstSlice(W.AddressRange) {
        const a = Answers.fresh() catch return .empty;
        var out: std.ArrayList(W.AddressRange) = .empty;
        var at: usize = 0;
        while (os.memory.freeFrom(at)) |r| : (at = r.start + r.len) out.append(a, .{ .start = r.start, .size = r.len }) catch return .empty;
        return .from(out.items);
    }

    pub fn main(_: *Memory) W.Module {
        return moduleOf(mem.Module.main());
    }

    pub fn modules(_: *Memory) skry.ConstSlice(W.Module) {
        const a = Answers.fresh() catch return .from(&.{});
        const all = os.module.list(a) catch return .from(&.{});
        const out = a.alloc(W.Module, all.len) catch return .from(&.{});
        for (out, all) |*to, one| to.* = .{ .name = .from(std.fs.path.basenameWindows(one.path)), .base = one.base, .size = one.size, .path = .from(one.path) };
        return .from(out);
    }

    pub fn module(m: *Memory, name: []const u8) W.MemoryError.Error!W.Module {
        return if (m.find(name)) |found| moduleOf(found) else |err| err;
    }

    pub fn awaitModule(m: *Memory, names: []const skry.String) ?W.Module {
        const g: *Game = @ptrCast(@alignCast(m));
        while (true) {
            const seen = g.names.changes.load(.acquire);
            for (names) |name| if (mem.Module.find(name.slice())) |found| return moduleOf(found) else |_| {};
            if (!g.tasks.futexWait(&g.names.changes.raw, seen, -1, true)) return null;
        }
    }

    pub fn awaitModuleAsync(m: *Memory, names: []const skry.String) wraith.Skry.Promise(skry.Opt(W.Module)) {
        const g: *Game = @ptrCast(@alignCast(m));
        return parks.later(g.tasks, awaitModule, .{ m, names });
    }

    pub fn moduleAt(m: *Memory, address: usize) skry.Result(W.MemoryError, W.Module) {
        const found = mem.Module.containing(address) catch return .from(m.fail(error.NotFound, "0x{x} isn't in a module", .{address}));
        return .from(moduleOf(found));
    }

    pub fn exported(m: *Memory, module_name: []const u8, name: []const u8) W.MemoryError.Error!usize {
        const found = m.find(module_name) catch |err| return err;
        return os.module.findExport(found.base, name) orelse m.fail(error.NotFound, "{s} doesn't export {s}", .{ module_name, name });
    }

    /// Windows' code page, or null for UTF-8.
    fn pageOf(encoding: W.TextEncoding) ?u32 {
        return switch (encoding) {
            .latin1 => 28591,
            .cp1252 => 1252,
            .shiftJis => 932,
            .gbk => 936,
            .big5 => 950,
            .eucKr => 949,
            else => null,
        };
    }

    fn fail(m: *Memory, err: anytype, comptime fmt: []const u8, args: anytype) @TypeOf(err) {
        const g: *Game = @ptrCast(@alignCast(m));
        return rt.explain(g.runtime, err, fmt, args);
    }

    fn got(m: *Memory, address: usize, into: []u8) Error!void {
        if (!probe.read(address, into)) return m.fail(error.Unreadable, "can't read {d} bytes at 0x{x}", .{ into.len, address });
        debugger.hide(address, into);
    }

    fn put(m: *Memory, address: usize, bytes: []const u8) Error!void {
        if (!debugger.write(address, bytes)) return m.fail(error.Unwritable, "can't write {d} bytes at 0x{x}", .{ bytes.len, address });
    }

    fn find(m: *Memory, name: []const u8) Error!mem.Module {
        return mem.Module.find(name) catch m.fail(error.NotFound, "no module {s}", .{name});
    }

    fn text(m: *Memory, address: usize, most: u32) Error!skry.String {
        return .from(try m.untilZero(u8, address, most));
    }

    fn text16(m: *Memory, address: usize, most: u32) Error!skry.String {
        const wide = try m.untilZero(u16, address, most);
        // A lone surrogate shouldn't lose the rest
        return .from(std.fmt.allocPrint(try m.answers(), "{f}", .{std.unicode.fmtUtf16Le(wide)}) catch return m.fail(error.Unreadable, "out of memory", .{}));
    }

    fn answers(m: *Memory) Error!std.mem.Allocator {
        return Answers.fresh() catch m.fail(error.Unreadable, "out of memory", .{});
    }

    /// Up to a 0 or `most`, or where what can be read ends.
    fn untilZero(m: *Memory, comptime T: type, address: usize, most: u32) Error![]T {
        const a = try m.answers();
        var out: std.ArrayList(T) = .empty;
        while (out.items.len < most) {
            const at = address +% out.items.len * @sizeOf(T);
            var value = probe.load(T, at) orelse {
                if (out.items.len == 0) return m.fail(error.Unreadable, "can't read 0x{x}", .{address});
                break;
            };
            debugger.hide(at, std.mem.asBytes(&value));
            if (value == 0) break;
            out.append(a, value) catch return m.fail(error.Unreadable, "out of memory", .{});
        }
        return out.items;
    }

    fn regionsOf(m: *Memory, name: []const u8, all: bool) Error![]const W.MemoryRegion {
        var start: usize = 0;
        var end: usize = std.math.maxInt(usize);
        if (name.len > 0) {
            const found = try m.find(name);
            start = found.base;
            end = found.base + (found.size() catch 0);
        }
        const a = try m.answers();
        var out: std.ArrayList(W.MemoryRegion) = .empty;
        var at = start;
        while (at < end) {
            const r = (if (all) os.memory.committedFrom(at) else os.memory.regionFrom(at)) orelse break;
            if (r.start >= end) break;
            out.append(a, regionOf(a, r)) catch return m.fail(error.Unreadable, "out of memory", .{});
            at = r.start + r.len;
        }
        return out.items;
    }
};

fn reader(comptime T: type) fn (*Memory, usize) skry.Result(W.MemoryError, T) {
    return struct {
        fn f(m: *Memory, address: usize) skry.Result(W.MemoryError, T) {
            var value = probe.load(T, address) orelse return .from(m.fail(error.Unreadable, "can't read 0x{x}", .{address}));
            debugger.hide(address, std.mem.asBytes(&value));
            return .from(value);
        }
    }.f;
}

fn writer(comptime T: type) fn (*Memory, usize, T) W.MemoryError {
    return struct {
        fn f(m: *Memory, address: usize, value: T) W.MemoryError {
            return .from(m.put(address, std.mem.asBytes(&value)));
        }
    }.f;
}

/// How much of `size` from `address` could be in `source`.
fn extent(source: W.CodeSource, address: usize, size: usize) usize {
    if (source != .live) {
        const m = mem.Module.containing(address) catch return 0;
        return @min(size, m.base + (m.size() catch return 0) - address);
    }
    var end = address;
    while (end - address < size) {
        const r = os.memory.committedFrom(end) orelse break;
        if (r.start > end) break;
        end = r.start + r.len;
    }
    return @min(size, end - address);
}

/// Fills `out` from `address` in `source` as far as it reads, giving how far.
pub fn available(source: W.CodeSource, address: usize, out: []u8) usize {
    if (out.len == 0 or address +% out.len < address) return 0;
    if (source != .live) {
        // Sections are copied whole, so halve the size until it fits
        var lo: usize = 0;
        var hi: usize = out.len;
        while (lo < hi) {
            const mid = lo + (hi - lo + 1) / 2;
            if (mem.originals.find(source, address, mid) != null) lo = mid else hi = mid - 1;
        }
        if (lo > 0) @memcpy(out[0..lo], mem.originals.find(source, address, lo).?);
        return lo;
    }
    // Page by page, as what reads changes only at a page
    const page = os.memory.page_size;
    var n: usize = 0;
    while (n < out.len) {
        const at = address + n;
        const chunk = @min(out.len - n, page - at % page);
        if (!probe.read(at, out[n..][0..chunk])) break;
        n += chunk;
    }
    debugger.hide(address, out[0..n]);
    return n;
}

fn moduleOf(m: mem.Module) W.Module {
    const size = m.size() catch 0;
    const a = Answers.fresh() catch return .{ .base = m.base, .size = size };
    const path = (m.path(a) catch null) orelse "";
    return .{ .name = .from(std.fs.path.basenameWindows(path)), .base = m.base, .size = size, .path = .from(path) };
}

fn nameOf(a: std.mem.Allocator, m: mem.Module) []const u8 {
    return (m.name(a) catch null) orelse "";
}

fn regionOf(a: std.mem.Allocator, r: os.memory.Region) W.MemoryRegion {
    var out: W.MemoryRegion = .{ .start = r.start, .size = r.len, .readable = r.readable, .writable = r.writable, .executable = r.executable };
    const m = mem.Module.containing(r.start) catch return out;
    out.module = .from(nameOf(a, m));
    var it = m.sections() catch return out;
    while (it.next()) |s| if (r.start >= s.start and r.start - s.start < s.len) {
        out.section = .from(a.dupe(u8, s.name()) catch "");
        break;
    };
    return out;
}

const tests = struct {
    const testing = std.testing;

    test "values read and write as their types, and what isn't there is an error that says where" {
        var h: Game.Harness = undefined;
        try h.init();
        defer h.deinit();
        const m = h.game.memory();
        var bytes: [16]u8 align(8) = @splat(0);
        const at = @intFromPtr(&bytes);
        try m.writeF32(at + 1, 1.5);
        try testing.expectEqual(1.5, try m.readF32(at + 1));
        try m.writeI16(at + 8, -2);
        try testing.expectEqual(-2, try m.readI16(at + 8));
        try testing.expectEqual(0xFFFE, try m.readU16(at + 8));
        try m.write(at, &[_]u8{ 1, 2, 3 });
        var three: [3]u8 = undefined;
        try m.read(at, &three);
        try testing.expectEqualSlices(u8, &.{ 1, 2, 3 }, &three);
        try testing.expectError(error.Unwritable, m.writeU32(8, 1));
        try testing.expectError(error.Unreadable, m.readU32(0x10));
        try testing.expectEqualStrings("can't read 0x10", rt.explanation(h.runtime, error.Unreadable));
    }

    test "text reads to its 0, and pointers follow" {
        var h: Game.Harness = undefined;
        try h.init();
        defer h.deinit();
        const m = h.game.memory();
        var text: [16]u8 = @splat(0xFF);
        const at = @intFromPtr(&text);
        try m.writeText(at, "hello");
        try testing.expectEqualStrings("hello", (try m.readText(at, 100)));
        try testing.expectEqualStrings("hel", (try m.readText(at, 3)));
        var wide: [16]u16 = @splat(0xFFFF);
        // What it just gave is good to hand it
        try m.writeText16(@intFromPtr(&wide), try m.readText(at, 100));
        try testing.expectEqualStrings("hello", (try m.readText16(@intFromPtr(&wide), 100)));
        try testing.expectError(error.Unreadable, m.readText(0x10, 4));

        // [[outer] + a pointer] + 4
        var target: [2]u32 = .{ 1, 2 };
        var inner: [2]usize = .{ 0, @intFromPtr(&target) };
        const outer: usize = @intFromPtr(&inner);
        try testing.expectEqual(@intFromPtr(&target[1]), try m.follow(@intFromPtr(&outer), &[_]isize{ @sizeOf(usize), 4 }));
        try testing.expectError(error.Unreadable, m.follow(0, &[_]isize{0}));
    }

    test "regions and modules say where things are" {
        var h: Game.Harness = undefined;
        try h.init();
        defer h.deinit();
        const m = h.game.memory();
        const exe = m.main();
        try testing.expect(exe.base != 0 and exe.size > 0 and std.ascii.endsWithIgnoreCase(exe.name.slice(), ".exe"));
        const text = try mem.Module.main().code();
        const r = try m.regionAt(text.start + 0x1234);
        try testing.expectEqual(text.start, r.start);
        try testing.expect(r.readable and r.executable and !r.writable);
        try testing.expectEqualStrings(".text", r.section.slice());
        try testing.expectEqual(exe.base, (try m.moduleAt(text.start)).base);
        try testing.expectError(error.NotFound, m.module("nothing-here.dll"));
        try testing.expect(try m.exported("kernel32.dll", "GetProcAddress") != 0);
        try testing.expectError(error.NotFound, m.exported("kernel32.dll", "NothingHere"));
        const all = m.modules();
        try testing.expectEqual(m.main().base, all[0].base);
        try testing.expect(all.len > 1 and std.mem.endsWith(u8, all[0].path.slice(), all[0].name.slice()));
        const name = m.main().name;
        const parts = (try m.regions(name.slice(), false));
        try testing.expect(parts.len > 1 and parts[0].start == exe.base);

        const taken = try os.memory.allocAny(1 << 16);
        defer os.memory.free(taken);
        const at = @intFromPtr(taken.ptr);
        const free = m.freeRanges();
        try testing.expect(free.len > 0);
        for (free) |f| try testing.expect(f.size > 0 and (at < f.start or at - f.start >= f.size));
    }

    test "text in every encoding, and what one can't write" {
        var h: Game.Harness = undefined;
        try h.init();
        defer h.deinit();
        const m = h.game.memory();
        const Case = struct { W.TextEncoding, []const u8, []const u8 };
        for ([_]Case{
            .{ .utf8, "é", "é" },
            .{ .latin1, "\xE9", "é" },
            .{ .cp1252, "\x80", "€" },
            .{ .shiftJis, "\x83\x4A\x83\x43", "カイ" },
            .{ .gbk, "\xC4\xE3", "你" },
            .{ .big5, "\xA7\x41", "你" },
            .{ .eucKr, "\xC7\xD1", "한" },
        }) |case| {
            try testing.expectEqualStrings(case[2], try m.decode(case[1], case[0]));
            try testing.expectEqualSlices(u8, case[1], try m.encode(case[2], case[0]));
        }
        try testing.expectEqualStrings("Kai", try m.decode("Kai\x00junk", .shiftJis));
        try testing.expectError(error.Unwritable, m.encode("é", .shiftJis));
    }

    test "reads come from the copy asked for, as far as it goes" {
        var h: Game.Harness = undefined;
        try h.init();
        defer h.deinit();
        const m = h.game.memory();
        const text = try mem.Module.main().code();
        const live: [*]const u8 = @ptrFromInt(text.start);
        for ([_]W.CodeSource{ .live, .snapshot, .disk }) |source| try testing.expectEqualSlices(u8, live[0..32], m.readAvailable(text.start, 32, source));
        // Past the section's end, only the part inside
        try testing.expectEqual(16, m.readAvailable(text.start + text.len - 16, 64, .snapshot).len);
        // Live, up to the first page that can't be read
        const two = try os.memory.allocAny(2 * os.memory.page_size);
        defer os.memory.free(two);
        const second = @intFromPtr(two.ptr) + os.memory.page_size;
        _ = try os.memory.protect(second, os.memory.page_size, .no_access);
        try testing.expectEqual(8, m.readAvailable(second - 8, std.math.maxInt(u32), .live).len);
        try testing.expectEqual(0, m.readAvailable(second, 8, .live).len);
    }

    const Awaiting = struct {
        memory: W.Memory,
        names: []const skry.String,

        /// Its base, as its name doesn't outlive the task.
        found: ?usize = null,

        done: os.atomic.Value(bool) = .init(false),

        fn run(a: *Awaiting) void {
            if (a.memory.awaitModule(a.names)) |found| a.found = found.base;
            a.done.store(true, .release);
        }
    };

    test "awaiting a module gives the first loaded, or null as it's cancelled" {
        var h: Game.Harness = undefined;
        try h.init();
        defer h.deinit();
        const m = h.game.memory();
        var loaded: Awaiting = .{ .memory = m, .names = &.{ .from("nothing-here.dll"), .from("kernel32.dll") } };
        try testing.expect(h.tasks.spawn(.init(&loaded, Awaiting.run)));
        var missing: Awaiting = .{ .memory = m, .names = &.{.from("nothing-here.dll")} };
        try testing.expect(h.tasks.spawn(.init(&missing, Awaiting.run)));
        for (0..500) |_| if (loaded.done.load(.acquire)) break else os.thread.sleepMs(10);
        try testing.expectEqual((try mem.Module.find("kernel32.dll")).base, loaded.found.?);
        // A change it hears isn't the one it waits for
        h.names.managedMoved(false);
        os.thread.sleepMs(20);
        try testing.expect(!missing.done.load(.acquire));
        h.tasks.cancel();
        h.tasks.wait();
        try testing.expect(missing.done.load(.acquire) and missing.found == null);
    }
};

test {
    _ = tests;
}
