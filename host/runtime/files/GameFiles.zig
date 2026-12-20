//! `Wraith.GameFiles`: files used in the game's process, recorded by hooking ntdll's file calls.

const std = @import("std");
const builtin = @import("builtin");
const os = @import("lib_os");
const hook = @import("host_hook");
const wraith = @import("wraith");
const Answers = @import("../game/Answers.zig");
const Record = @import("record.zig").Record;
const W = wraith.Wraith;
const skry = wraith.skry;
const Hook = hook.Hook;
const sys = os.sys;
const F = sys.Win32.Foundation;
const N = sys.Win32.System.Native;
const IO_STATUS_BLOCK = sys.Win32.System.IO.IO_STATUS_BLOCK;

const GameFiles = @This();

const log = std.log.scoped(.game_files);
const is_x86 = builtin.cpu.arch == .x86;

/// Null when nothing's hooked, as in tests.
state: ?*State = null,

/// For where nothing is.
pub var unhooked: GameFiles = .{};

// `Wraith.GameFiles`

pub fn isHooked(g: *GameFiles) bool {
    return if (g.state) |s| s.all_hooked else false;
}

pub fn list(g: *GameFiles) skry.ConstSlice(W.GameFile) {
    const s = g.state orelse return .empty;
    const a = Answers.fresh() catch return .empty;
    return .from(s.record.list(a) catch return .empty);
}

pub fn activity(g: *GameFiles) skry.ConstSlice(W.FileActivity) {
    const s = g.state orelse return .empty;
    const a = Answers.fresh() catch return .empty;
    return .from(s.record.activity(a) catch return .empty);
}

// The hooks

const State = struct {
    a: std.mem.Allocator,
    record: Record,
    hooks: std.enums.EnumArray(Function, os.atomic.Value(?*Hook)) = .initFill(.init(null)),
    all_hooked: bool = true,

    /// Running file reads and writes. Only these are waited for, as a pipe's may never end.
    moving: os.atomic.Value(u32) = .init(0),
    closing: os.atomic.Value(bool) = .init(false),
};

/// The one hooked, for the detours. One at a time.
var active: os.atomic.Value(?*State) = .init(null);

/// Close comes first, so an old handle is never mistaken for a new one.
const Function = enum { NtClose, NtDuplicateObject, NtCreateFile, NtOpenFile, NtReadFile, NtWriteFile, NtCreateSection, NtQueryAttributesFile, NtQueryFullAttributesFile };

/// The original functions.
var originals: std.enums.EnumArray(Function, usize) = .initFill(0);

fn original(comptime f: Function) @field(N, @tagName(f) ++ "_fn") {
    return @ptrFromInt(originals.get(f));
}

/// Hooks them all. Ones that fail are logged and not recorded.
pub fn start(g: *GameFiles, a: std.mem.Allocator) void {
    g.state = create(a) catch return log.err("can't see the game's files, out of memory", .{});
    const s = g.state.?;
    active.store(s, .release);
    const ntdll = os.module.findBase("ntdll.dll");
    inline for (comptime std.enums.values(Function)) |f| {
        if (add(ntdll, f)) |h| s.hooks.getPtr(f).store(h, .release) else |err| {
            s.all_hooked = false;
            log.warn("can't see the game's calls of {t}: {t}", .{ f, err });
        }
    }
}

fn create(a: std.mem.Allocator) error{OutOfMemory}!*State {
    const s = try a.create(State);
    errdefer a.destroy(s);
    s.* = .{ .a = a, .record = try .init(a) };
    return s;
}

fn add(ntdll: ?usize, comptime f: Function) !*Hook {
    const at = os.module.findExport(ntdll orelse return error.NoNtdll, @tagName(f)) orelse return error.NoExport;
    const by: Hook.By = .{ .name = "Wraith" };
    return switch (f) {
        .NtReadFile, .NtWriteFile => Hook.createMid(at, .{ .ctx = originals.getPtr(f), .call = Moving(f).begin }, 0, .{ .direct = true, .by = by }),
        else => Hook.createFn(at, @intFromPtr(&@field(detours, @tagName(f))), .{ .direct = true, .original = originals.getPtr(f), .by = by }),
    };
}

/// Puts them back. False if a thread never left one, and then this stays.
pub fn deinit(g: *GameFiles) bool {
    const s = g.state orelse return true;
    s.closing.store(true, .seq_cst);
    var waited: u32 = 0;
    while (s.moving.load(.seq_cst) != 0) : (waited += 1) {
        if (waited == 2000) return false;
        os.thread.sleepMs(1);
    }
    var clear = true;
    for (&s.hooks.values) |*h| if (h.swap(null, .acq_rel)) |x| {
        if (!x.destroy()) clear = false;
    };
    if (!clear) return false;
    active.store(null, .release);
    g.state = null;
    s.record.deinit();
    s.a.destroy(s);
    return true;
}

