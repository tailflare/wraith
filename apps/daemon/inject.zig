//! Loads DLLs into other processes and calls into them, including 32-bit ones from x64.

const std = @import("std");
const builtin = @import("builtin");
const os = @import("lib_os");
const L = @import("shared_link").Link;
const sys = os.sys;
const F = sys.Win32.Foundation;
const Threading = sys.Win32.System.Threading;
const Memory = sys.Win32.System.Memory;
const Debug = sys.Win32.System.Diagnostics.Debug;
const ToolHelp = sys.Win32.System.Diagnostics.ToolHelp;
const Machine = sys.Win32.System.SystemInformation.IMAGE_FILE_MACHINE;
const Native = sys.Win32.System.Native;

pub const Error = error{ NotFound, Denied, ArchMismatch, TimedOut, Exited, Failed, OutOfMemory };

pub const Arch = enum { x86, x64 };

pub const self_arch: Arch = if (builtin.cpu.arch == .x86) .x86 else .x64;

const call_ms = 30_000;

/// How long a call into a paused process can take before resuming it, as it may need a lock a paused thread holds.
const stall_ms = 250;

/// A jump to itself.
const spin = [_]u8{ 0xEB, 0xFE };

/// How long a process just started has to get its loader up.
const ready_ms = 5000;

