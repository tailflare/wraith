//! What a stopped thread's in, and what that returns to.

const std = @import("std");
const builtin = @import("builtin");
const os = @import("lib_os");
const mem = @import("host_mem");
const Cpu = @import("host_asm").Cpu;
const context = @import("context.zig");

const Debug = os.sys.Win32.System.Diagnostics.Debug;

/// A call under way: where it is, and its stack pointer there.
pub const Frame = struct { ip: usize, sp: usize };

/// One after another, from where the thread is. It has to stay stopped.
pub const Walk = struct {
    ctx: context.CONTEXT align(16),
    first: bool = true,

    pub fn from(cpu: *const Cpu) Walk {
        var w: Walk = .{ .ctx = std.mem.zeroes(context.CONTEXT) };
        context.write(&w.ctx, cpu);
        return w;
    }

    /// From `ctx`, which has its integer registers.
    pub fn here(ctx: *const context.CONTEXT) Walk {
        return .{ .ctx = ctx.* };
    }

    pub fn next(w: *Walk) ?Frame {
        if (!w.first and !w.back()) return null;
        w.first = false;
        const at: Frame = .{ .ip = context.ip(&w.ctx), .sp = context.sp(&w.ctx) };
        return if (at.ip == 0) null else at;
    }

    /// Moves to its caller. False at the end, or if it can't be found.
    fn back(w: *Walk) bool {
        const was = context.sp(&w.ctx);
        if (!mem.isReadable(was, @sizeOf(usize))) return false;
        (if (builtin.cpu.arch == .x86_64) w.unwind() else w.unlink()) orelse return false;
        return context.sp(&w.ctx) > was and os.memory.isExecutable(context.ip(&w.ctx));
    }

    /// Uses the unwind data in its exe or DLL.
    fn unwind(w: *Walk) ?void {
        const c = &w.ctx;
        var base: u64 = 0;
        const entry = Debug.RtlLookupFunctionEntry(c.Rip, &base, null) orelse {
            // One that calls nothing has only its return address
            c.Rip = mem.probe.load(u64, c.Rsp) orelse return null;
            c.Rsp += 8;
            return;
        };
        var data: *anyopaque = undefined;
        var frame: u64 = 0;
        _ = Debug.RtlVirtualUnwind(std.mem.zeroes(Debug.RTL_VIRTUAL_UNWIND_HANDLER_TYPE), base, c.Rip, entry, c, &data, &frame, null);
    }

    /// By `ebp`, which has the one before's, but as a function starts, when it's the caller's.
    fn unlink(w: *Walk) ?void {
        const c = &w.ctx;
        const start = if (mem.functions.startOf(mem.Memory.local, (mem.Module.containing(c.Eip) catch return null).base, c.Eip)) |at| at == c.Eip else |_| false;
        if (!start) {
            const link = mem.probe.load([2]u32, c.Ebp) orelse return null;
            c.Esp = c.Ebp + 8;
            c.Ebp, c.Eip = link;
        } else {
            c.Eip = mem.probe.load(u32, c.Esp) orelse return null;
            c.Esp += 4;
        }
    }
};