/// Null when the process is ending, as a dead thread may hold the lock.
fn seeing() ?*Record {
    if (isEnding()) return null;
    return if (active.load(.acquire)) |s| &s.record else null;
}

fn isEnding() bool {
    return @backingInt(N.RtlDllShutdownInProgress()) != 0;
}

fn ok(status: F.NTSTATUS) bool {
    return @backingInt(status) >= 0;
}

fn number(h: F.HANDLE) usize {
    return @bitCast(@backingInt(h));
}

/// The caller's pointers were bad, so they can't be read here either.
fn isUnreadable(status: F.NTSTATUS) bool {
    return status == F.STATUS_ACCESS_VIOLATION or status == F.STATUS_DATATYPE_MISALIGNMENT;
}

/// For reads and writes. Only sends real files to `detour`, as other handles may block forever.
fn Moving(comptime f: Function) type {
    return struct {
        fn begin(_: *anyopaque, cpu: *W.Cpu) void {
            const s = active.load(.acquire) orelse return;
            const handle: usize = if (is_x86) @as(*align(1) const usize, @ptrFromInt(cpu.esp + 4)).* else cpu.rcx;
            if (s.record.handles.get(handle) == null or s.hooks.getPtr(f).load(.acquire) == null or isEnding()) return;
            // seq_cst pairs with `deinit`'s store-then-wait
            _ = s.moving.fetchAdd(1, .seq_cst);
            if (s.closing.load(.seq_cst)) {
                _ = s.moving.fetchSub(1, .seq_cst);
                return;
            }
            if (is_x86) cpu.eip = @intFromPtr(&detour) else cpu.rip = @intFromPtr(&detour);
        }

        /// From `begin`, which counted it.
        fn detour(handle: F.HANDLE, event: F.HANDLE, apc: ?*anyopaque, context: ?*anyopaque, io: *IO_STATUS_BLOCK, buffer: *anyopaque, len: u32, offset: ?*i64, key: ?*u32) callconv(.winapi) F.NTSTATUS {
            const s = active.load(.acquire).?;
            defer _ = s.moving.fetchSub(1, .seq_cst);
            const file = s.record.handles.get(number(handle));
            // Whatever was hooked before this, or the real one
            const next: @field(N, @tagName(f) ++ "_fn") = @ptrFromInt(s.hooks.getPtr(f).load(.acquire).?.next().load(.acquire));
            const status = next(handle, event, apc, context, io, buffer, len, offset, key);
            const x = file orelse return status;
            if (!ok(status) or isEnding()) return status;
            // One that isn't done may be at any time, and its block gone
            const bytes = if (status == F.STATUS_PENDING) len else @min(io.Information, len);
            s.record.moved(x, if (f == .NtReadFile) .read else .write, bytes, if (offset) |o| @max(o.*, -1) else -1);
            return status;
        }
    };
}

