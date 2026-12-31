//! Lists, starts and ends processes, and reads this one's environment.

const std = @import("std");
const sys = @import("sys.zig");
const pipe = @import("pipe.zig");
const F = sys.Win32.Foundation;
const ToolHelp = sys.Win32.System.Diagnostics.ToolHelp;
const Threading = sys.Win32.System.Threading;

/// An environment variable of this process's. Null if it isn't set.
pub fn envAlloc(gpa: std.mem.Allocator, name: []const u8) error{ OutOfMemory, Unexpected }!?[]u8 {
    var name_buf: [256:0]u16 = undefined;
    const n = std.unicode.utf8ToUtf16Le(&name_buf, name) catch return error.Unexpected;
    name_buf[n] = 0;
    var buf: [32768]u16 = undefined;
    const len = sys.Win32.System.Environment.GetEnvironmentVariableW(name_buf[0..n :0], &buf[0], buf.len);
    if (len == 0 or len >= buf.len) return null;
    return try std.unicode.wtf16LeToWtf8Alloc(gpa, buf[0..len]);
}

/// This process's memory, as Windows counts it.
pub const Memory = struct { working_set: u64 = 0, peak_working_set: u64 = 0, private: u64 = 0 };

pub fn memory() Memory {
    const Status = sys.Win32.System.ProcessStatus;
    var c: Status.PROCESS_MEMORY_COUNTERS_EX = .{ .cb = @sizeOf(Status.PROCESS_MEMORY_COUNTERS_EX) };
    if (!sys.ok(Status.K32GetProcessMemoryInfo(Threading.GetCurrentProcess(), @ptrCast(&c), c.cb))) return .{};
    return .{ .working_set = c.WorkingSetSize, .peak_working_set = c.PeakWorkingSetSize, .private = c.PrivateUsage };
}

/// Every process running, as of `init`.
pub const Processes = struct {
    snap: F.HANDLE,
    entry: ToolHelp.PROCESSENTRY32W = .{ .dwSize = @sizeOf(ToolHelp.PROCESSENTRY32W) },
    started: bool = false,
    name: [260 * 3]u8 = undefined,

    pub const Entry = struct {
        pid: u32,
        parent: u32,

        /// Its exe's file name. Valid until the next `next`.
        name: []const u8,
    };

    pub fn init() error{Unexpected}!Processes {
        return .{ .snap = try snapshot(.{ .TH32CS_SNAPPROCESS = true }, 0) };
    }

    pub fn deinit(p: *Processes) void {
        _ = F.CloseHandle(p.snap);
    }

    pub fn next(p: *Processes) ?Entry {
        const found = if (p.started) ToolHelp.Process32NextW(p.snap, &p.entry) else ToolHelp.Process32FirstW(p.snap, &p.entry);
        p.started = true;
        if (!sys.ok(found)) return null;
        const exe = std.mem.sliceTo(&p.entry.szExeFile, 0);
        return .{ .pid = p.entry.th32ProcessID, .parent = p.entry.th32ParentProcessID, .name = p.name[0..std.unicode.wtf16LeToWtf8(&p.name, exe)] };
    }
};

/// The modules `pid` has loaded, as of `init`, 32 and 64-bit both.
pub const Modules = struct {
    snap: F.HANDLE,
    entry: ToolHelp.MODULEENTRY32W = .{ .dwSize = @sizeOf(ToolHelp.MODULEENTRY32W) },
    started: bool = false,
    name: [256 * 3]u8 = undefined,

    /// Fails for processes we can't read, or still starting.
    pub fn init(pid: u32) error{Unexpected}!Modules {
        return .{ .snap = try snapshot(.{ .TH32CS_SNAPMODULE = true, .TH32CS_SNAPMODULE32 = true }, pid) };
    }

    pub fn deinit(m: *Modules) void {
        _ = F.CloseHandle(m.snap);
    }

    /// Its file name. Valid until the next `next`.
    pub fn next(m: *Modules) ?[]const u8 {
        const found = if (m.started) ToolHelp.Module32NextW(m.snap, &m.entry) else ToolHelp.Module32FirstW(m.snap, &m.entry);
        m.started = true;
        if (!sys.ok(found)) return null;
        return m.name[0..std.unicode.wtf16LeToWtf8(&m.name, std.mem.sliceTo(&m.entry.szModule, 0))];
    }
};

