//! Named pipes, `\\.\pipe\<name>`, for this user on this machine only. Overlapped, so one thread can read while another writes.

const std = @import("std");
const sys = @import("sys.zig");
const user = @import("user.zig");
const lib_atomic = @import("lib_atomic");
const Console = sys.Win32.System.Console;
const F = sys.Win32.Foundation;
const FileSystem = sys.Win32.Storage.FileSystem;
const IO = sys.Win32.System.IO;
const Pipes = sys.Win32.System.Pipes;
const Threading = sys.Win32.System.Threading;
const Security = sys.Win32.Security;
const Flags = FileSystem.FILE_FLAGS_AND_ATTRIBUTES;

const Allocator = std.mem.Allocator;

pub const Error = error{ Closed, Unexpected };

/// Each way's buffer. Larger messages still go, a buffer at a time.
const buffer_size = 64 * 1024;

const prefix = "\\\\.\\pipe\\";

fn event() error{Unexpected}!F.HANDLE {
    const h = Threading.CreateEventW(null, sys.of(true), sys.of(false), null);
    return if (sys.isNull(h)) error.Unexpected else h;
}

fn closed(e: F.WIN32_ERROR) bool {
    return switch (e) {
        .ERROR_BROKEN_PIPE, .ERROR_NO_DATA, .ERROR_PIPE_NOT_CONNECTED, .ERROR_OPERATION_ABORTED => true,
        else => false,
    };
}

/// One end of a connection.
pub const Connection = struct {
    handle: F.HANDLE,
    read_event: F.HANDLE,
    write_event: F.HANDLE,

    /// Set by `shutdown`, waking whatever's waiting.
    shut_event: F.HANDLE,

    fn init(handle: F.HANDLE) error{Unexpected}!Connection {
        const r = try event();
        errdefer _ = F.CloseHandle(r);
        const w = try event();
        errdefer _ = F.CloseHandle(w);
        return .{ .handle = handle, .read_event = r, .write_event = w, .shut_event = try event() };
    }

    /// This process's stdin and stdout, when started by `process.spawn` with an `End`. Detaches them from the process, so prints don't end up in the pipe.
    pub fn ofStdio() error{ NotAPipe, Unexpected }!Connection {
        const h = Console.GetStdHandle(.STD_INPUT_HANDLE);
        if (sys.isNull(h) or h != Console.GetStdHandle(.STD_OUTPUT_HANDLE) or FileSystem.GetFileType(h) != .FILE_TYPE_PIPE) return error.NotAPipe;
        for ([_]Console.STD_HANDLE{ .STD_INPUT_HANDLE, .STD_OUTPUT_HANDLE }) |std_handle| _ = Console.SetStdHandle(std_handle, sys.none(F.HANDLE));
        return .init(h);
    }

    /// Some bytes, at most `buf.len`. Closed once the other end's gone or it's shut down.
    pub fn read(c: *Connection, buf: []u8) Error!usize {
        var ov: IO.OVERLAPPED = .{ .hEvent = c.read_event };
        const started = sys.ok(FileSystem.ReadFile(c.handle, @ptrCast(buf.ptr), @intCast(@min(buf.len, buffer_size)), null, &ov));
        const n = try c.finish(&ov, started);
        if (n == 0) return error.Closed;
        return n;
    }

    pub fn writeAll(c: *Connection, bytes: []const u8) Error!void {
        var rest = bytes;
        while (rest.len > 0) {
            var ov: IO.OVERLAPPED = .{ .hEvent = c.write_event };
            const started = sys.ok(FileSystem.WriteFile(c.handle, @ptrCast(@constCast(rest.ptr)), @intCast(@min(rest.len, buffer_size)), null, &ov));
            const n = try c.finish(&ov, started);
            if (n == 0) return error.Closed;
            rest = rest[n..];
        }
    }

    /// Waits for an operation, or gives up on it once shut down.
    fn finish(c: *Connection, ov: *IO.OVERLAPPED, started: bool) Error!usize {
        if (!started) {
            const e = F.GetLastError();
            if (closed(e)) return error.Closed;
            if (e != .ERROR_IO_PENDING) return error.Unexpected;
        }
        var handles = [_]F.HANDLE{ ov.hEvent, c.shut_event };
        if (Threading.WaitForMultipleObjects(2, &handles[0], sys.of(false), Threading.INFINITE) != .WAIT_OBJECT_0) {
            _ = IO.CancelIoEx(c.handle, ov);
        }
        var n: u32 = 0;
        if (!sys.ok(IO.GetOverlappedResult(c.handle, ov, &n, sys.of(true)))) {
            return if (closed(F.GetLastError())) error.Closed else error.Unexpected;
        }
        return n;
    }

    /// Cancels a read or write on another thread. It and later ones fail with `Closed`. Any thread.
    pub fn shutdown(c: *Connection) void {
        _ = Threading.SetEvent(c.shut_event);
    }

    /// Once nothing's using it.
    pub fn deinit(c: *Connection) void {
        _ = F.CloseHandle(c.handle);
        _ = F.CloseHandle(c.read_event);
        _ = F.CloseHandle(c.write_event);
        _ = F.CloseHandle(c.shut_event);
    }

    /// The process serving it.
    pub fn serverPid(c: *Connection) ?u32 {
        var pid: u32 = 0;
        return if (sys.ok(Pipes.GetNamedPipeServerProcessId(c.handle, &pid))) pid else null;
    }

    /// The process that connected.
    pub fn clientPid(c: *Connection) ?u32 {
        var pid: u32 = 0;
        return if (sys.ok(Pipes.GetNamedPipeClientProcessId(c.handle, &pid))) pid else null;
    }
};