const detours = struct {
    fn NtCreateFile(out: *F.HANDLE, access: u32, named: *N.OBJECT_ATTRIBUTES, io: *IO_STATUS_BLOCK, allocation: ?*i64, attributes: u32, share: u32, disposition: u32, options: u32, ea: ?*anyopaque, ea_len: u32) callconv(.winapi) F.NTSTATUS {
        const status = original(.NtCreateFile)(out, access, named, io, allocation, attributes, share, disposition, options, ea, ea_len);
        opened(named, options, status, out);
        return status;
    }

    fn NtOpenFile(out: *F.HANDLE, access: u32, named: *N.OBJECT_ATTRIBUTES, io: *IO_STATUS_BLOCK, share: u32, options: u32) callconv(.winapi) F.NTSTATUS {
        const status = original(.NtOpenFile)(out, access, named, io, share, options);
        opened(named, options, status, out);
        return status;
    }

    fn opened(named: *const N.OBJECT_ATTRIBUTES, options: u32, status: F.NTSTATUS, out: *const F.HANDLE) void {
        if (isUnreadable(status)) return;
        const r = seeing() orelse return;
        r.opened(named, options, @bitCast(@backingInt(status)), if (ok(status)) number(out.*) else null);
    }

    fn NtQueryAttributesFile(named: *N.OBJECT_ATTRIBUTES, out: *anyopaque) callconv(.winapi) F.NTSTATUS {
        const status = original(.NtQueryAttributesFile)(named, out);
        checked(named, status);
        return status;
    }

    fn NtQueryFullAttributesFile(named: *N.OBJECT_ATTRIBUTES, out: *anyopaque) callconv(.winapi) F.NTSTATUS {
        const status = original(.NtQueryFullAttributesFile)(named, out);
        checked(named, status);
        return status;
    }

    fn checked(named: *const N.OBJECT_ATTRIBUTES, status: F.NTSTATUS) void {
        if (isUnreadable(status)) return;
        const r = seeing() orelse return;
        r.checked(named, @bitCast(@backingInt(status)));
    }

    /// Out of the table first, as another thread can be given the same handle as soon as it's closed.
    fn NtClose(handle: F.HANDLE) callconv(.winapi) F.NTSTATUS {
        const r = holding(handle) orelse return original(.NtClose)(handle);
        const file = r.handles.take(number(handle));
        const status = original(.NtClose)(handle);
        if (file) |x| if (ok(status)) r.closed(x) else r.handles.putBack(number(handle), x);
        return status;
    }

    fn NtDuplicateObject(from_process: F.HANDLE, from: F.HANDLE, to_process: F.HANDLE, to: ?*F.HANDLE, access: u32, attributes: u32, options: u32) callconv(.winapi) F.NTSTATUS {
        const this: usize = std.math.maxInt(usize);
        const r = (if (number(from_process) == this) holding(from) else null) orelse return original(.NtDuplicateObject)(from_process, from, to_process, to, access, attributes, options);
        // DUPLICATE_CLOSE_SOURCE, which closes it even if it can't be duplicated
        const closes = options & 1 != 0;
        const file = if (closes) r.handles.take(number(from)) else r.handles.get(number(from));
        const status = original(.NtDuplicateObject)(from_process, from, to_process, to, access, attributes, options);
        const x = file orelse return status;
        if (ok(status) and number(to_process) == this) if (to) |out| r.duplicated(x, number(out.*));
        if (closes) r.closed(x);
        return status;
    }

    /// Null if it isn't a file's, whoever's closing it.
    fn holding(handle: F.HANDLE) ?*Record {
        const s = active.load(.acquire) orelse return null;
        return if (s.record.handles.get(number(handle)) == null or isEnding()) null else &s.record;
    }

    fn NtCreateSection(out: *F.HANDLE, access: u32, named: ?*N.OBJECT_ATTRIBUTES, most: ?*i64, protection: u32, attributes: u32, handle: F.HANDLE) callconv(.winapi) F.NTSTATUS {
        const status = original(.NtCreateSection)(out, access, named, most, protection, attributes, handle);
        if (!ok(status)) return status;
        const r = seeing() orelse return status;
        if (r.handles.get(number(handle))) |x| r.mapped(x);
        return status;
    }
};

const testing = std.testing;
const Files = sys.Win32.Storage.FileSystem;

const Test = struct {
    const none = sys.none(F.HANDLE);

    fn open(path: [:0]const u16, writes: bool) F.HANDLE {
        const access: F.GENERIC_ACCESS_RIGHTS = .{ .GENERIC_READ = !writes, .GENERIC_WRITE = writes };
        return Files.CreateFileW(path, @bitCast(access), .{ .FILE_SHARE_READ = true, .FILE_SHARE_WRITE = true }, null, if (writes) .CREATE_ALWAYS else .OPEN_EXISTING, .{}, none);
    }

    fn find(all: []const W.GameFile, name: []const u8) ?W.GameFile {
        for (all) |f| if (std.mem.endsWith(u8, f.path.slice(), name)) return f;
        return null;
    }

    /// In a read that only finishes after a write.
    const Waiter = struct {
        pipe: F.HANDLE = none,
        got: u32 = 0,

        fn run(w: *Waiter) void {
            var byte: [1]u8 = undefined;
            _ = Files.ReadFile(w.pipe, @ptrCast(&byte), 1, &w.got, null);
        }
    };

    /// As Wraith would.
    const Ours = struct {
        path: [:0]const u16,

        fn run(o: *Ours) void {
            _ = F.CloseHandle(open(o.path, false));
        }
    };
};