/// Its Windows session. Services run in 0.
pub fn sessionOf(pid: u32) error{Unexpected}!u32 {
    var session: u32 = 0;
    if (!sys.ok(sys.Win32.System.RemoteDesktop.ProcessIdToSessionId(pid, &session))) return error.Unexpected;
    return session;
}

/// A window someone would see: visible, unowned, not a tool window.
pub const Window = struct { pid: u32, title: []const u8 };

fn isSeen(window: F.HWND) bool {
    const W = sys.Win32.UI.WindowsAndMessaging;
    if (!sys.ok(W.IsWindowVisible(window)) or !sys.isNull(W.GetWindow(window, .GW_OWNER))) return false;
    const style: W.WINDOW_EX_STYLE = @bitCast(W.GetWindowLongW(window, .GWL_EXSTYLE));
    return !style.WS_EX_TOOLWINDOW;
}

/// Whether process `pid` has one.
pub fn hasWindow(pid: u32) bool {
    const W = sys.Win32.UI.WindowsAndMessaging;
    const Search = struct {
        pid: u32,
        found: bool = false,

        fn each(window: F.HWND, context: F.LPARAM) callconv(.winapi) F.BOOL {
            const s: *@This() = @ptrFromInt(@as(usize, @bitCast(@backingInt(context))));
            var owner: u32 = 0;
            _ = W.GetWindowThreadProcessId(window, &owner);
            s.found = owner == s.pid and isSeen(window);
            return sys.of(!s.found);
        }
    };
    var s: Search = .{ .pid = pid };
    _ = W.EnumWindows(Search.each, @fromBackingInt(@bitCast(@intFromPtr(&s))));
    return s.found;
}

/// Every one on this desktop, front first. `arena` keeps their titles.
pub fn windowsAlloc(arena: std.mem.Allocator) error{OutOfMemory}![]Window {
    const W = sys.Win32.UI.WindowsAndMessaging;
    const Collect = struct {
        arena: std.mem.Allocator,
        found: std.ArrayList(Window) = .empty,
        failed: bool = false,

        fn each(window: F.HWND, context: F.LPARAM) callconv(.winapi) F.BOOL {
            const c: *@This() = @ptrFromInt(@as(usize, @bitCast(@backingInt(context))));
            c.add(window) catch {
                c.failed = true;
                return sys.of(false);
            };
            return sys.of(true);
        }

        fn add(c: *@This(), window: F.HWND) error{OutOfMemory}!void {
            if (!isSeen(window)) return;
            var pid: u32 = 0;
            _ = W.GetWindowThreadProcessId(window, &pid);
            // Another process's is read without asking it, so one that hangs doesn't hang us
            var room: usize = 256;
            const title = while (true) : (room *= 2) {
                const wide = try c.arena.alloc(u16, room);
                const n: usize = @intCast(@max(0, W.GetWindowTextW(window, &wide[0], @intCast(room))));
                // If there are more, it still fills what fits
                if (n + 1 < room) break wide[0..n];
            };
            try c.found.append(c.arena, .{ .pid = pid, .title = try std.unicode.wtf16LeToWtf8Alloc(c.arena, title) });
        }
    };
    var c: Collect = .{ .arena = arena };
    _ = W.EnumWindows(Collect.each, @fromBackingInt(@bitCast(@intFromPtr(&c))));
    if (c.failed) return error.OutOfMemory;
    return c.found.items;
}

/// A process this one started.
pub const Spawned = struct {
    pid: u32,
    handle: F.HANDLE,

    /// Its first thread, set if it started paused.
    thread: ?F.HANDLE = null,

    /// Lets one started paused go.
    pub fn go(s: Spawned) void {
        if (s.thread) |t| _ = Threading.ResumeThread(t);
    }

    /// What it exited with, null while it runs.
    pub fn exitCode(s: Spawned) ?u32 {
        var code: u32 = 0;
        if (Threading.WaitForSingleObject(s.handle, 0) != .WAIT_OBJECT_0 or !sys.ok(Threading.GetExitCodeProcess(s.handle, &code))) return null;
        return code;
    }

    /// Ends it and waits for it.
    pub fn kill(s: Spawned) void {
        _ = Threading.TerminateProcess(s.handle, 1);
        _ = Threading.WaitForSingleObject(s.handle, std.math.maxInt(u32));
    }

    pub fn close(s: Spawned) void {
        if (s.thread) |t| _ = F.CloseHandle(t);
        _ = F.CloseHandle(s.handle);
    }
};

