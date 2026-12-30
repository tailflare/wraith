//! Tests hooks on local functions.

const std = @import("std");
const builtin = @import("builtin");
const asm_ = @import("host_asm");
const os = @import("lib_os");
const mem = @import("host_mem");
const Hook = @import("Hook.zig");
const registry = @import("registry.zig");
const gate = @import("gate.zig");
const testing = std.testing;

const x86 = builtin.cpu.arch == .x86;

/// Nothing's left, in the registry or in the code.
pub fn finish() void {
    if (!registry.deinit()) @panic("hooks left");
}

pub fn gone(h: *Hook) void {
    if (!h.destroy()) @panic("a hook's calls never finished");
}

pub const SubFn = fn (i32, i32) callconv(.c) i32;

// `noinline` plus an asm barrier, or optimized builds fold the call
pub noinline fn subTarget(a: i32, b: i32) callconv(.c) i32 {
    return opaqueOf(a) - opaqueOf(b);
}

noinline fn addTarget(a: i32, b: i32) callconv(.c) i32 {
    return opaqueOf(a) + opaqueOf(b);
}

inline fn opaqueOf(v: anytype) @TypeOf(v) {
    var x = v;
    asm volatile (""
        : [x] "+r" (x),
    );
    return x;
}

/// A detour over an `i32` pair that changes what its original gives.
pub fn Changing(comptime change: fn (i32) i32) type {
    return struct {
        pub var original: usize = 0;

        pub fn detour(a: i32, b: i32) callconv(.c) i32 {
            return change(@as(*const SubFn, @ptrFromInt(original))(a, b));
        }

        pub fn on(address: usize) !*Hook {
            return Hook.createFn(address, @intFromPtr(&detour), .{ .original = &original });
        }
    };
}

pub const Plus100 = Changing(struct {
    fn f(x: i32) i32 {
        return x + 100;
    }
}.f);

const Times2 = Changing(struct {
    fn f(x: i32) i32 {
        return x * 2;
    }
}.f);

const Minus1 = Changing(struct {
    fn f(x: i32) i32 {
        return x - 1;
    }
}.f);

test "a hook runs till it's destroyed, and the bytes go back" {
    defer finish();
    const code: *const [16]u8 = @ptrFromInt(@intFromPtr(&subTarget));
    const before = code.*;
    const h = try Plus100.on(@intFromPtr(&subTarget));
    try testing.expectEqual(107, subTarget(10, 3));
    gone(h);
    try testing.expectEqual(7, subTarget(10, 3));
    try testing.expectEqualSlices(u8, &before, code);
}

test "a disabled hook passes calls on, keeping its place in the chain" {
    defer finish();
    const a = try Plus100.on(@intFromPtr(&subTarget));
    const b = try Times2.on(@intFromPtr(&subTarget));
    a.setEnabled(false);
    try testing.expectEqual(14, subTarget(10, 3));
    b.setEnabled(false);
    try testing.expectEqual(7, subTarget(10, 3));
    // Still under b, not newest
    a.setEnabled(true);
    b.setEnabled(true);
    try testing.expectEqual(214, subTarget(10, 3));
}

test "the newest hook wraps the older ones, and any can go" {
    defer finish();
    const a = try Plus100.on(@intFromPtr(&subTarget));
    const b = try Times2.on(@intFromPtr(&subTarget));
    const c = try Minus1.on(@intFromPtr(&subTarget));
    // c(b(a(f)))
    try testing.expectEqual((7 + 100) * 2 - 1, subTarget(10, 3));
    gone(b);
    try testing.expectEqual(7 + 100 - 1, subTarget(10, 3));
    gone(c);
    try testing.expectEqual(107, subTarget(10, 3));
    // Back on top, like a reloaded plugin's
    const b2 = try Times2.on(@intFromPtr(&subTarget));
    try testing.expectEqual(214, subTarget(10, 3));
    gone(a);
    try testing.expectEqual(14, subTarget(10, 3));
    gone(b2);
    try testing.expectEqual(7, subTarget(10, 3));
}

test "slot hooks chain on the pointer, and put it back" {
    defer finish();
    var table: [2]*const SubFn = .{ &addTarget, &subTarget };
    const slot = @intFromPtr(&table[1]);
    const a = try Hook.createSlot(slot, @intFromPtr(&Plus100.detour), .{ .original = &Plus100.original });
    const b = try Hook.createSlot(slot, @intFromPtr(&Times2.detour), .{ .original = &Times2.original });
    try testing.expectEqual(214, table[1](10, 3));
    // Direct calls don't go through it
    try testing.expectEqual(7, subTarget(10, 3));
    gone(a);
    try testing.expectEqual(14, table[1](10, 3));
    gone(b);
    try testing.expectEqual(&subTarget, table[1]);
}

