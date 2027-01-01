//! Wraith's licences, in a window for the launcher and setup.

const std = @import("std");
const os = @import("lib_os");
const kit = @import("lib_ui");
const native = @import("lib_window");
const Ui = @import("wraith_ui").Wraith.Ui;
const String = @import("wraith_ui").skry.String;
const licenses = @import("shared_licenses");
const Licenses = @import("lib_view").Licenses(licenses.License);

pub const License = licenses.License;

pub const LicensesWindow = struct {
    a: std.mem.Allocator,

    /// Used by the window's thread for each build.
    arena: std.heap.ArenaAllocator,

    plugin: std.heap.ArenaAllocator,

    list: Licenses = .{ .all = &licenses.all },
    window: ?*kit.PanelWindow = null,

    pub fn init(a: std.mem.Allocator) LicensesWindow {
        return .{ .a = a, .arena = .init(a), .plugin = .init(a) };
    }

    pub fn deinit(l: *LicensesWindow) void {
        if (l.window) |w| w.close();
        l.arena.deinit();
        l.plugin.deinit();
    }

    /// Opens it, or raises it if open. `surface` must outlive it.
    pub fn show(l: *LicensesWindow, surface: kit.Surface.Options) !void {
        if (l.window) |w| {
            if (!w.closed()) return w.raise();
            w.close();
            l.window = null;
        }
        try l.openAs("Wraith licences", surface);
    }

    /// Copies `all`, replacing any shown.
    pub fn showPlugin(l: *LicensesWindow, title: []const u8, all: []const licenses.License, surface: kit.Surface.Options) !void {
        if (l.window) |w| w.close();
        l.window = null;
        _ = l.plugin.reset(.free_all);
        const a = l.plugin.allocator();
        const copies = try a.alloc(licenses.License, all.len);
        for (all, copies) |one, *to| to.* = .{ .name = try a.dupe(u8, one.name), .text = try a.dupe(u8, one.text) };
        l.list = .{ .all = copies };
        try l.openAs(try std.fmt.allocPrint(a, "{s} licences", .{title}), surface);
    }

    fn openAs(l: *LicensesWindow, title: []const u8, surface: kit.Surface.Options) !void {
        l.window = try .open(l.a, .{
            .title = title,
            .width = 900,
            .height = 600,
            .icon = .load(std.unicode.utf8ToUtf16LeStringLiteral("WRAITH_ICON")),
            .surface = surface,
            .build = .init(l, build),
        });
    }

    fn build(l: *LicensesWindow, ui: Ui.View) void {
        _ = l.arena.reset(.retain_capacity);
        l.list.build(l.arena.allocator(), ui, .init(l, open)) catch ui.with(.{ .tone = .danger }).text("Out of memory.");
    }

    fn open(l: *LicensesWindow, url: []const u8) void {
        os.process.open(l.arena.allocator(), url) catch |err| std.log.warn("can't open {s}: {t}", .{ url, err });
    }
};