pub const SpawnOptions = struct {
    /// Without our console, and carrying on once we've gone.
    detached: bool = false,

    /// Where it starts. Ours if null.
    cwd: ?[]const u8 = null,

    /// Paused before any of its code runs, until `go`.
    paused: bool = false,

    /// Its stdin and stdout, the only handle of ours it inherits. None if null.
    stdio: ?pipe.End = null,

    /// Set in its environment, on top of ours.
    env: []const Variable = &.{},
};

pub const Variable = struct { name: []const u8, value: []const u8 };

/// Our environment with `more` in it, as Windows takes one.
fn environment(gpa: std.mem.Allocator, more: []const Variable) error{ OutOfMemory, Unexpected }![:0]u16 {
    const Environment = sys.Win32.System.Environment;
    const ours: [*:0]const u16 = @ptrCast(Environment.GetEnvironmentStringsW() orelse return error.Unexpected);
    defer _ = Environment.FreeEnvironmentStringsW(@constCast(&ours[0]));
    var out: std.ArrayList(u16) = .empty;
    defer out.deinit(gpa);
    var at = ours;
    next: while (at[0] != 0) {
        const one = std.mem.span(at);
        at += one.len + 1;
        for (more) |v| {
            const name = try sys.wide(gpa, v.name) orelse return error.Unexpected;
            defer gpa.free(name);
            if (one.len > name.len and one[name.len] == '=' and std.os.windows.eqlIgnoreCaseWtf16(one[0..name.len], name)) continue :next;
        }
        try out.appendSlice(gpa, one);
        try out.append(gpa, 0);
    }
    for (more) |v| for ([_][]const u8{ v.name, "=", v.value, "\x00" }) |part| {
        const text = std.unicode.wtf8ToWtf16LeAlloc(gpa, part) catch |err| return if (err == error.OutOfMemory) error.OutOfMemory else error.Unexpected;
        defer gpa.free(text);
        try out.appendSlice(gpa, text);
    };
    return out.toOwnedSliceSentinel(gpa, 0);
}

/// Starts `exe` with `args`. Only allocates from `gpa`.
pub fn spawn(gpa: std.mem.Allocator, exe: []const u8, args: []const []const u8, options: SpawnOptions) error{ OutOfMemory, NotFound, Unexpected }!Spawned {
    var cmd: std.ArrayList(u8) = .empty;
    defer cmd.deinit(gpa);
    try appendQuoted(gpa, &cmd, exe);
    for (args) |arg| {
        try cmd.append(gpa, ' ');
        try appendQuoted(gpa, &cmd, arg);
    }
    const exe_w = try sys.wide(gpa, exe) orelse return error.NotFound;
    defer gpa.free(exe_w);
    // It may write to the command line, so it gets its own copy
    const cmd_w = try sys.wide(gpa, cmd.items) orelse return error.Unexpected;
    defer gpa.free(cmd_w);
    const cwd_w = if (options.cwd) |d| try sys.wide(gpa, d) orelse return error.NotFound else null;
    defer if (cwd_w) |d| gpa.free(d);
    const env = if (options.env.len > 0) try environment(gpa, options.env) else null;
    defer if (env) |e| gpa.free(e);
    var si: Threading.STARTUPINFOEXW = .{ .StartupInfo = .{ .cb = @sizeOf(Threading.STARTUPINFOEXW) } };
    var room: [64]usize = undefined;
    var size: usize = @sizeOf(@TypeOf(room));
    const list: Threading.LPPROC_THREAD_ATTRIBUTE_LIST = @fromBackingInt(@bitCast(@intFromPtr(&room)));
    var listed = false;
    defer if (listed) Threading.DeleteProcThreadAttributeList(list);
    var handles: [1]F.HANDLE = undefined;
    if (options.stdio) |end| {
        handles = .{end.handle};
        // Made inheritable this late so no other new process gets it
        if (!sys.ok(F.SetHandleInformation(end.handle, 1, .{ .HANDLE_FLAG_INHERIT = true }))) return error.Unexpected;
        listed = sys.ok(Threading.InitializeProcThreadAttributeList(list, 1, 0, &size));
        if (!listed or !sys.ok(Threading.UpdateProcThreadAttribute(list, 0, Threading.PROC_THREAD_ATTRIBUTE_HANDLE_LIST, @ptrCast(&handles), @sizeOf(@TypeOf(handles)), null, null))) return error.Unexpected;
        si.lpAttributeList = list;
        si.StartupInfo.dwFlags = .{ .STARTF_USESTDHANDLES = true };
        si.StartupInfo.hStdInput = end.handle;
        si.StartupInfo.hStdOutput = end.handle;
    }
    var pi: Threading.PROCESS_INFORMATION = .{};
    const flags: Threading.PROCESS_CREATION_FLAGS = .{ .DETACHED_PROCESS = options.detached, .CREATE_NEW_PROCESS_GROUP = options.detached, .CREATE_SUSPENDED = options.paused, .CREATE_UNICODE_ENVIRONMENT = env != null, .EXTENDED_STARTUPINFO_PRESENT = true };
    if (!sys.ok(Threading.CreateProcessW(exe_w, &cmd_w[0], null, null, sys.of(options.stdio != null), flags, if (env) |e| e.ptr else null, if (cwd_w) |d| d else null, &si.StartupInfo, &pi))) {
        return switch (F.GetLastError()) {
            .ERROR_FILE_NOT_FOUND, .ERROR_PATH_NOT_FOUND, .ERROR_DIRECTORY => error.NotFound,
            else => error.Unexpected,
        };
    }
    if (!options.paused) {
        _ = F.CloseHandle(pi.hThread);
        return .{ .pid = pi.dwProcessId, .handle = pi.hProcess };
    }
    return .{ .pid = pi.dwProcessId, .handle = pi.hProcess, .thread = pi.hThread };
}