/// Another process, opened for injecting.
pub const Process = struct {
    pid: u32,
    handle: F.HANDLE,
    arch: Arch,

    /// It hasn't set up what its thread callbacks use yet, so calls end with none.
    is_starting: bool = false,

    /// `ArchMismatch` for an x64 one from x86.
    pub fn open(pid: u32) Error!Process {
        const access: Threading.PROCESS_ACCESS_RIGHTS = .{ .PROCESS_CREATE_THREAD = true, .PROCESS_VM_OPERATION = true, .PROCESS_VM_READ = true, .PROCESS_VM_WRITE = true, .PROCESS_QUERY_INFORMATION = true, .PROCESS_SYNCHRONIZE = true, .PROCESS_SUSPEND_RESUME = true };
        const handle = sys.opt(Threading.OpenProcess(access, sys.of(false), pid)) orelse return lastError();
        errdefer _ = F.CloseHandle(handle);
        const arch = try archOf(handle);
        if (arch == .x64 and self_arch == .x86) return error.ArchMismatch;
        return .{ .pid = pid, .handle = handle, .arch = arch };
    }

    pub fn close(p: Process) void {
        _ = F.CloseHandle(p.handle);
    }

    /// A module's base by file name, any case, 32-bit ones too. Null if it isn't loaded.
    pub fn findModule(p: Process, name: []const u8) Error!?usize {
        return p.findBy(name, .name);
    }

    /// Whether one's loaded, without waiting for a process that's just started.
    pub fn hasModule(p: Process, name: []const u8) bool {
        return (p.findModuleNow(name, .name) catch null) != null;
    }

    /// A module's base by its full path, any case, as two of one name can be loaded from different folders.
    pub fn findModuleAt(p: Process, path: []const u8) Error!?usize {
        return p.findBy(path, .path);
    }

    fn findBy(p: Process, name: []const u8, by: By) Error!?usize {
        // A process just started can't list them for a moment
        for (0..50) |i| {
            if (i != 0) os.thread.sleepMs(10);
            return p.findModuleNow(name, by) catch |err| switch (err) {
                error.TimedOut => continue,
                else => return err,
            };
        }
        return error.Failed;
    }

    const By = enum { name, path };

    fn findModuleNow(p: Process, name: []const u8, by: By) Error!?usize {
        const snap = ToolHelp.CreateToolhelp32Snapshot(.{ .TH32CS_SNAPMODULE = true, .TH32CS_SNAPMODULE32 = true }, p.pid);
        if (@backingInt(snap) == @backingInt(F.INVALID_HANDLE_VALUE)) return error.TimedOut;
        defer _ = F.CloseHandle(snap);
        var e: ToolHelp.MODULEENTRY32W = .{ .dwSize = @sizeOf(ToolHelp.MODULEENTRY32W) };
        var ok = sys.ok(ToolHelp.Module32FirstW(snap, &e));
        if (!ok) return error.TimedOut;
        while (ok) : (ok = sys.ok(ToolHelp.Module32NextW(snap, &e))) {
            if (nameEquals(switch (by) {
                .name => &e.szModule,
                .path => &e.szExePath,
            }, name)) return @intFromPtr(e.modBaseAddr);
        }
        return null;
    }

    /// An export's address, read from the module in the process, so in its own bitness. Follows forwards.
    pub fn findExport(p: Process, gpa: std.mem.Allocator, base: usize, name: []const u8) Error!usize {
        var dos: [64]u8 = undefined;
        try p.read(base, &dos);
        if (!std.mem.eql(u8, dos[0..2], "MZ")) return error.Failed;
        const nt = base + std.mem.readInt(u32, dos[60..64], .little);
        var head: [26]u8 = undefined;
        try p.read(nt, &head);
        if (!std.mem.eql(u8, head[0..4], "PE\x00\x00")) return error.Failed;
        // PE32 and PE32+ keep the export directory at different offsets
        const plus = std.mem.readInt(u16, head[24..26], .little) == 0x20B;
        var dir: [8]u8 = undefined;
        try p.read(nt + 24 + @as(usize, if (plus) 112 else 96), &dir);
        const dir_rva = std.mem.readInt(u32, dir[0..4], .little);
        const dir_size = std.mem.readInt(u32, dir[4..8], .little);
        if (dir_rva == 0) return error.NotFound;

        var ed: [40]u8 = undefined;
        try p.read(base + dir_rva, &ed);
        const funcs = std.mem.readInt(u32, ed[20..24], .little);
        const count = std.mem.readInt(u32, ed[24..28], .little);
        const names = try gpa.alloc(u32, count);
        defer gpa.free(names);
        try p.read(base + std.mem.readInt(u32, ed[32..36], .little), std.mem.sliceAsBytes(names));
        const ordinals = try gpa.alloc(u16, count);
        defer gpa.free(ordinals);
        try p.read(base + std.mem.readInt(u32, ed[36..40], .little), std.mem.sliceAsBytes(ordinals));

        // As much of each as tells, with room for `_` and `@`
        const start = try gpa.alloc(u8, name.len + 2);
        defer gpa.free(start);
        const index = for (names, 0..) |at, i| {
            if (nameMatches(try p.readStart(base + at, start), name)) break i;
        } else return error.NotFound;
        if (ordinals[index] >= funcs) return error.Failed;
        var rva_bytes: [4]u8 = undefined;
        try p.read(base + std.mem.readInt(u32, ed[28..32], .little) + @as(usize, ordinals[index]) * 4, &rva_bytes);
        const rva = std.mem.readInt(u32, &rva_bytes, .little);

        // Inside the export directory is a forward, like `NTDLL.RtlAllocateHeap`
        if (rva >= dir_rva and rva < dir_rva + dir_size) {
            const forward = try p.readString(gpa, base + rva);
            defer gpa.free(forward);
            const dot = std.mem.lastIndexOfScalar(u8, forward, '.') orelse return error.Failed;
            const dll_name = try std.fmt.allocPrint(gpa, "{s}.dll", .{forward[0..dot]});
            defer gpa.free(dll_name);
            const to = try p.findModule(dll_name) orelse return error.NotFound;
            return p.findExport(gpa, to, forward[dot + 1 ..]);
        }
        return base + rva;
    }

    /// Loads the DLL at `path` with the process's own `LoadLibraryW`.
    pub fn load(p: Process, gpa: std.mem.Allocator, path: []const u8) Error!void {
        // A new process may not have it yet
        try p.waitModule("kernel32.dll");
        return p.loadPaused(gpa, path, null);
    }

    /// Releases one load of the module at `base`.
    pub fn unloadModule(p: Process, gpa: std.mem.Allocator, base: usize) Error!void {
        const kernel32 = try p.findModule("kernel32.dll") orelse return error.Failed;
        _ = try p.call(try p.findExport(gpa, kernel32, "FreeLibrary"), base);
    }

    /// Has a paused or starting process spin at its entry point until `release`. One past it goes on.
    pub fn holdAtEntry(p: Process) Error!L.Held {
        var info: Threading.PROCESS_BASIC_INFORMATION = undefined;
        if (@backingInt(Native.NtQueryInformationProcess(p.handle, .ProcessBasicInformation, @ptrCast(&info), @sizeOf(@TypeOf(info)), null)) < 0) return error.Failed;
        // The PEB at our bitness, which has the exe's base for a WoW64 one too
        var word: [@sizeOf(usize)]u8 = undefined;
        try p.read(@intFromPtr(info.PebBaseAddress) + 2 * @sizeOf(usize), &word);
        const base = std.mem.readInt(usize, &word, .little);
        var dos: [64]u8 = undefined;
        try p.read(base, &dos);
        if (!std.mem.eql(u8, dos[0..2], "MZ")) return error.Failed;
        var rva: [4]u8 = undefined;
        try p.read(base + std.mem.readInt(u32, dos[60..64], .little) + 40, &rva);
        const at = base + std.mem.readInt(u32, &rva, .little);
        var held: L.Held = .{ .at = at, .size = spin.len };
        try p.read(at, held.was[0..spin.len]);
        // Another daemon's, which lets it go
        if (std.mem.eql(u8, held.was[0..spin.len], &spin)) return .{ .at = at };
        try p.patch(at, &spin);
        return held;
    }

    /// Lets one held at its entry point go on.
    pub fn release(p: Process, held: L.Held) void {
        if (held.size == 0) return;
        // Something else can be holding it there too, which puts our spin back as it lets go
        for (0..ready_ms) |_| {
            var now: [spin.len]u8 = undefined;
            p.read(@intCast(held.at), &now) catch return;
            if (std.mem.eql(u8, &now, &spin)) break;
            if (p.exited()) return;
            os.thread.sleepMs(1);
        } else return;
        p.patch(@intCast(held.at), held.was[0..held.size]) catch {};
    }

    /// Waits for a process just let go to load `name`.
    pub fn waitModule(p: Process, name: []const u8) Error!void {
        var waited: u32 = 0;
        while (true) : (waited += 1) {
            if (p.exited()) return error.Exited;
            if (p.hasModule(name)) return;
            if (waited >= ready_ms) return error.TimedOut;
            os.thread.sleepMs(1);
        }
    }

    /// Pauses it, as one that's running there could read half of it.
    fn patch(p: Process, at: usize, bytes: []const u8) Error!void {
        try p.pause();
        defer p.unpause();
        var was: Memory.PAGE_PROTECTION_FLAGS = undefined;
        if (!sys.ok(Memory.VirtualProtectEx(p.handle, @ptrFromInt(at), bytes.len, .{ .PAGE_EXECUTE_READWRITE = true }, &was))) return lastError();
        defer {
            var unused: Memory.PAGE_PROTECTION_FLAGS = undefined;
            _ = Memory.VirtualProtectEx(p.handle, @ptrFromInt(at), bytes.len, was, &unused);
        }
        if (!sys.ok(Debug.WriteProcessMemory(p.handle, @ptrFromInt(at), @constCast(bytes.ptr), bytes.len, null))) return lastError();
        _ = Debug.FlushInstructionCache(p.handle, @ptrFromInt(at), bytes.len);
    }

    /// Like `load`, for a new process. Holds it so the DLL loads before its own code runs.
    pub fn loadStarting(p: Process, gpa: std.mem.Allocator, path: []const u8) Error!void {
        var paused = false;
        defer if (paused) p.unpause();
        var waited: u32 = 0;
        while (true) {
            if (p.exited()) return error.Exited;
            try p.pause();
            paused = true;
            // Up once kernel32's listed
            if ((p.findModuleNow("kernel32.dll", .name) catch null) != null) break;
            p.unpause();
            paused = false;
            if (waited >= ready_ms) return error.TimedOut;
            os.thread.sleepMs(1);
            waited += 1;
        }
        try p.loadPaused(gpa, path, &paused);
    }

    fn loadPaused(p: Process, gpa: std.mem.Allocator, path: []const u8, paused: ?*bool) Error!void {
        const kernel32 = try p.findModule("kernel32.dll") orelse return error.Failed;
        const load_library = try p.findExport(gpa, kernel32, "LoadLibraryW");
        const wide = std.unicode.utf8ToUtf16LeAllocZ(gpa, path) catch return error.Failed;
        defer gpa.free(wide);
        const at = try p.put(std.mem.sliceAsBytes(wide[0 .. wide.len + 1]));
        defer p.free(at);
        // The module's base cut to 32 bits, 0 for failing
        if (try p.callPaused(load_library, at, paused) == 0) return error.Failed;
    }

    /// Copies `bytes` into new memory there. Free with `free`.
    pub fn put(p: Process, bytes: []const u8) Error!usize {
        const at = Memory.VirtualAllocEx(p.handle, null, bytes.len, .{ .MEM_COMMIT = true, .MEM_RESERVE = true }, .{ .PAGE_READWRITE = true }) orelse return lastError();
        errdefer p.free(@intFromPtr(at));
        if (!sys.ok(Debug.WriteProcessMemory(p.handle, at, @constCast(bytes.ptr), bytes.len, null))) return lastError();
        return @intFromPtr(at);
    }

    pub fn free(p: Process, at: usize) void {
        _ = Memory.VirtualFreeEx(p.handle, @ptrFromInt(at), 0, .MEM_RELEASE);
    }

    /// Calls `address` with `arg` on a new thread there, giving its exit code.
    pub fn call(p: Process, address: usize, arg: usize) Error!u32 {
        return p.callPaused(address, arg, null);
    }

    /// Lets a paused process go if the call stalls.
    fn callPaused(p: Process, address: usize, arg: usize, paused: ?*bool) Error!u32 {
        const quiet: ?usize = if (p.is_starting) try p.putQuiet(address) else null;
        // It may still be running there if it timed out
        var running = false;
        defer if (quiet) |at| if (!running) p.free(at);
        const thread = sys.opt(Threading.CreateRemoteThread(p.handle, null, 0, @ptrFromInt(quiet orelse address), @ptrFromInt(arg), 0, null)) orelse return lastError();
        defer _ = F.CloseHandle(thread);
        running = true;
        if (paused) |was| if (was.* and !try p.waitFor(thread, stall_ms)) {
            p.unpause();
            was.* = false;
        };
        if (!try p.waitFor(thread, call_ms)) return error.TimedOut;
        running = false;
        var code: u32 = 0;
        if (!sys.ok(Threading.GetExitCodeThread(thread, &code))) return error.Failed;
        return code;
    }

    /// Code there that calls `address`, then ends its thread with no callbacks. Free with `free`.
    fn putQuiet(p: Process, address: usize) Error!usize {
        const kernel32 = try p.findModule("kernel32.dll") orelse return error.Failed;
        const end = try p.findExport(std.heap.page_allocator, kernel32, "TerminateThread");
        var buffer: [64]u8 = undefined;
        const code = quietCode(&buffer, p.arch, address, end);
        const at = Memory.VirtualAllocEx(p.handle, null, code.len, .{ .MEM_COMMIT = true, .MEM_RESERVE = true }, .{ .PAGE_EXECUTE_READWRITE = true }) orelse return lastError();
        errdefer p.free(@intFromPtr(at));
        if (!sys.ok(Debug.WriteProcessMemory(p.handle, at, @constCast(code.ptr), code.len, null))) return lastError();
        _ = Debug.FlushInstructionCache(p.handle, at, code.len);
        return @intFromPtr(at);
    }

    /// False if it timed out.
    fn waitFor(p: Process, thread: F.HANDLE, ms: u32) Error!bool {
        var handles = [_]F.HANDLE{ thread, p.handle };
        return switch (@backingInt(Threading.WaitForMultipleObjects(handles.len, &handles[0], sys.of(false), ms))) {
            0 => true,
            1 => error.Exited,
            @backingInt(F.WAIT_EVENT.WAIT_TIMEOUT) => false,
            else => error.Failed,
        };
    }

    /// Counted, so each needs an `unpause`.
    pub fn pause(p: Process) Error!void {
        if (@backingInt(Native.NtSuspendProcess(p.handle)) < 0) return error.Failed;
    }

    pub fn unpause(p: Process) void {
        _ = Native.NtResumeProcess(p.handle);
    }

    pub fn exited(p: Process) bool {
        return @backingInt(Threading.WaitForSingleObject(p.handle, 0)) == 0;
    }

    pub fn read(p: Process, at: usize, into: []u8) Error!void {
        var n: usize = 0;
        if (!sys.ok(Debug.ReadProcessMemory(p.handle, @ptrFromInt(at), into.ptr, into.len, &n)) or n != into.len) return error.Failed;
    }

    /// The zero-ended text at `at`, or as much of it as `buf` has room for.
    fn readStart(p: Process, at: usize, buf: []u8) Error![]const u8 {
        if (p.read(at, buf)) return std.mem.sliceTo(buf, 0) else |_| {}
        // It may end just before what can't be read
        for (buf, 0..) |*b, i| {
            p.read(at + i, b[0..1]) catch |err| return if (i == 0) err else buf[0..i];
            if (b.* == 0) return buf[0..i];
        }
        return buf;
    }

    /// The whole of it.
    fn readString(p: Process, gpa: std.mem.Allocator, at: usize) Error![]u8 {
        var out: std.ArrayList(u8) = .empty;
        errdefer out.deinit(gpa);
        while (true) {
            var chunk: [64]u8 = undefined;
            const got = try p.readStart(at + out.items.len, &chunk);
            try out.appendSlice(gpa, got);
            if (got.len < chunk.len) return out.toOwnedSlice(gpa);
        }
    }
};

