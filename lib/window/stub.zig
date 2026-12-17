//! WNDPROC stub `Subclass` copies per window. Only the copies run.

const builtin = @import("builtin");

pub const Slot = enum(usize) { handler, context, original, forward, active };

const Template = struct { start: *const anyopaque, slots: *const anyopaque, end: *const anyopaque };

// Each starts aligned like its slots, so offsets are the same in every copy.

pub const template: Template = switch (builtin.cpu.arch) {
    .x86_64 => .{ .start = &x64.wraith_wndproc_x64_start, .slots = &x64.wraith_wndproc_x64_slots, .end = &x64.wraith_wndproc_x64_end },
    .x86 => .{ .start = &x86.wraith_wndproc_x86_start, .slots = &x86.wraith_wndproc_x86_slots, .end = &x86.wraith_wndproc_x86_end },
    else => @compileError("Unsupported architecture"),
};

// 0x58 frame keeps RSP aligned. Handler args 5-6 at 0x20/0x28, incoming args 0x30..0x48, result 0x50
const x64 = struct {
    comptime {
        if (builtin.cpu.arch == .x86_64) asm (
            \\.text
            \\.intel_syntax noprefix
            \\.global wraith_wndproc_x64_start
            \\.global wraith_wndproc_x64_slots
            \\.global wraith_wndproc_x64_end
            \\.p2align 3
            \\wraith_wndproc_x64_start:
            \\  sub rsp, 0x58
            \\  mov [rsp + 0x30], rcx
            \\  mov [rsp + 0x38], rdx
            \\  mov [rsp + 0x40], r8
            \\  mov [rsp + 0x48], r9
            \\  lock inc qword ptr [rip + .Lwraith_wndproc_x64_active]
            \\  mov rax, [rip + .Lwraith_wndproc_x64_handler]
            \\  test rax, rax
            \\  jz .Lwraith_wndproc_x64_skip
            \\  lea r10, [rsp + 0x50]
            \\  mov [rsp + 0x20], r10
            \\  mov r10, [rip + .Lwraith_wndproc_x64_context]
            \\  mov [rsp + 0x28], r10
            \\  call rax
            \\  lock dec qword ptr [rip + .Lwraith_wndproc_x64_active]
            \\  test al, al
            \\  jz .Lwraith_wndproc_x64_forward
            \\  mov rax, [rsp + 0x50]
            \\  add rsp, 0x58
            \\  ret
            \\.Lwraith_wndproc_x64_skip:
            \\  lock dec qword ptr [rip + .Lwraith_wndproc_x64_active]
            \\.Lwraith_wndproc_x64_forward:
            \\  mov rax, [rsp + 0x48]
            \\  mov [rsp + 0x20], rax
            \\  mov r9, [rsp + 0x40]
            \\  mov r8, [rsp + 0x38]
            \\  mov rdx, [rsp + 0x30]
            \\  mov rcx, [rip + .Lwraith_wndproc_x64_original]
            \\  call [rip + .Lwraith_wndproc_x64_forward_ptr]
            \\  add rsp, 0x58
            \\  ret
            \\.p2align 3
            \\wraith_wndproc_x64_slots:
            \\.Lwraith_wndproc_x64_handler: .quad 0
            \\.Lwraith_wndproc_x64_context: .quad 0
            \\.Lwraith_wndproc_x64_original: .quad 0
            \\.Lwraith_wndproc_x64_forward_ptr: .quad 0
            \\.Lwraith_wndproc_x64_active: .quad 0
            \\wraith_wndproc_x64_end:
            \\.att_syntax prefix
        );
    }
    extern const wraith_wndproc_x64_start: anyopaque;
    extern const wraith_wndproc_x64_slots: anyopaque;
    extern const wraith_wndproc_x64_end: anyopaque;
};

// stdcall args at [ebp+8..+20], result at [ebp-8]. Slots found by call/pop into EBX
const x86 = struct {
    // Label-difference operands still need AT&T.
    comptime {
        if (builtin.cpu.arch == .x86) asm (
            \\.text
            \\.intel_syntax noprefix
            \\.global _wraith_wndproc_x86_start
            \\.global _wraith_wndproc_x86_slots
            \\.global _wraith_wndproc_x86_end
            \\.p2align 2
            \\_wraith_wndproc_x86_start:
            \\  push ebp
            \\  mov ebp, esp
            \\  push ebx
            \\  sub esp, 4
            \\  call .Lwraith_wndproc_x86_pc
            \\.Lwraith_wndproc_x86_pc:
            \\  pop ebx
            \\.att_syntax prefix
            \\  lock incl (.Lwraith_wndproc_x86_active - .Lwraith_wndproc_x86_pc)(%ebx)
            \\  movl (.Lwraith_wndproc_x86_handler - .Lwraith_wndproc_x86_pc)(%ebx), %eax
            \\.intel_syntax noprefix
            \\  test eax, eax
            \\  jz .Lwraith_wndproc_x86_skip
            \\  lea ecx, [ebp - 8]
            \\.att_syntax prefix
            \\  pushl (.Lwraith_wndproc_x86_context - .Lwraith_wndproc_x86_pc)(%ebx)
            \\.intel_syntax noprefix
            \\  push ecx
            \\  push dword ptr [ebp + 20]
            \\  push dword ptr [ebp + 16]
            \\  push dword ptr [ebp + 12]
            \\  push dword ptr [ebp + 8]
            \\  call eax
            \\.att_syntax prefix
            \\  lock decl (.Lwraith_wndproc_x86_active - .Lwraith_wndproc_x86_pc)(%ebx)
            \\.intel_syntax noprefix
            \\  test al, al
            \\  jz .Lwraith_wndproc_x86_forward
            \\  mov eax, [ebp - 8]
            \\  jmp .Lwraith_wndproc_x86_return
            \\.Lwraith_wndproc_x86_skip:
            \\.att_syntax prefix
            \\  lock decl (.Lwraith_wndproc_x86_active - .Lwraith_wndproc_x86_pc)(%ebx)
            \\.intel_syntax noprefix
            \\.Lwraith_wndproc_x86_forward:
            \\  push dword ptr [ebp + 20]
            \\  push dword ptr [ebp + 16]
            \\  push dword ptr [ebp + 12]
            \\  push dword ptr [ebp + 8]
            \\.att_syntax prefix
            \\  pushl (.Lwraith_wndproc_x86_original - .Lwraith_wndproc_x86_pc)(%ebx)
            \\  calll *(.Lwraith_wndproc_x86_forward_ptr - .Lwraith_wndproc_x86_pc)(%ebx)
            \\.Lwraith_wndproc_x86_return:
            \\.intel_syntax noprefix
            \\  mov ebx, [ebp - 4]
            \\  mov esp, ebp
            \\  pop ebp
            \\  ret 16
            \\.p2align 2
            \\_wraith_wndproc_x86_slots:
            \\.Lwraith_wndproc_x86_handler: .long 0
            \\.Lwraith_wndproc_x86_context: .long 0
            \\.Lwraith_wndproc_x86_original: .long 0
            \\.Lwraith_wndproc_x86_forward_ptr: .long 0
            \\.Lwraith_wndproc_x86_active: .long 0
            \\_wraith_wndproc_x86_end:
            \\.att_syntax prefix
        );
    }
    extern const wraith_wndproc_x86_start: anyopaque;
    extern const wraith_wndproc_x86_slots: anyopaque;
    extern const wraith_wndproc_x86_end: anyopaque;
};