/// Starts `exe` as administrator, hidden. Windows asks the player first, over the window in front, and this waits for the answer.
/// `Declined` if they say no.
pub fn spawnElevated(gpa: std.mem.Allocator, exe: []const u8, args: []const []const u8) error{ OutOfMemory, NotFound, Declined, Unexpected }!Spawned {
    var line: std.ArrayList(u8) = .empty;
    defer line.deinit(gpa);
    for (args) |arg| {
        if (line.items.len > 0) try line.append(gpa, ' ');
        try appendQuoted(gpa, &line, arg);
    }
    const exe_w = try sys.wide(gpa, exe) orelse return error.NotFound;
    defer gpa.free(exe_w);
    const line_w = try sys.wide(gpa, line.items) orelse return error.Unexpected;
    defer gpa.free(line_w);
    const Shell = sys.Win32.UI.Shell;
    var info: Shell.SHELLEXECUTEINFOW = std.mem.zeroes(Shell.SHELLEXECUTEINFOW);
    info.cbSize = @sizeOf(Shell.SHELLEXECUTEINFOW);
    info.fMask = Shell.SEE_MASK_NOCLOSEPROCESS | Shell.SEE_MASK_NOASYNC | Shell.SEE_MASK_FLAG_NO_UI;
    // Else the question only blinks in the taskbar
    info.hwnd = sys.Win32.UI.WindowsAndMessaging.GetForegroundWindow();
    info.lpVerb = std.unicode.utf8ToUtf16LeStringLiteral("runas");
    info.lpFile = exe_w;
    info.lpParameters = line_w;
    if (!sys.ok(Shell.ShellExecuteExW(&info))) return switch (F.GetLastError()) {
        .ERROR_CANCELLED => error.Declined,
        .ERROR_FILE_NOT_FOUND, .ERROR_PATH_NOT_FOUND => error.NotFound,
        else => error.Unexpected,
    };
    return .{ .pid = Threading.GetProcessId(info.hProcess), .handle = info.hProcess };
}

/// Ends this process now, running none of its shutdown code.
pub fn abort(code: u32) noreturn {
    _ = Threading.TerminateProcess(Threading.GetCurrentProcess(), code);
    unreachable;
}

/// Opens `target`, a link like `steam://rungameid/1` or a file, as the shell would.
pub fn open(gpa: std.mem.Allocator, target: []const u8) error{ OutOfMemory, NotFound, Unexpected }!void {
    const w = try sys.wide(gpa, target) orelse return error.NotFound;
    defer gpa.free(w);
    const Shell = sys.Win32.UI.Shell;
    // Above 32 is success
    const got: usize = @bitCast(@backingInt(Shell.ShellExecuteW(@bitCast(@as(usize, 0)), std.unicode.utf8ToUtf16LeStringLiteral("open"), w, null, null, .SW_SHOWNORMAL)));
    if (got <= 32) return if (got == 2 or got == 3) error.NotFound else error.Unexpected;
}