/// Of any process Windows lets us ask about.
pub fn archOfPid(pid: u32) Error!Arch {
    const handle = sys.opt(Threading.OpenProcess(.{ .PROCESS_QUERY_LIMITED_INFORMATION = true }, sys.of(false), pid)) orelse return lastError();
    defer _ = F.CloseHandle(handle);
    return archOf(handle);
}

fn archOf(handle: F.HANDLE) Error!Arch {
    var process: Machine = .IMAGE_FILE_MACHINE_UNKNOWN;
    var native: Machine = .IMAGE_FILE_MACHINE_UNKNOWN;
    if (!sys.ok(Threading.IsWow64Process2(handle, &process, &native))) return error.Failed;
    // Unknown means it isn't under WoW64
    return switch (if (process == .IMAGE_FILE_MACHINE_UNKNOWN) native else process) {
        .IMAGE_FILE_MACHINE_I386 => .x86,
        .IMAGE_FILE_MACHINE_AMD64 => .x64,
        else => error.ArchMismatch,
    };
}

/// ASCII in any case, the rest as it is.
fn nameEquals(wide: []const u16, name: []const u8) bool {
    var w = std.unicode.Utf16LeIterator.init(std.mem.sliceTo(wide, 0));
    var n = (std.unicode.Utf8View.init(name) catch return false).iterator();
    while (true) {
        const x = w.nextCodepoint() catch return false;
        const y = n.nextCodepoint();
        if (x == null or y == null) return x == null and y == null;
        if (lower(x.?) != lower(y.?)) return false;
    }
}

