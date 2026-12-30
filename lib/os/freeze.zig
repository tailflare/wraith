//! Freezing the other threads while code changes under them.

const std = @import("std");
const builtin = @import("builtin");
const atomic = @import("lib_atomic");
const sys = @import("sys.zig");
const sync = @import("sync.zig");
const thread = @import("thread.zig");
const module = @import("module.zig");
const F = sys.Win32.Foundation;
const Debug = sys.Win32.System.Diagnostics.Debug;
const Native = sys.Win32.System.Native;
const Threading = sys.Win32.System.Threading;
const HANDLE = F.HANDLE;

pub const CodeRange = struct {
    start: usize,
    len: usize,

    pub fn contains(self: CodeRange, addr: usize) bool {
        return addr >= self.start and addr - self.start < self.len;
    }
};

/// What a suspended thread can't be using.
pub const Avoid = struct {
    /// No thread's IP can be in these.
    executing: []const CodeRange = &.{},

    /// No thread's registers can point into these.
    referenced: []const CodeRange = &.{},

    /// Also check threads in Windows' own code, like sleeping ones, whose registers can hold old values.
    referenced_asleep: bool = true,

    /// No thread may be about to return into these ranges: none can have an address in them on its stack. Leftover addresses count too.
    returning: []const CodeRange = &.{},

    /// Excludes matching threads.
    except: ?Except = null,

    /// Avoids threads holding the loader lock.
    loader_lock: bool = false,
};

/// For `Avoid.keep`.
pub const Info = struct {
    id: u32,

    /// 0 if unknown.
    start: usize,
};

pub const Except = struct {
    ctx: ?*anyopaque = null,
    func: *const fn (ctx: ?*anyopaque, thread: Info) bool,
};

const Registers = switch (builtin.cpu.arch) {
    .x86_64 => struct {
        const control = Debug.CONTEXT_FLAGS.CONTEXT_CONTROL_AMD64;
        const integer = Debug.CONTEXT_FLAGS.CONTEXT_INTEGER_AMD64;
        const ip = "Rip";
        const sp = "Rsp";
        const names = .{ "Rax", "Rcx", "Rdx", "Rbx", "Rbp", "Rsi", "Rdi", "R8", "R9", "R10", "R11", "R12", "R13", "R14", "R15" };
    },
    .x86 => struct {
        const control = Debug.CONTEXT_FLAGS.CONTEXT_CONTROL_X86;
        const integer = Debug.CONTEXT_FLAGS.CONTEXT_INTEGER_X86;
        const ip = "Eip";
        const sp = "Esp";
        const names = .{ "Eax", "Ecx", "Edx", "Ebx", "Ebp", "Esi", "Edi" };
    },
    else => @compileError("Unsupported architecture"),
};

const attempts = 20;

/// Held while threads are suspended, as two freezing at once would suspend each other for good.
var freezing: sync.Mutex = .{};

/// From the last freeze, to size the next one.
var last_thread_count: atomic.Value(usize) = .init(32);

/// Freezes other threads outside `avoid`. `deinit` resumes them. Never allocates or locks while they're frozen, as they may hold the heap lock.
pub fn threads(allocator: std.mem.Allocator, avoid: Avoid) !Frozen {
    var capacity = last_thread_count.load(.monotonic) + 16;
    var attempt: usize = 1;
    while (true) {
        const guard = threadsOnce(allocator, avoid, capacity) catch |err| switch (err) {
            error.OutOfRoom => {
                capacity *= 2;
                continue;
            },
            error.ThreadCollision => {
                if (attempt == attempts) return err;
                attempt += 1;
                thread.sleepMs(1);
                continue;
            },
            else => return err,
        };
        last_thread_count.store(guard.count(), .monotonic);
        return guard;
    }
}

