//! A crash's report, as text and as JSON, from what `crash` read out of the game.

const std = @import("std");
const builtin = @import("builtin");
const numbers = @import("lib_view").numbers;
pub const Size = numbers.Memory;
const shared = @import("shared_crash");

const Report = @This();

pub const Frame = struct {
    address: usize,

    /// Like `game.exe!update+0x12 main.zig:34`, or as much of that as is known.
    where: []const u8,
};

pub const Register = struct { name: []const u8, value: u64 };

pub const Line = struct { level: []const u8, scope: []const u8, message: []const u8 };

pub const Plugin = struct {
    id: []const u8,
    version: []const u8,

    /// A `Wraith.PluginState`'s name.
    state: []const u8,

    source: []const u8,
    folder: []const u8,

    /// Why it isn't running, if it should be.
    problem: ?[]const u8,

    pub fn format(p: Plugin, w: *std.Io.Writer) std.Io.Writer.Error!void {
        try w.print("{s} {s}, {s}, {s}, at {s}", .{ p.id, p.version, p.state, p.source, p.folder });
        if (p.problem) |why| try w.print(": {s}", .{why});
    }
};

pub const Fact = struct { group: []const u8, name: []const u8, value: []const u8 };

/// The game's addresses by what has them, in bytes.
pub const Memory = struct {
    /// In RAM now.
    working_set: u64 = 0,

    /// What Windows holds for it, in RAM or not.
    committed: u64 = 0,

    images: u64 = 0,
    mapped: u64 = 0,
    private: u64 = 0,
    reserved: u64 = 0,
    free: u64 = 0,

    /// The most it could still allocate at once.
    largest_free: u64 = 0,

    pub const Row = struct { name: []const u8, bytes: u64 };

    pub fn rows(m: *const Memory) [8]Row {
        return .{
            .{ .name = "In RAM", .bytes = m.working_set },
            .{ .name = "Committed", .bytes = m.committed },
            .{ .name = "Exe and DLLs", .bytes = m.images },
            .{ .name = "Mapped files", .bytes = m.mapped },
            .{ .name = "Private", .bytes = m.private },
            .{ .name = "Reserved", .bytes = m.reserved },
            .{ .name = "Free", .bytes = m.free },
            .{ .name = "Largest free piece", .bytes = m.largest_free },
        };
    }
};

/// One of Wraith's, or of the plugin `owner`.
pub const Heap = struct {
    /// Empty for Wraith's.
    owner: []const u8,

    name: []const u8,
    live: u64,
    peak: u64,

    /// How many allocations it has.
    count: u64,

    pub fn format(h: Heap, w: *std.Io.Writer) std.Io.Writer.Error!void {
        try w.print("{s}, {s}: {f}, {f}, {d}", .{ if (h.owner.len == 0) "Wraith" else h.owner, if (h.name.len == 0) "main" else h.name, Size{ .bytes = h.live }, Size{ .bytes = h.peak }, h.count });
    }
};

pub const Module = struct {
    name: []const u8,
    address: usize,
    size: usize,
    version: ?[]const u8,
    path: []const u8,

    pub fn format(m: Module, w: *std.Io.Writer) std.Io.Writer.Error!void {
        try w.print("0x{x:0>[3]}  {f}  {s}", .{ m.address, Size{ .bytes = m.size }, m.name, @sizeOf(usize) * 2 });
        if (m.version) |v| try w.print(" {s}", .{v});
        try w.print("  {s}", .{m.path});
    }
};

pub const Files = struct {
    report: []const u8,
    json: []const u8,

    /// Null if it couldn't be written.
    dump: ?[]const u8,
};

version: []const u8,
exe: []const u8,
pid: u32,
thread: u32,

/// The panic message, if it was one of ours.
panic: ?[]const u8 = null,

what: shared.What,
ip: Frame,
registers: []const Register,

/// Likely return addresses, newest first.
stack: []const Frame,

/// The last of Wraith's, oldest first.
log: []const Line,

/// How long Wraith had been in the game.
up_ms: u64 = 0,

plugins: []const Plugin = &.{},

/// What the Environment page says, but what's here besides.
environment: []const Fact = &.{},

memory: Memory = .{},

/// The biggest first.
heaps: []const Heap = &.{},

/// By address.
modules: []const Module = &.{},

/// The player's, by name, for the window it's shown in. It isn't written.
theme: []const u8 = "",

files: Files,

pub const arch = if (builtin.cpu.arch == .x86) "x86" else "x64";