/// `name` in full, as UTF-16.
fn fullName(gpa: Allocator, name: []const u8) error{ OutOfMemory, Unexpected }![:0]u16 {
    const full = try std.mem.concat(gpa, u8, &.{ prefix, name });
    defer gpa.free(full);
    return std.unicode.utf8ToUtf16LeAllocZ(gpa, full) catch |err| switch (err) {
        error.OutOfMemory => error.OutOfMemory,
        error.InvalidUtf8 => error.Unexpected,
    };
}

/// What a process can be started with as its stdin and stdout. Closed once it has been.
pub const End = struct {
    handle: F.HANDLE,

    pub fn close(e: End) void {
        _ = F.CloseHandle(e.handle);
    }
};

pub const Pair = struct { ours: Connection, theirs: End };

var pairs: lib_atomic.Value(u32) = .init(0);

/// Both ends of a new pipe, one of them for another process.
pub fn pair(gpa: Allocator) error{ OutOfMemory, Unexpected }!Pair {
    var buf: [64]u8 = undefined;
    const name = std.fmt.bufPrint(&buf, "pair-{d}-{d}", .{ Threading.GetCurrentProcessId(), pairs.fetchAdd(1, .monotonic) }) catch unreachable;
    var server = Server.init(gpa, name, .{ .first = true }) catch |err| return if (err == error.OutOfMemory) error.OutOfMemory else error.Unexpected;
    defer server.deinit();
    const theirs: End = .{ .handle = opened(gpa, name, 0) catch |err| return if (err == error.OutOfMemory) error.OutOfMemory else error.Unexpected };
    errdefer theirs.close();
    return .{ .ours = server.accept(0) catch return error.Unexpected, .theirs = theirs };
}

const ConnectError = error{ OutOfMemory, NotFound, TimedOut, AccessDenied, Unexpected };

/// Connects to `name`, waiting up to `timeout_ms` if every instance is busy.
pub fn connect(gpa: Allocator, name: []const u8, timeout_ms: u32) ConnectError!Connection {
    const h = try opened(gpa, name, timeout_ms);
    errdefer _ = F.CloseHandle(h);
    return .init(h);
}

