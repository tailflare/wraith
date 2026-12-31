//! Runs a program's tests, or every eighth from the first with `--part=0/8`.
//! With `--alone` no other program runs any meanwhile.

const std = @import("std");
const builtin = @import("builtin");
const Io = std.Io;
const testing = std.testing;
const Results = std.zig.Server.Message.TestResults;

pub const std_options: std.Options = .{ .logFn = log };

const io = Io.Threaded.global_single_threaded.io();
var errors_logged: usize = 0;
var part: usize = 0;
var parts: usize = 1;
var alone = false;
var cache_dir: ?[]const u8 = null;

pub fn main(init: std.process.Init.Minimal) !void {
    var room: [8192]u8 = undefined;
    var fixed: std.heap.FixedBufferAllocator = .init(&room);
    var listen = false;
    for ((try init.args.toSlice(fixed.allocator()))[1..]) |arg| {
        if (std.mem.eql(u8, arg, "--listen=-")) {
            listen = true;
        } else if (std.mem.cutPrefix(u8, arg, "--seed=")) |n| {
            testing.random_seed = try std.fmt.parseUnsigned(u64, n, 0);
        } else if (std.mem.cutPrefix(u8, arg, "--part=")) |of| {
            const which, const all = std.mem.cutScalar(u8, of, '/') orelse return error.InvalidPart;
            part = try std.fmt.parseUnsigned(usize, which, 10);
            parts = try std.fmt.parseUnsigned(usize, all, 10);
            if (part >= parts) return error.InvalidPart;
        } else if (std.mem.eql(u8, arg, "--alone")) {
            alone = true;
        } else if (std.mem.cutPrefix(u8, arg, "--cache-dir=")) |dir| {
            cache_dir = try fixed.allocator().dupe(u8, dir);
        } else {
            std.debug.panic("unknown argument {s}", .{arg});
        }
    }
    endWithUs();
    if (listen) try serve(init) else runAll(init);
}

/// What tests start ends with this process, even when it crashes. Zig waits for those to say what happened.
fn endWithUs() void {
    if (builtin.os.tag != .windows) return;
    const win = struct {
        extern "kernel32" fn CreateJobObjectW(attributes: ?*anyopaque, name: ?[*:0]const u16) callconv(.winapi) ?*anyopaque;
        extern "kernel32" fn SetInformationJobObject(job: *anyopaque, class: u32, information: *const anyopaque, size: u32) callconv(.winapi) i32;
        extern "kernel32" fn AssignProcessToJobObject(job: *anyopaque, process: *anyopaque) callconv(.winapi) i32;
        extern "kernel32" fn GetCurrentProcess() callconv(.winapi) *anyopaque;

        const Limits = extern struct {
            times: [2]i64 = @splat(0),
            flags: u32,
            sets: [2]usize = @splat(0),
            active: u32 = 0,
            affinity: usize = 0,
            priority: u32 = 0,
            scheduling: u32 = 0,
            io: [6]u64 = @splat(0),
            memory: [4]usize = @splat(0),
        };
    };
    const kill_on_close = 0x2000;
    const extended_limits = 9;
    // Closed with the process
    const job = win.CreateJobObjectW(null, null) orelse return;
    const limits: win.Limits = .{ .flags = kill_on_close };
    if (win.SetInformationJobObject(job, extended_limits, &limits, @sizeOf(win.Limits)) == 0) return;
    _ = win.AssignProcessToJobObject(job, win.GetCurrentProcess());
}

/// How many of the program's tests are in this part.
fn count() usize {
    const all = builtin.test_functions.len;
    return if (all <= part) 0 else (all - part - 1) / parts + 1;
}

fn testAt(i: usize) std.builtin.TestFn {
    return builtin.test_functions[part + i * parts];
}

