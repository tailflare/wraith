//! The entry to every hook: saves registers, counts the call and runs the detour.

const std = @import("std");
const builtin = @import("builtin");
const os = @import("lib_os");
const Cpu = @import("host_asm").Cpu;
const Hook = @import("Hook.zig");
const handing = @import("handing.zig");
const sys = os.sys;
const usage = @import("lib_usage");
const Debug = sys.Win32.System.Diagnostics.Debug;

const x86 = builtin.cpu.arch == .x86;
const native = if (x86) @import("x86.zig") else @import("x64.zig");
const Frame = native.Frame;

/// A hook's start, which the code above reads.
pub const Gate = extern struct {
    /// How many calls are running in it.
    active: os.atomic.Value(u32) = .init(0),

    address: usize,
};

/// Stack arguments a call passes on, at most.
const most_args = 32;

pub const lead = native.lead;
pub const stub_len = native.stub_len;
pub const originalIn = native.originalIn;

/// A stub's cell that `original` jumps through.
pub fn nextIn(stub: []u8) *os.atomic.Value(usize) {
    return @ptrCast(@alignCast(stub[native.next_cell..].ptr));
}

pub const Kind = enum { function, mid };

extern const wraith_hook_start: u8;
extern const wraith_hook_function: u8;
extern const wraith_hook_mid: u8;
extern const wraith_hook_end: u8;
extern var wraith_hook_entered: *const fn (*Gate, *Frame) callconv(.c) usize;
extern var wraith_hook_reached: *const fn (*Gate, *align(@alignOf(usize)) Cpu) callconv(.c) usize;
extern var wraith_hook_unwound: *const fn (*const Debug.EXCEPTION_RECORD, usize, *anyopaque, *anyopaque) callconv(.c) i32;
extern fn wraith_hook_invoke(frame: *Frame, detour: usize, args: usize, count: usize) callconv(.c) void;

/// `stub` is where it runs.
pub fn writeStub(stub: []u8, gate: *Gate, kind: Kind, next: usize) void {
    wraith_hook_entered = entered;
    wraith_hook_reached = reached;
    wraith_hook_unwound = unwound;
    if (!x86) {
        const avx = struct {
            extern var wraith_hook_avx: u32;
        };
        avx.wraith_hook_avx = @intFromBool(sys.ok(sys.Win32.System.Threading.IsProcessorFeaturePresent(.PF_AVX_INSTRUCTIONS_AVAILABLE)));
    }
    native.writeStub(stub[0..stub_len], @intFromPtr(stub.ptr), @intFromPtr(gate), @intFromPtr(if (kind == .function) &wraith_hook_function else &wraith_hook_mid), next);
}

/// Whether a stub's code is as `writeStub` wrote it. Others that follow our jumps may have hooked it.
pub fn isIntact(stub: []const u8, gate: *const Gate) bool {
    var written: [stub_len]u8 = undefined;
    native.writeStub(&written, @intFromPtr(stub.ptr), @intFromPtr(gate), 0, 0);
    return std.mem.eql(u8, stub[0..native.code_len], written[0..native.code_len]);
}

/// Has a stub go straight on to the next, using nothing outside it.
pub fn passOn(stub: []u8) void {
    const common: *os.atomic.Value(usize) = @ptrCast(@alignCast(stub[native.common_cell..].ptr));
    common.store(@intFromPtr(stub.ptr) + native.pass_offset, .release);
}

/// The code every stub goes through. A thread may be in it without being counted.
pub fn range() os.freeze.CodeRange {
    const start = @intFromPtr(&wraith_hook_start);
    return .{ .start = start, .len = @intFromPtr(&wraith_hook_end) - start };
}

/// Runs detours as tasks on the hooked thread, for whoever has tasks.
pub const Runner = struct {
    ctx: *anyopaque,

    /// Runs `call(arg)` as a task on this thread and waits, or directly if already in one.
    run: *const fn (ctx: *anyopaque, owner: ?*const Hook.Owner, arg: *anyopaque, call: *const fn (*anyopaque) void) void,
};

var runner: os.atomic.Value(?*const Runner) = .init(null);

/// `r` has to outlive it, until set again. Null runs every detour directly. Remove hooks before what it uses goes away.
pub fn setRunner(r: ?*const Runner) void {
    runner.store(r, .release);
}

/// Where the call this thread's detour is on goes back to. 0 outside one.
pub threadlocal var caller: usize = 0;

