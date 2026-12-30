//! Logs faults as they happen, including ones the game handles. The faulting thread only copies data, and ours logs it.

const std = @import("std");
const builtin = @import("builtin");
const os = @import("lib_os");
const shared = @import("shared_crash");
const usage = @import("lib_usage");
const mem = @import("host_mem");

const Debug = os.sys.Win32.System.Diagnostics.Debug;
const log = std.log.scoped(.crash);

const slots = 4;
const stack_words = 512;

/// How many it logs at most, for games that fault on purpose.
const most = 48;

const Slot = struct {
    fill: os.atomic.Value(enum(u8) { free, filling, full }) = .init(.free),
    what: shared.What = undefined,
    ip: usize = 0,
    thread: u32 = 0,

    /// A panic's, a copy. Empty for the rest.
    message: []u8 = &.{},

    stack: [stack_words]usize = undefined,
    stack_len: usize = 0,
};

var all: [slots]Slot = @splat(.{});

/// Before every other handler, and after them.
var handles: [2]?*anyopaque = @splat(null);

/// The game's exe.
var exe: struct { base: usize = 0, size: usize = 0 } = .{};

var thread: ?os.thread.Thread = null;
var wake: os.sync.Signal = .{};
var stopping: os.atomic.Value(bool) = .init(false);
var logged: os.atomic.Value(u32) = .init(0);

pub fn start() !void {
    stopping.store(false, .release);
    logged.store(0, .monotonic);
    thread = try os.thread.spawn("Wraith faults seen", {}, run);
    errdefer stop();
    exe = .{ .base = os.module.mainBase(), .size = try os.module.imageSize(os.module.mainBase()) };
    // Another tool's crash handler, like Dalamud's, may take the exe's and pass nothing on
    handles[0] = Debug.AddVectoredExceptionHandler(1, raisedInExe) orelse return error.CantInstall;
    // Elsewhere others handle some, like our own read faults, so those aren't logged
    handles[1] = Debug.AddVectoredExceptionHandler(0, raisedElsewhere) orelse return error.CantInstall;
}

pub fn stop() void {
    for (&handles) |*h| {
        if (h.*) |x| _ = Debug.RemoveVectoredExceptionHandler(x);
        h.* = null;
    }
    stopping.store(true, .release);
    wake.set();
    if (thread) |t| t.join();
    thread = null;
}

fn raisedInExe(info: *Debug.EXCEPTION_POINTERS) callconv(.winapi) i32 {
    if (isInExe(info)) note(info);
    return Debug.EXCEPTION_CONTINUE_SEARCH;
}

fn raisedElsewhere(info: *Debug.EXCEPTION_POINTERS) callconv(.winapi) i32 {
    if (!isInExe(info)) note(info);
    return Debug.EXCEPTION_CONTINUE_SEARCH;
}

fn isInExe(info: *const Debug.EXCEPTION_POINTERS) bool {
    const ip = ipOf(info.ContextRecord.?);
    // Our own reads are only in it in tests
    return ip -% exe.base < exe.size and !mem.probe.isOurs(ip);
}

fn ipOf(context: *const Debug.CONTEXT) usize {
    return if (builtin.cpu.arch == .x86) context.Eip else context.Rip;
}

/// On the thread at fault, which may hold any lock.
fn note(info: *Debug.EXCEPTION_POINTERS) void {
    const record = info.ExceptionRecord.?;
    switch (@as(u32, @bitCast(@backingInt(record.ExceptionCode)))) {
        // Access violations, and bad pages, instructions, alignment and integer maths. Not C++'s throws
        0xC0000005, 0xC0000006, 0xC000001D, 0xC0000096, 0x80000002, 0xC0000094, 0xC0000095 => copy(record, info.ContextRecord.?),
        // Unreal's fatal errors, and our panics, which the game can catch
        1, shared.panic_code => copy(record, info.ContextRecord.?),
        else => {},
    }
}

