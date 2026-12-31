//! The workbench's debugger, read once a frame. Threads only stay stopped while the workbench is drawn. Tool thread only.

const std = @import("std");
const skry = @import("wraith_ui").skry;
const Settings = @import("wraith_workbench").Wraith.Workbench;
const lib_view = @import("lib_view");
const copied = @import("lib_memory").copied;
const AddressBar = @import("places/AddressBar.zig");
const units = @import("plugins_shared").units;
const Ui = @import("wraith_ui").Wraith.Ui;
const W = @import("wraith").Wraith;
const Text = lib_view.Text;

const Debugging = @This();

a: std.mem.Allocator,
api: W.Api,

/// What `breakpoints` and `stopped` are in.
arenas: [2]std.heap.ArenaAllocator,

/// The player's keys for it, valid until the next frame.
keys: Settings.DebugKeys = .{},

/// By address.
breakpoints: []const W.Breakpoint = &.{},

/// The first first.
stopped: []const W.StoppedThread = &.{},

/// When the selected thread was last stepped, in nanoseconds, until it stops again. Its old state shows for a moment so nothing flickers.
stepped: ?u64 = null,

/// The selected stopped thread's id, and the last stop.
picked: u32 = 0,
last: u32 = 0,

/// What to show of the selected one, at the end of the frame.
shows: ?Shows = null,

/// Why the last thing asked for wasn't done, else empty.
problem: Text = .{},

/// Where the cursor is in the disassembly last used, to run to.
cursor: ?usize = null,

/// Goes up when something changed besides hit counts and stop times.
changes: u32 = 0,
seen: u64 = 0,

/// How long a stepped one keeps showing its old state.
const lingers = 300 * std.time.ns_per_ms;

pub const Shows = enum {
    /// Where it is, in a disassembly that follows.
    code,

    /// That, and the Stopped panel, in front of the game.
    all,
};

/// The `stop` of a breakpoint, as the player's asked.
pub const stops = [_]struct { mode: W.StopMode, label: [:0]const u8, command: [:0]const u8, tip: []const u8 }{
    .{ .mode = .thread, .label = "stop thread", .command = "Stop thread", .tip = "Stops only the thread that hits it" },
    .{ .mode = .all, .label = "stop all", .command = "Stop all", .tip = "Stops every game thread" },
    .{ .mode = .none, .label = "count only", .command = "Count only", .tip = "Counts hits without stopping" },
};

pub const kinds = [_]struct { kind: W.BreakpointKind, label: [:0]const u8, command: [:0]const u8, tip: []const u8 }{
    .{ .kind = .software, .label = "int3", .command = "Make software", .tip = "Uses an int3 in the code. No limit on how many" },
    .{ .kind = .hardware, .label = "debug register", .command = "Make hardware", .tip = "Uses a CPU debug register. Doesn't change the code, but there are only four, shared with watches" },
};

pub fn init(a: std.mem.Allocator, api: W.Api) Debugging {
    return .{ .a = a, .api = api, .arenas = .{ .init(a), .init(a) } };
}

pub fn deinit(d: *Debugging) void {
    d.problem.deinit();
    for (&d.arenas) |*arena| arena.deinit();
}

/// Once a frame, before anything's drawn.
pub fn follow(d: *Debugging) void {
    const its = d.api.debugger();
    d.breakpoints = taken(&d.arenas[0], its.breakpoints());
    const all = its.stopped();
    const fresh = if (newestOf(all)) |t| t.id > d.last else false;
    if (d.stepped) |at| if (!fresh and units.nanos(d.api) - at < lingers) return;
    d.stepped = null;
    d.stopped = taken(&d.arenas[1], all);
    const seen = d.look();
    if (seen != d.seen) d.changes +%= 1;
    d.seen = seen;
    const newest = newestOf(d.stopped) orelse return;
    if (newest.id <= d.last) return;
    d.last = newest.id;
    d.picked = newest.thread;
    d.shows = if (newest.reason == .step) .code else .all;
}

/// A copy of `all`, or none if there isn't the memory for it.
fn taken(arena: *std.heap.ArenaAllocator, all: anytype) @TypeOf(all) {
    _ = arena.reset(.retain_capacity);
    return (copied(arena.allocator(), all) catch return &.{});
}

