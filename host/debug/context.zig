//! A thread's registers between Windows' `CONTEXT` and `Wraith.Cpu`.

const std = @import("std");
const builtin = @import("builtin");
const os = @import("lib_os");
const Cpu = @import("host_asm").Cpu;

const Debug = os.sys.Win32.System.Diagnostics.Debug;
pub const CONTEXT = Debug.CONTEXT;

const x64 = switch (builtin.cpu.arch) {
    .x86_64 => true,
    .x86 => false,
    else => @compileError("Unsupported architecture"),
};

/// What `CONTEXT.ContextFlags` has for the debug registers.
pub const debug_flags: Debug.CONTEXT_FLAGS = if (x64) .CONTEXT_DEBUG_REGISTERS_AMD64 else .CONTEXT_DEBUG_REGISTERS_X86;

pub const xmm_flags: Debug.CONTEXT_FLAGS = if (x64) .CONTEXT_FLOATING_POINT_AMD64 else .CONTEXT_EXTENDED_REGISTERS_X86;

const names = if (x64) .{
    .{ "rax", "Rax" },       .{ "rcx", "Rcx" }, .{ "rdx", "Rdx" }, .{ "rbx", "Rbx" },
    .{ "rsp", "Rsp" },       .{ "rbp", "Rbp" }, .{ "rsi", "Rsi" }, .{ "rdi", "Rdi" },
    .{ "r8", "R8" },         .{ "r9", "R9" },   .{ "r10", "R10" }, .{ "r11", "R11" },
    .{ "r12", "R12" },       .{ "r13", "R13" }, .{ "r14", "R14" }, .{ "r15", "R15" },
    .{ "rflags", "EFlags" }, .{ "rip", "Rip" },
} else .{
    .{ "eax", "Eax" },       .{ "ecx", "Ecx" }, .{ "edx", "Edx" }, .{ "ebx", "Ebx" },
    .{ "esp", "Esp" },       .{ "ebp", "Ebp" }, .{ "esi", "Esi" }, .{ "edi", "Edi" },
    .{ "eflags", "EFlags" }, .{ "eip", "Eip" },
};

const xmm_count = if (x64) 16 else 8;

pub fn has(ctx: *const CONTEXT, flags: Debug.CONTEXT_FLAGS) bool {
    const want: u32 = @bitCast(flags);
    return @as(u32, @bitCast(ctx.ContextFlags)) & want == want;
}

pub fn add(ctx: *CONTEXT, flags: Debug.CONTEXT_FLAGS) void {
    ctx.ContextFlags = @bitCast(@as(u32, @bitCast(ctx.ContextFlags)) | @as(u32, @bitCast(flags)));
}

pub fn ip(ctx: *const CONTEXT) usize {
    return @intCast(if (x64) ctx.Rip else ctx.Eip);
}

pub fn sp(ctx: *const CONTEXT) usize {
    return @intCast(if (x64) ctx.Rsp else ctx.Esp);
}

pub fn ipOf(cpu: *const Cpu) usize {
    return if (x64) cpu.rip else cpu.eip;
}

pub fn spOf(cpu: *const Cpu) usize {
    return if (x64) cpu.rsp else cpu.esp;
}

pub fn setIpOf(cpu: *Cpu, to: usize) void {
    if (x64) cpu.rip = to else cpu.eip = @intCast(to);
}

/// Whether it stops after its next instruction.
pub fn trap(ctx: *CONTEXT, on: bool) void {
    const flag: u32 = 1 << 8;
    if (on) ctx.EFlags |= flag else ctx.EFlags &= ~flag;
}

/// The instruction it's on runs without its breakpoint in the debug registers.
pub fn passOnce(ctx: *CONTEXT) void {
    ctx.EFlags |= 1 << 16;
}

pub fn read(ctx: *const CONTEXT) Cpu {
    var cpu = std.mem.zeroes(Cpu);
    inline for (names) |n| @field(cpu, n[0]) = @field(ctx, n[1]);
    if (has(ctx, xmm_flags)) inline for (0..xmm_count) |i| {
        @memcpy(std.mem.asBytes(&@field(cpu, std.fmt.comptimePrint("xmm{d}", .{i}))), xmmBytes(ctx, i));
    };
    return cpu;
}

pub fn write(ctx: *CONTEXT, cpu: *const Cpu) void {
    inline for (names) |n| @field(ctx, n[1]) = @intCast(@field(cpu, n[0]));
    if (has(ctx, xmm_flags)) inline for (0..xmm_count) |i| {
        @memcpy(@constCast(xmmBytes(ctx, i)), std.mem.asBytes(&@field(cpu, std.fmt.comptimePrint("xmm{d}", .{i}))));
    };
}

/// In the FXSAVE area, which on x86 is `ExtendedRegisters`, 160 in.
fn xmmBytes(ctx: *const CONTEXT, i: usize) *const [16]u8 {
    return if (x64) @ptrCast(&ctx.Anonymous.FltSave.XmmRegisters[i]) else @ptrCast(ctx.ExtendedRegisters[160 + i * 16 ..][0..16]);
}