/// Opens the folder containing `path`, with it selected.
pub fn showFile(gpa: std.mem.Allocator, path: []const u8) error{ OutOfMemory, NotFound, Unexpected }!void {
    const args = try std.fmt.allocPrint(gpa, "/select,\"{s}\"", .{path});
    defer gpa.free(args);
    const w = try sys.wide(gpa, args) orelse return error.NotFound;
    defer gpa.free(w);
    const L = std.unicode.utf8ToUtf16LeStringLiteral;
    const got: usize = @bitCast(@backingInt(sys.Win32.UI.Shell.ShellExecuteW(@bitCast(@as(usize, 0)), L("open"), L("explorer.exe"), w, null, .SW_SHOWNORMAL)));
    if (got <= 32) return error.Unexpected;
}

/// The full path of `pid`'s exe.
pub fn imagePathAlloc(gpa: std.mem.Allocator, pid: u32) error{ OutOfMemory, Unexpected }![]u8 {
    const h = sys.opt(Threading.OpenProcess(.{ .PROCESS_QUERY_LIMITED_INFORMATION = true }, sys.of(false), pid)) orelse return error.Unexpected;
    defer _ = F.CloseHandle(h);
    var buf: [32768]u16 = undefined;
    var len: u32 = buf.len;
    if (!sys.ok(Threading.QueryFullProcessImageNameW(h, .PROCESS_NAME_WIN32, &buf[0], &len))) return error.Unexpected;
    return std.unicode.wtf16LeToWtf8Alloc(gpa, buf[0..len]);
}

/// Ends `pid` and waits for it. False if it can't.
pub fn kill(pid: u32) bool {
    const h = sys.opt(Threading.OpenProcess(.{ .PROCESS_TERMINATE = true, .PROCESS_SYNCHRONIZE = true }, sys.of(false), pid)) orelse return false;
    defer _ = F.CloseHandle(h);
    const s: Spawned = .{ .pid = pid, .handle = h };
    s.kill();
    return true;
}

/// Whether `pid` ends within `ms`, or has already. One we can't open counts as ended.
pub fn exitsWithin(pid: u32, ms: u32) bool {
    const h = sys.opt(Threading.OpenProcess(.{ .PROCESS_SYNCHRONIZE = true }, sys.of(false), pid)) orelse return true;
    defer _ = F.CloseHandle(h);
    return @backingInt(Threading.WaitForSingleObject(h, ms)) == 0;
}

/// Whether nothing runs as `pid`. One we can't open is there.
pub fn isGone(pid: u32) bool {
    const h = sys.opt(Threading.OpenProcess(.{ .PROCESS_SYNCHRONIZE = true }, sys.of(false), pid)) orelse return F.GetLastError() == .ERROR_INVALID_PARAMETER;
    defer _ = F.CloseHandle(h);
    return @backingInt(Threading.WaitForSingleObject(h, 0)) == 0;
}

/// As the C runtime splits a command line back into arguments.
fn appendQuoted(gpa: std.mem.Allocator, out: *std.ArrayList(u8), arg: []const u8) error{OutOfMemory}!void {
    if (arg.len > 0 and std.mem.indexOfAny(u8, arg, " \t\"") == null) return out.appendSlice(gpa, arg);
    try out.append(gpa, '"');
    var slashes: usize = 0;
    for (arg) |c| {
        if (c == '\\') {
            slashes += 1;
            continue;
        }
        // Backslashes before a quote are doubled, and the quote escaped
        try out.appendNTimes(gpa, '\\', if (c == '"') slashes * 2 + 1 else slashes);
        slashes = 0;
        try out.append(gpa, c);
    }
    try out.appendNTimes(gpa, '\\', slashes * 2);
    try out.append(gpa, '"');
}

fn snapshot(flags: ToolHelp.CREATE_TOOLHELP_SNAPSHOT_FLAGS, pid: u32) error{Unexpected}!F.HANDLE {
    // It fails while the process is loading or freeing a DLL
    for (0..100) |_| {
        const snap = ToolHelp.CreateToolhelp32Snapshot(flags, pid);
        if (@backingInt(snap) != @backingInt(F.INVALID_HANDLE_VALUE)) return snap;
        if (F.GetLastError() != .ERROR_BAD_LENGTH) break;
    }
    return error.Unexpected;
}

