//! Changes in any number of folders and below them, told through one completion port. One thread waits, any adds and removes.

const std = @import("std");
const sys = @import("sys.zig");
const sync = @import("sync.zig");
const F = sys.Win32.Foundation;
const FileSystem = sys.Win32.Storage.FileSystem;
const IO = sys.Win32.System.IO;
const Threading = sys.Win32.System.Threading;

const Allocator = std.mem.Allocator;

const Watch = @This();

gpa: Allocator,
port: F.HANDLE,

/// Over `folders` and `next`.
lock: sync.Mutex = .{},
folders: std.ArrayList(*Folder) = .empty,
next: u64 = 1,

const Folder = struct {
    key: u64,
    handle: F.HANDLE,
    ov: IO.OVERLAPPED = .{},
    buffer: [16 * 1024]u8 align(@alignOf(u32)) = undefined,

    /// Removed. Freed once its read is cancelled.
    gone: bool = false,
};

pub const Error = error{ OutOfMemory, Unwatchable };

pub const Event = union(enum) {
    /// Something in the folder with this key changed.
    changed: u64,

    /// The folder with this key can't be watched, like when it's deleted. It's removed.
    lost: u64,

    /// `stop` was called.
    stopped,

    timeout,
};

pub fn init(gpa: Allocator) Error!Watch {
    const port = IO.CreateIoCompletionPort(F.INVALID_HANDLE_VALUE, sys.none(F.HANDLE), 0, 1);
    if (sys.isNull(port)) return error.Unwatchable;
    return .{ .gpa = gpa, .port = port };
}

/// Once nothing waits.
pub fn deinit(w: *Watch) void {
    var pending: usize = 0;
    for (w.folders.items) |f| {
        if (!f.gone) _ = IO.CancelIoEx(f.handle, &f.ov);
        f.gone = true;
        pending += 1;
    }
    // Each cancelled read still completes, after which its buffer is free
    while (pending > 0) : (pending -= 1) {
        var bytes: u32 = 0;
        var key: usize = 0;
        var ov: ?*IO.OVERLAPPED = null;
        _ = IO.GetQueuedCompletionStatus(w.port, &bytes, &key, @ptrCast(&ov), Threading.INFINITE);
        if (key == 0) {
            pending += 1;
            continue;
        }
        w.free(@ptrFromInt(key));
    }
    w.folders.deinit(w.gpa);
    _ = F.CloseHandle(w.port);
}

/// Watches `path` and below it. Returns its key.
pub fn add(w: *Watch, path: []const u8) Error!u64 {
    const wide = try sys.wide(w.gpa, path) orelse return error.Unwatchable;
    defer w.gpa.free(wide);
    const list_directory: u32 = 1;
    const handle = FileSystem.CreateFileW(wide, list_directory, .{ .FILE_SHARE_READ = true, .FILE_SHARE_WRITE = true, .FILE_SHARE_DELETE = true }, null, .OPEN_EXISTING, .{ .FILE_FLAG_BACKUP_SEMANTICS = true, .FILE_FLAG_OVERLAPPED = true }, sys.none(F.HANDLE));
    if (handle == F.INVALID_HANDLE_VALUE) return error.Unwatchable;
    const f = w.gpa.create(Folder) catch {
        _ = F.CloseHandle(handle);
        return error.OutOfMemory;
    };
    f.* = .{ .key = 0, .handle = handle };
    if (sys.isNull(IO.CreateIoCompletionPort(handle, w.port, @intFromPtr(f), 0)) or !arm(f)) {
        _ = F.CloseHandle(handle);
        w.gpa.destroy(f);
        return error.Unwatchable;
    }
    w.lock.lock();
    defer w.lock.unlock();
    f.key = w.next;
    w.next += 1;
    w.folders.append(w.gpa, f) catch {
        // It's freed as its cancelled read completes
        f.gone = true;
        _ = IO.CancelIoEx(handle, &f.ov);
        return error.OutOfMemory;
    };
    return f.key;
}

