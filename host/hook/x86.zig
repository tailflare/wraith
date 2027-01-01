//! Gets calls from a hook's stub to the router and back on x86.

const std = @import("std");
const Cpu = @import("host_asm").Cpu;
const context = @import("context.zig");

/// The call's registers, then the result's. The stub's hook and return address follow.
pub const Frame = extern struct {
    xmm: [8][16]u8 align(4),

    /// On the SEH chain during the call, to see it unwind.
    seh_next: usize,

    seh_handler: usize,

    /// Bytes the detour popped, as stdcall does.
    popped: u32,

    /// What it left in ST0, if `has_st0`.
    st0: [10]u8 align(4),

    has_st0: u16,

    eax: u32,
    ecx: u32,
    edx: u32,
    hook: usize,
    caller: usize,

    pub fn args(f: *const Frame) usize {
        return @intFromPtr(f) + @sizeOf(Frame);
    }
};

comptime {
    std.debug.assert(@offsetOf(Frame, "seh_next") == 128 and @offsetOf(Frame, "popped") == 136 and @offsetOf(Frame, "st0") == 140);
    std.debug.assert(@offsetOf(Frame, "has_st0") == 150 and @offsetOf(Frame, "eax") == 152 and @offsetOf(Frame, "hook") == 164);
    std.debug.assert(@offsetOf(Cpu, "eip") == 164 and @offsetOf(Cpu, "esp") == 140);
}

const nop2 = [_]u8{ 0x66, 0x90 };
const nop3 = [_]u8{ 0x0F, 0x1F, 0x00 };

/// Code others may hook. Longer than any jump they'd write, with none for them to follow.
pub const lead = nop3 ++ nop3 ++ nop2;

pub const stub_len = 44;

/// The start of a stub: `push hook`, a lead, `jmp [common]`, then `original`'s `jmp [next]`.
const original_offset = 16;

/// `common` once the hook is gone: `lea esp, [esp+4]`, which leaves the flags, then `jmp [next]`.
pub const pass_offset = 24;

pub const common_cell = 36;
pub const next_cell = 40;

/// Cells start here. Only code comes before.
pub const code_len = common_cell;

/// `at` is where it runs.
pub fn writeStub(dest: *[stub_len]u8, at: usize, hook: usize, common: usize, next: usize) void {
    @memset(dest, 0xCC);
    dest[0] = 0x68;
    std.mem.writeInt(u32, dest[1..5], hook, .little);
    dest[5..10].* = nop3 ++ nop2;
    dest[10..12].* = .{ 0xFF, 0x25 };
    std.mem.writeInt(u32, dest[12..16], at + common_cell, .little);
    dest[original_offset..][0..2].* = .{ 0xFF, 0x25 };
    std.mem.writeInt(u32, dest[original_offset + 2 ..][0..4], at + next_cell, .little);
    dest[pass_offset..][0..4].* = .{ 0x8D, 0x64, 0x24, 0x04 };
    dest[pass_offset + 4 ..][0..2].* = .{ 0xFF, 0x25 };
    std.mem.writeInt(u32, dest[pass_offset + 6 ..][0..4], at + next_cell, .little);
    std.mem.writeInt(u32, dest[common_cell..][0..4], common, .little);
    std.mem.writeInt(u32, dest[next_cell..][0..4], next, .little);
}

pub fn originalIn(stub: usize) usize {
    return stub + original_offset;
}