test "a library stays loaded while there's a hook or patch in it" {
    defer finish();
    const a = testing.allocator;
    const name = "cabinet.dll";
    try testing.expectEqual(null, try os.Library.loaded(a, name));
    const library = try os.Library.open(a, name);
    const at = @intFromPtr(library.find(*const anyopaque, "FDICreate").?);
    const first = try Hook.createFn(at, @intFromPtr(&Plus100.detour), .{});
    const second = try Hook.createFn(at, @intFromPtr(&Plus100.detour), .{});
    library.close();
    gone(first);
    try testing.expect(try os.Library.loaded(a, name) != null);
    const patch = try registry.addPatch(@intFromPtr(library.find(*const anyopaque, "FCICreate").?), &.{0xCC}, .{});
    gone(second);
    try testing.expect(try os.Library.loaded(a, name) != null);
    patch.destroy();
    try testing.expectEqual(null, try os.Library.loaded(a, name));
}

test "overlapping another target is refused" {
    defer finish();
    _ = try Plus100.on(@intFromPtr(&subTarget));
    try testing.expectError(error.AlreadyHooked, Plus100.on(@intFromPtr(&subTarget) + 1));
}

// Every kind of argument, on the stack too

const Many = fn (i32, f64, i64, f32, u8, f64, i32, f32, i64) callconv(.c) f64;

noinline fn many(a: i32, b: f64, c: i64, d: f32, e: u8, f: f64, g: i32, h: f32, i: i64) callconv(.c) f64 {
    const ints: f64 = @floatFromInt(@as(i64, opaqueOf(a)) + c * 10 + @as(i64, e) * 100 + @as(i64, g) * 1000 + i * 10000);
    return ints + b + d * 2 + f * 3 + h * 4;
}

const OverMany = struct {
    var original: usize = 0;

    fn detour(a: i32, b: f64, c: i64, d: f32, e: u8, f: f64, g: i32, h: f32, i: i64) callconv(.c) f64 {
        return @as(*const Many, @ptrFromInt(original))(a + 1, b, c, d, e, f, g, h, i) + 0.5;
    }
};

test "arguments and results pass through, floats and ones on the stack too" {
    defer finish();
    const before = many(1, 0.25, 2, 1.5, 3, 2.5, 4, 3.5, 5);
    _ = try Hook.createFn(@intFromPtr(&many), @intFromPtr(&OverMany.detour), .{ .original = &OverMany.original });
    try testing.expectEqual(before + 1.5, many(1, 0.25, 2, 1.5, 3, 2.5, 4, 3.5, 5));
}

const Big = extern struct { a: [5]u64 };

noinline fn bigOf(n: u64) callconv(.c) Big {
    const x = opaqueOf(@as(usize, @intCast(n)));
    return .{ .a = .{ x, x + 1, x + 2, x + 3, x + 4 } };
}

const OverBig = struct {
    var original: usize = 0;

    fn detour(n: u64) callconv(.c) Big {
        var b = @as(*const fn (u64) callconv(.c) Big, @ptrFromInt(original))(n);
        b.a[4] *= 2;
        return b;
    }
};

test "a result returned through memory" {
    defer finish();
    _ = try Hook.createFn(@intFromPtr(&bigOf), @intFromPtr(&OverBig.detour), .{ .original = &OverBig.original });
    try testing.expectEqual([5]u64{ 5, 6, 7, 8, 18 }, bigOf(5).a);
}

const stdcall: std.builtin.CallingConvention = if (x86) .{ .x86_stdcall = .{} } else .c;

noinline fn popping(a: i32, b: i32, c: i32) callconv(stdcall) i32 {
    return opaqueOf(a) + b * 10 + c * 100;
}

const OverPopping = struct {
    var original: usize = 0;

    fn detour(a: i32, b: i32, c: i32) callconv(stdcall) i32 {
        return @as(*const @TypeOf(popping), @ptrFromInt(original))(a, b, c) + 1000;
    }
};

test "stdcall's arguments come off the stack once" {
    if (!x86) return error.SkipZigTest;
    defer finish();
    const h = try Hook.createFn(@intFromPtr(&popping), @intFromPtr(&OverPopping.detour), .{ .original = &OverPopping.original });
    try testing.expectEqual(0, drift(@intFromPtr(&popping)));
    try testing.expectEqual(1321, popping(1, 2, 3));
    h.setEnabled(false);
    try testing.expectEqual(0, drift(@intFromPtr(&popping)));
    try testing.expectEqual(321, popping(1, 2, 3));
}

/// How far ESP moves over pushing three args and calling stdcall `f`, which pops them.
fn drift(f: usize) i32 {
    if (!x86) unreachable;
    return asm volatile (
        \\movl %%esp, %%esi
        \\pushl $3
        \\pushl $2
        \\pushl $1
        \\calll *%[f]
        \\movl %%esp, %%eax
        \\subl %%esi, %%eax
        \\movl %%esi, %%esp
        : [out] "={eax}" (-> i32),
        : [f] "{edi}" (f),
        : .{ .esi = true, .ecx = true, .edx = true, .memory = true });
}

// Registers a function may change but a caller built with it can know it doesn't

