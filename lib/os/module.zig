//! Loaded exes and DLLs in this process, read from their PE headers.

const std = @import("std");

const sys = @import("sys.zig");
const F = sys.Win32.Foundation;
const L = sys.Win32.System.LibraryLoader;
const Native = sys.Win32.System.Native;

const max_path = 260;

fn baseOf(h: F.HMODULE) ?usize {
    return if (sys.isNull(h)) null else @bitCast(@backingInt(h));
}

fn handleOf(base: usize) F.HMODULE {
    return @fromBackingInt(@bitCast(base));
}
const memory = @import("memory.zig");
const atomic = @import("lib_atomic");

/// The exe.
pub fn mainBase() usize {
    return baseOf(L.GetModuleHandleW(null)).?;
}

/// The module this code's linked into.
pub fn selfBase() usize {
    return containingBase(@intFromPtr(&selfBase)).?;
}

/// A loaded module by file name, like `kernel32.dll`. Doesn't allocate.
pub fn findBase(name: []const u8) ?usize {
    var buf: [max_path:0]u16 = undefined;
    if (name.len >= buf.len) return null;
    const n = std.unicode.utf8ToUtf16Le(&buf, name) catch return null;
    buf[n] = 0;
    return baseOf(L.GetModuleHandleW(buf[0..n :0].ptr));
}

pub fn containingBase(at: usize) ?usize {
    if (at == 0) return null;
    var base: *anyopaque = undefined;
    return @intFromPtr(sys.Win32.System.Diagnostics.Debug.RtlPcToFileHeader(@ptrFromInt(at), &base) orelse return null);
}

/// Its file name, like `game.exe`, in `a`.
pub fn nameOf(a: std.mem.Allocator, base: usize) error{OutOfMemory}!?[]u8 {
    const path = try pathOf(a, base) orelse return null;
    defer a.free(path);
    return try a.dupe(u8, std.fs.path.basenameWindows(path));
}

/// In `a`. The exe's for a `base` of 0.
pub fn pathOf(a: std.mem.Allocator, base: usize) error{OutOfMemory}!?[]u8 {
    var usual: [max_path]u16 = undefined;
    const len = L.GetModuleFileNameW(handleOf(base), &usual[0], usual.len);
    if (len == 0) return null;
    if (len < usual.len) return try std.unicode.wtf16LeToWtf8Alloc(a, usual[0..len]);
    // The longest Windows has
    const wide = try a.alloc(u16, 32 << 10);
    defer a.free(wide);
    const all = L.GetModuleFileNameW(handleOf(base), &wide[0], @intCast(wide.len));
    if (all == 0 or all == wide.len) return null;
    return try std.unicode.wtf16LeToWtf8Alloc(a, wide[0..all]);
}

pub const Loaded = struct { base: usize, size: usize, path: []const u8 };

/// Every one this process has, the exe first, in `a`, each path too.
pub fn list(a: std.mem.Allocator) error{ OutOfMemory, Unexpected }![]Loaded {
    const ToolHelp = sys.Win32.System.Diagnostics.ToolHelp;
    var it: @import("process.zig").Modules = try .init(std.os.windows.GetCurrentProcessId());
    defer it.deinit();
    var out: std.ArrayList(Loaded) = .empty;
    errdefer {
        for (out.items) |one| a.free(one.path);
        out.deinit(a);
    }
    while (it.next()) |_| {
        const entry: *const ToolHelp.MODULEENTRY32W = &it.entry;
        const base = @intFromPtr(entry.modBaseAddr);
        // Unloaded since
        const path = try pathOf(a, base) orelse continue;
        errdefer a.free(path);
        try out.append(a, .{ .base = base, .size = entry.modBaseSize, .path = path });
    }
    return out.toOwnedSlice(a);
}

