//! How calls get from a hook's stub to the router and back on x64.

const std = @import("std");
const Cpu = @import("host_asm").Cpu;
const context = @import("context.zig");

/// The call's registers, then the result's. Above it are the stub's hook, the return address and the shadow space.
pub const Frame = extern struct {
    rax: u64,
    rcx: u64,
    rdx: u64,
    r8: u64,
    r9: u64,
    r10: u64,
    r11: u64,
    _pad: u64,
    xmm: [6][16]u8 align(16),

    hook: usize,
    caller: usize,
    shadow: [4]u64,

    /// Where its stack arguments start.
    pub fn args(f: *const Frame) usize {
        return @intFromPtr(f) + @sizeOf(Frame);
    }
};

comptime {
    std.debug.assert(@offsetOf(Frame, "xmm") == 64 and @offsetOf(Frame, "hook") == 160);
    std.debug.assert(@offsetOf(Cpu, "rip") == 392 and @offsetOf(Cpu, "rbx") == 352 and @offsetOf(Cpu, "r15") == 256);
}

const nop3 = [_]u8{ 0x0F, 0x1F, 0x00 };
const nop9 = [_]u8{ 0x66, 0x0F, 0x1F, 0x84, 0, 0, 0, 0, 0 };

/// What code others may hook starts with: more than any jump of theirs takes, and nothing they'd follow to where it leads now, neither
/// in what they move nor where they come back.
pub const lead = nop9 ++ [_]u8{ 0x66, 0x0F, 0x1F, 0x44, 0, 0 } ++ nop3;

pub const stub_len = 72;

/// What a stub starts with: `push [hook]`, a lead, `jmp [common]`, then `original`'s `jmp [next]`.
const original_offset = 24;

/// What `common` is set to once the hook's gone: `lea rsp, [rsp+8]`, which keeps the flags, then `jmp [next]`.
pub const pass_offset = 32;

const hook_cell = 48;
pub const common_cell = 56;
pub const next_cell = 64;

/// Where the cells start. Only code's before it.
pub const code_len = hook_cell;

/// `at` is where it runs.
pub fn writeStub(dest: *[stub_len]u8, at: usize, hook: usize, common: usize, next: usize) void {
    _ = at;
    @memset(dest, 0xCC);
    dest[0..6].* = .{ 0xFF, 0x35, hook_cell - 6, 0, 0, 0 };
    dest[6..18].* = nop9 ++ nop3;
    dest[18..24].* = .{ 0xFF, 0x25, common_cell - 24, 0, 0, 0 };
    dest[original_offset..][0..6].* = .{ 0xFF, 0x25, next_cell - original_offset - 6, 0, 0, 0 };
    dest[pass_offset..][0..5].* = .{ 0x48, 0x8D, 0x64, 0x24, 0x08 };
    dest[pass_offset + 5 ..][0..6].* = .{ 0xFF, 0x25, next_cell - pass_offset - 11, 0, 0, 0 };
    std.mem.writeInt(u64, dest[hook_cell..][0..8], hook, .little);
    std.mem.writeInt(u64, dest[common_cell..][0..8], common, .little);
    std.mem.writeInt(u64, dest[next_cell..][0..8], next, .little);
}

/// What a detour calls to carry on, in the stub at `stub`.
pub fn originalIn(stub: usize) usize {
    return stub + original_offset;
}