comptime {
    asm (if (x86)
            \\.text
            \\.intel_syntax noprefix
            \\.global _wraith_test_trash
            \\.global _wraith_test_marked
            \\_wraith_test_trash:
            \\mov ecx, -1; mov edx, -1
            \\pcmpeqd xmm0, xmm0; pcmpeqd xmm1, xmm1; pcmpeqd xmm2, xmm2; pcmpeqd xmm3, xmm3
            \\pcmpeqd xmm4, xmm4; pcmpeqd xmm5, xmm5; pcmpeqd xmm6, xmm6; pcmpeqd xmm7, xmm7
            \\mov eax, 7
            \\ret
            \\_wraith_test_marked:
            \\push ebx
            \\mov eax, [esp + 8]
            \\mov ebx, 0x20
            \\movd xmm0, ebx; inc ebx; movd xmm1, ebx; inc ebx; movd xmm2, ebx; inc ebx; movd xmm3, ebx
            \\inc ebx; movd xmm4, ebx; inc ebx; movd xmm5, ebx; inc ebx; movd xmm6, ebx; inc ebx; movd xmm7, ebx
            \\mov ecx, 0x11
            \\call eax
            \\xor eax, eax
            \\cmp ecx, 0x11; setne bl; movzx ebx, bl; or eax, ebx
            \\movd ecx, xmm0; cmp ecx, 0x20; setne bl; movzx ebx, bl; shl ebx, 1; or eax, ebx
            \\movd ecx, xmm1; cmp ecx, 0x21; setne bl; movzx ebx, bl; shl ebx, 2; or eax, ebx
            \\movd ecx, xmm2; cmp ecx, 0x22; setne bl; movzx ebx, bl; shl ebx, 3; or eax, ebx
            \\movd ecx, xmm3; cmp ecx, 0x23; setne bl; movzx ebx, bl; shl ebx, 4; or eax, ebx
            \\movd ecx, xmm4; cmp ecx, 0x24; setne bl; movzx ebx, bl; shl ebx, 5; or eax, ebx
            \\movd ecx, xmm5; cmp ecx, 0x25; setne bl; movzx ebx, bl; shl ebx, 6; or eax, ebx
            \\movd ecx, xmm6; cmp ecx, 0x26; setne bl; movzx ebx, bl; shl ebx, 7; or eax, ebx
            \\movd ecx, xmm7; cmp ecx, 0x27; setne bl; movzx ebx, bl; shl ebx, 8; or eax, ebx
            \\pop ebx
            \\ret
            \\.att_syntax prefix
        else
            \\.text
            \\.intel_syntax noprefix
            \\.global wraith_test_trash
            \\.global wraith_test_marked
            \\wraith_test_trash:
            \\mov rcx, -1; mov rdx, -1; mov r8, -1; mov r9, -1; mov r10, -1; mov r11, -1
            \\pcmpeqd xmm1, xmm1; pcmpeqd xmm2, xmm2; pcmpeqd xmm3, xmm3
            \\pcmpeqd xmm4, xmm4; pcmpeqd xmm5, xmm5
            \\mov eax, 7
            \\ret
            \\wraith_test_marked:
            \\push rbx
            \\mov rax, rcx
            \\mov ebx, 0x21; movq xmm1, rbx; inc ebx; movq xmm2, rbx; inc ebx; movq xmm3, rbx
            \\inc ebx; movq xmm4, rbx; inc ebx; movq xmm5, rbx
            \\mov ecx, 0x11; mov edx, 0x12; mov r8d, 0x13; mov r9d, 0x14; mov r10d, 0x15; mov r11d, 0x16
            \\sub rsp, 32
            \\call rax
            \\add rsp, 32
            \\xor eax, eax
            \\cmp rcx, 0x11; setne bl; movzx ebx, bl; or eax, ebx
            \\cmp rdx, 0x12; setne bl; movzx ebx, bl; shl ebx, 1; or eax, ebx
            \\cmp r8, 0x13; setne bl; movzx ebx, bl; shl ebx, 2; or eax, ebx
            \\cmp r9, 0x14; setne bl; movzx ebx, bl; shl ebx, 3; or eax, ebx
            \\cmp r10, 0x15; setne bl; movzx ebx, bl; shl ebx, 4; or eax, ebx
            \\cmp r11, 0x16; setne bl; movzx ebx, bl; shl ebx, 5; or eax, ebx
            \\movq rcx, xmm1; cmp rcx, 0x21; setne bl; movzx ebx, bl; shl ebx, 6; or eax, ebx
            \\movq rcx, xmm2; cmp rcx, 0x22; setne bl; movzx ebx, bl; shl ebx, 7; or eax, ebx
            \\movq rcx, xmm3; cmp rcx, 0x23; setne bl; movzx ebx, bl; shl ebx, 8; or eax, ebx
            \\movq rcx, xmm4; cmp rcx, 0x24; setne bl; movzx ebx, bl; shl ebx, 9; or eax, ebx
            \\movq rcx, xmm5; cmp rcx, 0x25; setne bl; movzx ebx, bl; shl ebx, 10; or eax, ebx
            \\pop rbx
            \\ret
            \\.att_syntax prefix
    );
}

