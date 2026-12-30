//! Print Screen screenshots of all monitors, the one with the mouse with Ctrl, or the front window with Alt. Saves a PNG and optionally an EXR, and copies it. Uses the in-game screenshot settings.

const std = @import("std");
const os = @import("lib_os");
const Desktop = @import("Desktop.zig");
const math = @import("lib_math");
const images = @import("lib_images");
const window = @import("lib_window");
const kit = @import("lib_ui");
const core = @import("shared_core");
const names = @import("shared_screenshots");
const Ui = @import("wraith_ui").Wraith.Ui;
const W = @import("wraith").Wraith;
const Settings = @import("wraith_shell").Wraith.Shell.Screenshots;

const sys = os.sys;
const F = sys.Win32.Foundation;
const M = sys.Win32.UI.WindowsAndMessaging;
const Keys = sys.Win32.UI.Input.KeyboardAndMouse;
const log = std.log.scoped(.screenshots);

const Screenshots = @This();

/// Brightness left unchanged when tone mapping, with white as 1.
const knee = 0.8;

const title = "Screenshot";

a: std.mem.Allocator,
io: std.Io,

/// What its toasts are drawn with.
looks: kit.ToastWindow.Options,

// The model's thread's

/// What says how each went, while it's on.
toasts: ?*kit.ToastWindow = null,

keys: ?*window.Thread = null,
failed: bool = false,

// The keys' thread's
hook: ?M.HHOOK = null,
held: bool = false,
shooting: ?os.thread.Thread = null,

/// One's being taken or saved.
busy: os.atomic.Value(bool) = .init(false),

/// What the one being taken is of.
of: Of = .monitors,

const Of = union(enum) { monitors, monitor: math.Rect, window: F.HWND };

/// Whose the key is, as Windows tells the hook nothing of it. Only its thread's.
var current: ?*Screenshots = null;

/// On or off. Nothing if it's so already.
pub fn turn(s: *Screenshots, on: bool) void {
    if (!on) {
        s.failed = false;
        return s.stop();
    }
    if (s.keys != null or s.failed) return;
    if (s.toasts == null) s.toasts = kit.ToastWindow.open(s.a, s.looks) catch |err| no: {
        log.err("can't show notifications: {t}", .{err});
        break :no null;
    };
    const t = window.Thread.start(s.a, .{}) catch |err| return s.broke(err);
    s.keys = t;
    t.run(s, listen) catch |err| return s.broke(err);
    if (s.hook == null) s.broke(error.NoHook);
}

/// Logs the error once, until it's turned on again.
fn broke(s: *Screenshots, err: anyerror) void {
    log.err("can't use Print Screen: {t}", .{err});
    _ = s.say(.{ .kind = .failure, .title = .from("Screenshots are off"), .text = .from("Windows won't let Wraith use the Print Screen key."), .seconds = 8 });
    s.stopKeys();
    s.failed = true;
}

/// Waits for one that's being saved.
pub fn stop(s: *Screenshots) void {
    s.stopKeys();
    if (s.toasts) |t| t.close();
    s.toasts = null;
}

/// Its id, or 0 with nothing to say it. Any thread while it's on.
fn say(s: *Screenshots, toast: Ui.Toast) u32 {
    return if (s.toasts) |t| t.push(toast) else 0;
}

fn stopKeys(s: *Screenshots) void {
    const t = s.keys orelse return;
    s.keys = null;
    t.run(s, unlisten) catch {};
    t.stop();
}

// On the keys' thread

fn listen(s: *Screenshots) void {
    current = s;
    s.hook = sys.opt(M.SetWindowsHookExW(.WH_KEYBOARD_LL, &onKey, sys.as(F.HINSTANCE, sys.Win32.System.LibraryLoader.GetModuleHandleW(null)), 0));
}

fn unlisten(s: *Screenshots) void {
    if (s.hook) |h| _ = M.UnhookWindowsHookEx(h);
    s.hook = null;
    current = null;
    s.held = false;
    if (s.shooting) |t| t.join();
    s.shooting = null;
}

fn onKey(code: i32, w: F.WPARAM, l: F.LPARAM) callconv(.winapi) F.LRESULT {
    if (code == 0) if (current) |s| {
        const k: *const M.KBDLLHOOKSTRUCT = @ptrFromInt(@as(usize, @bitCast(@backingInt(l))));
        if (k.vkCode == @backingInt(Keys.VIRTUAL_KEY.VK_SNAPSHOT) and s.key(!k.flags.LLKHF_UP, k.flags.LLKHF_ALTDOWN)) return @fromBackingInt(1);
    };
    return M.CallNextHookEx(sys.none(M.HHOOK), code, w, l);
}

