//! Hears a packed game's own code do something, as by then it's unpacked.

const std = @import("std");
const builtin = @import("builtin");
const os = @import("lib_os");
const hook = @import("host_hook");
const Cpu = @import("host_asm").Cpu;
const W = @import("wraith").Wraith;

const Unpacking = @This();

const log = std.log.scoped(.unpacking);

a: std.mem.Allocator,

/// Told once `did` is set, and when a DLL has loaded that `hookLoaded` may want.
ctx: ?*anyopaque,
wake: *const fn (ctx: ?*anyopaque) void,

until: Until,

/// The game's exe.
exe: usize,

/// The unpacker's own section, if Steam packed it.
stub: ?os.module.Section = null,

/// What its own code did first, as an index in `spots`. `nothing` till then.
did: os.atomic.Value(u32) = .init(nothing),

watch: os.module.Watch = undefined,
spots: [places.len + 1]Spot = undefined,

pub const Until = union(W.PackedUntilKind) {
    auto,
    steam,
    window,
    input,
    graphics,

    /// Split at its `!`.
    call: Function,

    /// From how `Packed` has it. Null if it's neither a way nor a function.
    pub fn parse(text: []const u8) ?Until {
        inline for (.{ "auto", "steam", "window", "input", "graphics" }) |name| if (std.mem.eql(u8, text, name)) return @unionInit(Until, name, {});
        const at = std.mem.findScalar(u8, text, '!') orelse return null;
        if (at == 0 or at + 1 == text.len) return null;
        return .{ .call = .{ .dll = text[0..at], .name = text[at + 1 ..] } };
    }
};

const Function = struct { dll: []const u8, name: []const u8 };

const Place = struct { sign: std.meta.Tag(Until), function: Function };

/// What only a game's own code calls from the exe.
const places = [_]Place{
    // The compiler's startup code asks for the time first, for its stack cookie. `kernel32.dll`'s jumps here
    of(.steam, "kernelbase.dll", "GetSystemTimeAsFileTime"),
    of(.window, "user32.dll", "CreateWindowExW"),
    of(.window, "user32.dll", "CreateWindowExA"),
    of(.input, "user32.dll", "RegisterRawInputDevices"),
    of(.input, "dinput8.dll", "DirectInput8Create"),
    of(.input, "dinput.dll", "DirectInputCreateA"),
    of(.input, "dinput.dll", "DirectInputCreateW"),
    of(.input, "xinput1_4.dll", "XInputGetState"),
    of(.input, "xinput1_3.dll", "XInputGetState"),
    of(.input, "xinput9_1_0.dll", "XInputGetState"),
    of(.graphics, "d3d8.dll", "Direct3DCreate8"),
    of(.graphics, "d3d9.dll", "Direct3DCreate9"),
    of(.graphics, "d3d9.dll", "Direct3DCreate9Ex"),
    of(.graphics, "d3d10.dll", "D3D10CreateDevice"),
    of(.graphics, "d3d10.dll", "D3D10CreateDeviceAndSwapChain"),
    of(.graphics, "d3d11.dll", "D3D11CreateDevice"),
    of(.graphics, "d3d11.dll", "D3D11CreateDeviceAndSwapChain"),
    of(.graphics, "d3d12.dll", "D3D12CreateDevice"),
    of(.graphics, "dxgi.dll", "CreateDXGIFactory"),
    of(.graphics, "dxgi.dll", "CreateDXGIFactory1"),
    of(.graphics, "dxgi.dll", "CreateDXGIFactory2"),
    of(.graphics, "opengl32.dll", "wglCreateContext"),
    of(.graphics, "vulkan-1.dll", "vkCreateInstance"),
};

const nothing = std.math.maxInt(u32);

fn of(sign: std.meta.Tag(Until), dll: []const u8, name: []const u8) Place {
    return .{ .sign = sign, .function = .{ .dll = dll, .name = name } };
}

/// One place, hooked once its DLL has loaded.
const Spot = struct {
    u: *Unpacking,
    index: u32,
    place: Place,
    hooked: ?*hook.Hook = null,

    /// It isn't in its DLL, or can't be hooked.
    failed: bool = false,
};

/// Steam's unpacker, where `exe` starts, or null if it isn't packed by it.
pub fn steamsStub(exe: usize) ?os.module.Section {
    const entry = (os.module.entryPoint(exe) catch return null) orelse return null;
    var all = os.module.sections(exe) catch return null;
    while (all.next()) |s| if (entry >= s.start and entry - s.start < s.len) return if (std.mem.eql(u8, s.name(), ".bind")) s else null;
    return null;
}

/// Don't move it until `stop`. Call `hookLoaded` after, and when woken.
pub fn start(u: *Unpacking) void {
    for (places, 0..) |place, i| u.spots[i] = .{ .u = u, .index = @intCast(i), .place = place };
    const last = places.len;
    u.spots[last] = .{ .u = u, .index = last, .place = .{ .sign = .call, .function = if (u.until == .call) u.until.call else .{ .dll = "", .name = "" } } };
    u.watch = .{ .ctx = u, .changed = loaded };
    u.watch.start() catch |err| log.warn("can't hear DLLs load: {t}", .{err});
}

/// False if a call never left, and then it has to stay.
pub fn stop(u: *Unpacking) bool {
    u.watch.stop();
    var clear = true;
    for (&u.spots) |*s| if (s.hooked) |h| {
        if (!h.destroy()) clear = false;
        s.hooked = null;
    };
    return clear;
}

/// What its own code did first, like `user32.dll!CreateWindowExW`. Null till then.
pub fn first(u: *const Unpacking) ?Function {
    const at = u.did.load(.acquire);
    return if (at == nothing) null else u.spots[at].place.function;
}