extern fn wraith_test_trash() callconv(.c) u32;
extern fn wraith_test_marked(f: usize) callconv(.c) u32;

noinline fn plain() callconv(.c) u32 {
    return @intCast(opaqueOf(@as(usize, 5)));
}

test "registers a caller may know its function keeps are kept" {
    defer finish();
    const before = wraith_test_marked(@intFromPtr(&plain));
    const h = try Hook.createFn(@intFromPtr(&plain), @intFromPtr(&wraith_test_trash), .{});
    try testing.expectEqual(0, wraith_test_marked(@intFromPtr(&plain)));
    try testing.expectEqual(7, plain());
    h.setEnabled(false);
    try testing.expectEqual(before, wraith_test_marked(@intFromPtr(&plain)));
}

test "a thread with no thread-locals, as Windows loads DLLs on, goes straight on" {
    defer finish();
    _ = try Hook.createFn(@intFromPtr(&subTarget), @intFromPtr(&Noticing.detour), .{ .original = &Noticing.original });
    const locals: *volatile usize = @ptrCast(&std.os.windows.teb().ThreadLocalStoragePointer);
    const was = locals.*;
    locals.* = 0;
    const without = subTarget(10, 3);
    locals.* = was;
    try testing.expectEqual(7, without);
    try testing.expectEqual(107, subTarget(10, 3));
}

// Tasks

/// Passes calls on itself, changing thread state in between, like a task runner would.
const FakeRunner = struct {
    runs: u32 = 0,

    fn run(ctx: *anyopaque, _: ?*const Hook.Owner, arg: *anyopaque, call: *const fn (*anyopaque) void) void {
        const r: *FakeRunner = @ptrCast(@alignCast(ctx));
        r.runs += 1;
        // A hook hit while handing off runs straight, not through here again
        _ = subTarget(1, 1);
        std.os.windows.teb().LastErrorValue = @fromBackingInt(1234);
        call(arg);
        std.os.windows.teb().LastErrorValue = @fromBackingInt(5678);
    }
};

const Noticing = struct {
    var original: usize = 0;
    var seen: u32 = 0;

    fn detour(a: i32, b: i32) callconv(.c) i32 {
        seen = @backingInt(std.os.windows.GetLastError());
        std.os.windows.teb().LastErrorValue = @fromBackingInt(99);
        return @as(*const SubFn, @ptrFromInt(original))(a, b) + 100;
    }
};

test "detours go through the runner unless direct, with LastError as the game's" {
    defer finish();
    var fake: FakeRunner = .{};
    const runner: gate.Runner = .{ .ctx = &fake, .run = FakeRunner.run };
    gate.setRunner(&runner);
    defer gate.setRunner(null);
    const h = try Hook.createFn(@intFromPtr(&subTarget), @intFromPtr(&Noticing.detour), .{ .original = &Noticing.original });
    std.os.windows.teb().LastErrorValue = @fromBackingInt(42);
    const got = subTarget(10, 3);
    const left = std.os.windows.GetLastError();
    try testing.expectEqual(107, got);
    try testing.expectEqual(1, fake.runs);
    // It saw the game's value, and the game sees what it changed
    try testing.expectEqual(42, Noticing.seen);
    try testing.expectEqual(99, @backingInt(left));
    gone(h);
    _ = try Hook.createFn(@intFromPtr(&subTarget), @intFromPtr(&Plus100.detour), .{ .original = &Plus100.original, .direct = true });
    try testing.expectEqual(107, subTarget(10, 3));
    try testing.expectEqual(1, fake.runs);
}

const Asking = struct {
    var original: usize = 0;
    var from: usize = 0;

    fn detour(a: i32, b: i32) callconv(.c) i32 {
        const got = @as(*const SubFn, @ptrFromInt(original))(a, b);
        from = gate.caller;
        return got;
    }
};

test "a detour can tell who called, after calls inside it too" {
    defer finish();
    _ = try Hook.createFn(@intFromPtr(&addTarget), @intFromPtr(&Asking.detour), .{ .original = &Asking.original, .direct = true });
    const Outer = struct {
        var original: usize = 0;
        var before: usize = 0;
        var after: usize = 0;

        fn detour(a: i32, b: i32) callconv(.c) i32 {
            before = gate.caller;
            defer after = gate.caller;
            return addTarget(a, b);
        }
    };
    _ = try Hook.createFn(@intFromPtr(&subTarget), @intFromPtr(&Outer.detour), .{ .original = &Outer.original, .direct = true });
    try testing.expectEqual(13, subTarget(10, 3));
    try testing.expectEqual(os.module.selfBase(), os.module.containingBase(Outer.before));
    try testing.expectEqual(Outer.before, Outer.after);
    try testing.expect(Asking.from != 0 and Asking.from != Outer.before);
    try testing.expectEqual(0, gate.caller);
}