/// Whether it's taken from everyone else.
fn key(s: *Screenshots, down: bool, alt: bool) bool {
    if (!down) {
        defer s.held = false;
        return s.held;
    }
    if (s.held) return true;
    // Windows uses Win and Print Screen itself
    for ([_]Keys.VIRTUAL_KEY{ .VK_LWIN, .VK_RWIN }) |win| if (Keys.GetAsyncKeyState(@intCast(@backingInt(win))) < 0) return false;
    s.held = true;
    if (s.busy.swap(true, .acquire)) {
        _ = s.say(.{ .title = .from(title), .text = .from("Still saving the last one."), .seconds = 2 });
        return true;
    }
    if (s.shooting) |t| t.join();
    s.of = .monitors;
    if (alt) {
        if (sys.opt(M.GetForegroundWindow())) |w| s.of = .{ .window = w };
    } else if (Keys.GetAsyncKeyState(@intCast(@backingInt(Keys.VIRTUAL_KEY.VK_CONTROL))) < 0) {
        s.of = .{ .monitor = window.monitorAt(window.cursor()).area };
    }
    s.shooting = os.thread.spawn("Wraith screenshot", s, shoot) catch no: {
        s.busy.store(false, .release);
        break :no null;
    };
    return true;
}

// Runs on its own thread

fn shoot(s: *Screenshots) void {
    defer s.busy.store(false, .release);
    var arena: std.heap.ArenaAllocator = .init(s.a);
    defer arena.deinit();
    const a = arena.allocator();
    var toast: u32 = 0;
    const said = s.take(a, &toast) catch |err| failed: {
        log.err("can't take a screenshot: {t}", .{err});
        break :failed Said{ .kind = .failure, .text = switch (err) {
            error.NoDisplay => "Windows won't allow screenshots right now.",
            error.NoPictures => "You don't have a Pictures folder.",
            error.OutOfMemory => "Out of memory.",
            else => std.fmt.allocPrint(a, "Couldn't take it: {t}", .{err}) catch "Couldn't take it.",
        } };
    };
    if (s.toasts) |t| t.update(toast, .{ .kind = said.kind, .title = .from(title), .text = .from(said.text) });
}

const Said = struct { kind: Ui.ToastKind, text: []const u8 };

/// What to say of it, in place of `toast`, which says it's being saved.
fn take(s: *Screenshots, a: std.mem.Allocator, toast: *u32) !Said {
    const saving: Ui.Toast = .{ .title = .from(title), .text = .from("Saving..."), .seconds = 0 };
    const unseen = if (s.toasts) |t| t.unseen else false;
    if (unseen) toast.* = s.say(saving);
    const at = os.time.local();
    const shot: Desktop = try .read(s.a, switch (s.of) {
        .monitors => null,
        .monitor => |area| area,
        .window => |w| frameOf(w),
    });
    defer shot.deinit();
    // Hide our window, as it'd be in the picture
    if (!unseen) toast.* = s.say(saving);

    var wrong: std.ArrayList(u8) = .empty;
    const want = settings(a, s.io) catch |err| usual: {
        try wrong.print(a, "\nCan't read your screenshot settings: {t}", .{err});
        break :usual Settings{};
    };
    const folder = try std.fs.path.resolve(a, &.{ try os.shell.folderAlloc(a, .pictures) orelse return error.NoPictures, names.folderOf(want.folder.slice()) });
    try std.Io.Dir.cwd().createDirPath(s.io, folder);
    const path = try pathIn(a, s.io, folder, .{ .year = at.year, .month = at.month, .day = at.day, .hour = at.hour, .minute = at.minute, .second = at.second, .millisecond = at.millisecond });

    const image: images.Image = .{
        .width = shot.width,
        .height = shot.height,
        .format = .r16g16b16a16_sfloat,
        .space = .scrgb,
        // The brightness of SDR white
        .white = 80,
        .knee = knee,
        .pixels = std.mem.sliceAsBytes(shot.pixels),
    };
    var exr: File = .{ .s = s, .image = image, .kind = .exr, .path = try std.mem.concat(a, u8, &.{ path, ".exr" }) };
    if (want.exr) exr.start();
    defer exr.wait();
    // Tone mapped once, for both that need it
    const flat = try images.convert(s.a, s.io, image, .b8g8r8a8_unorm);
    defer s.a.free(flat.pixels);
    var png: File = .{ .s = s, .image = flat, .kind = .png, .path = try std.mem.concat(a, u8, &.{ path, ".png" }) };
    png.start();
    defer png.wait();
    if (want.copies) os.clipboard.setPicture(flat.width, flat.height, flat.pixels) catch |err| try wrong.print(a, "\nCouldn't copy it: {t}", .{err});
    png.wait();
    exr.wait();
    if (exr.failed) |err| try wrong.print(a, "\nCouldn't save the EXR: {t}", .{err});
    if (png.failed) |err| return .{ .kind = .failure, .text = try std.fmt.allocPrint(a, "Couldn't save it: {t}{s}", .{ err, wrong.items }) };
    return .{
        .kind = if (wrong.items.len > 0) .warning else .success,
        .text = try std.fmt.allocPrint(a, "Saved {s}{s}{s}", .{ png.path, if (want.exr and exr.failed == null) " and an EXR" else "", wrong.items }),
    };
}

