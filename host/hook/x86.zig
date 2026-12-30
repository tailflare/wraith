//! How calls get from a hook's stub to the router and back on x86.

const std = @import("std");
const Cpu = @import("host_asm").Cpu;
const context = @import("context.zig");

/// The call's registers, then the result's. Above it are the stub's hook and the return address.
pub const Frame = extern struct {
    xmm: [8][16]u8 align(4),

    /// On the thread's SEH chain while the call's in, so an exception leaving it is seen.
    seh_next: usize,

    seh_handler: usize,

    /// What the detour took off the stack, as stdcall does.
    popped: u32,

    /// What it left in ST0, if `has_st0`.
    st0: [10]u8 align(4),

    has_st0: u16,

    eax: u32,
    ecx: u32,
    edx: u32,
    hook: usize,
    caller: usize,

    /// Where its stack arguments start.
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

/// What code others may hook starts with: more than any jump of theirs takes, and nothing they'd follow to where it leads now, neither
/// in what they move nor where they come back.
pub const lead = nop3 ++ nop3 ++ nop2;

pub const stub_len = 44;

/// What a stub starts with: `push hook`, a lead, `jmp [common]`, then `original`'s `jmp [next]`.
const original_offset = 16;

/// What `common` is set to once the hook's gone: `lea esp, [esp+4]`, which keeps the flags, then `jmp [next]`.
pub const pass_offset = 24;

pub const common_cell = 36;
pub const next_cell = 40;

/// Where the cells start. Only code's before it.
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

/// What a detour calls to carry on, in the stub at `stub`.
pub fn originalIn(stub: usize) usize {
    return stub + original_offset;
}

// A hook's first word counts the calls in it, checked before it's freed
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
        // Handled, so back to the caller, taking what the detour did off the stack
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
        // An exception's leaving the call. Listed, or Windows won't call it in an MSVC build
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
        // The game may be in the middle of x87 maths, so calls get an empty FPU with the same rounding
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
        \\lock dec dword ptr [esi]
        \\mov esp, ebx
        // Where it continues, for the `ret`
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
        // Whether it left a result in ST0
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

/// Where a detour with a context gets its arguments.
pub const Plan = struct {
    ecx: Source = .keep,
    edx: Source = .keep,

    /// A word put into the stack arguments.
    insert: ?struct { at: u32, from: Source } = null,

    /// The callee takes its arguments off the stack, so the detour takes one more word.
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

/// The first two words that fit go in ECX and EDX, a hidden pointer first.
fn fastcall(params: []const context.Value, hidden: bool) Plan {
    var p: Plan = .{ .pops = true };
    const first = fitting(params, 0) orelse {
        if (hidden) p.edx = .value else p.ecx = .value;
        return p;
    };
    if (hidden) {
        // ECX keeps the pointer, and what was in EDX goes on the stack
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

/// Stack words `params` take, but `skip`, which is in a register.
fn words(params: []const context.Value, skip: ?usize) u32 {
    var n: u32 = 0;
    for (params, 0..) |v, i| if (i != skip) {
        n += @max(1, (v.size + 3) / 4);
    };
    return n;
}

/// `f` and its stack arguments with `value` put in. Gives the stack arguments' count.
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

/// Puts the detour's result back in `f`, less the word put in if it pops.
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

/// The hook of the call an exception's leaving, from what its handler is given.
pub fn unwoundHook(established: usize) usize {
    return @as(*const usize, @ptrFromInt(established + 164 - 128)).*;
}

pub fn setIp(cpu: *Cpu, ip: usize) void {
    cpu.eip = ip;
}

pub fn ipOf(cpu: *const Cpu) usize {
    return cpu.eip;
}
