//! One of the shell's windows, with the memory it's built from. Freed shortly after `close`, when nothing is using it.

const std = @import("std");
const wraith = @import("wraith");
const Ui = @import("wraith_ui").Wraith.Ui;
const W = wraith.Wraith;

/// `T` has `build(*T, Allocator, Ui.View) !void`. Its memory lasts until the next build and `deinit`.
pub fn Page(comptime T: type) type {
    return struct {
        const Self = @This();

        a: std.mem.Allocator,
        arena: std.heap.ArenaAllocator,
        panel: W.OverlayPanel = .none,
        of: T,

        pub fn open(a: std.mem.Allocator, api: W.Api, options: W.PanelOptions, of: T) !*Self {
            const p = try a.create(Self);
            p.* = .{ .a = a, .arena = .init(a), .of = of };
            // It's freed if it can't be added
            const panel = api.panels().add(options, .owned(p, build, free), .none);
            if (panel.table == null) return error.Closing;
            p.panel = panel;
            return p;
        }

        pub fn close(p: *Self) void {
            p.panel.drop();
        }

        fn free(p: *Self) void {
            p.of.deinit();
            p.arena.deinit();
            p.a.destroy(p);
        }

        fn build(p: *Self, ui: Ui.View) void {
            _ = p.arena.reset(.retain_capacity);
            p.of.build(p.arena.allocator(), ui) catch ui.with(.{ .tone = .danger }).text("Out of memory.");
        }
    };
}