fn opened(gpa: Allocator, name: []const u8, timeout_ms: u32) ConnectError!F.HANDLE {
    const name_w = try fullName(gpa, name);
    defer gpa.free(name_w);
    const access: F.GENERIC_ACCESS_RIGHTS = .{ .GENERIC_READ = true, .GENERIC_WRITE = true };
    // Identification only: the server can tell who we are, not act as us
    const flags = Flags.SECURITY_SQOS_PRESENT.with(Flags.SECURITY_IDENTIFICATION).with(.{ .FILE_FLAG_OVERLAPPED = true });
    while (true) {
        const h = FileSystem.CreateFileW(name_w, @bitCast(access), .{}, null, .OPEN_EXISTING, flags, sys.none(F.HANDLE));
        if (h != F.INVALID_HANDLE_VALUE) return h;
        switch (F.GetLastError()) {
            .ERROR_FILE_NOT_FOUND => return error.NotFound,
            .ERROR_ACCESS_DENIED => return error.AccessDenied,
            .ERROR_PIPE_BUSY => if (!sys.ok(Pipes.WaitNamedPipeW(name_w, timeout_ms))) return switch (F.GetLastError()) {
                .ERROR_FILE_NOT_FOUND => error.NotFound,
                else => error.TimedOut,
            },
            else => return error.Unexpected,
        }
    }
}

/// The names of pipes served now that start with `start`, without `\\.\pipe\`. Freed by the caller.
pub fn list(gpa: Allocator, start: []const u8) error{ OutOfMemory, Unexpected }![][]u8 {
    var found: std.ArrayList([]u8) = .empty;
    errdefer {
        for (found.items) |n| gpa.free(n);
        found.deinit(gpa);
    }
    var data: FileSystem.WIN32_FIND_DATAW = .{};
    const find = FileSystem.FindFirstFileW(std.unicode.utf8ToUtf16LeStringLiteral(prefix ++ "*"), &data);
    if (find == F.INVALID_HANDLE_VALUE) return found.toOwnedSlice(gpa);
    defer _ = FileSystem.FindClose(find);
    while (true) {
        const name = std.unicode.utf16LeToUtf8Alloc(gpa, std.mem.sliceTo(&data.cFileName, 0)) catch |err| switch (err) {
            error.OutOfMemory => return error.OutOfMemory,
            else => null,
        };
        if (name) |n| {
            if (std.mem.startsWith(u8, n, start)) try found.append(gpa, n) else gpa.free(n);
        }
        if (!sys.ok(FileSystem.FindNextFileW(find, &data))) break;
    }
    return found.toOwnedSlice(gpa);
}

pub const ServerOptions = struct {
    /// Fails with `Taken` if anyone serves the name already, making it a lock.
    first: bool = false,
};