fn copy(record: *const Debug.EXCEPTION_RECORD, context: *const Debug.CONTEXT) void {
    const s = for (&all) |*s| {
        if (s.fill.cmpxchgStrong(.free, .filling, .acq_rel, .acquire) == null) break s;
    } else return;
    const x86 = builtin.cpu.arch == .x86;
    s.what = .of(record);
    s.ip = ipOf(context);
    s.thread = os.thread.currentId();
    s.message = if (s.what.code == shared.panic_code and record.NumberParameters >= 2) said(record.ExceptionInformation[0], record.ExceptionInformation[1]) else &.{};
    s.stack_len = 0;
    const sp: usize = if (x86) context.Esp else context.Rsp;
    // Near the top of a stack there's less to read
    var n: usize = stack_words;
    while (n >= 16) : (n /= 2) if (os.memory.readSafe(sp, std.mem.sliceAsBytes(s.stack[0..n]))) {
        s.stack_len = n;
        break;
    };
    s.fill.store(.full, .release);
    wake.set();
}

/// Straight from the system, as the thread may hold a heap's lock.
fn said(at: usize, len: usize) []u8 {
    const out = std.heap.page_allocator.alloc(u8, len) catch return &.{};
    if (os.memory.readSafe(at, out)) return out;
    std.heap.page_allocator.free(out);
    return &.{};
}

fn run(_: void) void {
    while (!stopping.load(.acquire)) {
        _ = wake.wait(null);
        flush();
    }
}

/// Logs what's copied and not yet logged, on this thread.
pub fn flush() void {
    for (&all) |*s| {
        if (s.fill.cmpxchgStrong(.full, .filling, .acq_rel, .acquire) != null) continue;
        if (logged.fetchAdd(1, .monotonic) < most) write(s);
        std.heap.page_allocator.free(s.message);
        s.message = &.{};
        s.fill.store(.free, .release);
    }
}

fn write(s: *const Slot) void {
    var arena: std.heap.ArenaAllocator = .init(usage.heap.named("crash"));
    defer arena.deinit();
    const a = arena.allocator();
    var stack: std.Io.Writer.Allocating = .init(a);
    var found: usize = 0;
    for (s.stack[0..s.stack_len]) |word| {
        if (found == 16) break;
        if (!os.memory.isExecutable(word)) continue;
        const name = (os.symbols.describe(a, word) catch break) orelse continue;
        stack.writer.print("{s}{s}", .{ if (found == 0) "" else ", ", name }) catch break;
        found += 1;
    }
    log.warn("fault on thread {d}: {f}{s}{s} in {s}. The game may handle it. Stack: {s}", .{
        s.thread,
        s.what,
        if (s.message.len > 0) ": " else "",
        s.message,
        (os.symbols.describe(a, s.ip) catch null) orelse "no module",
        if (found == 0) "no code addresses" else stack.written(),
    });
    if (logged.load(.monotonic) == most) log.warn("too many faults, not logging any more", .{});
}

const tests = struct {
    const testing = std.testing;

    /// Takes calls to what isn't code, as another tool's handler would.
    fn takeCall(info: *Debug.EXCEPTION_POINTERS) callconv(.winapi) i32 {
        if (info.ExceptionRecord.?.ExceptionCode != os.sys.Win32.Foundation.STATUS_ACCESS_VIOLATION) return Debug.EXCEPTION_CONTINUE_SEARCH;
        const context = info.ContextRecord.?;
        // Returns to the caller
        if (builtin.cpu.arch == .x86) {
            context.Eip = @as(*const u32, @ptrFromInt(context.Esp)).*;
            context.Esp += 4;
        } else {
            context.Rip = @as(*const u64, @ptrFromInt(context.Rsp)).*;
            context.Rsp += 8;
        }
        return Debug.EXCEPTION_CONTINUE_EXECUTION;
    }

    test "logs a fault in the exe that another handler takes, but not one elsewhere" {
        const level = testing.log_level;
        testing.log_level = .err;
        defer testing.log_level = level;
        const theirs = Debug.AddVectoredExceptionHandler(1, takeCall) orelse return error.CantInstall;
        defer _ = Debug.RemoveVectoredExceptionHandler(theirs);
        const page = try testing.allocator.alloc(u8, 16);
        defer testing.allocator.free(page);
        for ([_]usize{ os.module.mainBase(), @intFromPtr(page.ptr) }, [_]u32{ 1, 0 }) |at, expected| {
            {
                try start();
                defer stop();
                var target = at;
                const call: *const fn () callconv(.c) void = @ptrFromInt(@as(*volatile usize, &target).*);
                call();
            }
            flush();
            try testing.expectEqual(expected, logged.load(.monotonic));
        }
    }
};

test {
    _ = tests;
}