/// Returns where to continue, with all registers unchanged, or 0 if it's handled.
fn entered(gate: *Gate, frame: *Frame) callconv(.c) usize {
    const hook: *Hook = @alignCast(@fieldParentPtr("gate", gate));
    if (hook.passes() or !os.thread.hasLocals()) return hook.next().load(.acquire);
    const C = struct {
        hook: *Hook,
        frame: *Frame,
        args: usize,
        count: usize,

        fn run(c: *@This()) void {
            const in = c.hook.context orelse return wraith_hook_invoke(c.frame, c.hook.detour, c.args, c.count);
            var shifted: Frame = undefined;
            var args: [most_args + 1]usize = undefined;
            const count = native.shift(c.frame, @ptrFromInt(c.args), c.count, in.value, in.plan, &shifted, &args);
            wraith_hook_invoke(&shifted, c.hook.detour, @intFromPtr(&args), count);
            native.unshift(c.frame, &shifted, in.plan);
        }
    };
    const args = frame.args();
    var call: C = .{ .hook = hook, .frame = frame, .args = args, .count = @min((os.thread.stackBase() -| args) / @sizeOf(usize), most_args) };
    const span = hook.begin();
    const outer = caller;
    caller = frame.caller;
    inside(hook, &call, C.run);
    caller = outer;
    hook.end(span);
    return 0;
}

/// Where to go on to.
fn reached(gate: *Gate, at: *align(@alignOf(usize)) Cpu) callconv(.c) usize {
    const hook: *Hook = @alignCast(@fieldParentPtr("gate", gate));
    if (hook.passes() or !os.thread.hasLocals()) return hook.next().load(.acquire);
    const C = struct {
        hook: *Hook,
        cpu: Cpu,

        fn run(c: *@This()) void {
            c.hook.mid.call(c.hook.mid.ctx, &c.cpu);
        }
    };
    // Copied, as it's only as aligned as the game's stack
    var call: C = .{ .hook = hook, .cpu = at.* };
    native.setIp(&call.cpu, gate.address);
    const last = lastError().*;
    const span = hook.begin();
    inside(hook, &call, C.run);
    hook.end(span);
    lastError().* = last;
    at.* = call.cpu;
    const ip = native.ipOf(&call.cpu);
    if (ip != gate.address) return ip;
    return if (hook.replaces) hook.target.resume_addr else hook.next().load(.acquire);
}

/// Runs `function(ctx)` as a task on this thread, or directly. Keeps the thread's LastError and rounding mode.
fn inside(hook: *const Hook, ctx: anytype, comptime function: fn (@TypeOf(ctx)) void) void {
    const r = runner.load(.acquire) orelse return function(ctx);
    if (hook.direct) return function(ctx);
    const slot = handing.enter() orelse return function(ctx);
    defer handing.leave(slot);
    const C = struct {
        ctx: @TypeOf(ctx),
        last: Last,
        maths: Maths,

        fn call(p: *anyopaque) void {
            const c: *@This() = @ptrCast(@alignCast(p));
            const mine: Maths = .now();
            lastError().* = c.last;
            c.maths.set();
            function(c.ctx);
            c.last = lastError().*;
            c.maths = .now();
            mine.set();
        }
    };
    var c: C = .{ .ctx = ctx, .last = lastError().*, .maths = .now() };
    r.run(r.ctx, hook.by.owner, &c, C.call);
    lastError().* = c.last;
    c.maths.set();
}

const Last = @FieldType(std.os.windows.TEB, "LastErrorValue");

/// Straight from the TEB, as the calls for it could be hooked.
fn lastError() *Last {
    return &std.os.windows.teb().LastErrorValue;
}

/// How a thread's maths rounds, which each task has its own of.
const Maths = struct {
    sse: u32,
    x87: u16,

    fn now() Maths {
        var m: Maths = undefined;
        asm volatile ("stmxcsr (%[p])"
            :
            : [p] "r" (&m.sse),
            : .{ .memory = true });
        asm volatile ("fnstcw (%[p])"
            :
            : [p] "r" (&m.x87),
            : .{ .memory = true });
        // Not the exceptions it's seen
        m.sse &= ~@as(u32, 0x3F);
        return m;
    }

    fn set(m: Maths) void {
        asm volatile ("ldmxcsr (%[p])"
            :
            : [p] "r" (&m.sse),
            : .{ .memory = true });
        asm volatile ("fldcw (%[p])"
            :
            : [p] "r" (&m.x87),
            : .{ .memory = true });
    }
};

/// Windows tells of each call an exception, or a `longjmp`, is leaving.
fn unwound(record: *const Debug.EXCEPTION_RECORD, established: usize, _: *anyopaque, _: *anyopaque) callconv(.c) i32 {
    const unwinding = 2;
    const exit_unwind = 4;
    if (record.ExceptionFlags & (unwinding | exit_unwind) != 0) {
        const gate: *Gate = @ptrFromInt(native.unwoundHook(established));
        const hook: *Hook = @alignCast(@fieldParentPtr("gate", gate));
        if (hook.record) |r| usage.timing.leave(r);
        _ = gate.active.fetchSub(1, .seq_cst);
    }
    // On to the next
    return 1;
}
