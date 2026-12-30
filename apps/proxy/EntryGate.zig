//! Holds the game's main thread at its entry point until `open`, so Wraith loads first. A one-time jump that restores the original bytes.

const std = @import("std");
const builtin = @import("builtin");
const os = @import("lib_os");
const sys = os.sys;
const Memory = sys.Win32.System.Memory;
const L = @import("wraith_link").Wraith.Link;

const patch_len = if (builtin.cpu.arch == .x86) 5 else 14;

var at: usize = 0;
var original: [patch_len]u8 = @splat(0);
var opened: os.sync.Signal = .{};
var wait_ms: u32 = 0;
var timed_out: os.atomic.Value(bool) = .init(false);

/// Nothing waits if the entry point already ran, as when loaded later.
pub fn hold(timeout_ms: u32) !void {
    try holdAt(try entryPoint(exeBase()), timeout_ms);
}

/// What `hold` wrote over.
pub fn held() L.Held {
    var h: L.Held = .{ .at = at, .size = if (at == 0) 0 else patch_len };
    h.was[0..patch_len].* = original;
    return h;
}

/// Any thread can call it.
pub fn open() void {
    opened.set();
}

/// `hold`'s wait ran out before `open`.
pub fn timedOut() bool {
    return timed_out.load(.acquire);
}

fn holdAt(address: usize, timeout_ms: u32) !void {
    opened = .{};
    wait_ms = timeout_ms;
    at = address;
    timed_out.store(false, .release);
    @memcpy(&original, @as([*]const u8, @ptrFromInt(address))[0..patch_len]);
    var jump: [patch_len]u8 = undefined;
    switch (builtin.cpu.arch) {
        // jmp [rip+0], then the address
        .x86_64 => {
            jump[0..6].* = .{ 0xFF, 0x25, 0, 0, 0, 0 };
            std.mem.writeInt(u64, jump[6..14], @intFromPtr(&stub), .little);
        },
        // jmp rel32
        .x86 => {
            jump[0] = 0xE9;
            std.mem.writeInt(u32, jump[1..5], @intFromPtr(&stub) -% (address + 5), .little);
        },
        else => @compileError("x86 and x64 only"),
    }
    try write(address, &jump);
}

fn write(address: usize, bytes: []const u8) !void {
    var was: Memory.PAGE_PROTECTION_FLAGS = undefined;
    if (!sys.ok(Memory.VirtualProtect(@ptrFromInt(address), bytes.len, .{ .PAGE_EXECUTE_READWRITE = true }, &was))) return error.Unexpected;
    @memcpy(@as([*]u8, @ptrFromInt(address))[0..bytes.len], bytes);
    _ = Memory.VirtualProtect(@ptrFromInt(address), bytes.len, was, &was);
    _ = sys.Win32.System.Diagnostics.Debug.FlushInstructionCache(sys.Win32.System.Threading.GetCurrentProcess(), @ptrFromInt(address), bytes.len);
}

/// Restores the bytes, waits and returns the original entry point.
fn wait() callconv(.c) usize {
    write(at, &original) catch {};
    if (!opened.wait(wait_ms)) timed_out.store(true, .release);
    return at;
}

/// Saves the integer registers and returns to the address from `wait`. Float registers aren't saved, as an entry point takes none.
fn stub() callconv(.naked) noreturn {
    switch (builtin.cpu.arch) {
        .x86_64 => asm volatile (
            \\subq $8, %%rsp
            \\pushq %%rax
            \\pushq %%rcx
            \\pushq %%rdx
            \\pushq %%r8
            \\pushq %%r9
            \\pushq %%r10
            \\pushq %%r11
            \\subq $40, %%rsp
            \\callq %[wait:P]
            \\addq $40, %%rsp
            \\movq %%rax, 56(%%rsp)
            \\popq %%r11
            \\popq %%r10
            \\popq %%r9
            \\popq %%r8
            \\popq %%rdx
            \\popq %%rcx
            \\popq %%rax
            \\retq
            :
            : [wait] "X" (&wait),
        ),
        .x86 => asm volatile (
            \\subl $4, %%esp
            \\pushl %%eax
            \\pushl %%ecx
            \\pushl %%edx
            \\calll %[wait:P]
            \\movl %%eax, 12(%%esp)
            \\popl %%edx
            \\popl %%ecx
            \\popl %%eax
            \\retl
            :
            : [wait] "X" (&wait),
        ),
        else => @compileError("x86 and x64 only"),
    }
}

fn exeBase() usize {
    return @bitCast(@backingInt(sys.Win32.System.LibraryLoader.GetModuleHandleW(null)));
}

/// The exe's, from its PE headers.
fn entryPoint(base: usize) !usize {
    const dos: [*]const u8 = @ptrFromInt(base);
    if (!std.mem.eql(u8, dos[0..2], "MZ")) return error.InvalidImage;
    const nt = base + std.mem.readInt(u32, dos[0x3C..0x40], .little);
    const headers: [*]const u8 = @ptrFromInt(nt);
    if (!std.mem.eql(u8, headers[0..4], "PE\x00\x00")) return error.InvalidImage;
    // The optional header follows the 20-byte file header, with AddressOfEntryPoint at 16
    const rva = std.mem.readInt(u32, headers[24 + 16 ..][0..4], .little);
    if (rva == 0) return error.NoEntryPoint;
    return base + rva;
}

const tests = struct {
    const testing = std.testing;

    const Target = struct {
        var calls: u32 = 0;

        /// Long enough for the jump, and its args show the registers held.
        noinline fn run(a: u32, b: u32, c: u32, d: u32) callconv(.c) u32 {
            calls += 1;
            return a *% 1000003 +% b *% 10007 +% c *% 101 +% d;
        }

        fn opener() void {
            os.thread.sleepMs(100);
            open();
        }
    };

    fn now() u64 {
        return sys.Win32.System.SystemInformation.GetTickCount64();
    }

    test "the entry point is in the image" {
        try testing.expect(try entryPoint(exeBase()) > exeBase());
    }

    test "it holds, keeps the args, and lets go once" {
        var f: *const fn (u32, u32, u32, u32) callconv(.c) u32 = &Target.run;
        const run = @as(*volatile @TypeOf(f), &f).*;
        const expected = run(1, 2, 3, 4);

        try holdAt(@intFromPtr(run), 5000);
        const thread = try std.Thread.spawn(.{}, Target.opener, .{});
        const start = now();
        try testing.expectEqual(expected, run(1, 2, 3, 4));
        try testing.expect(now() - start >= 50);
        thread.join();
        try testing.expect(!timedOut());

        // The bytes are back, so no wait
        const again = now();
        try testing.expectEqual(expected, run(1, 2, 3, 4));
        try testing.expect(now() - again < 50);
    }

    test "it lets go when the wait runs out" {
        var f: *const fn (u32, u32, u32, u32) callconv(.c) u32 = &Target.run;
        const run = @as(*volatile @TypeOf(f), &f).*;
        const expected = run(5, 6, 7, 8);
        try holdAt(@intFromPtr(run), 50);
        try testing.expectEqual(expected, run(5, 6, 7, 8));
        try testing.expect(timedOut());
    }
};

test {
    _ = tests;
}
