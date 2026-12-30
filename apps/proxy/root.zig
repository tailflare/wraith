//! A proxy DLL beside the game's exe, named like a Windows one. Loads the runtime and forwards every call to the real DLL.

const std = @import("std");
const builtin = @import("builtin");
const os = @import("lib_os");
const sys = os.sys;
const L = @import("wraith_link").Wraith.Link;
const install = @import("install_current");
const forward = @import("forward.zig");
const EntryGate = @import("EntryGate.zig");
const F = sys.Win32.Foundation;
const FileSystem = sys.Win32.Storage.FileSystem;
const Contexts = sys.Win32.System.ApplicationInstallationAndServicing;

const dll = @field(L.ProxyDll, @import("proxy_options").dll);
const Windows = forward.Forwarder(dll);

/// How long the game's held at its entry point for Wraith.
const gate_ms = 15_000;

const marker = std.fmt.comptimePrint("{s}", .{L.proxyMarker}).*;

comptime {
    @export(&marker, .{ .name = "wraith_proxy_marker" });
}

const runtime_file = std.mem.span(if (builtin.cpu.arch == .x86) L.runtimeX86 else L.runtimeX64);

/// x86's stdcall names end in their argument bytes, and MSVC's start with `_`.
const init_names = if (builtin.cpu.arch == .x86) .{ std.mem.span(L.initExport) ++ "@4", "_" ++ std.mem.span(L.initExport) ++ "@4" } else .{std.mem.span(L.initExport) ++ ""};

pub fn DllMain(_: *anyopaque, reason: u32, _: ?*anyopaque) std.os.windows.BOOL {
    const process_attach = 1;
    if (reason != process_attach) return .TRUE;
    said = readSaid();
    log(.CREATE_ALWAYS, forward.fileName(dll) ++ " loaded", .{});
    // Our thread runs in us, even if the game lets us go
    os.Library.pin(@ptrCast(&DllMain));
    // The game can't use us without the real DLL behind us
    Windows.load() catch |err| {
        log(.OPEN_ALWAYS, "can't load Windows' " ++ forward.fileName(dll) ++ ": {t}", .{err});
        return .FALSE;
    };
    if (skipped()) {
        log(.OPEN_ALWAYS, "started without Wraith, as asked", .{});
        return .TRUE;
    }
    EntryGate.hold(gate_ms) catch |err| log(.OPEN_ALWAYS, "can't hold the game until Wraith loads, so it may miss the start: {t}", .{err});
    const thread = os.thread.spawn("Wraith loader", {}, loadQuietly) catch |err| {
        log(.OPEN_ALWAYS, "can't start loading Wraith: {t}", .{err});
        EntryGate.open();
        return .TRUE;
    };
    thread.detach();
    return .TRUE;
}

/// The game hasn't set up what its thread callbacks use as this ends.
fn loadQuietly(_: void) void {
    load({});
    os.thread.endQuietly(0);
}

/// Runs once the loader lock's free.
fn load(_: void) void {
    defer EntryGate.open();
    // Not the one the loader had as it started this
    var cookie: usize = 0;
    const switched = sys.ok(Contexts.ActivateActCtx(sys.none(F.HANDLE), &cookie));
    defer if (switched) {
        _ = Contexts.DeactivateActCtx(0, cookie);
    };
    run() catch |err| return log(.OPEN_ALWAYS, "Wraith didn't load: {t}", .{err});
    log(.OPEN_ALWAYS, "{s}", .{if (EntryGate.timedOut()) "Wraith loaded, but the game didn't wait for it" else "Wraith loaded"});
}

fn run() !void {
    var arena: std.heap.ArenaAllocator = .init(std.heap.page_allocator);
    defer arena.deinit();
    const a = arena.allocator();
    var threaded: std.Io.Threaded = .init(a, .{});
    defer threaded.deinit();

    const at = try Where.parse(said orelse return error.NoPathFile);

    var init: L.Init = .{ .early = true, .held = EntryGate.held() };
    if (try std.unicode.calcUtf16LeLen(at.pipe) >= init.pipe.len) return error.PipeTooLong;
    _ = try std.unicode.utf8ToUtf16Le(&init.pipe, at.pipe);

    const bin = try install.bin(a, threaded.io(), at.folder) orelse at.folder;
    const path = try std.fs.path.join(a, &.{ bin, runtime_file });
    log(.OPEN_ALWAYS, "loading {s}", .{path});
    const runtime = try os.Library.open(a, path);
    const start = inline for (init_names) |name| {
        if (runtime.find(*const fn (*const L.Init) callconv(.winapi) u32, name)) |f| break f;
    } else return error.NoInit;
    switch (start(&init)) {
        0 => {},
        // Someone else got it in first, and keeps it loaded
        L.alreadyIn => runtime.close(),
        else => return error.InitFailed,
    }
}