// First the count of calls in it, checked before freeing
comptime {
    asm (
        \\.text
        \\.intel_syntax noprefix
        \\.global _wraith_hook_start
        \\.global _wraith_hook_function
        \\.global _wraith_hook_mid
        \\.global _wraith_hook_end
        \\.global _wraith_hook_invoke
        \\.global _wraith_hook_entered
        \\.global _wraith_hook_reached
        \\.global _wraith_hook_unwound
        \\.p2align 4
        \\_wraith_hook_start:
        \\_wraith_hook_function:
        \\push edx; push ecx; push eax
        \\sub esp, 152
        \\movdqu [esp + 0], xmm0;   movdqu [esp + 16], xmm1
        \\movdqu [esp + 32], xmm2;  movdqu [esp + 48], xmm3
        \\movdqu [esp + 64], xmm4;  movdqu [esp + 80], xmm5
        \\movdqu [esp + 96], xmm6;  movdqu [esp + 112], xmm7
        \\mov ecx, [esp + 164]
        \\lock inc dword ptr [ecx]
        \\mov dword ptr [esp + 136], 0
        \\mov word ptr [esp + 150], 0
        \\mov eax, offset _wraith_hook_unwinding
        \\mov [esp + 132], eax
        \\mov eax, dword ptr fs:[0]
        \\mov [esp + 128], eax
        \\lea eax, [esp + 128]
        \\mov dword ptr fs:[0], eax
        \\mov eax, esp
        \\push eax
        \\push ecx
        \\call dword ptr [_wraith_hook_entered]
        \\add esp, 8
        \\mov ecx, [esp + 128]
        \\mov dword ptr fs:[0], ecx
        \\mov ecx, [esp + 164]
        \\lock dec dword ptr [ecx]
        \\movdqu xmm0, [esp + 0];   movdqu xmm1, [esp + 16]
        \\movdqu xmm2, [esp + 32];  movdqu xmm3, [esp + 48]
        \\movdqu xmm4, [esp + 64];  movdqu xmm5, [esp + 80]
        \\movdqu xmm6, [esp + 96];  movdqu xmm7, [esp + 112]
        \\test eax, eax
        \\jz .Lwraith_hook_handled
        // Past the hook, to where the router said
        \\mov [esp + 164], eax
        \\add esp, 152
        \\pop eax; pop ecx; pop edx
        \\ret
        // Pops what the detour popped
        \\.Lwraith_hook_handled:
        \\cmp word ptr [esp + 150], 0
        \\je .Lwraith_hook_no_float
        \\fld tbyte ptr [esp + 140]
        \\.Lwraith_hook_no_float:
        \\mov ecx, [esp + 136]
        \\mov eax, [esp + 168]
        \\mov [esp + ecx + 168], eax
        \\mov eax, [esp + 156]
        \\mov [esp + ecx + 164], eax
        \\mov edx, [esp + 160]
        \\mov eax, [esp + 152]
        \\lea esp, [esp + ecx + 164]
        \\pop ecx
        \\ret
        \\
        // Without safeseh, Windows won't call it in an MSVC build
        \\.safeseh _wraith_hook_unwinding
        \\_wraith_hook_unwinding:
        \\jmp dword ptr [_wraith_hook_unwound]
        \\
        \\.p2align 4
        \\_wraith_hook_mid:
        \\pushfd
        \\pushad
        \\sub esp, 128
        \\cld
        \\movdqu [esp + 0], xmm0;   movdqu [esp + 16], xmm1
        \\movdqu [esp + 32], xmm2;  movdqu [esp + 48], xmm3
        \\movdqu [esp + 64], xmm4;  movdqu [esp + 80], xmm5
        \\movdqu [esp + 96], xmm6;  movdqu [esp + 112], xmm7
        // ESP was pushed after the hook and the flags
        \\add dword ptr [esp + 140], 8
        \\mov ebx, esp
        \\mov esi, [ebx + 164]
        \\lock inc dword ptr [esi]
        // Any call may clear the upper halves of YMM0 to 7
        \\sub esp, 256
        \\vmovdqu [esp + 0], ymm0;   vmovdqu [esp + 32], ymm1
        \\vmovdqu [esp + 64], ymm2;  vmovdqu [esp + 96], ymm3
        \\vmovdqu [esp + 128], ymm4; vmovdqu [esp + 160], ymm5
        \\vmovdqu [esp + 192], ymm6; vmovdqu [esp + 224], ymm7
        \\vzeroupper
        // The game may be mid x87 maths, so calls get an empty FPU with the same rounding
        \\sub esp, 108
        \\fnsave [esp]
        \\fldcw [esp]
        \\mov edi, esp
        \\and esp, -16
        \\sub esp, 8
        \\push ebx
        \\push esi
        \\call dword ptr [_wraith_hook_reached]
        \\frstor [edi]
        \\vmovdqu ymm0, [edi + 108 + 0];   vmovdqu ymm1, [edi + 108 + 32]
        \\vmovdqu ymm2, [edi + 108 + 64];  vmovdqu ymm3, [edi + 108 + 96]
        \\vmovdqu ymm4, [edi + 108 + 128]; vmovdqu ymm5, [edi + 108 + 160]
        \\vmovdqu ymm6, [edi + 108 + 192]; vmovdqu ymm7, [edi + 108 + 224]
        \\lock dec dword ptr [esi]
        \\mov esp, ebx
        // For the `ret`
        \\mov [esp + 164], eax
        \\movdqu xmm0, [esp + 0];   movdqu xmm1, [esp + 16]
        \\movdqu xmm2, [esp + 32];  movdqu xmm3, [esp + 48]
        \\movdqu xmm4, [esp + 64];  movdqu xmm5, [esp + 80]
        \\movdqu xmm6, [esp + 96];  movdqu xmm7, [esp + 112]
        \\add esp, 128
        // popad skips the saved ESP
        \\popad
        \\popfd
        \\ret
        \\_wraith_hook_end:
        \\
        // invoke(frame, detour, args, count)
        \\.p2align 4
        \\_wraith_hook_invoke:
        \\push ebp
        \\mov ebp, esp
        \\push ebx; push esi; push edi
        \\mov ebx, [ebp + 8]
        \\mov esi, [ebp + 16]
        \\mov ecx, [ebp + 20]
        \\.Lwraith_hook_copy:
        \\test ecx, ecx
        \\jz .Lwraith_hook_copied
        \\push dword ptr [esi + ecx * 4 - 4]
        \\dec ecx
        \\jmp .Lwraith_hook_copy
        \\.Lwraith_hook_copied:
        \\mov esi, esp
        \\movdqu xmm0, [ebx + 0];   movdqu xmm1, [ebx + 16]
        \\movdqu xmm2, [ebx + 32];  movdqu xmm3, [ebx + 48]
        \\movdqu xmm4, [ebx + 64];  movdqu xmm5, [ebx + 80]
        \\movdqu xmm6, [ebx + 96];  movdqu xmm7, [ebx + 112]
        \\mov eax, [ebx + 152]
        \\mov ecx, [ebx + 156]
        \\mov edx, [ebx + 160]
        \\call dword ptr [ebp + 12]
        \\mov [ebx + 152], eax
        \\mov [ebx + 160], edx
        \\mov eax, esp
        \\sub eax, esi
        \\mov [ebx + 136], eax
        \\fxam
        \\fnstsw ax
        \\and eax, 0x4500
        \\cmp eax, 0x4100
        \\je .Lwraith_hook_invoked
        \\fstp tbyte ptr [ebx + 140]
        \\mov word ptr [ebx + 150], 1
        \\.Lwraith_hook_invoked:
        \\lea esp, [ebp - 12]
        \\pop edi; pop esi; pop ebx
        \\pop ebp
        \\ret
        \\
        \\.data
        \\.p2align 2
        \\_wraith_hook_entered: .long 0
        \\_wraith_hook_reached: .long 0
        \\_wraith_hook_unwound: .long 0
        \\.text
        \\.att_syntax prefix
    );
}