/// A file being written on its own thread.
const File = struct {
    s: *Screenshots,
    image: images.Image,
    kind: images.Kind,
    path: []const u8,
    thread: ?os.thread.Thread = null,
    failed: ?anyerror = null,

    /// Don't move it until `wait`.
    fn start(f: *File) void {
        f.thread = os.thread.spawn("Wraith screenshot file", f, write) catch |err| no: {
            f.failed = err;
            break :no null;
        };
    }

    fn wait(f: *File) void {
        if (f.thread) |t| t.join();
        f.thread = null;
    }

    fn write(f: *File) void {
        f.tryWrite() catch |err| {
            f.failed = err;
        };
    }

    fn tryWrite(f: *File) !void {
        const file = try images.encode(f.s.a, f.s.io, f.image, f.kind);
        defer f.s.a.free(file);
        try std.Io.Dir.cwd().writeFile(f.s.io, .{ .sub_path = f.path, .data = file });
    }
};

/// What the player's set in game for every game. Only the game writes it.
fn settings(a: std.mem.Allocator, io: std.Io) !Settings {
    const path = try (try core.Roots.ofUser(a)).chosen(a, null);
    const text = std.Io.Dir.cwd().readFileAlloc(io, path, a, .unlimited) catch |err| return if (err == error.FileNotFound) .{} else err;
    return settingsIn(a, text);
}

/// Missing or invalid settings use their defaults, like in the game.
fn settingsIn(a: std.mem.Allocator, text: []const u8) !Settings {
    var out: Settings = .{};
    var at = try std.json.parseFromSliceLeaky(std.json.Value, a, text, .{});
    for ([_][]const u8{ "settings", "wraith.shell", "values", "Wraith.Shell.Screenshots" }) |name| {
        if (at != .object) return out;
        at = at.object.get(name) orelse return out;
    }
    if (at != .object) return out;
    if (at.object.get("folder")) |v| if (v == .string) {
        out.folder = .from(v.string);
    };
    if (at.object.get("copies")) |v| if (v == .bool) {
        out.copies = v.bool;
    };
    if (at.object.get("exr")) |v| if (v == .bool) {
        out.exr = v.bool;
    };
    return out;
}

/// The next path in `folder`, without its extension.
fn pathIn(a: std.mem.Allocator, io: std.Io, folder: []const u8, at: W.Date) ![]const u8 {
    var n: u32 = 1;
    while (true) : (n += 1) {
        const path = try std.fs.path.join(a, &.{ folder, try names.nameOf(a, "Windows", at, n) });
        // Another taken in the same second
        std.Io.Dir.cwd().access(io, try std.mem.concat(a, u8, &.{ path, ".png" }), .{}) catch return path;
    }
}

/// The window's visible edges, without its shadow.
fn frameOf(w: F.HWND) ?math.Rect {
    const Dwm = sys.Win32.Graphics.Dwm;
    var r: F.RECT = .{};
    if (!os.com.ok(Dwm.DwmGetWindowAttribute(w, @intCast(@backingInt(Dwm.DWMWINDOWATTRIBUTE.DWMWA_EXTENDED_FRAME_BOUNDS)), &r, @sizeOf(F.RECT)))) return null;
    if (r.right <= r.left or r.bottom <= r.top) return null;
    return .{ .x = r.left, .y = r.top, .width = @intCast(r.right - r.left), .height = @intCast(r.bottom - r.top) };
}

const tests = struct {
    const testing = std.testing;

    test "as it's set in game, or as it is at first where that's not so" {
        var arena: std.heap.ArenaAllocator = .init(testing.allocator);
        defer arena.deinit();
        const a = arena.allocator();
        const set = try settingsIn(a,
            \\{"settings": {"wraith.shell": {"values": {"Wraith.Shell.Screenshots": {"folder": "C:\\Shots", "exr": false, "copies": 3}}}}}
        );
        try testing.expectEqualStrings("C:\\Shots", set.folder.slice());
        try testing.expect(!set.exr and set.copies);
        const none = try settingsIn(a, "{}");
        try testing.expect(none.exr and none.copies and none.folder.slice().len == 0);
    }

    test "its key is taken from others only while it's down, and one at a time" {
        var s: Screenshots = .{ .a = testing.allocator, .io = testing.io, .looks = undefined };
        // What a save in progress leaves behind
        s.busy.store(true, .release);
        try testing.expect(!s.key(false, false));
        try testing.expect(s.key(true, false) and s.held);
        try testing.expect(s.key(true, true));
        try testing.expect(s.key(false, false) and !s.held);
        try testing.expectEqual(null, s.shooting);
    }
};

test {
    _ = tests;
}