/// What there is, less what moves by itself.
fn look(d: *const Debugging) u64 {
    var h: std.hash.Wyhash = .init(0);
    for (d.breakpoints) |*b| {
        const o = &b.options;
        for ([_]u64{ b.id, b.address, @intCast(@backingInt(o.kind)), @intCast(@backingInt(o.stop)), o.every, @intFromBool(o.on) }) |x| h.update(std.mem.asBytes(&x));
    }
    for (d.stopped) |*t| {
        h.update(std.mem.asBytes(&t.id));
        h.update(std.mem.asBytes(&t.cpu));
    }
    return h.final();
}

fn newestOf(all: []const W.StoppedThread) ?*const W.StoppedThread {
    var out: ?*const W.StoppedThread = null;
    for (all) |*t| if (out == null or t.id > out.?.id) {
        out = t;
    };
    return out;
}

/// The selected one, or the newest. Null if none is stopped.
pub fn current(d: *const Debugging) ?*const W.StoppedThread {
    for (d.stopped) |*t| if (t.thread == d.picked) return t;
    return newestOf(d.stopped);
}

pub fn pick(d: *Debugging, thread: u32) void {
    if (d.picked == thread) return;
    d.picked = thread;
    d.changes +%= 1;
}

pub fn any(d: *const Debugging) bool {
    return d.stopped.len > 0;
}

pub fn pointAt(d: *const Debugging, address: usize) ?*const W.Breakpoint {
    for (d.breakpoints) |*b| if (b.address == address) return b;
    return null;
}

pub fn ipOf(cpu: *const W.Cpu) usize {
    return if (@hasField(W.Cpu, "rip")) cpu.rip else cpu.eip;
}

pub fn spOf(cpu: *const W.Cpu) usize {
    return if (@hasField(W.Cpu, "rip")) cpu.rsp else cpu.esp;
}

// Actions

/// Shows an error after `what`.
fn check(d: *Debugging, what: []const u8, result: W.DebuggerError.Error!void) void {
    d.problem.clear();
    result catch |err| d.complain(what, err);
}

/// Why the last action failed.
pub fn say(d: *Debugging, text: []const u8) void {
    d.problem.set(d.a, text) catch {};
}

fn complain(d: *Debugging, what: []const u8, err: anyerror) void {
    const said = @import("skry_rt_zig").explanation(d.api.runtime(), err);
    const all = std.mem.concat(d.a, u8, &.{ what, if (said.len > 0) said else @errorName(err) }) catch return;
    defer d.a.free(all);
    d.say(all);
}

pub fn set(d: *Debugging, address: usize, options: W.BreakpointOptions) void {
    d.check("Can't add the breakpoint: ", d.api.debugger().set(address, options));
}

pub fn remove(d: *Debugging, address: usize) void {
    d.api.debugger().remove(address);
}

pub fn removeAll(d: *Debugging) void {
    for (d.breakpoints) |b| d.remove(b.address);
}

/// Removes the one there, or adds one of `kind`.
pub fn toggle(d: *Debugging, address: usize, kind: W.BreakpointKind) void {
    if (d.pointAt(address) != null) d.remove(address) else d.set(address, .{ .kind = kind });
}

/// `text` is as an address is typed anywhere.
pub fn add(d: *Debugging, text: []const u8) bool {
    d.problem.clear();
    const word = std.mem.trim(u8, text, " \t");
    if (word.len == 0) return false;
    const address = AddressBar.bare(word) orelse (d.api.addresses().find(word, &.{}) catch |err| {
        d.complain("", err);
        return false;
    });
    d.set(address, .{});
    return d.problem.get().len == 0;
}

/// Keeps any thread from running, or lets it go.
pub fn hold(d: *Debugging, thread: u32, on: bool) void {
    d.check("Can't hold it: ", d.api.debugger().hold(thread, on));
}

/// Resumes the selected thread.
pub fn go(d: *Debugging, how: W.ResumeHow) void {
    d.resumeAt(how, d.cursor orelse 0);
}

/// Till it's at `address`.
pub fn runTo(d: *Debugging, address: usize) void {
    d.resumeAt(.to, address);
}