/// The contents of the file beside us. See `Link.proxyPath`.
const Where = struct {
    folder: []const u8,
    pipe: []const u8,
    log: ?[]const u8,

    fn parse(text: []const u8) error{NoFolder}!Where {
        var lines = std.mem.splitScalar(u8, text, '\n');
        const folder = next(&lines) orelse return error.NoFolder;
        return .{ .folder = folder, .pipe = next(&lines) orelse "", .log = next(&lines) };
    }

    fn next(lines: *std.mem.SplitIterator(u8, .scalar)) ?[]const u8 {
        const line = std.mem.trimEnd(u8, lines.next() orelse return null, "\r");
        return if (line.len > 0) line else null;
    }
};

/// The file's contents, read before anything's logged as it says where to.
var said: ?[]const u8 = null;
var said_buf: [256 << 10]u8 = undefined;

/// Only by calls that work under the loader lock.
fn readSaid() ?[]const u8 {
    var fixed: std.heap.FixedBufferAllocator = .init(&path_buf);
    const wide = beside(fixed.allocator(), L.proxyPath) orelse return null;
    const file = FileSystem.CreateFileW(wide, @bitCast(F.GENERIC_ACCESS_RIGHTS{ .GENERIC_READ = true }), .{ .FILE_SHARE_READ = true, .FILE_SHARE_WRITE = true, .FILE_SHARE_DELETE = true }, null, .OPEN_EXISTING, .{}, sys.none(F.HANDLE));
    if (file == F.INVALID_HANDLE_VALUE) return null;
    defer _ = F.CloseHandle(file);
    var len: u32 = 0;
    if (!sys.ok(FileSystem.ReadFile(file, &said_buf[0], said_buf.len, &len, null))) return null;
    return said_buf[0..len];
}

/// Whether this start's to be without Wraith, only once.
fn skipped() bool {
    var fixed: std.heap.FixedBufferAllocator = .init(&path_buf);
    const wide = beside(fixed.allocator(), L.proxySkip) orelse return false;
    return sys.ok(FileSystem.DeleteFileW(wide));
}

fn beside(a: std.mem.Allocator, name: [*:0]const u8) ?[:0]const u16 {
    const self = (os.Library.containing(@ptrCast(&path_buf)) orelse return null).pathAlloc(a) catch return null;
    const path = std.fs.path.join(a, &.{ std.fs.path.dirname(self) orelse return null, std.mem.span(name) }) catch return null;
    return std.unicode.utf8ToUtf16LeAllocZ(a, path) catch null;
}

/// Where we're told, or beside us, as nothing else can hear this early.
fn log(how: FileSystem.FILE_CREATION_DISPOSITION, comptime fmt: []const u8, args: anytype) void {
    var fixed: std.heap.FixedBufferAllocator = .init(&path_buf);
    const a = fixed.allocator();
    const told = if (said) |text| if (Where.parse(text)) |w| w.log else |_| null else null;
    const wide = if (told) |path| std.unicode.utf8ToUtf16LeAllocZ(a, path) catch return else beside(a, L.proxyLog) orelse return;
    const append: FileSystem.FILE_ACCESS_RIGHTS = .{ .FILE_APPEND_DATA = true };
    const file = FileSystem.CreateFileW(wide, @bitCast(append), .{ .FILE_SHARE_READ = true }, null, how, .{ .FILE_ATTRIBUTE_NORMAL = true }, sys.none(F.HANDLE));
    if (@backingInt(file) == @backingInt(F.INVALID_HANDLE_VALUE)) return;
    defer _ = F.CloseHandle(file);
    const line = std.fmt.allocPrint(a, "[pid {d}] " ++ fmt ++ "\r\n", .{std.os.windows.GetCurrentProcessId()} ++ args) catch return;
    _ = FileSystem.WriteFile(file, &line[0], @intCast(line.len), null, null);
}

/// `log`'s, which one thread at a time calls: the loader's, then ours.
var path_buf: [256 << 10]u8 = undefined;

const tests = struct {
    test "where Wraith is" {
        const plain = try Where.parse("C:\\example\\wraith\r\n");
        try std.testing.expectEqualStrings("C:\\example\\wraith", plain.folder);
        try std.testing.expectEqualStrings("", plain.pipe);
        try std.testing.expectEqualStrings("a-pipe", (try Where.parse("C:\\example\\wraith\na-pipe\n")).pipe);
        const logged = try Where.parse("C:\\example\\wraith\r\n\r\nC:\\example\\proxy.log\r\n");
        try std.testing.expectEqualStrings("", logged.pipe);
        try std.testing.expectEqualStrings("C:\\example\\proxy.log", logged.log.?);
        try std.testing.expectError(error.NoFolder, Where.parse("\n"));
    }
};

test {
    _ = tests;
    _ = forward;
    _ = EntryGate;
}