fn threadsOnce(allocator: std.mem.Allocator, avoid: Avoid, capacity: usize) !Frozen {
    var guard: Frozen = .{ .allocator = allocator, .handles = try .initCapacity(allocator, capacity) };
    errdefer guard.deinit();

    const current = thread.currentId();
    // Found now, as it can need the loader lock
    var asleep: [2]CodeRange = @splat(.{ .start = 0, .len = 0 });
    if (avoid.referenced.len != 0 and !avoid.referenced_asleep) for ([_][]const u8{ "ntdll.dll", "win32u.dll" }, &asleep) |name, *r| {
        const base = module.findBase(name) orelse continue;
        r.* = .{ .start = base, .len = module.imageSize(base) catch 0 };
    };
    const access: Threading.THREAD_ACCESS_RIGHTS = .{
        .THREAD_SUSPEND_RESUME = true,
        .THREAD_GET_CONTEXT = true,
        .THREAD_QUERY_LIMITED_INFORMATION = true,
        .THREAD_QUERY_INFORMATION = avoid.except != null or avoid.returning.len != 0,
    };

    // Faster than a Toolhelp snapshot. Each handle is the cursor for the next call
    var cursor: ?HANDLE = null;
    var cursor_given = false;
    defer if (cursor) |h| if (!cursor_given) {
        _ = F.CloseHandle(h);
    };

    while (true) {
        var next: HANDLE = sys.none(HANDLE);
        const status = Native.NtGetNextThread(Threading.GetCurrentProcess(), cursor orelse sys.none(HANDLE), @bitCast(access), 0, 0, &next);
        if (cursor) |h| if (!cursor_given) {
            _ = F.CloseHandle(h);
        };
        cursor = null;
        if (status == F.STATUS_NO_MORE_ENTRIES) break;
        if (status != F.STATUS_SUCCESS) return error.Unexpected;

        cursor = next;
        cursor_given = false;
        const id = Threading.GetThreadId(next);
        if (id == current) continue;
        if (avoid.except) |except| if (except.func(except.ctx, .{ .id = id, .start = thread.startOf(next) })) continue;

        if (guard.handles.items.len == guard.handles.capacity) return error.OutOfRoom;
        guard.handles.appendAssumeCapacity(next);
        guard.frozen += 1;
        cursor_given = true;
    }

    // Choose which threads to skip before freezing any, as the filter can need the loader lock. Close failed ones in deinit, as closing now could block on a frozen thread's lock
    freezing.lock();
    guard.suspended = true;
    var i: usize = 0;
    while (i < guard.frozen) {
        if (Threading.SuspendThread(guard.handles.items[i]) == std.math.maxInt(u32)) {
            guard.frozen -= 1;
            std.mem.swap(HANDLE, &guard.handles.items[i], &guard.handles.items[guard.frozen]);
            continue;
        }
        i += 1;
    }

    // Checked after suspending them all, since waiting per thread would serialize them
    const owner = if (avoid.loader_lock) loaderLockOwner() else 0;
    for (guard.handles.items[0..guard.frozen]) |h| {
        // errdefer resumes everything so the caller can retry
        if (owner != 0 and Threading.GetThreadId(h) == owner) return error.ThreadCollision;
        // Also waits for the suspend to land
        var ctx: Debug.CONTEXT align(16) = std.mem.zeroes(Debug.CONTEXT);
        ctx.ContextFlags = @bitCast(@as(u32, @bitCast(Registers.control)) | if (avoid.referenced.len != 0) @as(u32, @bitCast(Registers.integer)) else 0);
        if (!sys.ok(Debug.GetThreadContext(h, &ctx))) continue;
        const ip: usize = @intCast(@field(ctx, Registers.ip));
        if (inAny(avoid.executing, ip)) return error.ThreadCollision;
        if (avoid.referenced.len != 0 and !inAny(&asleep, ip)) inline for (Registers.names) |name| {
            if (inAny(avoid.referenced, @intCast(@field(ctx, name)))) return error.ThreadCollision;
        };
        if (avoid.returning.len != 0 and stackHolds(h, @intCast(@field(ctx, Registers.sp)), avoid.returning)) return error.ThreadCollision;
    }
    return guard;
}

/// Whether a frozen thread's stack, from `sp` up, has an address in `ranges`.
fn stackHolds(h: HANDLE, sp: usize, ranges: []const CodeRange) bool {
    const Basic = extern struct { ExitStatus: i32, Teb: ?*const std.os.windows.TEB, ClientId: [2]usize, Affinity: usize, Priority: i32, BasePriority: i32 };
    var basic: Basic = undefined;
    if (Native.NtQueryInformationThread(h, .ThreadBasicInformation, &basic, @sizeOf(Basic), null) != F.STATUS_SUCCESS) return false;
    const tib = &(basic.Teb orelse return false).NtTib;
    const top = @intFromPtr(tib.StackBase);
    if (sp < @intFromPtr(tib.StackLimit) or sp >= top) return false;
    const from = std.mem.alignForward(usize, sp, @sizeOf(usize));
    for (@as([*]const usize, @ptrFromInt(from))[0 .. (top - from) / @sizeOf(usize)]) |word| if (inAny(ranges, word)) return true;
    return false;
}