/// One line, like `access violation reading 0x10 in game.exe+0x1234`.
pub fn writeSummary(r: *const Report, w: *std.Io.Writer) !void {
    if (r.panic) |message| return w.print("Wraith panicked: {s}", .{message});
    try w.print("{f} in {s}", .{ r.what, r.ip.where });
}

pub fn writeText(r: *const Report, w: *std.Io.Writer) !void {
    try w.writeAll("Wraith crash report\r\n\r\n");
    try w.print("Game: {s} (pid {d}, {s})\r\n", .{ r.exe, r.pid, arch });
    try w.print("Wraith: {s}\r\n", .{r.version});
    if (r.panic) |message| try w.print("Panic: {s}\r\n", .{message});
    try w.print("What: {f} in {s}\r\n", .{ r.what, r.ip.where });
    try w.print("Code: 0x{X:0>8}{s}\r\n", .{ r.what.code, if (r.what.continuable) "" else ", can't continue" });
    try w.print("Thread: {d}\r\n", .{r.thread});
    if (r.up_ms > 0) try w.print("Up for: {f}\r\n", .{numbers.Up{ .ms = r.up_ms }});

    try w.writeAll("\r\nRegisters\r\n");
    for (r.registers) |x| try w.print("  {s: <6} 0x{x:0>[2]}\r\n", .{ x.name, x.value, @sizeOf(usize) * 2 });

    try w.writeAll("\r\nOn the stack (likely return addresses, newest first)\r\n");
    for (r.stack) |f| try w.print("  {s}\r\n", .{f.where});
    if (r.stack.len == 0) try w.writeAll("  (nothing found)\r\n");

    if (r.log.len > 0) {
        try w.writeAll("\r\nWraith's log\r\n");
        for (r.log) |l| try w.print("  {s: <5} ({s}) {s}\r\n", .{ l.level, l.scope, l.message });
    }
    if (r.plugins.len > 0) {
        try w.writeAll("\r\nPlugins\r\n");
        for (r.plugins) |*x| try w.print("  {f}\r\n", .{x});
    }
    var group: []const u8 = "";
    for (r.environment) |f| {
        if (!std.mem.eql(u8, group, f.group)) try w.print("\r\n{s}\r\n", .{f.group});
        group = f.group;
        try w.print("  {s}: {s}\r\n", .{ f.name, f.value });
    }
    try w.writeAll("\r\nMemory\r\n");
    for (r.memory.rows()) |x| try w.print("  {s: <18} {f}\r\n", .{ x.name, Size{ .bytes = x.bytes } });
    if (r.heaps.len > 0) {
        try w.writeAll("\r\nWraith's and its plugins' memory (now, at most, how many)\r\n");
        for (r.heaps) |*x| try w.print("  {f}\r\n", .{x});
    }
    if (r.modules.len > 0) {
        try w.writeAll("\r\nModules\r\n");
        for (r.modules) |*x| try w.print("  {f}\r\n", .{x});
    }
    if (r.files.dump) |d| try w.print("\r\nMinidump: {s}\r\n", .{d});
}

pub fn writeJson(r: *const Report, a: std.mem.Allocator, w: *std.Io.Writer) !void {
    var s: std.json.Stringify = .{ .writer = w, .options = .{ .whitespace = .indent_2 } };
    var summary: std.Io.Writer.Allocating = .init(a);
    defer summary.deinit();
    try r.writeSummary(&summary.writer);
    var code: [12]u8 = undefined;
    const fault: ?struct { access: []const u8, address: Hex } = if (r.what.fault) |f| .{ .access = f.access, .address = .{ .value = f.address } } else null;
    try s.beginObject();
    inline for (.{
        .{ "version", r.version },
        .{ "arch", arch },
        .{ "game", .{ .exe = r.exe, .pid = r.pid } },
        .{ "thread", r.thread },
        .{ "summary", summary.written() },
        .{ "panic", r.panic },
        .{ "exception", .{ .name = r.what.name, .code = try std.fmt.bufPrint(&code, "0x{X:0>8}", .{r.what.code}), .continuable = r.what.continuable, .fault = fault } },
        .{ "ip", .{ .address = Hex{ .value = r.ip.address }, .where = r.ip.where } },
    }) |field| {
        try s.objectField(field[0]);
        try s.write(field[1]);
    }
    try s.objectField("registers");
    try s.beginObject();
    for (r.registers) |x| {
        try s.objectField(x.name);
        try s.write(Hex{ .value = x.value });
    }
    try s.endObject();
    try s.objectField("stack");
    try s.beginArray();
    for (r.stack) |f| try s.write(.{ .address = Hex{ .value = f.address }, .where = f.where });
    try s.endArray();
    try s.objectField("log");
    try s.write(r.log);
    inline for (.{ "up_ms", "plugins", "environment", "memory", "heaps" }) |name| {
        try s.objectField(name);
        try s.write(@field(r, name));
    }
    try s.objectField("modules");
    try s.beginArray();
    for (r.modules) |m| try s.write(.{ .name = m.name, .address = Hex{ .value = m.address }, .size = m.size, .version = m.version, .path = m.path });
    try s.endArray();
    try s.objectField("files");
    try s.write(r.files);
    try s.endObject();
}