fn resumeAt(d: *Debugging, how: W.ResumeHow, to: usize) void {
    const t = d.current() orelse return;
    d.check("Can't continue: ", d.api.debugger().@"resume"(t.id, how, to));
    if (d.problem.get().len == 0) switch (how) {
        .into, .over, .out, .to => d.stepped = units.nanos(d.api),
        else => {},
    };
}

pub fn goAll(d: *Debugging) void {
    d.problem.clear();
    d.api.debugger().resumeAll();
}

/// Sets the registers it will have when it resumes.
pub fn setCpu(d: *Debugging, t: *const W.StoppedThread, cpu: *const W.Cpu) void {
    d.check("Can't change it: ", d.api.debugger().setCpu(t.id, cpu));
}

/// The selected thread continues from `address`, without running anything before that.
pub fn setNext(d: *Debugging, address: usize) void {
    const t = d.current() orelse return;
    var cpu = t.cpu;
    if (@hasField(W.Cpu, "rip")) cpu.rip = address else cpu.eip = @intCast(address);
    d.setCpu(t, &cpu);
}

// Its commands

const Step = struct { how: W.ResumeHow, label: [:0]const u8, key: []const u8, tip: []const u8 };

pub const steps = [_]Step{
    .{ .how = .over, .label = "Over", .key = "over", .tip = "" },
    .{ .how = .into, .label = "Into", .key = "into", .tip = "" },
    .{ .how = .out, .label = "Out", .key = "out", .tip = "Run until the function returns" },
    .{ .how = .to, .label = "To the cursor", .key = "toCursor", .tip = "Run to the selected instruction" },
};

/// It can do `how` now. A crash can't be stepped past, as it'd crash again.
pub fn can(d: *const Debugging, how: W.ResumeHow) bool {
    if (d.stepped != null) return false;
    const t = d.current() orelse return false;
    return switch (how) {
        .run, .skip => true,
        .crash => t.reason == .crash,
        .to => t.reason != .crash and d.cursor != null and d.cursor != ipOf(&t.cpu),
        else => t.reason != .crash,
    };
}

pub const skip_tip = "Continue after this instruction without running it";
pub const crash_tip = "Let the game crash and make a report";
pub const run_tip = "";

/// The selected thread's commands, in `a`. Their shortcuts work everywhere through the title bar, so elsewhere they're only in the tips.
pub fn describe(d: *Debugging, a: std.mem.Allocator, ui: Ui.View, keys: bool) !void {
    const press = lib_view.handlers.press;
    const k = &d.keys;
    ui.with(.{ .enabled = d.can(.run), .marked = true, .tip = try tipped(a, run_tip, k.run, keys) }).command("Continue", if (keys) k.run.slice() else &.{}, try press(a, go, .{ d, W.ResumeHow.run }));
    inline for (steps) |s| {
        const its = @field(k, s.key);
        ui.with(.{ .enabled = d.can(s.how), .marked = true, .tip = try tipped(a, s.tip, its, keys) }).command(s.label, if (keys) its.slice() else &.{}, try press(a, go, .{ d, @as(W.ResumeHow, s.how) }));
    }
    ui.with(.{ .enabled = d.can(.skip), .marked = true, .tip = try tipped(a, skip_tip, k.skip, keys) }).command("Skip it", if (keys) k.skip.slice() else &.{}, try press(a, go, .{ d, W.ResumeHow.skip }));
    ui.with(.{ .enabled = d.can(.crash), .tip = .from(crash_tip) }).command("Let it crash", &.{}, try press(a, go, .{ d, W.ResumeHow.crash }));
    ui.with(.{ .enabled = d.any() }).command("Continue all threads", &.{}, .init(d, goAll));
}

/// `tip` with the keys that do it, unless the command says them itself.
fn tipped(a: std.mem.Allocator, tip: []const u8, keys: skry.ConstSlice(Ui.Chord), says: bool) !skry.String {
    return .from(if (says) tip else try lib_view.keys.tipped(a, tip, keys.slice()));
}

// Text

/// Its name, or else its id.
pub fn called(a: std.mem.Allocator, t: *const W.StoppedThread) []const u8 {
    const name = t.name.slice();
    return if (name.len > 0) name else units.say(a, "{d}", .{t.thread});
}