/// Whether `path` is in System32, or SysWOW64, like Windows' own DLLs.
pub fn inSystemTree(path: []const u8) bool {
    var buf: [max_path]u16 = undefined;
    const Information = sys.Win32.System.SystemInformation;
    for ([_]@TypeOf(Information.GetSystemDirectoryW){ Information.GetSystemDirectoryW, Information.GetSystemWow64DirectoryW }) |get| {
        const len = get(&buf[0], buf.len);
        if (len == 0 or len >= buf.len) continue;
        var utf8: [max_path * 3]u8 = undefined;
        const n = std.unicode.utf16LeToUtf8(&utf8, buf[0..len]) catch continue;
        const dir = std.mem.trimEnd(u8, utf8[0..n], "\\/");
        if (path.len > dir.len and std.ascii.startsWithIgnoreCase(path, dir) and (path[dir.len] == '\\' or path[dir.len] == '/')) return true;
    }
    return false;
}

/// Whether `path` came with a device's driver, like its overlay's DLLs.
pub fn isDrivers(path: []const u8) bool {
    return std.ascii.findIgnoreCase(path, "\\DriverStore\\FileRepository\\") != null;
}

/// Its optional header and section headers.
const Headers = struct {
    optional: usize,
    optional_len: u16,
    sections: usize,
    count: u16,
};

fn headersOf(base: usize) error{InvalidImage}!Headers {
    if (!memory.isReadable(base, 0x40)) return error.InvalidImage;
    const b: [*]const u8 = @ptrFromInt(base);
    if (std.mem.readInt(u16, b[0..2], .little) != 0x5A4D) return error.InvalidImage;
    const lfanew = std.mem.readInt(i32, b[0x3c..][0..4], .little);
    if (lfanew <= 0) return error.InvalidImage;
    const nt = base + @as(usize, @intCast(lfanew));
    // The signature and file header
    if (!memory.isReadable(nt, 24)) return error.InvalidImage;
    const n: [*]const u8 = @ptrFromInt(nt);
    if (std.mem.readInt(u32, n[0..4], .little) != 0x4550) return error.InvalidImage;
    const count = std.mem.readInt(u16, n[6..8], .little);
    const optional_len = std.mem.readInt(u16, n[20..22], .little);
    const first = nt + 24 + optional_len;
    if (!memory.isReadable(nt + 24, optional_len) or !memory.isReadable(first, @as(usize, count) * 40)) return error.InvalidImage;
    return .{ .optional = nt + 24, .optional_len = optional_len, .sections = first, .count = count };
}

fn optionalU32(h: Headers, offset: usize) error{InvalidImage}!u32 {
    if (h.optional_len < offset + 4) return error.InvalidImage;
    return std.mem.readInt(u32, @as([*]const u8, @ptrFromInt(h.optional + offset))[0..4], .little);
}

pub fn imageSize(base: usize) error{InvalidImage}!usize {
    // SizeOfImage is at the same offset in PE32 and PE32+
    return try optionalU32(try headersOf(base), 56);
}

/// Null if it has none.
pub fn entryPoint(base: usize) error{InvalidImage}!?usize {
    const rva = try optionalU32(try headersOf(base), 16);
    return if (rva == 0) null else base + rva;
}

pub const Section = struct {
    name_buf: [8]u8,
    name_len: u8,
    start: usize,
    len: usize,
    executable: bool,
    readable: bool,
    writable: bool,

    pub fn name(s: *const Section) []const u8 {
        return s.name_buf[0..s.name_len];
    }
};

pub const Sections = struct {
    base: usize,
    headers: [*]const u8,
    count: u16,
    index: u16 = 0,

    pub fn next(it: *Sections) ?Section {
        if (it.index == it.count) return null;
        const h = it.headers + @as(usize, it.index) * 40;
        it.index += 1;
        const flags = std.mem.readInt(u32, h[36..40], .little);
        var s: Section = .{
            .name_buf = h[0..8].*,
            .name_len = @intCast(std.mem.indexOfScalar(u8, h[0..8], 0) orelse 8),
            .start = it.base + std.mem.readInt(u32, h[12..16], .little),
            .len = std.mem.readInt(u32, h[8..12], .little),
            .executable = flags & 0x2000_0000 != 0,
            .readable = flags & 0x4000_0000 != 0,
            .writable = flags & 0x8000_0000 != 0,
        };
        @memset(s.name_buf[s.name_len..], 0);
        return s;
    }
};