/// As a string, as JSON's numbers can't hold every 64-bit one.
const Hex = struct {
    value: u64,

    pub fn jsonStringify(h: Hex, s: anytype) !void {
        try s.print("\"0x{x}\"", .{h.value});
    }
};

pub const sample: Report = .{
    .version = "0.1.0",
    .exe = "kai.exe",
    .pid = 42,
    .thread = 7,
    .what = .{ .code = 0xC0000005, .name = "access violation", .continuable = true, .fault = .{ .access = "writing", .address = 0x10 } },
    .ip = .{ .address = 0x401000, .where = "kai.exe+0x1000" },
    .registers = &.{.{ .name = "rax", .value = 0x10 }},
    .stack = &.{.{ .address = 0x4010a0, .where = "kai.exe!main+0x20" }},
    .log = &.{.{ .level = "info", .scope = "wraith.runtime", .message = "before the crash" }},
    .up_ms = 65_000,
    .plugins = &.{.{ .id = "example.one", .version = "1.2.0", .state = "failed", .source = "from a file", .folder = "C:\\example\\one", .problem = "no code for x64" }},
    .environment = &.{ .{ .group = "Game", .name = "Name", .value = "Example" }, .{ .group = "Renderer", .name = "GPU", .value = "Example 1" } },
    .memory = .{ .free = 3 << 20, .largest_free = 2 << 20 },
    .heaps = &.{.{ .owner = "", .name = "log", .live = 2048, .peak = 4096, .count = 3 }},
    .modules = &.{.{ .name = "kai.exe", .address = 0x400000, .size = 0x20000, .version = null, .path = "C:\\example\\kai.exe" }},
    .files = .{ .report = "C:\\crashes\\kai-42-crash.txt", .json = "C:\\crashes\\kai-42-crash.json", .dump = null },
};

const tests = struct {
    const testing = std.testing;

    test writeText {
        var buf: [8192]u8 = undefined;
        var w: std.Io.Writer = .fixed(&buf);
        try sample.writeText(&w);
        for ([_][]const u8{
            "What: access violation writing 0x10 in kai.exe+0x1000\r\n",
            "Game: kai.exe (pid 42, ",
            "  kai.exe!main+0x20\r\n",
            "(wraith.runtime) before the crash",
            "Up for: 1m 5s\r\n",
            "  example.one 1.2.0, failed, from a file, at C:\\example\\one: no code for x64\r\n",
            "\r\nRenderer\r\n  GPU: Example 1\r\n",
            "Largest free piece 2.0 MB\r\n",
            "  Wraith, log: 2.0 KB, 4.0 KB, 3\r\n",
            "  0.1 MB  kai.exe  C:\\example\\kai.exe\r\n",
        }) |text| try testing.expect(std.mem.find(u8, w.buffered(), text) != null);
    }

    test writeJson {
        var r = sample;
        r.panic = "index out of bounds";
        var buf: [8192]u8 = undefined;
        var w: std.Io.Writer = .fixed(&buf);
        try r.writeJson(testing.allocator, &w);
        const parsed = try std.json.parseFromSlice(struct {
            summary: []const u8,
            exception: struct { code: []const u8, fault: struct { address: []const u8 } },
            stack: []struct { address: []const u8 },
            log: []struct { message: []const u8 },
            plugins: []struct { state: []const u8 },
            memory: struct { largest_free: u64 },
            modules: []struct { address: []const u8 },
        }, testing.allocator, w.buffered(), .{ .ignore_unknown_fields = true });
        defer parsed.deinit();
        const v = parsed.value;
        try testing.expectEqualStrings("Wraith panicked: index out of bounds", v.summary);
        try testing.expectEqualStrings("0xC0000005", v.exception.code);
        try testing.expectEqualStrings("0x10", v.exception.fault.address);
        try testing.expectEqualStrings("0x4010a0", v.stack[0].address);
        try testing.expectEqualStrings("before the crash", v.log[0].message);
        try testing.expectEqualStrings("failed", v.plugins[0].state);
        try testing.expectEqual(2 << 20, v.memory.largest_free);
        try testing.expectEqualStrings("0x400000", v.modules[0].address);
    }
};

test {
    _ = tests;
}