const Parked = struct {
    var original: usize = 0;
    var in: os.sync.Signal = .{};
    var go: os.sync.Signal = .{};

    fn detour(a: i32, b: i32) callconv(.c) i32 {
        in.set();
        _ = go.wait(null);
        return @as(*const SubFn, @ptrFromInt(original))(a, b) + 100;
    }

    fn call(out: *i32) void {
        out.* = subTarget(10, 3);
    }

    fn release(_: void) void {
        os.thread.sleepMs(20);
        go.set();
    }
};

test "one going waits for the calls in it, which finish as it was" {
    defer finish();
    const h = try Hook.createFn(@intFromPtr(&subTarget), @intFromPtr(&Parked.detour), .{ .original = &Parked.original });
    var got: i32 = 0;
    const t = try os.thread.spawn("test", &got, Parked.call);
    _ = Parked.in.wait(null);
    try testing.expectEqual(1, h.active());
    const releasing = try os.thread.spawn("test", {}, Parked.release);
    gone(h);
    t.join();
    releasing.join();
    try testing.expectEqual(107, got);
    try testing.expectEqual(7, subTarget(10, 3));
}

/// Parked, then takes out another hook before it's done.
const Taking = struct {
    var original: usize = 0;
    var other: *Hook = undefined;

    fn detour(a: i32, b: i32) callconv(.c) i32 {
        Parked.in.set();
        _ = Parked.go.wait(null);
        gone(other);
        return @as(*const SubFn, @ptrFromInt(original))(a, b);
    }
};

test "one going waits for a call that takes out others, on its place too" {
    defer finish();
    for ([_]*const SubFn{ &addTarget, &subTarget }) |place| {
        Parked.in = .{};
        Parked.go = .{};
        Taking.other = try Plus100.on(@intFromPtr(place));
        const h = try Hook.createFn(@intFromPtr(&subTarget), @intFromPtr(&Taking.detour), .{ .original = &Taking.original });
        var got: i32 = 0;
        const t = try os.thread.spawn("test", &got, Parked.call);
        _ = Parked.in.wait(null);
        const releasing = try os.thread.spawn("test", {}, Parked.release);
        gone(h);
        t.join();
        releasing.join();
        try testing.expectEqual(7, got);
        try testing.expectEqual(7, subTarget(10, 3));
        try testing.expectEqual(13, addTarget(10, 3));
    }
}

test "one whose call won't finish is left, says so, and goes once it has" {
    defer finish();
    const waits = registry.destroy_timeout_ms;
    registry.destroy_timeout_ms = 10;
    defer registry.destroy_timeout_ms = waits;
    const level = testing.log_level;
    testing.log_level = .err;
    defer testing.log_level = level;
    Parked.in = .{};
    Parked.go = .{};
    const at = @intFromPtr(&subTarget);
    const h = try Hook.createFn(at, @intFromPtr(&Parked.detour), .{ .original = &Parked.original, .by = .{ .name = "a" } });
    var got: i32 = 0;
    const t = try os.thread.spawn("test", &got, Parked.call);
    _ = Parked.in.wait(null);
    var arena: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena.deinit();
    try testing.expectEqual(1, (try registry.found(arena.allocator(), at, 1))[0].running);

    try testing.expect(!h.destroy());
    const there = try registry.found(arena.allocator(), at, 1);
    try testing.expectEqual(1, there.len);
    try testing.expect(there[0].left and !there[0].placed);
    try testing.expectEqualStrings("a", there[0].owner);
    const code = try registry.found(arena.allocator(), h.entry(), 1);
    try testing.expect(code[0].left and code[0].placed);
    try testing.expectEqual(1, code[0].running);
    try testing.expectEqual(7, subTarget(10, 3));

    Parked.go.set();
    t.join();
    try testing.expectEqual(107, got);
    try testing.expectEqual(0, (try registry.found(arena.allocator(), h.entry(), 1))[0].running);
}

