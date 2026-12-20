//! Logs faults as they happen, including ones the game handles. The faulting thread only copies data, and ours logs it.

const std = @import("std");
const builtin = @import("builtin");
const os = @import("lib_os");
const shared = @import("shared_crash");
const usage = @import("lib_usage");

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
    stack: [stack_words]usize = undefined,
    stack_len: usize = 0,
};

var all: [slots]Slot = @splat(.{});
var handle: ?*anyopaque = null;
var thread: ?os.thread.Thread = null;
var wake: os.sync.Signal = .{};
var stopping: os.atomic.Value(bool) = .init(false);
var logged: os.atomic.Value(u32) = .init(0);

pub fn start() !void {
    stopping.store(false, .release);
    logged.store(0, .monotonic);
    thread = try os.thread.spawn("Wraith faults seen", {}, run);
    errdefer stop();
    // Added last, so it doesn't log exceptions others handle, like our own read faults
    handle = Debug.AddVectoredExceptionHandler(0, raised) orelse return error.CantInstall;
}

pub fn stop() void {
    if (handle) |h| _ = Debug.RemoveVectoredExceptionHandler(h);
    handle = null;
    stopping.store(true, .release);
    wake.set();
    if (thread) |t| t.join();
    thread = null;
}

/// On the thread at fault, which may hold any lock.
fn raised(info: *Debug.EXCEPTION_POINTERS) callconv(.winapi) i32 {
    const record = info.ExceptionRecord.?;
    switch (@as(u32, @bitCast(@backingInt(record.ExceptionCode)))) {
        // Access violations, and bad pages, instructions, alignment and integer maths. Not C++'s throws
        0xC0000005, 0xC0000006, 0xC000001D, 0xC0000096, 0x80000002, 0xC0000094, 0xC0000095 => copy(record, info.ContextRecord.?),
        // Unreal's fatal errors
        1 => copy(record, info.ContextRecord.?),
        else => {},
    }
    return Debug.EXCEPTION_CONTINUE_SEARCH;
}

fn copy(record: *const Debug.EXCEPTION_RECORD, context: *const Debug.CONTEXT) void {
    const s = for (&all) |*s| {
        if (s.fill.cmpxchgStrong(.free, .filling, .acq_rel, .acquire) == null) break s;
    } else return;
    const x86 = builtin.cpu.arch == .x86;
    s.what = .of(record);
    s.ip = if (x86) context.Eip else context.Rip;
    s.thread = os.thread.currentId();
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
    log.warn("fault on thread {d}: {f} in {s}. The game may handle it. Stack: {s}", .{
        s.thread,
        s.what,
        (os.symbols.describe(a, s.ip) catch null) orelse "no module",
        if (found == 0) "no code addresses" else stack.written(),
    });
    if (logged.load(.monotonic) == most) log.warn("too many faults, not logging any more", .{});
}
