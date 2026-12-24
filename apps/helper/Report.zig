//! A crash's report, as text and as JSON, from what `crash` read out of the game.

const std = @import("std");
const builtin = @import("builtin");
const shared = @import("shared_crash");

const Report = @This();

pub const Frame = struct {
    address: usize,

    /// Like `game.exe!update+0x12 main.zig:34`, or as much of that as is known.
    where: []const u8,
};

pub const Register = struct { name: []const u8, value: u64 };

pub const Line = struct { level: []const u8, scope: []const u8, message: []const u8 };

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

    try w.writeAll("\r\nRegisters\r\n");
    for (r.registers) |x| try w.print("  {s: <6} 0x{x:0>[2]}\r\n", .{ x.name, x.value, @sizeOf(usize) * 2 });

    try w.writeAll("\r\nOn the stack (likely return addresses, newest first)\r\n");
    for (r.stack) |f| try w.print("  {s}\r\n", .{f.where});
    if (r.stack.len == 0) try w.writeAll("  (nothing found)\r\n");

    if (r.log.len > 0) {
        try w.writeAll("\r\nWraith's log\r\n");
        for (r.log) |l| try w.print("  {s: <5} ({s}) {s}\r\n", .{ l.level, l.scope, l.message });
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

const testing = std.testing;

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
    .files = .{ .report = "C:\\crashes\\kai-42-crash.txt", .json = "C:\\crashes\\kai-42-crash.json", .dump = null },
};

test writeText {
    var buf: [4096]u8 = undefined;
    var w: std.Io.Writer = .fixed(&buf);
    try sample.writeText(&w);
    for ([_][]const u8{
        "What: access violation writing 0x10 in kai.exe+0x1000\r\n",
        "Game: kai.exe (pid 42, ",
        "  kai.exe!main+0x20\r\n",
        "(wraith.runtime) before the crash",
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
    }, testing.allocator, w.buffered(), .{ .ignore_unknown_fields = true });
    defer parsed.deinit();
    const v = parsed.value;
    try testing.expectEqualStrings("Wraith panicked: index out of bounds", v.summary);
    try testing.expectEqualStrings("0xC0000005", v.exception.code);
    try testing.expectEqualStrings("0x10", v.exception.fault.address);
    try testing.expectEqualStrings("0x4010a0", v.stack[0].address);
    try testing.expectEqualStrings("before the crash", v.log[0].message);
}
