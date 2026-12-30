//! Files used in the game's process, recorded and replaced by hooking ntdll's file calls. `PluginGameFiles` is `Wraith.GameFiles`.

const std = @import("std");
const builtin = @import("builtin");
const os = @import("lib_os");
const hook = @import("host_hook");
const mem = @import("host_mem");
const usage = @import("lib_usage");
const wraith = @import("wraith");
const Answers = @import("../game/Answers.zig");
const FileOffers = @import("FileOffers.zig");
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

pub const State = struct {
    a: std.mem.Allocator,
    record: Record,
    offers: FileOffers = .{},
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
    s.offers.deinit();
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

/// What a plugin gives the game in place of a file. Stays where it is until `done`.
const Instead = struct {
    given: ?FileOffers.Given = null,

    /// Windows' name for it.
    name: []u16 = &.{},

    text: F.UNICODE_STRING = undefined,
    to: N.OBJECT_ATTRIBUTES = undefined,

    /// What to open, which is `named` if it's the game's own. Null if it's missing.
    fn find(x: *Instead, named: *N.OBJECT_ATTRIBUTES, options: u32, how: FileOffers.How) ?*N.OBJECT_ATTRIBUTES {
        const s = active.load(.acquire) orelse return named;
        // FILE_DIRECTORY_FILE and FILE_OPEN_BY_FILE_ID
        if (s.offers.count.load(.acquire) == 0 or options & 0x2001 != 0 or isEnding() or usage.timing.whose() != null or !isReadable(named)) return named;
        const path = s.record.whole(named) orelse return named;
        defer s.a.free(path);
        x.given = s.offers.ask(path, how) orelse return named;
        x.name = windowsName(s.a, x.given.?.path orelse return null) catch {
            x.given.?.done();
            x.given = null;
            return named;
        };
        const size: u16 = @intCast(x.name.len * 2);
        x.text = .{ .Length = size, .MaximumLength = size, .Buffer = @ptrCast(x.name.ptr) };
        x.to = named.*;
        x.to.RootDirectory = sys.none(F.HANDLE);
        x.to.ObjectName = &x.text;
        return &x.to;
    }

    fn by(x: *const Instead) skry.String {
        return if (x.given) |g| g.by else .empty;
    }

    fn done(x: *Instead) void {
        const g = x.given orelse return;
        active.load(.acquire).?.a.free(x.name);
        g.done();
    }

    fn windowsName(a: std.mem.Allocator, path: []const u8) error{ OutOfMemory, TooLong }![]u16 {
        const shared = std.mem.startsWith(u8, path, "\\\\");
        const full = try std.mem.concat(a, u8, &.{ if (shared) "\\??\\UNC\\" else "\\??\\", if (shared) path[2..] else path });
        defer a.free(full);
        const name = std.unicode.wtf8ToWtf16LeAlloc(a, full) catch return error.OutOfMemory;
        if (name.len > 0x7fff) {
            a.free(name);
            return error.TooLong;
        }
        return name;
    }

    /// Before Windows has looked, a bad caller's pointers can go nowhere.
    fn isReadable(named: *const N.OBJECT_ATTRIBUTES) bool {
        const it = mem.probe.load(N.OBJECT_ATTRIBUTES, @intFromPtr(named)) orelse return false;
        const name = mem.probe.load(F.UNICODE_STRING, @intFromPtr(it.ObjectName orelse return false)) orelse return false;
        if (name.Length < 2) return true;
        const at = @intFromPtr(name.Buffer orelse return false);
        return mem.probe.load(u16, at) != null and mem.probe.load(u16, at + name.Length - 2) != null;
    }
};

/// Whether a call with these can change the file.
fn canWrite(access: u32, disposition: u32) bool {
    // FILE_WRITE_DATA, FILE_APPEND_DATA, DELETE, GENERIC_ALL, GENERIC_WRITE. Then anything but FILE_OPEN and FILE_OPEN_IF empties or makes it
    return access & 0x5001_0006 != 0 or (disposition != 1 and disposition != 3);
}

const detours = struct {
    fn NtCreateFile(out: *F.HANDLE, access: u32, named: *N.OBJECT_ATTRIBUTES, io: *IO_STATUS_BLOCK, allocation: ?*i64, attributes: u32, share: u32, disposition: u32, options: u32, ea: ?*anyopaque, ea_len: u32) callconv(.winapi) F.NTSTATUS {
        var instead: Instead = .{};
        defer instead.done();
        const status = if (instead.find(named, options, if (canWrite(access, disposition)) .writes else .reads)) |to|
            original(.NtCreateFile)(out, access, to, io, allocation, attributes, share, disposition, options, ea, ea_len)
        else
            F.STATUS_OBJECT_NAME_NOT_FOUND;
        opened(named, options, status, out, instead.by());
        return status;
    }

    fn NtOpenFile(out: *F.HANDLE, access: u32, named: *N.OBJECT_ATTRIBUTES, io: *IO_STATUS_BLOCK, share: u32, options: u32) callconv(.winapi) F.NTSTATUS {
        var instead: Instead = .{};
        defer instead.done();
        const status = if (instead.find(named, options, if (canWrite(access, 1)) .writes else .reads)) |to| original(.NtOpenFile)(out, access, to, io, share, options) else F.STATUS_OBJECT_NAME_NOT_FOUND;
        opened(named, options, status, out, instead.by());
        return status;
    }

    fn opened(named: *const N.OBJECT_ATTRIBUTES, options: u32, status: F.NTSTATUS, out: *const F.HANDLE, by: skry.String) void {
        if (isUnreadable(status)) return;
        const r = seeing() orelse return;
        r.opened(named, options, @bitCast(@backingInt(status)), if (ok(status)) number(out.*) else null, by);
    }

    fn NtQueryAttributesFile(named: *N.OBJECT_ATTRIBUTES, out: *anyopaque) callconv(.winapi) F.NTSTATUS {
        var instead: Instead = .{};
        defer instead.done();
        const status = if (instead.find(named, 0, .checks)) |to| original(.NtQueryAttributesFile)(to, out) else F.STATUS_OBJECT_NAME_NOT_FOUND;
        checked(named, status, instead.by());
        return status;
    }

    fn NtQueryFullAttributesFile(named: *N.OBJECT_ATTRIBUTES, out: *anyopaque) callconv(.winapi) F.NTSTATUS {
        var instead: Instead = .{};
        defer instead.done();
        const status = if (instead.find(named, 0, .checks)) |to| original(.NtQueryFullAttributesFile)(to, out) else F.STATUS_OBJECT_NAME_NOT_FOUND;
        checked(named, status, instead.by());
        return status;
    }

    fn checked(named: *const N.OBJECT_ATTRIBUTES, status: F.NTSTATUS, by: skry.String) void {
        if (isUnreadable(status)) return;
        const r = seeing() orelse return;
        r.checked(named, @bitCast(@backingInt(status)), by);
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

const tests = struct {
    const testing = std.testing;
    const Files = sys.Win32.Storage.FileSystem;

    const Test = struct {
        const none = sys.none(F.HANDLE);

        /// What a file that can't be opened gives.
        const invalid: F.HANDLE = @fromBackingInt(-1);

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

    fn pathOf(path: []const u8) W.AssetId {
        return .{ .kind = .path, .scope = .empty, .text = .from(path), .value = 0 };
    }

    /// One plugin's answers, asked about what's in `folder`.
    const Answering = struct {
        folder: []const u8,
        bytes: W.Bytes,
        asked: os.atomic.Value(u32) = .init(0),
        wrote: os.atomic.Value(u32) = .init(0),
        thread: os.atomic.Value(u32) = .init(0),

        fn answer(x: *Answering, request: W.FileRequest) W.FileAnswer {
            _ = x.asked.fetchAdd(1, .monotonic);
            if (request.writes) _ = x.wrote.fetchAdd(1, .monotonic);
            x.thread.store(os.thread.currentId(), .monotonic);
            const path = request.path.slice();
            // The game's own, as it's this plugin's
            const at = std.unicode.wtf8ToWtf16LeAllocZ(testing.allocator, path) catch unreachable;
            defer testing.allocator.free(at);
            const own = Test.open(at, false);
            if (own != Test.invalid) _ = F.CloseHandle(own);
            if (std.mem.endsWith(u8, path, "gone.txt")) return .of(.missing);
            if (std.mem.endsWith(u8, path, "own.txt")) return .of(.nothing);
            return .of(.{ .data = x.bytes.reader(.{ .bytes = .from("asked"), .owner = .none }) catch return .of(.nothing) });
        }
    };

    test "what plugins give in place of a file, the newest first, till they stop" {
        const About = @import("../About.zig");
        const Assets = @import("../assets/Assets.zig");
        const PluginAssets = @import("../assets/PluginAssets.zig");
        const Bytes = @import("Bytes.zig");
        const Harness = @import("../Harness.zig");
        const PluginFiles = @import("Files.zig");
        const PluginGameFiles = @import("PluginGameFiles.zig");
        var arena: std.heap.ArenaAllocator = .init(testing.allocator);
        defer arena.deinit();
        const a = arena.allocator();
        var tmp = testing.tmpDir(.{});
        defer tmp.cleanup();
        const folder = try tmp.dir.realPathFileAlloc(testing.io, ".", a);
        var g: GameFiles = .{};
        var h: Harness = undefined;
        try h.init(true);
        defer h.deinit();
        var assets: Assets = try .init(testing.allocator);
        defer assets.deinit();
        defer testing.expect(g.deinit()) catch unreachable;
        defer for (&h.plugins) |*p| p.unload();
        for ([_][]const u8{ "one", "two", "own", "gone" }) |name| try tmp.dir.writeFile(testing.io, .{ .sub_path = try std.fmt.allocPrint(a, "{s}.txt", .{name}), .data = name });
        // What an ended game left, and another's
        try tmp.dir.createDirPath(testing.io, "cache/replaced/4294967292/1");
        try tmp.dir.createDirPath(testing.io, "cache/replaced/other");
        g.start(testing.allocator);
        try testing.expect(g.isHooked());

        var about: About = try .init(a);
        about.said.roaming = .from(folder);
        about.said.local = .from(folder);
        var files: [2]PluginFiles = undefined;
        var plugins: [2]PluginGameFiles = undefined;
        for (&files, &plugins, &h.plugins) |*f, *to, *p| {
            f.* = .{ .tasks = &p.tasks, .things = &p.things, .id = p.things.id, .folder = null, .about = &about };
            to.* = .{ .files = f, .seen = &g };
        }
        const first = &plugins[0];
        const second = &plugins[1];
        const bytes: W.Bytes = .from(@as(*Bytes.Api, @ptrCast(&h.plugins[1].things)));

        const Game = struct {
            a: std.mem.Allocator,
            folder: []const u8,

            fn at(x: @This(), name: []const u8) ![]const u8 {
                return std.fs.path.join(x.a, &.{ x.folder, name });
            }

            fn wide(x: @This(), name: []const u8) ![:0]const u16 {
                return std.unicode.wtf8ToWtf16LeAllocZ(x.a, try x.at(name));
            }

            /// What it reads and checks is `want`, or null if it isn't there.
            fn expect(x: @This(), name: []const u8, want: ?[]const u8) !void {
                const there = Files.GetFileAttributesW(try x.wide(name)) != Files.INVALID_FILE_ATTRIBUTES;
                try testing.expectEqual(want != null, there);
                const in = Test.open(try x.wide(name), false);
                if (want == null) return testing.expectEqual(Test.invalid, in);
                try testing.expect(in != Test.invalid);
                defer _ = F.CloseHandle(in);
                var got: [64]u8 = undefined;
                var n: u32 = 0;
                try testing.expect(sys.ok(Files.ReadFile(in, @ptrCast(&got), got.len, &n, null)));
                try testing.expectEqualStrings(want.?, got[0..n]);
            }
        };
        const game: Game = .{ .a = a, .folder = folder };
        try game.expect("one.txt", "one");

        // Another file, one that never was, and a missing one
        const other = first.replace(try game.at("ONE.txt"), .of(.{ .path = .from(try game.at("two.txt")) }));
        try game.expect("one.txt", "two");
        const made = second.replace(try game.at("new.txt"), .of(.{ .data = try bytes.reader(.{ .bytes = .from("made"), .owner = .none }) }));
        for (0..2) |_| try game.expect("new.txt", "made");
        const gone = second.replace(try game.at("one.txt"), .of(.missing));
        try game.expect("one.txt", null);
        gone.drop();
        try game.expect("one.txt", "two");

        // What it writes goes there too, but not to data
        const saved = Test.open(try game.wide("one.txt"), true);
        var hello = "hello".*;
        var n: u32 = 0;
        try testing.expect(sys.ok(Files.WriteFile(saved, @ptrCast(&hello), 5, &n, null)));
        _ = F.CloseHandle(saved);
        try testing.expectEqualStrings("hello", try tmp.dir.readFileAlloc(testing.io, "two.txt", a, .unlimited));

        // Whose it was
        const listed = Test.find(g.list().slice(), "\\one.txt").?;
        try testing.expectEqualStrings("example.first", listed.replacedBy.slice());
        const last = for (0..g.activity().len) |i| {
            const all = g.activity().slice();
            const x = all[all.len - 1 - i];
            if (x.kind == .open and std.mem.endsWith(u8, x.path.slice(), "\\new.txt")) break x;
        } else return error.NotSeen;
        try testing.expectEqualStrings("example.second", last.replacedBy.slice());

        // Asked, on another thread, and only for what fits
        var answering: Answering = .{ .folder = folder, .bytes = bytes };
        const types = [_]skry.String{.from("TXT")};
        const asked = second.intercept(.{ .folder = .from(folder), .types = .from(&types) }, .init(&answering, Answering.answer));
        try game.expect("one.txt", "asked");
        try testing.expect(answering.thread.load(.monotonic) != os.thread.currentId());
        try game.expect("own.txt", "own");
        try game.expect("gone.txt", null);
        const before = answering.asked.load(.monotonic);
        try game.expect("one.dat", null);
        try testing.expectEqual(before, answering.asked.load(.monotonic));
        try testing.expectEqual(0, answering.wrote.load(.monotonic));
        asked.drop();
        try game.expect("one.txt", "hello");

        // In place, on the game's thread
        const here = second.interceptUnsafe(.{ .folder = .from(folder), .types = .from(&types) }, .init(&answering, Answering.answer));
        try game.expect("one.txt", "asked");
        try testing.expectEqual(os.thread.currentId(), answering.thread.load(.monotonic));
        here.drop();

        // What replaces a source's assets, by their paths in its folder
        try tmp.dir.createDirPath(testing.io, "data/in");
        for ([_][]const u8{ "a", "b" }) |name| try tmp.dir.writeFile(testing.io, .{ .sub_path = try std.fmt.allocPrint(a, "data/in/{s}.pkg", .{name}), .data = name });
        var its: [2]PluginAssets = undefined;
        for (&its, &plugins, &h.plugins) |*to, *files_of, *p| to.* = .{ .things = &p.things, .assets = &assets, .game_files = files_of };
        const source = its[0].addSource("Files", .{}, .none);
        const ids = [_]W.AssetId{ pathOf("in/A.pkg"), .{ .kind = .hash, .scope = .empty, .text = .empty, .value = 5 }, pathOf("in/packed.pkg") };
        for ([_][]const W.AssetId{ ids[0..1], ids[1..3] }, 0..) |its_ids, key| source.list(&.{.{ .kind = .container, .ids = .from(its_ids), .type = .empty, .from = .empty, .size = .none, .key = key }});
        const kinds = [_]skry.String{.from("pkg")};
        source.asFiles(.{ .folder = .from(try game.at("data")), .types = .from(&kinds) });
        try game.expect("data/in/a.pkg", "a");
        // Checked, then opened
        try testing.expectEqual(2, assets.done.count);
        const changed = its[1].replace(ids[0], .of(.{ .data = try bytes.reader(.{ .bytes = .from("changed"), .owner = .none }) }));
        const packed_ = its[1].replace(ids[1], .of(.{ .data = try bytes.reader(.{ .bytes = .from("unpacked"), .owner = .none }) }));
        try game.expect("data/in/a.pkg", "changed");
        try game.expect("data/in/packed.pkg", "unpacked");
        try game.expect("data/in/b.pkg", "b");
        const used = its[0].activity().slice();
        try testing.expectEqualStrings("example.second", used[used.len - 1].replacedBy.slice());
        try testing.expectEqualStrings("", used[0].replacedBy.slice());
        changed.drop();
        packed_.drop();
        const hidden = its[1].replace(ids[0], .of(.missing));
        try game.expect("data/in/a.pkg", null);
        hidden.drop();
        // It says when they're used
        source.asFiles(.{ .folder = .from(try game.at("data")), .types = .from(&kinds), .saysUsed = false });
        const again = its[1].replace(ids[0], .of(.{ .data = try bytes.reader(.{ .bytes = .from("changed"), .owner = .none }) }));
        const count = assets.done.count;
        try game.expect("data/in/a.pkg", "changed");
        try testing.expectEqual(count, assets.done.count);
        _ = source.used(.{ .kind = .container, .ids = .from(ids[0..1]), .type = .empty, .from = .empty, .outcome = .loaded, .key = 0 });
        const said = its[0].activity().slice();
        try testing.expectEqualStrings("example.second", said[said.len - 1].replacedBy.slice());
        again.drop();
        source.drop();
        try game.expect("data/in/a.pkg", "a");

        // A DLL, and what's asked as one loads
        const system = try std.unicode.wtf8ToWtf16LeAllocZ(a, try game.at("example.dll"));
        const real = first.replace(try game.at("example.dll"), .of(.{ .path = .from("C:\\Windows\\System32\\msimg32.dll") }));
        const as_loads = second.intercept(.{ .folder = .from(folder) }, .init(&answering, Answering.answer));
        const unasked = answering.asked.load(.monotonic);
        testing.log_level = .err;
        const library = sys.Win32.System.LibraryLoader.LoadLibraryW(system);
        testing.log_level = .warn;
        try testing.expect(library != sys.none(F.HMODULE));
        defer _ = F.FreeLibrary(library);
        try testing.expect(answering.asked.load(.monotonic) <= unasked + 1);
        as_loads.drop();
        real.drop();
        other.drop();

        // Its copies go with it, as others' of games that ended did
        try testing.expectError(error.FileNotFound, tmp.dir.access(testing.io, "cache/replaced/4294967292", .{}));
        try tmp.dir.access(testing.io, "cache/replaced/other", .{});
        made.drop();
        try game.expect("new.txt", null);
        try game.expect("one.txt", "one");
        const mine = try std.fmt.allocPrint(a, "cache/replaced/{d}", .{std.os.windows.GetCurrentProcessId()});
        var left = try tmp.dir.openDir(testing.io, mine, .{ .iterate = true });
        defer left.close(testing.io);
        try testing.expectEqual(0, (try os.folder.entriesAlloc(a, left)).len);
    }
};

test {
    _ = tests;
}
