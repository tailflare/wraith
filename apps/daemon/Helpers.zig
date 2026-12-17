//! `wraith-helper` processes, one per job, so a crash or hang there doesn't affect anything else.

const std = @import("std");
const os = @import("lib_os");
const wraith = @import("wraith");
const core = @import("shared_core");
const rt = @import("skry_rt_zig");
const L = @import("shared_link").Link;
const W = wraith.Wraith;

const Helpers = @This();

const log = std.log.scoped(.daemon);

gpa: std.mem.Allocator,
io: std.Io,
runtime: rt.Runtime,
unit: *const core.Unit,

/// Where they and their DLLs are.
utils: []const u8,

/// Guards the rest.
lock: os.sync.Mutex = .{},
running: std.ArrayList(os.process.Spawned) = .empty,
closed: bool = false,

/// Stops them all, so their work fails. No more start after this.
pub fn close(s: *Helpers) void {
    s.lock.lock();
    defer s.lock.unlock();
    s.closed = true;
    for (s.running.items) |h| h.kill();
}

/// Once each has had its `end`.
pub fn deinit(s: *Helpers) void {
    s.running.deinit(s.gpa);
    s.gpa.free(s.utils);
}

/// A running helper.
pub const Helper = struct {
    of: *Helpers,
    process: os.process.Spawned,
    line: *core.Line,
    calls: L.Helper,

    pub fn end(h: Helper) void {
        h.line.destroy();
        h.of.remove(h.process);
    }
};

/// `files` is served to it, if it's asked for any. `Failed` says why.
pub fn start(s: *Helpers, arch: W.Arch, files: L.ShaderFiles) error{ OutOfMemory, Failed }!Helper {
    var both = os.pipe.pair(s.gpa) catch |err| return if (err == error.OutOfMemory) error.OutOfMemory else s.refuse("can't make a pipe for the helper", .{});
    const process = s.spawn(arch, both.theirs) catch |err| {
        both.theirs.close();
        both.ours.deinit();
        return err;
    };
    both.theirs.close();
    errdefer s.remove(process);
    const line = core.Line.create(s.gpa, s.io, s.runtime, both.ours, s.unit) catch |err| {
        both.ours.deinit();
        return err;
    };
    errdefer line.destroy();
    const pair = line.peer.client(s.unit.decl("Wraith.Link.Helper")) catch return error.OutOfMemory;
    if (files.table != null) line.peer.serve(s.unit.decl("Wraith.Link.ShaderFiles"), .{ .self = @intFromPtr(files.self), .table = @intFromPtr(files.table) }) catch return error.OutOfMemory;
    line.start() catch return error.OutOfMemory;
    return .{ .of = s, .process = process, .line = line, .calls = .{ .self = @ptrFromInt(@as(usize, @intCast(pair.self))), .table = @ptrFromInt(@as(usize, @intCast(pair.table))) } };
}

fn spawn(s: *Helpers, arch: W.Arch, stdio: os.pipe.End) error{ OutOfMemory, Failed }!os.process.Spawned {
    const exe = try std.fs.path.join(s.gpa, &.{ s.utils, if (arch == .x86) "wraith-helper_x86.exe" else "wraith-helper_x64.exe" });
    defer s.gpa.free(exe);
    s.lock.lock();
    defer s.lock.unlock();
    if (s.closed) return rt.explain(s.runtime, error.Failed, "Wraith is stopping", .{});
    try s.running.ensureUnusedCapacity(s.gpa, 1);
    const process = os.process.spawn(s.gpa, exe, &.{}, .{ .detached = true, .stdio = stdio }) catch |err| return s.refuse("can't start {s}: {t}", .{ exe, err });
    s.running.appendAssumeCapacity(process);
    return process;
}

fn remove(s: *Helpers, process: os.process.Spawned) void {
    s.lock.lock();
    defer s.lock.unlock();
    for (s.running.items, 0..) |h, i| if (h.pid == process.pid) {
        _ = s.running.swapRemove(i);
        break;
    };
    process.kill();
    process.close();
}

fn refuse(s: *Helpers, comptime fmt: []const u8, args: anytype) error{Failed} {
    log.warn(fmt, args);
    return rt.explain(s.runtime, error.Failed, fmt, args);
}