const tests = struct {
    const lib_atomic = @import("lib_atomic");

    const testing = std.testing;

    test "this process among them, with kernel32 loaded" {
        const pid = std.os.windows.GetCurrentProcessId();
        var ps: Processes = try .init();
        defer ps.deinit();
        while (ps.next()) |e| {
            if (e.pid == pid) break;
        } else return error.TestUnexpectedResult;
        var ms: Modules = try .init(pid);
        defer ms.deinit();
        while (ms.next()) |name| {
            if (std.ascii.eqlIgnoreCase(name, "kernel32.dll")) break;
        } else return error.TestUnexpectedResult;
    }

    test "what's loaded, while DLLs come and go" {
        const Loading = struct {
            var stop: lib_atomic.Value(bool) = .init(false);

            fn run(_: void) void {
                const L = sys.Win32.System.LibraryLoader;
                while (!stop.load(.acquire)) _ = F.FreeLibrary(L.LoadLibraryW(std.unicode.utf8ToUtf16LeStringLiteral("winmm.dll")));
            }
        };
        const loading = try @import("thread.zig").spawn("test", {}, Loading.run);
        defer loading.join();
        defer Loading.stop.store(true, .release);
        for (0..5000) |_| {
            var ms: Modules = try .init(std.os.windows.GetCurrentProcessId());
            defer ms.deinit();
            while (ms.next()) |name| {
                if (std.ascii.eqlIgnoreCase(name, "kernel32.dll")) break;
            } else return error.TestUnexpectedResult;
        }
    }

    test "this process's memory" {
        const m = memory();
        try testing.expect(m.private > 0 and m.working_set > 0 and m.peak_working_set >= m.working_set);
    }

    test "quoting" {
        var out: std.ArrayList(u8) = .empty;
        defer out.deinit(testing.allocator);
        for ([_][]const u8{ "plain", " ", "C:\\a b\\", "say \"hi\"" }) |arg| try appendQuoted(testing.allocator, &out, arg);
        try testing.expectEqualStrings("plain\" \"\"C:\\a b\\\\\"\"say \\\"hi\\\"\"", out.items);
    }

    test "a process started, then killed" {
        const cmd = (try envAlloc(testing.allocator, "ComSpec")).?;
        defer testing.allocator.free(cmd);
        const s = try spawn(testing.allocator, cmd, &.{ "/c", "pause" }, .{ .detached = true, .cwd = "C:\\" });
        defer s.close();
        try testing.expect(!exitsWithin(s.pid, 0));
        const image = try imagePathAlloc(testing.allocator, s.pid);
        defer testing.allocator.free(image);
        // WoW64 may give SysWOW64's
        try testing.expect(std.ascii.endsWithIgnoreCase(image, "\\cmd.exe"));
        try testing.expect(kill(s.pid));
        try testing.expect(exitsWithin(s.pid, 0));
        var code: u32 = 0;
        try testing.expect(sys.ok(Threading.GetExitCodeProcess(s.handle, &code)));
        try testing.expectEqual(1, code);
        try testing.expectError(error.NotFound, spawn(testing.allocator, "C:\\example\\none.exe", &.{}, .{}));
    }

    test "a process given more in its environment" {
        const cmd = (try envAlloc(testing.allocator, "ComSpec")).?;
        defer testing.allocator.free(cmd);
        // Ours is still there, but for what's given in its place
        const check = "if \"%WRAITH_EXAMPLE%\"==\"12 3\" if \"%os%\"==\"other\" if defined SystemRoot exit 7";
        const s = try spawn(testing.allocator, cmd, &.{ "/s", "/c", check }, .{ .detached = true, .env = &.{ .{ .name = "WRAITH_EXAMPLE", .value = "12 3" }, .{ .name = "os", .value = "other" } } });
        defer s.close();
        try testing.expect(exitsWithin(s.pid, 10_000));
        try testing.expectEqual(7, s.exitCode());
    }

    test "an environment variable, or null" {
        const windir = (try envAlloc(testing.allocator, "SystemRoot")).?;
        defer testing.allocator.free(windir);
        try testing.expect(windir.len > 0);
        try testing.expectEqual(null, try envAlloc(testing.allocator, "WRAITH_NOT_SET_EXAMPLE"));
    }
};

test {
    _ = tests;
}