/// Runs what the build asks for, by its place in this part.
fn serve(init: std.process.Init.Minimal) !void {
    var in_room: [4096]u8 = undefined;
    var out_room: [4096]u8 = undefined;
    var in: Io.File.Reader = .initStreaming(.stdin(), io, &in_room);
    var out: Io.File.Writer = .initStreaming(.stdout(), io, &out_room);
    var server: std.zig.Server = .{ .in = &in.interface, .out = &out.interface };
    try server.serveStringMessage(.zig_version, builtin.zig_version_string);
    var turn: ?Io.File = null;
    while (true) switch ((try server.receiveMessage()).tag) {
        .exit => std.process.exit(0),
        .query_test_metadata => {
            const a = std.heap.page_allocator;
            var text: std.ArrayList(u8) = .empty;
            defer text.deinit(a);
            // 0 is for no name
            try text.append(a, 0);
            const names = try a.alloc(u32, count());
            defer a.free(names);
            const panics = try a.alloc(u32, count());
            defer a.free(panics);
            @memset(panics, 0);
            for (names, 0..) |*name, i| {
                name.* = @intCast(text.items.len);
                try text.appendSlice(a, testAt(i).name);
                try text.append(a, 0);
            }
            try server.serveTestMetadata(.{ .names = names, .expected_panic_msgs = panics, .string_bytes = text.items });
        },
        .run_test => {
            const index = try server.receiveBody_u32();
            try server.serveStringMessage(.test_started, &.{});
            if (turn == null) turn = try takeTurn(&server);
            const said = run(init, testAt(index));
            try server.serveTestResults(.{ .index = index, .flags = .{
                .status = said.status,
                .fuzz = false,
                .log_err_count = std.math.lossyCast(@FieldType(Results.Flags, "log_err_count"), errors_logged),
                .leak_count = std.math.lossyCast(@FieldType(Results.Flags, "leak_count"), said.leaks),
            } });
        },
        else => |tag| std.debug.panic("unknown message {d}", .{@backingInt(tag)}),
    };
}

/// Waits till this can run beside what's running. Its turn ends with the process.
/// Each `test_started` starts `--test-timeout` over, so the wait isn't counted.
fn takeTurn(server: *std.zig.Server) !Io.File {
    var room: [Io.Dir.max_path_bytes]u8 = undefined;
    const path = try std.fmt.bufPrint(&room, "{s}/tests.lock", .{cache_dir orelse return error.NoCacheDir});
    while (true) {
        return Io.Dir.cwd().createFile(io, path, .{ .truncate = false, .lock = if (alone) .exclusive else .shared, .lock_nonblocking = true }) catch |err| {
            if (err != error.WouldBlock) return err;
            try io.sleep(.fromMilliseconds(100), .awake);
            try server.serveStringMessage(.test_started, &.{});
            continue;
        };
    }
}

/// For a program started by hand.
fn runAll(init: std.process.Init.Minimal) void {
    var failed: usize = 0;
    for (0..count()) |i| {
        const t = testAt(i);
        std.debug.print("{d}/{d} {s}...", .{ i + 1, count(), t.name });
        const said = run(init, t);
        std.debug.print("{t}{s}\n", .{ said.status, if (said.leaks != 0) ", leaked" else "" });
        if (said.status == .fail or said.leaks != 0 or errors_logged != 0) failed += 1;
    }
    std.debug.print("{d} of {d} failed\n", .{ failed, count() });
    if (failed != 0) std.process.exit(1);
}

fn run(init: std.process.Init.Minimal, t: std.builtin.TestFn) struct { status: Results.Status, leaks: usize } {
    testing.environ = init.environ;
    testing.allocator_instance = .init(std.heap.page_allocator, .{ .canary = 0xc3a701ba, .check_write_after_free = true });
    testing.io_instance = .init(testing.allocator, .{ .argv0 = .init(init.args), .environ = init.environ });
    errors_logged = 0;
    const status: Results.Status = if (t.func()) |_| .pass else |err| switch (err) {
        error.SkipZigTest => .skip,
        else => failed: {
            if (@errorReturnTrace()) |trace| std.debug.dumpErrorReturnTrace(trace);
            break :failed .fail;
        },
    };
    testing.io_instance.deinit();
    return .{ .status = status, .leaks = testing.allocator_instance.deinit() };
}

fn log(comptime level: std.log.Level, comptime scope: @EnumLiteral(), comptime format: []const u8, args: anytype) void {
    if (level == .err) errors_logged +|= 1;
    if (@backingInt(level) <= @backingInt(testing.log_level)) std.debug.print("[" ++ @tagName(scope) ++ "] (" ++ @tagName(level) ++ "): " ++ format ++ "\n", args);
}