/// Another program's hook, which adds 1000.
const Theirs = struct {
    at: usize,
    page: os.memory.PageSlice,
    before: [16]u8 = undefined,

    var original: usize = 0;

    fn detour(a: i32, b: i32) callconv(.c) i32 {
        return @as(*const SubFn, @ptrFromInt(original))(a, b) + 1000;
    }

    /// Where jumps from `at` lead now.
    fn followed(at: usize) usize {
        const code: [*]const u8 = @ptrFromInt(at);
        const next = switch (code[0]) {
            0xE9 => at + 5 +% @as(usize, @bitCast(@as(isize, std.mem.readInt(i32, code[1..5], .little)))),
            0xEB => at + 2 +% @as(usize, @bitCast(@as(isize, @as(i8, @bitCast(code[1]))))),
            0xFF => next: {
                if (code[1] != 0x25) return at;
                const to = std.mem.readInt(i32, code[2..6], .little);
                const cell: usize = if (x86) @as(u32, @bitCast(to)) else at + 6 +% @as(usize, @bitCast(@as(isize, to)));
                break :next @as(*align(1) const usize, @ptrFromInt(cell)).*;
            },
            else => return at,
        };
        return followed(next);
    }

    /// Moves at least `len` bytes of what's at `at`. Jumps are made to where they lead now, as some do, like Dalamud's.
    fn on(at: usize, len: usize) !Theirs {
        const page = (try os.memory.allocNear(at, 256)).?;
        errdefer os.memory.free(page);
        const jump = asm_.encodeJmp(@intFromPtr(page.ptr), @intFromPtr(&detour));
        @memcpy(page[0..jump.len], jump.slice());
        original = @intFromPtr(page.ptr) + 32;
        const moved = try asm_.relocate.buildTrampoline(at, @intCast(len), original, page[32..]);
        for (0..@as(usize, moved.stolen_len) + 1) |i| {
            const from = original + (moved.after(i) orelse continue);
            const to = followed(at + i);
            if (to == at + i and i < moved.stolen_len) continue;
            const ours = gate.range();
            try testing.expect(to < ours.start or to >= ours.start + ours.len);
            const back = asm_.encodeJmp(from, to);
            @memcpy(@as([*]u8, @ptrFromInt(from)), back.slice());
            break;
        }
        var t: Theirs = .{ .at = at, .page = page };
        @memcpy(&t.before, @as(*const [16]u8, @ptrFromInt(at)));
        try os.memory.writeCode(at, &asm_.encodeNearJmp(at, @intFromPtr(page.ptr)).?);
        return t;
    }

    fn off(t: Theirs) !void {
        try os.memory.writeCode(t.at, t.before[0..asm_.near_jmp_len]);
        os.memory.free(t.page);
    }
};

test "someone else's hook in our stub still runs once ours is gone" {
    defer finish();
    const at = @intFromPtr(&subTarget);
    const before = @as(*const [16]u8, @ptrFromInt(at)).*;
    for ([_]usize{ asm_.near_jmp_len, 8, asm_.abs_jmp_len }) |len| {
        const h = try Plus100.on(at);
        const theirs = try Theirs.on(h.entry(), len);
        try testing.expectEqual(1107, subTarget(10, 3));
        gone(h);
        try testing.expectEqual(1007, subTarget(10, 3));
        // Nothing of ours is needed, so we can unload
        try testing.expect(registry.deinit());
        try testing.expectEqual(1007, subTarget(10, 3));
        try theirs.off();
        try testing.expectEqual(7, subTarget(10, 3));
        finish();
        try testing.expectEqualSlices(u8, &before, @as(*const [16]u8, @ptrFromInt(at)));
    }
}

test "hooks come and go around one someone else hooked" {
    defer finish();
    const at = @intFromPtr(&subTarget);
    const under = try Minus1.on(at);
    const h = try Plus100.on(at);
    const over = try Times2.on(at);
    const theirs = try Theirs.on(h.entry(), asm_.near_jmp_len);
    try testing.expectEqual((7 - 1 + 100 + 1000) * 2, subTarget(10, 3));
    gone(h);
    try testing.expectEqual((7 - 1 + 1000) * 2, subTarget(10, 3));
    gone(under);
    try testing.expectEqual((7 + 1000) * 2, subTarget(10, 3));
    gone(over);
    try testing.expectEqual(7 + 1000, subTarget(10, 3));
    const again = try Plus100.on(at);
    try testing.expectEqual(7 + 1000 + 100, subTarget(10, 3));
    try theirs.off();
    try testing.expectEqual(107, subTarget(10, 3));
    gone(again);
}

test "a mid hook someone else hooked passes calls on" {
    defer finish();
    const at = @intFromPtr(&subTarget);
    const h = try Hook.createMid(at, .{ .ctx = undefined, .call = clearsMaths }, 0, .{});
    const theirs = try Theirs.on(h.entry(), asm_.near_jmp_len);
    gone(h);
    try testing.expectEqual(1007, subTarget(10, 3));
    try theirs.off();
}

test "someone else's hook in a target's own code or over its patch keeps it patched, and it's used again" {
    defer finish();
    const at = @intFromPtr(&subTarget);
    const before = @as(*const [16]u8, @ptrFromInt(at)).*;
    for ([_]bool{ false, true }) |over| {
        const h = try Plus100.on(at);
        try testing.expectEqual(@intFromPtr(h.target.place.?.code.ptr), Theirs.followed(at));
        const theirs = try Theirs.on(if (over) at else @intFromPtr(h.target.place.?.code.ptr), asm_.near_jmp_len);
        try testing.expectEqual(1107, subTarget(10, 3));
        gone(h);
        try testing.expect(registry.deinit());
        try testing.expectEqual(1007, subTarget(10, 3));
        const again = try Plus100.on(at);
        try testing.expectEqual(1107, subTarget(10, 3));
        gone(again);
        try theirs.off();
        finish();
        try testing.expectEqualSlices(u8, &before, @as(*const [16]u8, @ptrFromInt(at)));
    }
}