/// Accepts any number of clients, one `accept` at a time. Don't move it after calling `accept`.
pub const Server = struct {
    gpa: Allocator,
    name_w: [:0]u16,

    /// This user only.
    descriptor: Security.PSECURITY_DESCRIPTOR,

    /// The instance waiting for the next client.
    instance: ?F.HANDLE,

    ov: IO.OVERLAPPED = .{},
    connect_event: F.HANDLE,
    stop_event: F.HANDLE,

    /// A connect is under way on `instance`.
    waiting: bool = false,

    pub fn init(gpa: Allocator, name: []const u8, options: ServerOptions) error{ Taken, OutOfMemory, Unexpected }!Server {
        const name_w = try fullName(gpa, name);
        errdefer gpa.free(name_w);
        const descriptor = try userOnly(gpa);
        errdefer _ = F.LocalFree(@fromBackingInt(@backingInt(descriptor)));
        const connect_event = try event();
        errdefer _ = F.CloseHandle(connect_event);
        const stop_event = try event();
        errdefer _ = F.CloseHandle(stop_event);
        var s: Server = .{ .gpa = gpa, .name_w = name_w, .descriptor = descriptor, .instance = null, .connect_event = connect_event, .stop_event = stop_event };
        s.instance = try s.newInstance(options.first);
        return s;
    }

    fn newInstance(s: *Server, first: bool) error{ Taken, Unexpected }!F.HANDLE {
        var attrs: Security.SECURITY_ATTRIBUTES = .{ .nLength = @sizeOf(Security.SECURITY_ATTRIBUTES), .lpSecurityDescriptor = @ptrFromInt(@as(usize, @bitCast(@backingInt(s.descriptor)))) };
        var open = Flags.PIPE_ACCESS_DUPLEX.with(.{ .FILE_FLAG_OVERLAPPED = true });
        if (first) open = open.with(Flags.FILE_FLAG_FIRST_PIPE_INSTANCE);
        // Bytes and blocking are both 0
        const h = Pipes.CreateNamedPipeW(s.name_w, open, .{ .PIPE_REJECT_REMOTE_CLIENTS = true }, Pipes.PIPE_UNLIMITED_INSTANCES, buffer_size, buffer_size, 0, &attrs);
        if (h != F.INVALID_HANDLE_VALUE) return h;
        return if (F.GetLastError() == .ERROR_ACCESS_DENIED) error.Taken else error.Unexpected;
    }

    /// The next client, waiting up to `timeout_ms`, or forever if null.
    pub fn accept(s: *Server, timeout_ms: ?u32) error{ Stopped, TimedOut, Unexpected }!Connection {
        const inst = s.instance orelse return error.Unexpected;
        if (!s.waiting) {
            s.ov = .{ .hEvent = s.connect_event };
            if (!sys.ok(Pipes.ConnectNamedPipe(inst, &s.ov))) switch (F.GetLastError()) {
                .ERROR_IO_PENDING => s.waiting = true,
                // Came before we asked, or came and went, which reads as closed
                .ERROR_PIPE_CONNECTED, .ERROR_NO_DATA => {},
                else => return error.Unexpected,
            };
        }
        if (s.waiting) {
            var handles = [_]F.HANDLE{ s.connect_event, s.stop_event };
            const got = Threading.WaitForMultipleObjects(2, &handles[0], sys.of(false), timeout_ms orelse Threading.INFINITE);
            switch (@backingInt(got)) {
                0 => {},
                1 => return error.Stopped,
                @backingInt(F.WAIT_EVENT.WAIT_TIMEOUT) => return error.TimedOut,
                else => return error.Unexpected,
            }
            s.waiting = false;
            var n: u32 = 0;
            _ = IO.GetOverlappedResult(inst, &s.ov, &n, sys.of(false));
        }
        // The next client gets a new instance
        s.instance = s.newInstance(false) catch null;
        return Connection.init(inst) catch |err| {
            _ = F.CloseHandle(inst);
            return err;
        };
    }

    /// Cancels `accept`. It and later ones fail with `Stopped`. Any thread.
    pub fn stop(s: *Server) void {
        _ = Threading.SetEvent(s.stop_event);
    }

    /// Frees the name for the next server.
    pub fn deinit(s: *Server) void {
        if (s.instance) |inst| {
            if (s.waiting) {
                _ = IO.CancelIoEx(inst, &s.ov);
                var n: u32 = 0;
                _ = IO.GetOverlappedResult(inst, &s.ov, &n, sys.of(true));
            }
            _ = F.CloseHandle(inst);
        }
        _ = F.CloseHandle(s.connect_event);
        _ = F.CloseHandle(s.stop_event);
        _ = F.LocalFree(@fromBackingInt(@backingInt(s.descriptor)));
        s.gpa.free(s.name_w);
    }
};

/// A descriptor that only gives this user access. Free it with `LocalFree`.
fn userOnly(gpa: Allocator) error{ OutOfMemory, Unexpected }!Security.PSECURITY_DESCRIPTOR {
    const sid = try user.sidAlloc(gpa);
    defer gpa.free(sid);
    const sddl = try std.fmt.allocPrint(gpa, "D:P(A;;GA;;;{s})", .{sid});
    defer gpa.free(sddl);
    const sddl_w = std.unicode.utf8ToUtf16LeAllocZ(gpa, sddl) catch return error.OutOfMemory;
    defer gpa.free(sddl_w);
    var out: Security.PSECURITY_DESCRIPTOR = @fromBackingInt(0);
    if (!sys.ok(Security.Authorization.ConvertStringSecurityDescriptorToSecurityDescriptorW(sddl_w, Security.Authorization.SDDL_REVISION_1, &out, null))) return error.Unexpected;
    return out;
}

const testing = std.testing;

/// A name no other test or process uses.
fn testName(buf: []u8, comptime what: []const u8) []const u8 {
    return std.fmt.bufPrint(buf, "lib-os-test-{d}-" ++ what, .{Threading.GetCurrentProcessId()}) catch unreachable;
}

