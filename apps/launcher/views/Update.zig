//! The whole window while Wraith updates. `tell` is for the model's thread, `draw` for the window's.

const std = @import("std");
const os = @import("lib_os");
const kit = @import("lib_ui");
const gpu = @import("lib_gpu");
const resources = @import("shared_resources");
const updating = @import("shared_updating");
const Model = @import("../model/Model.zig");

const Rect = kit.paint.Rect;

const Update = @This();

a: std.mem.Allocator,
m: *Model,
logo: *gpu.Image,

/// Over `shown`.
lock: os.sync.Mutex = .{},
shown: ?Shown = null,

const Shown = struct { arena: std.heap.ArenaAllocator, what: updating.Shown };

pub fn init(a: std.mem.Allocator, m: *Model) !Update {
    return .{ .a = a, .m = m, .logo = try .read(a, resources.logo_png, .{ .width = 256, .height = 256 }) };
}

pub fn deinit(u: *Update) void {
    if (u.shown) |*s| s.arena.deinit();
    u.logo.release();
}

pub fn tell(u: *Update) void {
    var next: ?Shown = if (u.m.updates.showing()) u.of() catch null else null;
    u.lock.lock();
    std.mem.swap(?Shown, &u.shown, &next);
    u.lock.unlock();
    if (next) |*s| s.arena.deinit();
}

fn of(u: *Update) !Shown {
    var arena: std.heap.ArenaAllocator = .init(u.a);
    errdefer arena.deinit();
    const a = arena.allocator();
    const x = u.m.updates.info();
    const step = if (x) |i| i.step else .idle;
    const version = if (x) |i| i.version.slice() else "";
    const newest = if (x) |i| i.newest.optional() orelse "" else "";
    return .{ .arena = arena, .what = .{
        .heading = "UPDATING WRAITH",
        .line = if (newest.len > 0) try std.fmt.allocPrint(a, "{s} → {s} · running games move to it", .{ version, newest }) else "",
        .step = switch (step) {
            .idle, .checking => "finding the newest version",
            .downloading => "downloading",
            .installing => "installing",
            .restarting => "restarting the daemon",
            _ => "",
        },
        .done = if (step == .downloading and x.?.total > 0) @floatCast(@as(f64, @floatFromInt(x.?.done)) / @as(f64, @floatFromInt(x.?.total))) else null,
    } };
}

/// Whether it's drawn over `r`.
pub fn draw(u: *Update, ui: *kit.Widgets, r: Rect) bool {
    u.lock.lock();
    defer u.lock.unlock();
    const s = u.shown orelse return false;
    updating.draw(ui, u.logo, r, s.what);
    return true;
}
