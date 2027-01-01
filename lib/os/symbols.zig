//! Names code from PDBs on disk, through System32's dbghelp. No symbol server. A module's first lookup reads its PDB, which can be slow.

const std = @import("std");
const sys = @import("sys.zig");
const module = @import("module.zig");
const sync = @import("sync.zig");
const F = sys.Win32.Foundation;
const D = sys.Win32.System.Diagnostics.Debug;
const Threading = sys.Win32.System.Threading;

/// For every dbghelp call, as it isn't thread-safe.
var lock: sync.Mutex = .{};

var state: union(enum) { untried, failed, open: Session } = .untried;

/// `state`'s dbghelp handle.
var this: F.HANDLE = undefined;

const Fns = struct {
    SymSetOptions: D.SymSetOptions_fn,
    SymInitializeW: D.SymInitializeW_fn,
    SymCleanup: D.SymCleanup_fn,
    SymSetSearchPathW: D.SymSetSearchPathW_fn,
    SymLoadModuleExW: D.SymLoadModuleExW_fn,
    SymUnloadModule64: D.SymUnloadModule64_fn,
    SymFromAddrW: D.SymFromAddrW_fn,
    SymGetLineFromAddrW64: D.SymGetLineFromAddrW64_fn,
};

const Session = struct {
    /// For what outlasts a call.
    a: std.mem.Allocator,

    fns: Fns,

    /// Needs query and read rights. Must outlive this.
    process: F.HANDLE,

    /// By base, with a hash of the path to notice another one there.
    given: std.hash_map.Auto(usize, u64) = .empty,

    fn open(a: std.mem.Allocator, process: F.HANDLE) ?Session {
        const base = module.systemBase("dbghelp.dll") catch return null;
        var fns: Fns = undefined;
        inline for (comptime std.meta.fieldNames(Fns)) |name| @field(fns, name) = @ptrFromInt(module.findExport(base, name) orelse return null);
        _ = fns.SymSetOptions(D.SYMOPT_UNDNAME | D.SYMOPT_DEFERRED_LOADS | D.SYMOPT_LOAD_LINES | D.SYMOPT_FAIL_CRITICAL_ERRORS | D.SYMOPT_NO_PROMPTS);
        // Passed as needed, so each PDB is found beside it
        if (!sys.ok(fns.SymInitializeW(process, null, sys.of(false)))) return null;
        return .{ .a = a, .fns = fns, .process = process };
    }

    fn close(s: *Session) void {
        _ = s.fns.SymCleanup(s.process);
        s.given.deinit(s.a);
    }

    fn give(s: *Session, a: std.mem.Allocator, base: usize, size: usize, path: []const u8) error{OutOfMemory}!void {
        const hash = std.hash.Wyhash.hash(0, path);
        if (s.given.get(base)) |old| {
            if (old == hash) return;
            _ = s.fns.SymUnloadModule64(s.process, base);
        }
        const file = try sys.wide(a, path) orelse return;
        defer a.free(file);
        const dir = try sys.wide(a, std.fs.path.dirnameWindows(path) orelse ".") orelse return;
        defer a.free(dir);
        try s.given.put(s.a, base, hash);
        // Its folder first, where a PDB named without one is
        _ = s.fns.SymSetSearchPathW(s.process, dir);
        _ = s.fns.SymLoadModuleExW(s.process, sys.none(F.HANDLE), file, null, base, @intCast(size), null, sys.none(D.SYM_LOAD_FLAGS));
    }

    fn describe(s: *Session, a: std.mem.Allocator, at: usize, name: []const u8) error{OutOfMemory}!?[]u8 {
        var found: D.SYMBOL_INFO_PACKAGEW = .{};
        found.si.SizeOfStruct = @sizeOf(D.SYMBOL_INFOW);
        found.si.MaxNameLen = found.name.len;
        var after: u64 = 0;
        if (!sys.ok(s.fns.SymFromAddrW(s.process, at, &after, &found.si))) return null;
        var out: std.Io.Writer.Allocating = .init(a);
        defer out.deinit();
        const w = &out.writer;
        const symbol: [*]const u16 = &found.si.Name;
        w.print("{s}!{f}+0x{x}", .{ name, std.unicode.fmtUtf16Le(symbol[0..found.si.NameLen]), after }) catch return error.OutOfMemory;
        var line: D.IMAGEHLP_LINEW64 = .{ .SizeOfStruct = @sizeOf(D.IMAGEHLP_LINEW64) };
        var column: u32 = 0;
        if (sys.ok(s.fns.SymGetLineFromAddrW64(s.process, at, &column, &line))) if (line.FileName) |file| {
            const path = std.mem.span(@as([*:0]const u16, @ptrCast(file)));
            const start = if (std.mem.findLastAny(u16, path, &.{ '\\', '/' })) |i| i + 1 else 0;
            w.print(" {f}:{d}", .{ std.unicode.fmtUtf16Le(path[start..]), line.LineNumber }) catch return error.OutOfMemory;
        }
        return try out.toOwnedSlice();
    }
};

