//! The exception handler for breakpoints, steps and debug registers. The thread may hold any lock, so never allocate or log here.

const std = @import("std");
const os = @import("lib_os");
const Cpu = @import("host_asm").Cpu;
const context = @import("context.zig");
const points = @import("points.zig");
const registers = @import("registers.zig");

const F = os.sys.Win32.Foundation;
const Debug = os.sys.Win32.System.Diagnostics.Debug;

pub const DebugRegisters = struct {
    address: [registers.count]usize = @splat(0),

    /// DR6: which hit.
    status: usize = 0,

    /// DR7: which are on, and for what.
    control: usize = 0,

    pub fn of(ctx: *const context.CONTEXT) DebugRegisters {
        return .{
            .address = .{ @intCast(ctx.Dr0), @intCast(ctx.Dr1), @intCast(ctx.Dr2), @intCast(ctx.Dr3) },
            .status = @intCast(ctx.Dr6),
            .control = @intCast(ctx.Dr7),
        };
    }

    pub fn put(r: *const DebugRegisters, ctx: *context.CONTEXT) void {
        ctx.Dr0 = @intCast(r.address[0]);
        ctx.Dr1 = @intCast(r.address[1]);
        ctx.Dr2 = @intCast(r.address[2]);
        ctx.Dr3 = @intCast(r.address[3]);
        ctx.Dr6 = @intCast(r.status);
        ctx.Dr7 = @intCast(r.control);
    }
};

/// One being handled.
pub const Event = struct {
    ctx: *context.CONTEXT,

    /// Restored after it's handled.
    debug: DebugRegisters = .{},

    /// Raised while handling another, like when reading watched memory. Ignored.
    nested: bool = false,

    pub fn ip(e: *const Event) usize {
        return context.ip(e.ctx);
    }

    pub fn cpu(e: *const Event) Cpu {
        return context.read(e.ctx);
    }
};

var lock: os.sync.Mutex = .{};
var users: u32 = 0;
var handle: ?*anyopaque = null;

/// Each `use` needs a `letGo`.
pub fn use() error{CantInstall}!void {
    lock.lock();
    defer lock.unlock();
    if (users == 0) handle = Debug.AddVectoredExceptionHandler(1, vectored) orelse return error.CantInstall;
    users += 1;
}

pub fn letGo() void {
    lock.lock();
    defer lock.unlock();
    users -= 1;
    if (users > 0) return;
    _ = Debug.RemoveVectoredExceptionHandler(handle.?);
    handle = null;
}

/// Set while this thread's in here.
threadlocal var inside = false;

fn vectored(info: *Debug.EXCEPTION_POINTERS) callconv(.winapi) i32 {
    const code = info.ExceptionRecord.?.ExceptionCode;
    if (code != F.STATUS_SINGLE_STEP and code != F.STATUS_BREAKPOINT) return Debug.EXCEPTION_CONTINUE_SEARCH;
    const ctx = info.ContextRecord.?;
    var e: Event = .{ .ctx = ctx, .nested = inside };
    inside = true;
    defer inside = e.nested;
    if (context.has(ctx, context.debug_flags)) e.debug = .of(ctx);
    if (code == F.STATUS_BREAKPOINT) {
        if (!points.broke(ctx, e.nested)) return Debug.EXCEPTION_CONTINUE_SEARCH;
        e.debug.status = 0;
    } else {
        // With none on, Windows can leave them all out, so then it's a step
        const trapped = e.debug.status & step_bit != 0 or e.debug.status & 0xF == 0;
        const watched = registers.raised(&e);
        if (points.raised(ctx, trapped)) e.debug.status &= ~step_bit else if (!watched and !registers.isLate(&e)) return Debug.EXCEPTION_CONTINUE_SEARCH;
    }
    // They may have changed since this thread had its own read, or while it was stopped
    const now = registers.current();
    e.debug.address = now.address;
    e.debug.control = now.control;
    e.debug.put(ctx);
    context.add(ctx, context.debug_flags);
    // A step at the same time is someone else's
    return if (e.debug.status & step_bit != 0) Debug.EXCEPTION_CONTINUE_SEARCH else Debug.EXCEPTION_CONTINUE_EXECUTION;
}

/// DR6's for a step with the trap flag.
const step_bit: usize = 1 << 14;