// A hook's first word counts the calls in it, checked before it's freed. The second is its target
comptime {
    asm (
        \\.text
        \\.intel_syntax noprefix
        \\.global wraith_hook_start
        \\.global wraith_hook_function
        \\.global wraith_hook_mid
        \\.global wraith_hook_end
        \\.global wraith_hook_invoke
        \\.global wraith_hook_avx
        \\.global wraith_hook_entered
        \\.global wraith_hook_reached
        \\.global wraith_hook_unwound
        \\.p2align 4
        \\wraith_hook_start:
        \\wraith_hook_function:
        \\.seh_proc wraith_hook_function
        \\.seh_handler wraith_hook_unwinding, @unwind
        // The hook its stub pushed
        \\.seh_stackalloc 8
        \\sub rsp, 192
        \\.seh_stackalloc 192
        \\.seh_endprologue
        \\mov [rsp + 32], rax; mov [rsp + 40], rcx; mov [rsp + 48], rdx; mov [rsp + 56], r8
        \\mov [rsp + 64], r9; mov [rsp + 72], r10; mov [rsp + 80], r11
        \\movdqa [rsp + 96], xmm0; movdqa [rsp + 112], xmm1; movdqa [rsp + 128], xmm2
        \\movdqa [rsp + 144], xmm3; movdqa [rsp + 160], xmm4; movdqa [rsp + 176], xmm5
        \\mov rcx, [rsp + 192]
        \\lock inc dword ptr [rcx]
        \\lea rdx, [rsp + 32]
        \\call qword ptr [rip + wraith_hook_entered]
        \\mov rcx, [rsp + 192]
        \\lock dec dword ptr [rcx]
        \\mov [rsp + 192], rax
        \\test rax, rax
        \\mov rax, [rsp + 32]; mov rcx, [rsp + 40]; mov rdx, [rsp + 48]; mov r8, [rsp + 56]
        \\mov r9, [rsp + 64]; mov r10, [rsp + 72]; mov r11, [rsp + 80]
        \\movdqa xmm0, [rsp + 96]; movdqa xmm1, [rsp + 112]; movdqa xmm2, [rsp + 128]
        \\movdqa xmm3, [rsp + 144]; movdqa xmm4, [rsp + 160]; movdqa xmm5, [rsp + 176]
        \\jz .Lwraith_hook_handled
        // Past the hook, to where the router said
        \\add rsp, 192
        \\ret
        // Handled, so back to the caller
        \\.Lwraith_hook_handled:
        \\add rsp, 200
        \\ret
        \\.seh_endproc
        \\
        // An exception's leaving the call
        \\wraith_hook_unwinding:
        \\jmp qword ptr [rip + wraith_hook_unwound]
        \\
        \\.p2align 4
        \\wraith_hook_mid:
        \\pushfq
        \\push rax; push rcx; push rdx; push rbx
        \\push rsp; push rbp; push rsi; push rdi
        \\push r8;  push r9;  push r10; push r11
        \\push r12; push r13; push r14; push r15
        \\sub rsp, 256
        \\cld
        \\movdqu [rsp + 0], xmm0;   movdqu [rsp + 16], xmm1
        \\movdqu [rsp + 32], xmm2;  movdqu [rsp + 48], xmm3
        \\movdqu [rsp + 64], xmm4;  movdqu [rsp + 80], xmm5
        \\movdqu [rsp + 96], xmm6;  movdqu [rsp + 112], xmm7
        \\movdqu [rsp + 128], xmm8; movdqu [rsp + 144], xmm9
        \\movdqu [rsp + 160], xmm10;movdqu [rsp + 176], xmm11
        \\movdqu [rsp + 192], xmm12;movdqu [rsp + 208], xmm13
        \\movdqu [rsp + 224], xmm14;movdqu [rsp + 240], xmm15
        // RSP was pushed after the hook, the flags and four registers
        \\add qword ptr [rsp + 344], 48
        \\mov rbx, rsp
        \\mov rcx, [rbx + 392]
        \\mov r12, rcx
        \\lock inc dword ptr [rcx]
        // The upper halves of YMM0 to 15, which any call may clear
        \\sub rsp, 512
        \\cmp dword ptr [rip + wraith_hook_avx], 0
        \\je .Lwraith_hook_mid_saved
        \\vmovdqu [rsp + 0], ymm0; vmovdqu [rsp + 32], ymm1
        \\vmovdqu [rsp + 64], ymm2; vmovdqu [rsp + 96], ymm3
        \\vmovdqu [rsp + 128], ymm4; vmovdqu [rsp + 160], ymm5
        \\vmovdqu [rsp + 192], ymm6; vmovdqu [rsp + 224], ymm7
        \\vmovdqu [rsp + 256], ymm8; vmovdqu [rsp + 288], ymm9
        \\vmovdqu [rsp + 320], ymm10; vmovdqu [rsp + 352], ymm11
        \\vmovdqu [rsp + 384], ymm12; vmovdqu [rsp + 416], ymm13
        \\vmovdqu [rsp + 448], ymm14; vmovdqu [rsp + 480], ymm15
        \\vzeroupper
        \\.Lwraith_hook_mid_saved:
        // As an interrupt leaves a stack, so unwinding finds the game's code from here
        \\mov rax, ss; push rax
        \\push qword ptr [rbx + 344]
        \\push qword ptr [rbx + 384]
        \\mov rax, cs; push rax
        \\push qword ptr [rcx + 8]
        \\wraith_hook_mid_call:
        \\.seh_proc wraith_hook_mid_call
        \\.seh_pushframe
        // Before RBP's changed, as unwinding takes them back in reverse
        \\.seh_savereg rbx, 904
        \\.seh_savereg rbp, 888
        \\.seh_savereg rsi, 880
        \\.seh_savereg rdi, 872
        \\.seh_savereg r12, 832
        \\.seh_savereg r13, 824
        \\.seh_savereg r14, 816
        \\.seh_savereg r15, 808
        \\mov rbp, rsp
        \\.seh_setframe rbp, 0
        \\.seh_endprologue
        \\and rsp, -16
        \\sub rsp, 32
        \\mov rdx, rbx
        \\call qword ptr [rip + wraith_hook_reached]
        \\lock dec dword ptr [r12]
        // Where it continues, for the `ret`
        \\mov [rbx + 392], rax
        \\cmp dword ptr [rip + wraith_hook_avx], 0
        \\je .Lwraith_hook_mid_restore
        \\vmovdqu ymm0, [rbp + 40 + 0]; vmovdqu ymm1, [rbp + 40 + 32]
        \\vmovdqu ymm2, [rbp + 40 + 64]; vmovdqu ymm3, [rbp + 40 + 96]
        \\vmovdqu ymm4, [rbp + 40 + 128]; vmovdqu ymm5, [rbp + 40 + 160]
        \\vmovdqu ymm6, [rbp + 40 + 192]; vmovdqu ymm7, [rbp + 40 + 224]
        \\vmovdqu ymm8, [rbp + 40 + 256]; vmovdqu ymm9, [rbp + 40 + 288]
        \\vmovdqu ymm10, [rbp + 40 + 320]; vmovdqu ymm11, [rbp + 40 + 352]
        \\vmovdqu ymm12, [rbp + 40 + 384]; vmovdqu ymm13, [rbp + 40 + 416]
        \\vmovdqu ymm14, [rbp + 40 + 448]; vmovdqu ymm15, [rbp + 40 + 480]
        \\.Lwraith_hook_mid_restore:
        \\mov rsp, rbx
        \\movdqu xmm0, [rsp + 0];   movdqu xmm1, [rsp + 16]
        \\movdqu xmm2, [rsp + 32];  movdqu xmm3, [rsp + 48]
        \\movdqu xmm4, [rsp + 64];  movdqu xmm5, [rsp + 80]
        \\movdqu xmm6, [rsp + 96];  movdqu xmm7, [rsp + 112]
        \\movdqu xmm8, [rsp + 128]; movdqu xmm9, [rsp + 144]
        \\movdqu xmm10, [rsp + 160];movdqu xmm11, [rsp + 176]
        \\movdqu xmm12, [rsp + 192];movdqu xmm13, [rsp + 208]
        \\movdqu xmm14, [rsp + 224];movdqu xmm15, [rsp + 240]
        \\add rsp, 256
        \\pop r15; pop r14; pop r13; pop r12
        \\pop r11; pop r10; pop r9;  pop r8
        \\pop rdi; pop rsi; pop rbp; add rsp, 8
        \\pop rbx; pop rdx; pop rcx; pop rax
        \\popfq
        \\ret
        \\.seh_endproc
        \\wraith_hook_end:
        \\
        // invoke(frame, detour, args, count)
        \\.p2align 4
        \\wraith_hook_invoke:
        \\.seh_proc wraith_hook_invoke
        \\push rbp
        \\.seh_pushreg rbp
        \\push rbx
        \\.seh_pushreg rbx
        \\sub rsp, 8
        \\.seh_stackalloc 8
        \\mov rbp, rsp
        \\.seh_setframe rbp, 0
        \\.seh_endprologue
        \\mov rbx, rcx
        \\mov r11, rdx
        \\lea rax, [r9 * 8 + 47]
        \\and rax, -16
        \\sub rsp, rax
        \\xor eax, eax
        \\.Lwraith_hook_copy:
        \\cmp rax, r9
        \\jae .Lwraith_hook_copied
        \\mov r10, [r8 + rax * 8]
        \\mov [rsp + rax * 8 + 32], r10
        \\inc rax
        \\jmp .Lwraith_hook_copy
        \\.Lwraith_hook_copied:
        \\mov rcx, [rbx + 8]; mov rdx, [rbx + 16]; mov r8, [rbx + 24]; mov r9, [rbx + 32]; mov r10, [rbx + 40]
        \\movdqa xmm0, [rbx + 64]; movdqa xmm1, [rbx + 80]; movdqa xmm2, [rbx + 96]
        \\movdqa xmm3, [rbx + 112]; movdqa xmm4, [rbx + 128]; movdqa xmm5, [rbx + 144]
        \\call r11
        \\mov [rbx], rax
        \\movdqa [rbx + 64], xmm0
        \\lea rsp, [rbp + 8]
        \\pop rbx
        \\pop rbp
        \\ret
        \\.seh_endproc
        \\
        \\.data
        \\.p2align 3
        \\wraith_hook_entered: .quad 0
        \\wraith_hook_reached: .quad 0
        \\wraith_hook_unwound: .quad 0
        \\wraith_hook_avx: .long 0
        \\.text
        \\.att_syntax prefix
    );
}