test "a pointer someone else took over still goes through where our hook was" {
    defer finish();
    var slot: usize = @intFromPtr(&subTarget);
    const h = try Hook.createSlot(@intFromPtr(&slot), @intFromPtr(&Plus100.detour), .{ .original = &Plus100.original });
    const call: *const volatile *const SubFn = @ptrCast(&slot);
    const ours = slot;
    Theirs.original = ours;
    slot = @intFromPtr(&Theirs.detour);
    try testing.expectEqual(1107, call.*(10, 3));
    // Over theirs, so the one under it can't just be skipped
    const over = try Hook.createSlot(@intFromPtr(&slot), @intFromPtr(&Times2.detour), .{ .original = &Times2.original });
    gone(h);
    try testing.expectEqual(2014, call.*(10, 3));
    gone(over);
    try testing.expectEqual(1007, call.*(10, 3));
    try testing.expect(registry.deinit());
    try testing.expectEqual(1007, call.*(10, 3));
    // Put back, so it can go
    slot = ours;
    finish();
    try testing.expectEqual(@intFromPtr(&subTarget), slot);
}

const Hammer = struct {
    stop: os.atomic.Value(bool) = .init(false),
    wrong: os.atomic.Value(u32) = .init(0),

    fn run(h: *Hammer) void {
        while (!h.stop.load(.monotonic)) {
            const got = subTarget(10, 3);
            if (got != 7 and got != 107) _ = h.wrong.fetchAdd(1, .monotonic);
        }
    }
};

test "coming and going under threads that keep calling" {
    defer finish();
    var hammer: Hammer = .{};
    var threads: [4]os.thread.Thread = undefined;
    for (&threads) |*t| t.* = try os.thread.spawn("test", &hammer, Hammer.run);
    {
        defer {
            hammer.stop.store(true, .monotonic);
            for (threads) |t| t.join();
        }
        for (0..20) |_| {
            const h = try Plus100.on(@intFromPtr(&subTarget));
            os.thread.sleepMs(1);
            gone(h);
        }
    }
    try testing.expectEqual(0, hammer.wrong.load(.monotonic));
}

// Unwinding

extern fn wraith_test_catch(f: *const fn () callconv(.c) void) callconv(.c) c_int;
extern fn wraith_test_jump() callconv(.c) void;

noinline fn jumps() callconv(.c) void {
    asm volatile ("");
}

test "a call an exception or longjmp leaves is counted out" {
    defer finish();
    const h = try Hook.createFn(@intFromPtr(&jumps), @intFromPtr(&wraith_test_jump), .{ .direct = true });
    try testing.expectEqual(1, wraith_test_catch(&jumps));
    try testing.expectEqual(0, h.active());
    gone(h);
    try testing.expectEqual(0, wraith_test_catch(&jumps));
}

var walked: [32]usize = undefined;
var walked_len: usize = 0;

fn walk() callconv(.c) void {
    const w = std.os.windows;
    var ctx: w.CONTEXT = undefined;
    w.ntdll.RtlCaptureContext(&ctx);
    var history = std.mem.zeroes(w.UNWIND_HISTORY_TABLE);
    walked_len = 0;
    while (walked_len < walked.len) {
        const regs = ctx.getRegs();
        var base: usize = 0;
        if (w.ntdll.RtlLookupFunctionEntry(regs.ip, &base, &history)) |f| {
            var data: ?*anyopaque = null;
            var frame: usize = 0;
            _ = w.ntdll.RtlVirtualUnwind(w.UNW_FLAG_NHANDLER, base, regs.ip, f, &ctx, &data, &frame, null);
        } else {
            if (regs.sp == 0) break;
            ctx.setIp(@as(*const usize, @ptrFromInt(regs.sp)).*);
            ctx.setSp(regs.sp + 8);
        }
        const ip = ctx.getRegs().ip;
        if (ip == 0) break;
        walked[walked_len] = ip;
        walked_len += 1;
    }
}

fn walkedThrough(f: usize) bool {
    for (walked[0..walked_len]) |ip| if (ip >= f and ip < f + 0x100) return true;
    return false;
}

noinline fn callJumps() void {
    jumps();
    asm volatile ("");
}

fn walkMid(_: *anyopaque, _: *asm_.Cpu) void {
    walk();
}

noinline fn callMid() void {
    _ = midTarget(1);
    asm volatile ("");
}

test "unwinding from a detour, and from a mid hook, reaches the game's code" {
    if (x86) return error.SkipZigTest;
    defer finish();
    _ = try Hook.createFn(@intFromPtr(&jumps), @intFromPtr(&walk), .{});
    callJumps();
    try testing.expect(walkedThrough(@intFromPtr(&callJumps)));
    walked_len = 0;
    _ = try Hook.createMid(@intFromPtr(&midTarget), .{ .ctx = undefined, .call = walkMid }, 0, .{});
    callMid();
    try testing.expect(walkedThrough(@intFromPtr(&midTarget)));
    try testing.expect(walkedThrough(@intFromPtr(&callMid)));
}