/// Hooks what's wanted of the DLLs that have loaded.
pub fn hookLoaded(u: *Unpacking) void {
    for (&u.spots) |*s| if (s.hooked == null and !s.failed and u.wants(s.place.sign)) u.hookAt(s);
}

fn wants(u: *const Unpacking, sign: std.meta.Tag(Until)) bool {
    if (sign == .steam and u.stub == null) return false;
    return u.until == sign or (u.until == .auto and sign != .call);
}

fn hookAt(u: *Unpacking, s: *Spot) void {
    const f = s.place.function;
    const dll = os.Library.ready(u.a, f.dll) orelse return;
    defer dll.close();
    if (dll.base() == u.exe) {
        s.failed = true;
        return log.err("Packed: {s}!{s} is in the exe, which is still packed, so it can't be hooked. Use a DLL's function", .{ f.dll, f.name });
    }
    const at = os.module.findExport(dll.base(), f.name) orelse {
        s.failed = true;
        // Older ones don't have all of ours
        return if (s.place.sign == .call) log.err("Packed: {s} has no {s}", .{ f.dll, f.name }) else {};
    };
    s.hooked = hook.Hook.createMid(at, .{ .ctx = s, .call = called }, 0, .{ .by = .{ .name = "Wraith" }, .direct = true }) catch |err| {
        s.failed = true;
        return log.warn("can't hook {s}!{s}: {t}", .{ f.dll, f.name, err });
    };
}

/// In the loader lock.
fn loaded(ctx: ?*anyopaque, change: os.module.Watch.Change) void {
    const u: *Unpacking = @ptrCast(@alignCast(ctx.?));
    if (change.loaded) u.wake(u.ctx);
}

fn called(ctx: *anyopaque, cpu: *Cpu) void {
    const s: *Spot = @ptrCast(@alignCast(ctx));
    const u = s.u;
    if (u.did.load(.monotonic) != nothing) return;
    // Overlays and drivers call these too
    if (s.place.sign != .call and !u.isGame(@as(*const usize, @ptrFromInt(if (builtin.cpu.arch == .x86) cpu.esp else cpu.rsp)).*)) return;
    if (u.did.cmpxchgStrong(nothing, s.index, .acq_rel, .acquire) == null) u.wake(u.ctx);
}

/// Whether `address` is in the exe, but not its unpacker.
fn isGame(u: *const Unpacking, address: usize) bool {
    if (u.stub) |stub| if (address >= stub.start and address - stub.start < stub.len) return false;
    var all = os.module.sections(u.exe) catch return false;
    while (all.next()) |s| if (address >= s.start and address - s.start < s.len) return true;
    return false;
}

const tests = struct {
    const testing = std.testing;

    fn count(ctx: ?*anyopaque) void {
        @as(*u32, @ptrCast(@alignCast(ctx.?))).* += 1;
    }

    fn askTime() !void {
        var now: os.sys.Win32.Foundation.FILETIME = undefined;
        os.sys.Win32.System.SystemInformation.GetSystemTimeAsFileTime(&now);
        try testing.expect(now.dwHighDateTime != 0);
    }

    fn makeWindow() !void {
        const Windows = os.sys.Win32.UI.WindowsAndMessaging;
        const none = os.sys.none;
        const w = Windows.CreateWindowExW(.{}, std.unicode.utf8ToUtf16LeStringLiteral("STATIC"), null, .{}, 0, 0, 0, 0, Windows.HWND_MESSAGE, none(Windows.HMENU), none(os.sys.Win32.Foundation.HINSTANCE), null);
        try testing.expect(!os.sys.isNull(w));
        _ = Windows.DestroyWindow(w);
    }

    test "what the game's own code calls first tells, but not what its unpacker or another DLL does" {
        const exe = os.module.mainBase();
        // Our exe isn't packed
        try testing.expectEqual(null, steamsStub(exe));
        var all = try os.module.sections(exe);
        var code: os.module.Section = undefined;
        var other: os.module.Section = undefined;
        while (all.next()) |s| if (s.executable) {
            code = s;
        } else {
            other = s;
        };
        const Case = struct { []const u8, ?os.module.Section, usize, ?[]const u8 };
        for ([_]Case{
            .{ "auto", null, exe, "CreateWindowExW" },
            .{ "auto", other, exe, "GetSystemTimeAsFileTime" },
            .{ "steam", other, exe, "GetSystemTimeAsFileTime" },
            .{ "auto", code, exe, null },
            .{ "window", null, os.module.findBase("kernel32.dll").?, null },
            .{ "window", null, exe, "CreateWindowExW" },
            .{ "graphics", null, exe, null },
            .{ "kernelbase.dll!GetSystemTimeAsFileTime", code, exe, "GetSystemTimeAsFileTime" },
        }) |c| {
            var told: u32 = 0;
            var u: Unpacking = .{ .a = testing.allocator, .ctx = &told, .wake = count, .until = Until.parse(c[0]).?, .exe = c[2], .stub = c[1] };
            u.start();
            defer if (!u.stop() or !hook.deinit()) @panic("a call never left a hook");
            u.hookLoaded();
            try testing.expectEqual(null, u.first());
            for (0..2) |_| {
                try askTime();
                try makeWindow();
            }
            try testing.expectEqualDeep(c[3], if (u.first()) |f| f.name else null);
        }
    }

    test "how it's said" {
        try testing.expectEqual(.steam, std.meta.activeTag(Until.parse("steam").?));
        try testing.expectEqualStrings("steam_api64.dll", Until.parse("steam_api64.dll!SteamAPI_Init").?.call.dll);
        for ([_][]const u8{ "", "soon", "!x", "a.dll!" }) |text| try testing.expectEqual(null, Until.parse(text));
    }
};

test {
    _ = tests;
}