fn lower(c: u21) u21 {
    return if (c < 0x80) std.ascii.toLower(@intCast(c)) else c;
}

/// Allows x86 stdcall names like `name@8`, or MSVC's `_name@8`.
fn nameMatches(got: []const u8, name: []const u8) bool {
    if (std.mem.eql(u8, got, name)) return true;
    const at = std.mem.lastIndexOfScalar(u8, got, '@') orelse got.len;
    return at < got.len and std.mem.eql(u8, std.mem.trimStart(u8, got[0..at], "_"), name);
}

fn lastError() Error {
    return switch (F.GetLastError()) {
        .ERROR_ACCESS_DENIED => error.Denied,
        .ERROR_INVALID_PARAMETER => error.NotFound,
        else => error.Failed,
    };
}

/// A thread's start that calls `address`, then `end` (`TerminateThread`) on itself with what it gave.
fn quietCode(buffer: *[64]u8, arch: Arch, address: usize, end: usize) []const u8 {
    var w: std.Io.Writer = .fixed(buffer);
    write(&w, arch, address, end) catch unreachable;
    return w.buffered();
}

fn write(w: *std.Io.Writer, arch: Arch, address: usize, end: usize) std.Io.Writer.Error!void {
    switch (arch) {
        .x64 => {
            // sub rsp, 28h / mov rax, address / call rax
            try w.writeAll(&.{ 0x48, 0x83, 0xEC, 0x28, 0x48, 0xB8 });
            try w.writeInt(u64, address, .little);
            // mov edx, eax / mov rcx, -2 / mov rax, end / call rax
            try w.writeAll(&.{ 0xFF, 0xD0, 0x89, 0xC2, 0x48, 0xC7, 0xC1, 0xFE, 0xFF, 0xFF, 0xFF, 0x48, 0xB8 });
            try w.writeInt(u64, end, .little);
            try w.writeAll(&.{ 0xFF, 0xD0, 0xCC });
        },
        .x86 => {
            // push [esp + 4] / mov eax, address / call eax
            try w.writeAll(&.{ 0xFF, 0x74, 0x24, 0x04, 0xB8 });
            try w.writeInt(u32, @intCast(address), .little);
            // push eax / push -2 / mov eax, end / call eax
            try w.writeAll(&.{ 0xFF, 0xD0, 0x50, 0x6A, 0xFE, 0xB8 });
            try w.writeInt(u32, @intCast(end), .little);
            try w.writeAll(&.{ 0xFF, 0xD0, 0xCC });
        },
    }
}

