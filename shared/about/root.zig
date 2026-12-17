//! What the launcher and setup show about Wraith in windows of their own: its licences, as the overlay has them.

const std = @import("std");
const os = @import("lib_os");
const kit = @import("lib_ui");
const native = @import("lib_window");
const Ui = @import("wraith_ui").Wraith.Ui;
const String = @import("wraith_ui").skry.String;
const licenses = @import("shared_licenses");
const Licenses = @import("lib_view").Licenses(licenses.License);

/// The licences in a window, opened as it's asked for.
pub const LicensesWindow = struct {
    a: std.mem.Allocator,

    /// The window's thread's, for each build.
    arena: std.heap.ArenaAllocator,
    list: Licenses = .{ .all = &licenses.all },
    window: ?*kit.PanelWindow = null,

    pub fn init(a: std.mem.Allocator) LicensesWindow {
        return .{ .a = a, .arena = .init(a) };
    }

    pub fn deinit(l: *LicensesWindow) void {
        if (l.window) |w| w.close();
        l.arena.deinit();
    }

    /// Opens it, or raises it if it's open. `surface` outlives it.
    pub fn show(l: *LicensesWindow, surface: kit.Surface.Options) !void {
        if (l.window) |w| {
            if (!w.closed()) return w.raise();
            w.close();
            l.window = null;
        }
        l.window = try .open(l.a, .{
            .title = "Wraith licences",
            .width = 900,
            .height = 600,
            .icon = .load(std.unicode.utf8ToUtf16LeStringLiteral("WRAITH_ICON")),
            .surface = surface,
            .build = .init(l, build),
        });
    }

    fn build(l: *LicensesWindow, ui: Ui.View) void {
        _ = l.arena.reset(.retain_capacity);
        l.list.build(l.arena.allocator(), ui, .init(l, open)) catch ui.with(.{ .tone = .danger }).text(.from("Out of memory."));
    }

    fn open(l: *LicensesWindow, url: String) void {
        os.process.open(l.arena.allocator(), url.slice()) catch |err| std.log.warn("can't open {s}: {t}", .{ url.slice(), err });
    }
};