// Mid hooks

const MidFn = fn (usize) callconv(.c) usize;

noinline fn midTarget(a: usize) callconv(.c) usize {
    return opaqueOf(a) + 1;
}

noinline fn midInstead(a: usize) callconv(.c) usize {
    return opaqueOf(a) * 100;
}

fn ipOf(cpu: *asm_.Cpu) *if (x86) u32 else u64 {
    return if (x86) &cpu.eip else &cpu.rip;
}

/// cdecl's is just above the return address.
fn firstArg(cpu: *asm_.Cpu) *if (x86) u32 else u64 {
    return if (x86) @ptrFromInt(cpu.esp + 4) else &cpu.rcx;
}

/// What ran, in order.
const Order = struct {
    var ran: [8]u8 = undefined;
    var n: usize = 0;
    var original: usize = 0;

    fn add(c: u8) void {
        ran[n] = c;
        n += 1;
    }

    fn mid(_: *anyopaque, cpu: *asm_.Cpu) void {
        add('m');
        if (firstArg(cpu).* == 5) firstArg(cpu).* = 41;
    }

    fn detour(a: usize) callconv(.c) usize {
        add('f');
        return @as(*const MidFn, @ptrFromInt(original))(a) * 2;
    }
};

test "a mid hook changes registers, and chains with fn hooks, newest first" {
    defer finish();
    const mid = try Hook.createMid(@intFromPtr(&midTarget), .{ .ctx = undefined, .call = Order.mid }, 0, .{});
    try testing.expectEqual(42, midTarget(5));
    const over = try Hook.createFn(@intFromPtr(&midTarget), @intFromPtr(&Order.detour), .{ .original = &Order.original });
    Order.n = 0;
    // The fn hook's newer, so it runs first, and its original is the mid hook
    try testing.expectEqual(84, midTarget(5));
    try testing.expectEqualStrings("fm", Order.ran[0..Order.n]);
    gone(mid);
    try testing.expectEqual(12, midTarget(5));
    gone(over);
    try testing.expectEqual(6, midTarget(5));
}

fn elsewhere(ctx: *anyopaque, cpu: *asm_.Cpu) void {
    const seen: *usize = @ptrCast(@alignCast(ctx));
    seen.* = ipOf(cpu).*;
    // Same args and stack at entry, so it's a tail call
    ipOf(cpu).* = @intFromPtr(&midInstead);
}

test "a mid hook sees its ip and can jump elsewhere" {
    defer finish();
    var seen: usize = 0;
    const h = try Hook.createMid(@intFromPtr(&midTarget), .{ .ctx = &seen, .call = elsewhere }, 0, .{});
    try testing.expectEqual(500, midTarget(5));
    try testing.expectEqual(@intFromPtr(&midTarget), seen);
    h.setEnabled(false);
    try testing.expectEqual(6, midTarget(5));
}

fn clearsMaths(_: *anyopaque, _: *asm_.Cpu) void {
    if (x86) asm volatile ("fninit") else asm volatile ("vzeroupper");
}

test "a mid hook leaves the game's maths registers be" {
    defer finish();
    const avx = os.sys.ok(os.sys.Win32.System.Threading.IsProcessorFeaturePresent(.PF_AVX_INSTRUCTIONS_AVAILABLE));
    if (!x86 and !avx) return error.SkipZigTest;
    _ = try Hook.createMid(@intFromPtr(&midTarget), .{ .ctx = undefined, .call = clearsMaths }, 0, .{});
    if (x86) {
        // 1 + 1, with the first on the FPU over the call
        var out: i32 = 0;
        asm volatile (
            \\fld1
            \\pushl $5
            \\calll *%[f]
            \\addl $4, %%esp
            \\fld1
            \\faddp
            \\fistpl (%[out])
            :
            : [f] "{edi}" (&midTarget),
              [out] "{esi}" (&out),
            : .{ .eax = true, .ecx = true, .edx = true, .memory = true });
        try testing.expectEqual(2, out);
    } else {
        var high: [4]u64 align(32) = undefined;
        asm volatile (
            \\vpcmpeqd %%xmm6, %%xmm6, %%xmm6
            \\vinsertf128 $1, %%xmm6, %%ymm6, %%ymm6
            \\subq $32, %%rsp
            \\movq $5, %%rcx
            \\callq *%[f]
            \\addq $32, %%rsp
            \\vmovupd %%ymm6, (%[out])
            \\vzeroupper
            :
            : [f] "{rdi}" (&midTarget),
              [out] "{rsi}" (&high),
            : .{ .rax = true, .rcx = true, .rdx = true, .r8 = true, .r9 = true, .r10 = true, .r11 = true, .xmm0 = true, .xmm1 = true, .xmm2 = true, .xmm3 = true, .xmm4 = true, .xmm5 = true, .xmm6 = true, .memory = true });
        try testing.expectEqual(@as([4]u64, @splat(std.math.maxInt(u64))), high);
    }
}