const tests = struct {
    const testing = std.testing;

    test "a call into one that's starting gives its answer with no thread callbacks" {
        // Only a thread's end with callbacks frees its fiber-local values
        const Called = struct {
            var freed: os.atomic.Value(u32) = .init(0);
            var index: u32 = 0;

            fn free(_: ?*anyopaque) callconv(.winapi) void {
                _ = freed.fetchAdd(1, .monotonic);
            }

            fn run(arg: ?*anyopaque) callconv(.winapi) u32 {
                _ = Threading.FlsSetValue(index, arg);
                return @truncate(@intFromPtr(arg) + 1);
            }
        };
        Called.index = Threading.FlsAlloc(Called.free);
        var p = try Process.open(std.os.windows.GetCurrentProcessId());
        defer p.close();
        try testing.expectEqual(42, try p.call(@intFromPtr(&Called.run), 41));
        try testing.expectEqual(1, Called.freed.load(.monotonic));
        p.is_starting = true;
        try testing.expectEqual(42, try p.call(@intFromPtr(&Called.run), 41));
        try testing.expectEqual(1, Called.freed.load(.monotonic));
    }

    test "it finds modules and exports as Windows does" {
        const p = try Process.open(std.os.windows.GetCurrentProcessId());
        defer p.close();
        try testing.expectEqual(self_arch, p.arch);
        const k32 = (try p.findModule("KERNEL32.dll")).?;
        const Loader = sys.Win32.System.LibraryLoader;
        const module = Loader.GetModuleHandleW(std.unicode.utf8ToUtf16LeStringLiteral("kernel32.dll"));
        try testing.expectEqual(@as(usize, @bitCast(@backingInt(module))), k32);
        try testing.expectEqual(@intFromPtr(Loader.GetProcAddress(module, "LoadLibraryW").?), try p.findExport(testing.allocator, k32, "LoadLibraryW"));
        // Forwarded to ntdll
        try testing.expectEqual(@intFromPtr(Loader.GetProcAddress(module, "HeapAlloc").?), try p.findExport(testing.allocator, k32, "HeapAlloc"));
        try testing.expectEqual(null, try p.findModule("not_loaded_zz.dll"));
    }

    test "a process that isn't there" {
        // Pids are multiples of four, so this is never one
        try testing.expectError(error.NotFound, Process.open(3));
    }

    test "one held at its entry point goes on as it was" {
        const Round = struct {
            fn run(failed: *os.atomic.Value(u32)) void {
                for (0..held_rounds) |_| once() catch {
                    _ = failed.fetchAdd(1, .monotonic);
                };
            }

            fn once() !void {
                const child = try os.process.spawn(std.heap.page_allocator, "C:\\Windows\\System32\\cmd.exe", &.{ "/c", "exit", "7" }, .{ .paused = true, .detached = true });
                defer child.close();
                defer child.kill();
                const p = try Process.open(child.pid);
                defer p.close();
                const held = try p.holdAtEntry();
                child.go();
                // It's spinning by then
                os.thread.sleepMs(30);
                p.release(held);
                if (!os.process.exitsWithin(child.pid, 10_000)) return error.StillHeld;
                try testing.expectEqual(7, child.exitCode());
            }
        };
        var failed: os.atomic.Value(u32) = .init(0);
        var threads: [4]std.Thread = undefined;
        for (&threads) |*t| t.* = try .spawn(.{}, Round.run, .{&failed});
        for (threads) |t| t.join();
        try testing.expectEqual(0, failed.load(.monotonic));
    }

    const held_rounds = 4;

    test "stdcall names" {
        try testing.expect(nameMatches("wraith_init@4", "wraith_init"));
        try testing.expect(nameMatches("_wraith_init@4", "wraith_init"));
        try testing.expect(!nameMatches("wraith_initx", "wraith_init"));
    }
};

test {
    _ = tests;
}