/// 0 if none.
fn loaderLockOwner() u32 {
    return @truncate(@intFromPtr(std.os.windows.peb().LoaderLock.OwningThread));
}

fn inAny(ranges: []const CodeRange, addr: usize) bool {
    for (ranges) |range| if (range.contains(addr)) return true;
    return false;
}

pub const Frozen = struct {
    allocator: std.mem.Allocator,
    handles: std.ArrayList(HANDLE),

    /// The first `frozen` handles are the suspended threads, the rest just get closed.
    frozen: usize = 0,

    suspended: bool = false,

    /// Resumes them all before closing any. Closing can be hooked and need a lock a frozen thread holds.
    pub fn deinit(self: *Frozen) void {
        if (self.suspended) {
            for (self.handles.items[0..self.frozen]) |h| _ = Threading.ResumeThread(h);
            freezing.unlock();
        }
        for (self.handles.items) |h| _ = F.CloseHandle(h);
        self.handles.deinit(self.allocator);
    }

    pub fn count(self: *const Frozen) usize {
        return self.frozen;
    }
};

/// Another thread, held still.
pub const One = struct {
    handle: HANDLE,

    /// Where it is: its integer registers, stack and instruction pointers.
    ctx: Debug.CONTEXT align(16),

    /// Resumes it.
    pub fn let(o: *const One) void {
        _ = Threading.ResumeThread(o.handle);
        _ = F.CloseHandle(o.handle);
    }
};

/// Freezes `id` until `let`, at a point where it can't hold any of Windows' locks, like the heap's or loader's.
pub fn one(id: u32) error{ Gone, Busy }!One {
    if (id == thread.currentId()) return error.Gone;
    const access: Threading.THREAD_ACCESS_RIGHTS = .{ .THREAD_SUSPEND_RESUME = true, .THREAD_GET_CONTEXT = true, .THREAD_QUERY_INFORMATION = true, .THREAD_QUERY_LIMITED_INFORMATION = true };
    const h = sys.opt(Threading.OpenThread(access, F.FALSE, id)) orelse return error.Gone;
    errdefer _ = F.CloseHandle(h);
    if (Threading.GetProcessIdOfThread(h) != Threading.GetCurrentProcessId()) return error.Gone;
    // Found now, as it can need the loader lock
    const base = module.findBase("ntdll.dll") orelse return error.Busy;
    const ntdll: CodeRange = .{ .start = base, .len = module.imageSize(base) catch 0 };
    for (0..200) |_| {
        {
            freezing.lock();
            defer freezing.unlock();
            if (Threading.SuspendThread(h) == std.math.maxInt(u32)) return error.Gone;
            var o: One = .{ .handle = h, .ctx = std.mem.zeroes(Debug.CONTEXT) };
            o.ctx.ContextFlags = @bitCast(@as(u32, @bitCast(Registers.control)) | @as(u32, @bitCast(Registers.integer)));
            // Also waits for the suspend to land
            if (sys.ok(Debug.GetThreadContext(h, &o.ctx)) and loaderLockOwner() != id and !mayLock(ntdll, @intCast(@field(o.ctx, Registers.ip)))) return o;
            _ = Threading.ResumeThread(h);
        }
        thread.sleepMs(1);
    }
    return error.Busy;
}

/// In `ntdll`, where its locks are taken, but not as it waits in a call to Windows.
fn mayLock(ntdll: CodeRange, ip: usize) bool {
    if (!ntdll.contains(ip) or ip - ntdll.start < 2) return false;
    const call: [2]u8 = @as(*const [2]u8, @ptrFromInt(ip - 2)).*;
    const waits = if (builtin.cpu.arch == .x86_64) [_][2]u8{ .{ 0x0F, 0x05 }, .{ 0xCD, 0x2E } } else [_][2]u8{ .{ 0xFF, 0xD2 }, .{ 0x0F, 0x34 } };
    for (waits) |w| if (std.mem.eql(u8, &call, &w)) return false;
    return true;
}