/// Where a detour with a context gets its arguments.
pub const Plan = struct {
    hidden: bool,

    /// Which of the first four places are floats, in XMM.
    floats: [4]bool,
};

pub fn plan(shape: context.Shape) error{Unsupported}!Plan {
    if (shape.convention == .vectorcall) return error.Unsupported;
    var p: Plan = .{ .hidden = shape.result.hidden(), .floats = @splat(false) };
    const first = @intFromBool(p.hidden);
    for (shape.params, first..) |v, i| if (i < 4) {
        p.floats[i] = v.kind == .float;
    };
    return p;
}

/// `f` and its stack arguments with `value` put in. Gives the stack arguments' count.
pub fn shift(f: *const Frame, args: [*]const usize, count: usize, value: usize, p: Plan, out: *Frame, out_args: []usize) usize {
    out.* = f.*;
    const at = @intFromBool(p.hidden);
    for (0..4) |i| {
        if (i < at) continue;
        if (i == at) {
            general(out, i).* = value;
            continue;
        }
        if (p.floats[i - 1]) out.xmm[i] = f.xmm[i - 1] else general(out, i).* = general(f, i - 1).*;
    }
    out_args[0] = if (p.floats[3]) std.mem.readInt(u64, f.xmm[3][0..8], .little) else f.r9;
    @memcpy(out_args[1 .. count + 1], args[0..count]);
    return count + 1;
}

/// Puts what the detour gave, from `from`, back in `f`.
pub fn unshift(f: *Frame, from: *const Frame, _: Plan) void {
    f.rax = from.rax;
    f.xmm[0] = from.xmm[0];
}

fn general(f: anytype, i: usize) @TypeOf(&f.rcx) {
    return switch (i) {
        0 => &f.rcx,
        1 => &f.rdx,
        2 => &f.r8,
        else => &f.r9,
    };
}

/// The frame of the call an exception's leaving, from what its handler is given.
pub fn unwoundHook(established: usize) usize {
    return @as(*const usize, @ptrFromInt(established + 192)).*;
}

pub fn setIp(cpu: *Cpu, ip: usize) void {
    cpu.rip = ip;
}

pub fn ipOf(cpu: *const Cpu) usize {
    return cpu.rip;
}
