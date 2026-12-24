//! The debugger: breakpoints and stopped threads, from `points` and `stops`.

const std = @import("std");
const os = @import("lib_os");
const mem = @import("host_mem");
const asm_ = @import("host_asm");
const W = @import("wraith").Wraith;
const context = @import("context.zig");
const exceptions = @import("exceptions.zig");
const points = @import("points.zig");
const stack = @import("stack.zig");
const stops = @import("stops.zig");
pub const threads = @import("threads.zig");

const Cpu = asm_.Cpu;
const insn = asm_.insn;

pub const hide = points.hide;
pub const write = points.write;
pub const isSite = points.isSite;
pub const breakpoints = points.list;
pub const remove = points.remove;
pub const resumeAll = stops.letAll;
pub const By = threads.By;

pub const Error = points.Error || stops.Error;

/// Exceptions are handled from first use until `deinit`, as one can arrive late.
var started = false;

var starting: os.sync.Mutex = .{};

fn start() error{CantInstall}!void {
    starting.lock();
    defer starting.unlock();
    if (started) return;
    try exceptions.use();
    errdefer exceptions.letGo();
    stops.holding.start() catch return error.CantInstall;
    started = true;
}

/// `owner`'s gone, with its breakpoints, and what holds threads.
pub fn leave(owner: *const anyopaque) void {
    threads.letAll(owner);
    points.removeAll(owner);
}

/// Lets every thread go, and takes every breakpoint out.
pub fn deinit() void {
    threads.letAll(null);
    starting.lock();
    defer starting.unlock();
    if (!started) return;
    stops.holding.end();
    points.clear();
    // One that hit an `int3` just before
    os.thread.sleepMs(5);
    exceptions.letGo();
    started = false;
}

/// Puts one at `address`, or changes the one there.
pub fn set(address: usize, options: W.BreakpointOptions, by: By) Error!void {
    try start();
    try points.set(address, options, by);
}

/// The stopped threads, allocated with `a`. Threads only stop while this is being called.
pub fn stopped(a: std.mem.Allocator) Error![]W.StoppedThread {
    try start();
    stops.ask();
    return stops.list(a);
}

/// `to` is for `.to`.
pub fn @"resume"(id: u32, how: W.ResumeHow, to: usize) Error!void {
    const s = try stops.get(id);
    const at = context.ipOf(&s.cpu);
    switch (how) {
        .into => try stops.let(id, .into),
        .crash => try stops.let(id, .crash),
        .over => {
            const one = instructionAt(at) orelse return stops.let(id, .into);
            if (!one.over) return stops.let(id, .into);
            try points.land(at + one.len, s.thread, context.spOf(&s.cpu), s.mode);
            try stops.let(id, .run);
        },
        .out => {
            var walk: stack.Walk = .from(&s.cpu);
            _ = walk.next();
            const caller = walk.next() orelse return error.InvalidAddress;
            try points.land(caller.ip, s.thread, caller.sp, s.mode);
            try stops.let(id, .run);
        },
        .to => {
            try points.land(to, s.thread, 0, s.mode);
            try stops.let(id, .run);
        },
        .skip => {
            const one = instructionAt(at) orelse return error.InvalidAddress;
            var cpu = s.cpu;
            context.setIpOf(&cpu, at + one.len);
            try stops.setCpu(id, &cpu);
            try stops.let(id, .run);
        },
        else => try stops.let(id, .run),
    }
}

pub fn setCpu(id: u32, cpu: *const Cpu) Error!void {
    if (!os.memory.isExecutable(context.ipOf(cpu))) return error.InvalidAddress;
    try stops.setCpu(id, cpu);
}

/// The thread's address and its callers, allocated with `a`. Empty if unknown.
pub fn callStack(a: std.mem.Allocator, thread: u32) error{OutOfMemory}![]usize {
    const id = stops.of(thread) orelse return threads.callStack(a, thread);
    const s = stops.get(id) catch return &.{};
    var out: std.ArrayList(usize) = .empty;
    var walk: stack.Walk = .from(&s.cpu);
    while (walk.next()) |f| try out.append(a, f.ip);
    return out.items;
}

/// Null if it's gone, or this one.
pub fn registersOf(thread: u32) ?asm_.Cpu {
    if (stops.of(thread)) |id| return (stops.get(id) catch return null).cpu;
    return threads.registers(thread);
}

/// Called by the last-chance handler on the crashed thread. True if it should continue with the registers in `info`.
pub fn crashed(info: *os.sys.Win32.System.Diagnostics.Debug.EXCEPTION_POINTERS) bool {
    const record = info.ExceptionRecord.?;
    const code: u32 = @bitCast(record.ExceptionCode);
    // An access violation and a failed page read say what memory it was
    const has_fault = (code == 0xC0000005 or code == 0xC0000006) and record.NumberParameters >= 2;
    return points.crashed(info.ContextRecord.?, .{
        .reason = .crash,
        .mode = .all,
        .code = code,
        .fault = if (has_fault) record.ExceptionInformation[1] else null,
    });
}

/// The original instruction at `address`: its length, and whether stepping over it takes more than one step.
fn instructionAt(address: usize) ?struct { len: usize, over: bool } {
    var buf: [insn.max_len]u8 = undefined;
    var bytes: []u8 = &buf;
    while (!mem.probe.read(address, bytes)) {
        bytes = bytes[0 .. bytes.len - 1];
        if (bytes.len == 0) return null;
    }
    points.hide(address, bytes);
    const d = insn.decodeBytes(bytes, address) catch return null;
    return .{ .len = d.len, .over = d.isCall() or repeats(bytes[0..d.len]) };
}

/// Like `rep movsb`, which a step stops in each time round.
fn repeats(bytes: []const u8) bool {
    var rep = false;
    for (bytes) |b| switch (b) {
        0xF2, 0xF3 => rep = true,
        0x26, 0x2E, 0x36, 0x3E, 0x64...0x67 => {},
        0x40...0x4F => if (@sizeOf(usize) == 4) return false,
        0x6C...0x6F, 0xA4...0xA7, 0xAA...0xAF => return rep,
        else => return false,
    };
    return false;
}

test {
    _ = @import("tests_debugger.zig");
}