/// Stops watching the folder with `key`.
pub fn remove(w: *Watch, key: u64) void {
    w.lock.lock();
    defer w.lock.unlock();
    for (w.folders.items) |f| if (f.key == key and !f.gone) {
        f.gone = true;
        _ = IO.CancelIoEx(f.handle, &f.ov);
    };
}

/// Wakes `wait`. Any thread.
pub fn stop(w: *Watch) void {
    _ = IO.PostQueuedCompletionStatus(w.port, 0, 0, null);
}

/// Waits up to `ms`, or until something happens with null.
pub fn wait(w: *Watch, ms: ?u32) Event {
    while (true) {
        var bytes: u32 = 0;
        var key: usize = 0;
        var ov: ?*IO.OVERLAPPED = null;
        const got = sys.ok(IO.GetQueuedCompletionStatus(w.port, &bytes, &key, @ptrCast(&ov), ms orelse Threading.INFINITE));
        if (ov == null) return if (got and key == 0) .stopped else .timeout;
        const f: *Folder = @ptrFromInt(key);
        w.lock.lock();
        defer w.lock.unlock();
        if (f.gone) {
            w.drop(f);
            continue;
        }
        // An empty buffer means too much changed to list, which is still a change
        if (got and arm(f)) return .{ .changed = f.key };
        const lost = f.key;
        f.gone = true;
        // A read still pending completes later, else it's freed now
        if (!got or !sys.ok(IO.CancelIoEx(f.handle, &f.ov))) w.drop(f);
        return .{ .lost = lost };
    }
}

fn arm(f: *Folder) bool {
    f.ov = .{};
    const what: FileSystem.FILE_NOTIFY_CHANGE = .{ .FILE_NOTIFY_CHANGE_FILE_NAME = true, .FILE_NOTIFY_CHANGE_DIR_NAME = true, .FILE_NOTIFY_CHANGE_SIZE = true, .FILE_NOTIFY_CHANGE_LAST_WRITE = true };
    return sys.ok(FileSystem.ReadDirectoryChangesW(f.handle, &f.buffer, f.buffer.len, sys.of(true), what, null, &f.ov, null));
}

/// Takes it out of `folders` and frees it. Under the lock.
fn drop(w: *Watch, f: *Folder) void {
    for (w.folders.items, 0..) |x, i| if (x == f) {
        _ = w.folders.swapRemove(i);
        break;
    };
    w.free(f);
}

fn free(w: *Watch, f: *Folder) void {
    _ = F.CloseHandle(f.handle);
    w.gpa.destroy(f);
}

const tests = struct {
    const testing = std.testing;

    test "tells of a change below a folder" {
        var tmp = testing.tmpDir(.{});
        defer tmp.cleanup();
        try tmp.dir.createDirPath(testing.io, "a/b");
        const path = try tmp.dir.realPathFileAlloc(testing.io, "a", testing.allocator);
        defer testing.allocator.free(path);
        var w: Watch = try .init(testing.allocator);
        defer w.deinit();
        const key = try w.add(path);
        try testing.expectEqual(Event.timeout, w.wait(0));
        try tmp.dir.writeFile(testing.io, .{ .sub_path = "a/b/c.txt", .data = "x" });
        try testing.expectEqual(Event{ .changed = key }, w.wait(5000));
        w.stop();
        // Changes may come in several reads
        while (true) switch (w.wait(5000)) {
            .stopped => break,
            .changed => continue,
            else => return error.TestUnexpectedResult,
        };
        w.remove(key);
        try testing.expectEqual(Event.timeout, w.wait(50));
    }

    test "a folder that isn't there can't be watched" {
        var w: Watch = try .init(testing.allocator);
        defer w.deinit();
        try testing.expectError(error.Unwatchable, w.add("Z:\\example\\nowhere"));
    }
};

test {
    _ = tests;
}