pub fn sections(base: usize) error{InvalidImage}!Sections {
    const h = try headersOf(base);
    return .{ .base = base, .headers = @ptrFromInt(h.sections), .count = h.count };
}

pub fn section(base: usize, name: []const u8) error{InvalidImage}!?Section {
    var it = try sections(base);
    while (it.next()) |s| if (std.mem.eql(u8, s.name(), name)) return s;
    return null;
}

/// The game's code: `.text`, or the first section that runs, as packers rename them.
pub fn code(base: usize) error{InvalidImage}!?Section {
    var it = try sections(base);
    var first: ?Section = null;
    while (it.next()) |s| if (s.executable) {
        if (std.mem.eql(u8, s.name(), ".text")) return s;
        if (first == null) first = s;
    };
    return first;
}

/// The section that runs with `address` in it, as packers can split the code, or `code`.
pub fn codeAt(base: usize, address: usize) error{InvalidImage}!?Section {
    var it = try sections(base);
    while (it.next()) |s| if (s.executable and address >= s.start and address - s.start < s.len) return s;
    return code(base);
}

/// The loader follows forwarders.
pub fn findExport(base: usize, name: []const u8) ?usize {
    // MSVC's decorated names are at most this
    var buf: [4096:0]u8 = undefined;
    if (name.len > buf.len) return null;
    @memcpy(buf[0..name.len], name);
    buf[name.len] = 0;
    return @intFromPtr(L.GetProcAddress(handleOf(base), buf[0..name.len :0].ptr) orelse return null);
}

/// The name of the export at `address`, from the module's memory. Null if it's only exported by number.
pub fn exportAt(base: usize, address: usize) ?[]const u8 {
    const h = headersOf(base) catch return null;
    // The export directory's the first there is, after more fields in PE32+
    const magic: *align(1) const u16 = @ptrFromInt(h.optional);
    const at = optionalU32(h, if (magic.* == 0x20B) 112 else 96) catch return null;
    if (at == 0 or !memory.isReadable(base + at, 40)) return null;
    const d: *align(1) const [10]u32 = @ptrFromInt(base + at);
    const functions = table(u32, base + d[7], d[5]) orelse return null;
    const names = table(u32, base + d[8], d[6]) orelse return null;
    const numbers = table(u16, base + d[9], d[6]) orelse return null;
    const rva = std.math.cast(u32, address -% base) orelse return null;
    const i = std.mem.findScalar(u32, functions, rva) orelse return null;
    const n = std.mem.findScalar(u16, numbers, std.math.cast(u16, i) orelse return null) orelse return null;
    if (!memory.isReadable(base + names[n], 1)) return null;
    return std.mem.span(@as([*:0]const u8, @ptrFromInt(base + names[n])));
}

/// Null if it isn't all there.
fn table(T: type, at: usize, len: usize) ?[]const T {
    if (at % @alignOf(T) != 0 or !memory.isReadable(at, len * @sizeOf(T))) return null;
    return @as([*]const T, @ptrFromInt(at))[0..len];
}

/// An export by number, for ones without a name.
pub fn findOrdinal(base: usize, ordinal: u16) ?usize {
    const f: *const fn (module: F.HMODULE, ordinal: usize) callconv(.winapi) ?*const anyopaque = @ptrCast(L.GetProcAddress);
    return @intFromPtr(f(handleOf(base), ordinal) orelse return null);
}