test "a client and server talk both ways" {
    const a = testing.allocator;
    var buf: [64]u8 = undefined;
    const name = testName(&buf, "talk");
    var server: Server = try .init(a, name, .{ .first = true });
    defer server.deinit();

    var client = try connect(a, name, 1000);
    defer client.deinit();
    var conn = try server.accept(1000);
    defer conn.deinit();

    try client.writeAll("hi");
    var got: [8]u8 = undefined;
    try testing.expectEqualStrings("hi", got[0..try conn.read(&got)]);
    try conn.writeAll("yo");
    try testing.expectEqualStrings("yo", got[0..try client.read(&got)]);

    const me = Threading.GetCurrentProcessId();
    try testing.expectEqual(me, client.serverPid());
    try testing.expectEqual(me, conn.clientPid());

    // A second client gets its own instance
    var other = try connect(a, name, 1000);
    defer other.deinit();
    var other_conn = try server.accept(1000);
    defer other_conn.deinit();
    try other.writeAll("2");
    try testing.expectEqualStrings("2", got[0..try other_conn.read(&got)]);

    // Gone reads as closed
    client.shutdown();
    client.deinit();
    client = try connect(a, name, 1000);
    try testing.expectError(error.Closed, conn.read(&got));
}

test "a pair talks both ways, and closes with its other end" {
    var both = try pair(testing.allocator);
    defer both.ours.deinit();
    var theirs: Connection = try .init(both.theirs.handle);
    try theirs.writeAll("hi");
    var got: [8]u8 = undefined;
    try testing.expectEqualStrings("hi", got[0..try both.ours.read(&got)]);
    try both.ours.writeAll("yo");
    try testing.expectEqualStrings("yo", got[0..try theirs.read(&got)]);
    theirs.deinit();
    try testing.expectError(error.Closed, both.ours.read(&got));
}

test "listing pipes" {
    var buf: [64]u8 = undefined;
    const name = testName(&buf, "listed");
    var server: Server = try .init(testing.allocator, name, .{});
    defer server.deinit();
    const names = try list(testing.allocator, name[0 .. name.len - 1]);
    defer {
        for (names) |n| testing.allocator.free(n);
        testing.allocator.free(names);
    }
    try testing.expectEqual(1, names.len);
    try testing.expectEqualStrings(name, names[0]);
}

test "the first server of a name holds it" {
    var buf: [64]u8 = undefined;
    const name = testName(&buf, "first");
    var server: Server = try .init(testing.allocator, name, .{ .first = true });
    try testing.expectError(error.Taken, Server.init(testing.allocator, name, .{ .first = true }));
    server.deinit();
    var again: Server = try .init(testing.allocator, name, .{ .first = true });
    again.deinit();
}

test "nobody serving, waiting and stopping" {
    var buf: [64]u8 = undefined;
    const name = testName(&buf, "nobody");
    try testing.expectError(error.NotFound, connect(testing.allocator, name, 100));

    var server: Server = try .init(testing.allocator, name, .{});
    defer server.deinit();
    try testing.expectError(error.TimedOut, server.accept(10));
    server.stop();
    try testing.expectError(error.Stopped, server.accept(null));
}

test "shutting down wakes a read in another thread" {
    var buf: [64]u8 = undefined;
    const name = testName(&buf, "shutdown");
    var server: Server = try .init(testing.allocator, name, .{});
    defer server.deinit();
    var client = try connect(testing.allocator, name, 1000);
    defer client.deinit();
    var conn = try server.accept(1000);
    defer conn.deinit();

    const Reader = struct {
        fn run(c: *Connection, result: *?Error!usize) void {
            var got: [8]u8 = undefined;
            result.* = c.read(&got);
        }
    };
    var result: ?Error!usize = null;
    const t = try std.Thread.spawn(.{}, Reader.run, .{ &client, &result });
    // Writing while it reads, which a pipe without overlapped I/O would block
    try client.writeAll("x");
    var got: [8]u8 = undefined;
    _ = try conn.read(&got);
    client.shutdown();
    t.join();
    try testing.expectError(error.Closed, result.?);
}