pub fn where(d: *const Debugging, a: std.mem.Allocator, address: usize) []const u8 {
    if (d.api.addresses().nameOf(address)) |name| return a.dupe(u8, name) catch "";
    return units.say(a, "{X}", .{address});
}

/// Why it stopped, like `breakpoint 1`.
pub fn why(a: std.mem.Allocator, t: *const W.StoppedThread) []const u8 {
    return switch (t.reason) {
        .breakpoint => units.say(a, "breakpoint {d}", .{t.breakpoint}),
        .step => "step",
        .crash => crash(a, t),
        _ => "",
    };
}

/// Like `access violation at 0x10`.
fn crash(a: std.mem.Allocator, t: *const W.StoppedThread) []const u8 {
    const what = switch (t.code) {
        0xC0000005 => "access violation",
        0xC0000006 => "page read failed",
        0xC000001D => "illegal instruction",
        0xC0000094 => "division by zero",
        0xC0000096 => "privileged instruction",
        0xC00000FD => "stack overflow",
        0xE06D7363 => "C++ exception",
        else => units.say(a, "0x{X:0>8}", .{t.code}),
    };
    return if (t.fault.get()) |fault| units.say(a, "{s} at 0x{X}", .{ what, fault }) else what;
}

/// A line of all that, like `Main thread stopped at Car.integrate+0x36, breakpoint 1`.
pub fn line(d: *const Debugging, a: std.mem.Allocator, t: *const W.StoppedThread) []const u8 {
    const name = t.name.slice();
    const who = if (name.len == 0) units.say(a, "Thread {d}", .{t.thread}) else if (std.mem.eql(u8, name, "Main")) "Main thread" else name;
    const at = d.where(a, ipOf(&t.cpu));
    if (t.reason == .step) return units.say(a, "{s} stopped at {s}", .{ who, at });
    return units.say(a, "{s} {s} at {s}, {s}", .{ who, if (t.reason == .crash) "crashed" else "stopped", at, why(a, t) });
}

/// Like `every 4th`.
pub fn when(a: std.mem.Allocator, b: *const W.Breakpoint) []const u8 {
    const o = &b.options;
    if (!o.on) return "off";
    const often = if (o.every <= 1) "always" else units.say(a, "every {s}", .{units.nth(a, o.every)});
    return switch (o.stop) {
        .none => "count only",
        .all => units.say(a, "{s}, stops all", .{often}),
        else => often,
    };
}

const tests = struct {
    test "why a thread stopped, and when a breakpoint does" {
        const eq = std.testing.expectEqualStrings;
        var arena: std.heap.ArenaAllocator = .init(std.testing.allocator);
        defer arena.deinit();
        const a = arena.allocator();
        var t = std.mem.zeroes(W.StoppedThread);
        t.reason, t.breakpoint = .{ .breakpoint, 3 };
        try eq("breakpoint 3", why(a, &t));
        t.reason, t.code, t.fault = .{ .crash, 0xC0000005, .from(0x10) };
        try eq("access violation at 0x10", why(a, &t));
        t.code, t.fault = .{ 0x80000003, .none };
        try eq("0x80000003", why(a, &t));
        var b: W.Breakpoint = .{ .id = 1, .address = 0, .options = .{}, .hits = 0, .plugin = .empty };
        try eq("always", when(a, &b));
        b.options.every = 4;
        try eq("every 4th", when(a, &b));
        b.options.stop = .all;
        try eq("every 4th, stops all", when(a, &b));
        b.options.on = false;
        try eq("off", when(a, &b));
    }

    test "the newest stop's picked till another is, or it goes on" {
        var d: Debugging = .init(std.testing.allocator, undefined);
        defer d.deinit();
        var all: [2]W.StoppedThread = @splat(std.mem.zeroes(W.StoppedThread));
        all[0].id, all[0].thread = .{ 1, 10 };
        all[1].id, all[1].thread = .{ 2, 20 };
        try std.testing.expectEqual(null, d.current());
        d.stopped = &all;
        try std.testing.expectEqual(20, d.current().?.thread);
        d.pick(10);
        try std.testing.expectEqual(10, d.current().?.thread);
        d.stopped = all[1..];
        try std.testing.expectEqual(20, d.current().?.thread);
    }
};

test {
    _ = tests;
}