/// `name` in System32, loaded if it isn't, and left loaded.
pub fn systemBase(name: []const u8) error{ NameTooLong, LoadFailed }!usize {
    var buf: [max_path:0]u16 = undefined;
    const path = systemPath(&buf, name) orelse return error.NameTooLong;
    return baseOf(L.GetModuleHandleW(path)) orelse baseOf(L.LoadLibraryW(path)) orelse error.LoadFailed;
}

/// `name` from System32, if it's loaded, whatever else is loaded by that name.
pub fn systemLoaded(name: []const u8) ?usize {
    var buf: [max_path:0]u16 = undefined;
    return baseOf(L.GetModuleHandleW(systemPath(&buf, name) orelse return null));
}

/// Whole, so it's that exact file.
fn systemPath(buf: *[max_path:0]u16, name: []const u8) ?[*:0]const u16 {
    const dir = sys.Win32.System.SystemInformation.GetSystemDirectoryW(&buf[0], buf.len);
    if (dir == 0 or dir + 1 + name.len >= buf.len) return null;
    buf[dir] = '\\';
    const n = std.unicode.utf8ToUtf16Le(buf[dir + 1 ..], name) catch return null;
    buf[dir + 1 + n] = 0;
    return buf[0 .. dir + 1 + n :0].ptr;
}

/// `name` from `dll` as function pointer `T`, found on first use so the DLL isn't loaded early. Loads `dll` from System32 if needed.
pub fn lazy(comptime dll: []const u8, comptime name: []const u8, comptime T: type) ?T {
    const Found = struct {
        // Named by all three, so each has its own address
        const key = .{ dll, name, T };
        var address: atomic.Value(usize) = .init(0);
    };
    var address = Found.address.load(.acquire);
    if (address == 0) {
        const base = findBase(dll) orelse (systemBase(dll) catch return null);
        address = findExport(base, name) orelse return null;
        Found.address.store(address, .release);
    }
    return @ptrFromInt(address);
}

/// Reports DLLs loading and unloading. Called inside the loader lock, so only take notes there. Doesn't report ones already loaded.
pub const Watch = struct {
    ctx: ?*anyopaque,
    changed: *const fn (ctx: ?*anyopaque, change: Change) void,
    cookie: ?*anyopaque = null,

    pub const Change = struct {
        loaded: bool,
        base: usize,
        size: usize,

        /// Like `dinput8.dll`, good only during the call.
        name: []const u16 = &.{},

        path: []const u16 = &.{},

        /// Whether it's `dll`, in lower case, like `dinput8.dll`.
        pub fn is(c: *const Change, dll: []const u8) bool {
            if (c.name.len != dll.len) return false;
            for (c.name, dll) |a, b| if (a > 127 or std.ascii.toLower(@intCast(a)) != b) return false;
            return true;
        }
    };

    /// Don't move `w` until `stop`.
    pub fn start(w: *Watch) error{Unexpected}!void {
        var cookie: *anyopaque = undefined;
        if (@backingInt(Native.LdrRegisterDllNotification(0, notified, w, &cookie)) != 0) return error.Unexpected;
        w.cookie = cookie;
    }

    /// Once it returns, nothing's being told.
    pub fn stop(w: *Watch) void {
        // Takes the loader lock, so it waits out a notification
        if (w.cookie) |c| _ = Native.LdrUnregisterDllNotification(c);
        w.cookie = null;
    }

    fn notified(reason: u32, data: *Native.LDR_DLL_NOTIFICATION_DATA, ctx: ?*anyopaque) callconv(.winapi) void {
        const w: *Watch = @ptrCast(@alignCast(ctx.?));
        const loaded = switch (reason) {
            Native.LDR_DLL_NOTIFICATION_REASON_LOADED => true,
            Native.LDR_DLL_NOTIFICATION_REASON_UNLOADED => false,
            else => return,
        };
        w.changed(w.ctx, .{ .loaded = loaded, .base = @intFromPtr(data.DllBase), .size = data.SizeOfImage, .name = textOf(data.BaseDllName), .path = textOf(data.FullDllName) });
    }

    fn textOf(s: *const F.UNICODE_STRING) []const u16 {
        return if (s.Buffer) |p| @as([*]const u16, @ptrCast(p))[0 .. s.Length / 2] else &.{};
    }
};