/// Like `game.exe!update+0x12 main.zig:34`, as far as known.
pub fn describe(a: std.mem.Allocator, at: usize) error{OutOfMemory}!?[]u8 {
    const base = module.containingBase(at) orelse return null;
    const path = try module.pathOf(a, base);
    defer if (path) |p| a.free(p);
    const name = if (path) |p| std.fs.path.basenameWindows(p) else "?";
    lock.lock();
    defer lock.unlock();
    if (state == .untried) state = if (openThis()) |s| .{ .open = s } else .failed;
    if (state == .open) {
        if (path) |p| try state.open.give(a, base, module.imageSize(base) catch 0, p);
        if (try state.open.describe(a, at, name)) |text| return text;
    }
    return try std.fmt.allocPrint(a, "{s}+0x{x}", .{ name, at - base });
}

/// Its own handle, as a game may use dbghelp with `GetCurrentProcess`.
fn openThis() ?Session {
    const process = sys.opt(Threading.OpenProcess(.{ .PROCESS_QUERY_INFORMATION = true, .PROCESS_VM_READ = true }, sys.of(false), Threading.GetCurrentProcessId())) orelse return null;
    this = process;
    return Session.open(std.heap.page_allocator, process) orelse {
        _ = F.CloseHandle(process);
        return null;
    };
}

/// Describes another process's code.
pub const Remote = struct {
    session: Session,

    pub const Module = struct { base: usize, size: usize, name: []const u8, path: []const u8 };

    /// `process` needs query and read rights, and must outlive this.
    pub fn open(a: std.mem.Allocator, process: F.HANDLE) ?Remote {
        lock.lock();
        defer lock.unlock();
        return .{ .session = Session.open(a, process) orelse return null };
    }

    pub fn close(r: *Remote) void {
        lock.lock();
        defer lock.unlock();
        r.session.close();
    }

    pub fn describe(r: *Remote, a: std.mem.Allocator, at: usize, in: Module) error{OutOfMemory}!?[]u8 {
        lock.lock();
        defer lock.unlock();
        try r.session.give(a, in.base, in.size, in.path);
        return r.session.describe(a, at, in.name);
    }
};

/// Until the next `describe`.
pub fn release() void {
    lock.lock();
    defer lock.unlock();
    if (state == .open) {
        state.open.close();
        _ = F.CloseHandle(this);
    }
    state = .untried;
}

/// Innermost first, without the first `skip`. Reads no files and allocates nothing.
pub noinline fn callers(out: []usize, skip: u32) []usize {
    if (out.len == 0) return out;
    return out[0..D.RtlCaptureStackBackTrace(skip + 1, @intCast(out.len), @ptrCast(out.ptr), null)];
}

const tests = struct {
    const testing = std.testing;

    test "a function of ours has its file and line, again once it's let go" {
        defer release();
        for (0..2) |_| {
            const text = (try describe(testing.allocator, @intFromPtr(&describe))).?;
            defer testing.allocator.free(text);
            errdefer std.debug.print("{s}\n", .{text});
            try testing.expect(std.mem.find(u8, text, "describe") != null);
            try testing.expect(std.mem.find(u8, text, "symbols.zig:") != null);
            release();
        }
    }

    test "an address in no module is nothing" {
        try testing.expectEqual(null, try describe(testing.allocator, 0x10));
    }

    test "this test calls itself" {
        var buf: [16]usize = undefined;
        const found = callers(&buf, 0);
        try testing.expect(found.len > 1);
        defer release();
        const text = (try describe(testing.allocator, found[0])).?;
        defer testing.allocator.free(text);
        try testing.expect(std.mem.find(u8, text, "this test calls itself") != null);
    }
};

test {
    _ = tests;
}