test "what the game and Wraith do with files is recorded, each as whose it was, and a pipe's read isn't waited for" {
    var arena: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    const folder = try tmp.dir.realPathFileAlloc(testing.io, ".", a);
    var paths: [3][:0]const u16 = undefined;
    for (&paths, [_][]const u8{ "Saved.dat", "missing.dat", "ours.dat" }) |*to, name| to.* = try std.unicode.wtf8ToWtf16LeAllocZ(a, try std.fs.path.join(a, &.{ folder, name }));
    const path, const missing, const ours = paths;
    _ = F.CloseHandle(Test.open(ours, true));

    var g: GameFiles = .{};
    g.start(testing.allocator);
    var done = false;
    defer if (!done) {
        _ = g.deinit();
        _ = hook.deinit();
    };
    try testing.expect(g.isHooked());
    const r = &g.state.?.record;

    var n: u32 = 0;
    const out = Test.open(path, true);
    var hello = "hello".*;
    for (0..3) |_| try testing.expect(sys.ok(Files.WriteFile(out, @ptrCast(&hello), 5, &n, null)));
    try testing.expect(sys.ok(F.CloseHandle(out)));

    const in = Test.open(path, false);
    var buffer: [10]u8 = undefined;
    for ([_]u32{ 10, 5, 0 }) |got| {
        try testing.expect(sys.ok(Files.ReadFile(in, @ptrCast(&buffer), buffer.len, &n, null)));
        try testing.expectEqual(got, n);
    }
    const process = sys.Win32.System.Threading.GetCurrentProcess();
    var second: F.HANDLE = undefined;
    try testing.expect(sys.ok(F.DuplicateHandle(process, in, process, &second, 0, F.FALSE, .{ .DUPLICATE_SAME_ACCESS = true })));
    try testing.expect(sys.ok(F.CloseHandle(in)));
    try testing.expectEqual(1, Test.find(try r.list(a), "\\Saved.dat").?.handles);
    const mapping = sys.Win32.System.Memory.CreateFileMappingW(second, null, .{ .PAGE_READONLY = true }, 0, 0, null);
    try testing.expect(mapping != Test.none);
    try testing.expect(sys.ok(F.CloseHandle(mapping)));
    try testing.expect(sys.ok(F.CloseHandle(second)));

    // From a folder's handle, by another case
    const inside = try tmp.dir.openFile(testing.io, "SAVED.DAT", .{});
    inside.close(testing.io);

    _ = Test.open(missing, false);
    _ = Files.GetFileAttributesW(missing);
    var as_ours: Test.Ours = .{ .path = ours };
    (try os.thread.spawn("test", &as_ours, Test.Ours.run)).join();

    const all = try r.list(a);
    const saved = Test.find(all, "\\Saved.dat").?;
    try testing.expect(std.ascii.startsWithIgnoreCase(saved.path.slice(), folder));
    try testing.expectEqual(null, Test.find(all, "\\SAVED.DAT"));
    try testing.expectEqual(3, saved.opens);
    try testing.expectEqual(0, saved.handles);
    try testing.expectEqual(3, saved.writes);
    try testing.expectEqual(15, saved.bytesWritten);
    try testing.expectEqual(15, saved.bytesRead);
    try testing.expectEqual(1, saved.maps);
    const gone = Test.find(all, "\\missing.dat").?;
    try testing.expectEqual([3]u32{ 0, 1, 1 }, [3]u32{ gone.opens, gone.fails, gone.checks });
    try testing.expect(gone.isMissing and !saved.isMissing);
    try testing.expect(saved.byGame and saved.byPlugins.len == 0);
    const opened = Test.find(all, "\\ours.dat").?;
    try testing.expectEqual(1, opened.byPlugins.len);
    try testing.expectEqualStrings("", opened.byPlugins.slice()[0].slice());
    try testing.expect(!opened.byGame and opened.opens == 1 and opened.handles == 0);

    var written: ?W.FileActivity = null;
    var failed: ?W.FileActivity = null;
    for (try r.activity(a), 0..) |x, i| {
        if (std.mem.endsWith(u8, x.path.slice(), "\\ours.dat")) try testing.expect(!x.byGame and x.plugin.len == 0);
        try testing.expectEqual(i, x.number);
        if (x.kind == .write and std.mem.endsWith(u8, x.path.slice(), "\\Saved.dat")) written = x;
        if (x.kind == .fail and std.mem.endsWith(u8, x.path.slice(), "\\missing.dat")) failed = x;
    }
    try testing.expectEqual(3, written.?.count);
    try testing.expect(written.?.byGame);
    try testing.expectEqual(15, written.?.bytes);
    try testing.expectEqual(os.thread.currentId(), written.?.thread);
    try testing.expectEqual(0xC0000034, failed.?.status);
    try testing.expect(failed.?.isMissing and !written.?.isMissing);

    var waiter: Test.Waiter = .{};
    var writes: F.HANDLE = undefined;
    try testing.expect(sys.ok(sys.Win32.System.Pipes.CreatePipe(&waiter.pipe, &writes, null, 0)));
    const t = try os.thread.spawn("test", &waiter, Test.Waiter.run);
    os.thread.sleepMs(20);
    done = true;
    const clear = g.deinit();
    try testing.expect(sys.ok(Files.WriteFile(writes, @ptrCast(&hello), 1, &n, null)));
    t.join();
    _ = F.CloseHandle(writes);
    _ = F.CloseHandle(waiter.pipe);
    try testing.expect(clear);
    try testing.expectEqual(1, waiter.got);
    try testing.expect(hook.deinit());
    _ = F.CloseHandle(Test.open(path, false));
}