pub const tests = struct {
    /// The headers of an image with `all`, for tests.
    pub fn fake(image: []align(8) u8, all: []const struct { name: []const u8, at: u32, len: u32, flags: u32 }) void {
        std.mem.writeInt(u16, image[0..2], 0x5A4D, .little);
        std.mem.writeInt(i32, image[0x3c..0x40], 0x40, .little);
        std.mem.writeInt(u32, image[0x40..0x44], 0x4550, .little);
        std.mem.writeInt(u16, image[0x46..0x48], @intCast(all.len), .little);
        for (all, 0..) |s, i| {
            const h = image[0x58 + i * 40 ..][0..40];
            @memset(h, 0);
            @memcpy(h[0..s.name.len], s.name);
            std.mem.writeInt(u32, h[8..12], s.len, .little);
            std.mem.writeInt(u32, h[12..16], s.at, .little);
            std.mem.writeInt(u32, h[36..40], s.flags, .little);
        }
    }

    const testing = std.testing;

    test "a driver's DLLs" {
        try testing.expect(isDrivers("C:\\Windows\\System32\\DriverStore\\FileRepository\\card.inf_amd64_1\\overlay.dll"));
        try testing.expect(!isDrivers("C:\\Windows\\System32\\d3d11.dll"));
        try testing.expect(!isDrivers("D:\\Games\\Example\\overlay.dll"));
    }

    test "modules by name and address, their headers and exports" {
        const k32 = findBase("kernel32.dll").?;
        const name = (try nameOf(testing.allocator, k32)).?;
        defer testing.allocator.free(name);
        try testing.expect(std.ascii.eqlIgnoreCase("kernel32.dll", name));
        const path = (try pathOf(testing.allocator, k32)).?;
        defer testing.allocator.free(path);
        try testing.expect(std.ascii.endsWithIgnoreCase(path, "\\kernel32.dll"));
        const sleep = findExport(k32, "Sleep").?;
        try testing.expectEqual(k32, containingBase(sleep).?);
        try testing.expect(sleep < k32 + try imageSize(k32));
        try testing.expectEqual(null, findExport(k32, "NotARealExport"));
        try testing.expectEqualStrings("Sleep", exportAt(k32, sleep).?);
        try testing.expectEqual(null, exportAt(k32, sleep + 1));
        try testing.expectEqual(null, findBase("not_loaded.dll"));
        const entry = (try entryPoint(k32)).?;
        try testing.expect(entry > k32 and entry < k32 + try imageSize(k32));

        const text = (try section(k32, ".text")).?;
        try testing.expect(text.executable and text.readable and !text.writable);
        try testing.expect(text.start <= sleep and sleep < text.start + text.len);
        try testing.expectEqual(null, try section(k32, ".nope"));
        // Tests are linked into the exe
        try testing.expectEqual(mainBase(), selfBase());
        try testing.expectError(error.InvalidImage, imageSize(0x10));
    }

    test "code is found by whether it runs, when a packer's renamed it" {
        var image: [0x200]u8 align(8) = @splat(0);
        const base = @intFromPtr(&image);
        // Named as in Tales of Berseria, whose code is in both that run
        fake(&image, &.{ .{ .name = ".tls", .at = 0x1000, .len = 0x100, .flags = 0x4000_0000 }, .{ .name = ".rdata", .at = 0x2000, .len = 0x100, .flags = 0x6000_0080 }, .{ .name = ".xdata", .at = 0x3000, .len = 0x100, .flags = 0x6000_0060 } });
        try testing.expectEqual(base + 0x2000, (try code(base)).?.start);
        try testing.expectEqual(base + 0x3000, (try codeAt(base, base + 0x3010)).?.start);
        try testing.expectEqual(base + 0x2000, (try codeAt(base, base + 0x1010)).?.start);
        // One that's named as usual is it, wherever it is
        fake(&image, &.{ .{ .name = ".rdata", .at = 0x1000, .len = 0x100, .flags = 0x6000_0080 }, .{ .name = ".text", .at = 0x2000, .len = 0x100, .flags = 0x6000_0020 } });
        try testing.expectEqual(base + 0x2000, (try code(base)).?.start);
        fake(&image, &.{.{ .name = ".data", .at = 0x1000, .len = 0x100, .flags = 0x4000_0040 }});
        try testing.expectEqual(null, try code(base));
    }

    test "a function found when it's first wanted" {
        const Tick = *const fn () callconv(.winapi) u64;
        const tick = lazy("kernel32.dll", "GetTickCount64", Tick).?;
        try testing.expect(tick() > 0);
        try testing.expectEqual(tick, lazy("kernel32.dll", "GetTickCount64", Tick).?);
        try testing.expectEqual(null, lazy("kernel32.dll", "NotARealExport", Tick));
        try testing.expectEqual(findBase("kernel32.dll").?, try systemBase("kernel32.dll"));
        try testing.expectError(error.LoadFailed, systemBase("not_there.dll"));
        try testing.expectEqual(findBase("kernel32.dll").?, systemLoaded("kernel32.dll").?);
        try testing.expectEqual(null, systemLoaded("not_there.dll"));
    }

    test "an export by number" {
        const xinput = systemBase("xinput1_4.dll") catch return error.SkipZigTest;
        try testing.expectEqual(findExport(xinput, "XInputGetState").?, findOrdinal(xinput, 2).?);
        try testing.expectEqual(null, findOrdinal(xinput, 60000));
    }

    test "every module, the exe first" {
        const a = std.testing.allocator;
        const loaded = try list(a);
        defer {
            for (loaded) |one| a.free(one.path);
            a.free(loaded);
        }
        try std.testing.expectEqual(mainBase(), loaded[0].base);
        const kernel = findBase("kernel32.dll").?;
        for (loaded) |one| {
            if (one.base == kernel) break try std.testing.expect(inSystemTree(one.path) and one.size == try imageSize(kernel));
        } else return error.NotThere;
    }

    test "DLLs loading and unloading are told" {
        const Seen = struct {
            /// It brings others with it.
            loaded: [32]usize = @splat(0),

            unloaded: [32]usize = @splat(0),

            fn changed(ctx: ?*anyopaque, c: Watch.Change) void {
                const s: *@This() = @ptrCast(@alignCast(ctx.?));
                const to = if (c.loaded) &s.loaded else &s.unloaded;
                if (std.mem.indexOfScalar(usize, to, 0)) |free| to[free] = c.base;
            }
        };
        // One the tests haven't loaded
        const name = for ([_][:0]const u16{ std.unicode.utf8ToUtf16LeStringLiteral("dinput8.dll"), std.unicode.utf8ToUtf16LeStringLiteral("xinput1_4.dll"), std.unicode.utf8ToUtf16LeStringLiteral("mscms.dll") }) |n| {
            if (sys.isNull(L.GetModuleHandleW(n))) break n;
        } else return error.SkipZigTest;
        var seen: Seen = .{};
        var w: Watch = .{ .ctx = &seen, .changed = Seen.changed };
        try w.start();
        defer w.stop();
        const handle = L.LoadLibraryW(name);
        if (sys.isNull(handle)) return error.SkipZigTest;
        try testing.expect(std.mem.indexOfScalar(usize, &seen.loaded, baseOf(handle).?) != null);
        _ = F.FreeLibrary(handle);
        // Some pin themselves
        if (!sys.isNull(L.GetModuleHandleW(name))) return;
        try testing.expect(std.mem.indexOfScalar(usize, &seen.unloaded, baseOf(handle).?) != null);
    }
};

test {
    _ = tests;
}