pub const Plan = struct {
    ecx: Source = .keep,
    edx: Source = .keep,

    /// A word put into the stack arguments.
    insert: ?struct { at: u32, from: Source } = null,

    /// The callee pops, so the detour pops one more word.
    pops: bool,
};

pub const Source = enum { keep, value, ecx, edx };

pub fn plan(shape: context.Shape) error{Unsupported}!Plan {
    const hidden = shape.result.hidden();
    return switch (shape.convention) {
        .c, .stdcall => .{ .insert = .{ .at = @intFromBool(hidden), .from = .value }, .pops = shape.convention == .stdcall },
        // `this` moves from ECX to the stack, after any hidden pointer
        .thiscall => if (shape.params.len == 0) .{ .ecx = .value, .pops = true } else .{ .ecx = .value, .insert = .{ .at = @intFromBool(hidden), .from = .ecx }, .pops = true },
        .fastcall => fastcall(shape.params, hidden),
        .vectorcall => error.Unsupported,
    };
}

/// The first two words that fit go in ECX and EDX, result pointer first.
fn fastcall(params: []const context.Value, hidden: bool) Plan {
    var p: Plan = .{ .pops = true };
    const first = fitting(params, 0) orelse {
        if (hidden) p.edx = .value else p.ecx = .value;
        return p;
    };
    if (hidden) {
        // ECX keeps the pointer, and EDX's value moves to the stack
        p.edx = .value;
        p.insert = .{ .at = words(params[0..first], null), .from = .edx };
        return p;
    }
    p.ecx = .value;
    p.edx = .ecx;
    const second = fitting(params, first + 1) orelse return p;
    p.insert = .{ .at = words(params[0..second], first), .from = .edx };
    return p;
}

fn fitting(params: []const context.Value, from: usize) ?usize {
    for (params[from..], from..) |v, i| if (v.kind == .int and v.size <= 4) return i;
    return null;
}

/// Stack words, without `skip`, which is in a register.
fn words(params: []const context.Value, skip: ?usize) u32 {
    var n: u32 = 0;
    for (params, 0..) |v, i| if (i != skip) {
        n += @max(1, (v.size + 3) / 4);
    }
    return n;
}

/// Copies the arguments with `value` inserted. Returns the stack argument count.
pub fn shift(f: *const Frame, args: [*]const usize, count: usize, value: usize, p: Plan, out: *Frame, out_args: []usize) usize {
    out.* = f.*;
    if (pick(f, p.ecx, value)) |x| out.ecx = x;
    if (pick(f, p.edx, value)) |x| out.edx = x;
    const in = p.insert orelse {
        @memcpy(out_args[0..count], args[0..count]);
        return count;
    };
    const at = @min(in.at, count);
    @memcpy(out_args[0..at], args[0..at]);
    out_args[at] = pick(f, in.from, value).?;
    @memcpy(out_args[at + 1 .. count + 1], args[at..count]);
    return count + 1;
}

/// Copies the result back, without the inserted word if it pops.
pub fn unshift(f: *Frame, from: *const Frame, p: Plan) void {
    f.eax = from.eax;
    f.edx = from.edx;
    f.st0 = from.st0;
    f.has_st0 = from.has_st0;
    f.popped = if (p.insert != null and p.pops and from.popped >= 4) from.popped - 4 else from.popped;
}

fn pick(f: *const Frame, s: Source, value: usize) ?u32 {
    return switch (s) {
        .keep => null,
        .value => value,
        .ecx => f.ecx,
        .edx => f.edx,
    };
}

/// The hook whose call is being unwound, from its handler's frame.
pub fn unwoundHook(established: usize) usize {
    return @as(*const usize, @ptrFromInt(established + 164 - 128)).*;
}

pub fn setIp(cpu: *Cpu, ip: usize) void {
    cpu.eip = ip;
}

pub fn ipOf(cpu: *const Cpu) usize {
    return cpu.eip;
}