const tests = struct {
    const testing = std.testing;
    const memory = @import("memory.zig");

    fn dummyTarget(x: u32) callconv(.c) u32 {
        return x + 42;
    }

    /// Up to two seconds, since a busy machine can be slow.
    fn eventually(check: anytype, args: anytype) !void {
        for (0..2000) |_| {
            if (@call(.auto, check, args)) return;
            thread.sleepMs(1);
        }
        return error.TimedOut;
    }

    /// Retries for up to two seconds.
    fn expectCollision(options: Avoid) !void {
        for (0..2000) |_| {
            if (threads(testing.allocator, options)) |frozen| {
                var guard = frozen;
                guard.deinit();
            } else |err| {
                if (err == error.ThreadCollision) return;
                return err;
            }
            thread.sleepMs(1);
        }
        return error.TestExpectedError;
    }

    const Spinner = struct {
        id: atomic.Value(u32) = .init(0),
        ticks: atomic.Value(u32) = .init(0),
        stop: atomic.Value(bool) = .init(false),

        fn run(self: *Spinner) void {
            self.id.store(thread.currentId(), .release);
            while (!self.stop.load(.acquire)) _ = self.ticks.fetchAdd(1, .monotonic);
        }

        fn moved(s: *const Spinner, before: u32) bool {
            return s.ticks.load(.monotonic) != before;
        }
    };

    test "freeze and resume" {
        var spinner: Spinner = .{};
        const t = try thread.spawn("test", &spinner, Spinner.run);
        defer {
            spinner.stop.store(true, .release);
            t.join();
        }
        while (spinner.id.load(.acquire) == 0) std.atomic.spinLoopHint();
        {
            var guard = try threads(testing.allocator, .{ .executing = &.{.{ .start = @intFromPtr(&dummyTarget), .len = 16 }} });
            defer guard.deinit();
            try testing.expect(guard.count() >= 1);
            const a = spinner.ticks.load(.monotonic);
            thread.sleepMs(2);
            try testing.expectEqual(a, spinner.ticks.load(.monotonic));
        }
        try eventually(Spinner.moved, .{ &spinner, spinner.ticks.load(.monotonic) });
    }

    test "one thread's held, and goes on" {
        var spinner: Spinner = .{};
        const t = try thread.spawn("test", &spinner, Spinner.run);
        defer {
            spinner.stop.store(true, .release);
            t.join();
        }
        while (spinner.id.load(.acquire) == 0) std.atomic.spinLoopHint();
        {
            const held = try one(spinner.id.load(.acquire));
            defer held.let();
            try testing.expect(memory.isExecutable(@intCast(@field(held.ctx, Registers.ip))));
            const a = spinner.ticks.load(.monotonic);
            thread.sleepMs(2);
            try testing.expectEqual(a, spinner.ticks.load(.monotonic));
        }
        try eventually(Spinner.moved, .{ &spinner, spinner.ticks.load(.monotonic) });
        try testing.expectError(error.Gone, one(thread.currentId()));
        try testing.expectError(error.Gone, one(1));
    }

    test "many freeze at once, each in turn" {
        const Freezer = struct {
            fn run(failed: *atomic.Value(bool)) void {
                for (0..200) |_| {
                    var guard = threads(std.heap.page_allocator, .{}) catch return failed.store(true, .release);
                    guard.deinit();
                }
            }
        };
        var failed: atomic.Value(bool) = .init(false);
        var all: [4]thread.Thread = undefined;
        for (&all) |*t| t.* = try thread.spawn("test", &failed, Freezer.run);
        for (all) |t| t.join();
        try testing.expect(!failed.load(.acquire));
    }

    test "grows room for more threads" {
        const Idle = struct {
            fn run(stop: *atomic.Value(bool)) void {
                while (!stop.load(.acquire)) thread.sleepMs(1);
            }
        };
        var stop: atomic.Value(bool) = .init(false);
        var idle: [40]thread.Thread = undefined;
        for (&idle) |*t| t.* = try thread.spawn("test", &stop, Idle.run);
        defer {
            stop.store(true, .release);
            for (idle) |t| t.join();
        }
        last_thread_count.store(0, .monotonic);
        var guard = try threads(testing.allocator, .{});
        defer guard.deinit();
        try testing.expect(guard.count() >= idle.len);
        try testing.expectEqual(guard.count(), last_thread_count.load(.monotonic));
    }

    test "keeps threads it's told to" {
        const Sparing = struct {
            fn except(ctx: ?*anyopaque, info: Info) bool {
                const s: *Spinner = @ptrCast(@alignCast(ctx.?));
                return info.id == s.id.load(.acquire) and info.start != 0;
            }
        };
        var spinner: Spinner = .{};
        const t = try thread.spawn("test", &spinner, Spinner.run);
        defer {
            spinner.stop.store(true, .release);
            t.join();
        }
        while (spinner.id.load(.acquire) == 0) std.atomic.spinLoopHint();
        var guard = try threads(testing.allocator, .{ .except = .{ .ctx = &spinner, .func = Sparing.except }, .loader_lock = true });
        defer guard.deinit();
        try eventually(Spinner.moved, .{ &spinner, spinner.ticks.load(.monotonic) });
    }

    test "collision in executing range" {
        // `jmp $` spins in this page until it's patched to `ret`
        const page = try memory.allocAny(64);
        defer memory.free(page);
        _ = try memory.protect(@intFromPtr(page.ptr), page.len, .read_write_execute);
        page[0..2].* = .{ 0xEB, 0xFE };
        const t = try thread.spawn("test", page.ptr, struct {
            fn run(p: [*]align(memory.page_size) u8) void {
                @as(*const fn () callconv(.c) void, @ptrCast(p))();
            }
        }.run);
        defer {
            @as(*volatile u8, &page[0]).* = 0xC3;
            t.join();
        }
        try expectCollision(.{ .executing = &.{.{ .start = @intFromPtr(page.ptr), .len = page.len }} });
        var guard = try threads(testing.allocator, .{ .executing = &.{.{ .start = @intFromPtr(&dummyTarget), .len = 16 }} });
        guard.deinit();
    }

    /// Keeps `p` in a callee-saved register until `stop`.
    fn holdInRegister(p: usize, stop: *const bool) void {
        switch (builtin.cpu.arch) {
            .x86_64 => asm volatile (
                \\1:
                \\  pause
                \\  cmpb $0, (%[stop])
                \\  je 1b
                :
                : [ptr] "{r12}" (p),
                  [stop] "r" (stop),
                : .{ .memory = true }),
            .x86 => asm volatile (
                \\1:
                \\  pause
                \\  cmpb $0, (%[stop])
                \\  je 1b
                :
                : [ptr] "{esi}" (p),
                  [stop] "r" (stop),
                : .{ .memory = true }),
            else => unreachable,
        }
    }

    test "collision on referenced pointer" {
        var target: [64]u8 = undefined;
        const range: CodeRange = .{ .start = @intFromPtr(&target), .len = target.len };
        var stop: atomic.Value(bool) = .init(false);
        var ready: atomic.Value(bool) = .init(false);
        const Holder = struct {
            p: usize,
            stop: *atomic.Value(bool),
            ready: *atomic.Value(bool),

            fn run(h: *@This()) void {
                h.ready.store(true, .release);
                holdInRegister(h.p, @ptrCast(h.stop));
            }
        };
        var holder: Holder = .{ .p = range.start + 8, .stop = &stop, .ready = &ready };
        const t = try thread.spawn("test", &holder, Holder.run);
        defer {
            stop.store(true, .release);
            t.join();
        }
        while (!ready.load(.acquire)) std.atomic.spinLoopHint();
        try expectCollision(.{ .referenced = &.{range} });
        // `executing` alone doesn't check registers
        var guard = try threads(testing.allocator, .{ .executing = &.{range} });
        guard.deinit();
    }

    test "collision on an address on a stack" {
        const Holder = struct {
            address: usize,
            stop: atomic.Value(bool) = .init(false),
            ready: atomic.Value(bool) = .init(false),

            fn run(h: *@This()) void {
                var held: [4]usize = @splat(h.address);
                std.mem.doNotOptimizeAway(&held);
                h.ready.store(true, .release);
                while (!h.stop.load(.acquire)) thread.sleepMs(1);
                std.mem.doNotOptimizeAway(&held);
            }
        };
        const page = try memory.allocAny(64);
        defer memory.free(page);
        const range: CodeRange = .{ .start = @intFromPtr(page.ptr), .len = page.len };
        var holder: Holder = .{ .address = range.start + 8 };
        const t = try thread.spawn("test", &holder, Holder.run);
        while (!holder.ready.load(.acquire)) std.atomic.spinLoopHint();
        try expectCollision(.{ .returning = &.{range} });
        holder.stop.store(true, .release);
        t.join();
        var guard = try threads(testing.allocator, .{ .returning = &.{range} });
        guard.deinit();
    }
};

test {
    _ = tests;
}
