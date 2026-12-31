//! A workbench panel built with a `Ui.View`. `T` has:
//!
//!     fn build(*T, Allocator, Ui.View) !void
//!
//! The allocator lasts until the next build. Optional: `fn seen(*T) void`, each frame it's visible, and `fn used(*T) void`, when it gets the focus.

const std = @import("std");
const Page = @import("plugins_shared").Page;
const Shared = @import("Shared.zig");
const Ui = @import("wraith_ui").Wraith.Ui;
const W = @import("wraith").Wraith;

/// How often the contents are refreshed, in milliseconds.
pub const often = 500;

/// A panel or a view in a document. `follow` is called each frame, before any's built, and `changed` has it built again.
pub const Following = struct { ctx: *anyopaque, follow: *const fn (ctx: *anyopaque) void, changed: *const fn (ctx: *anyopaque) void };

pub fn Described(comptime T: type) type {
    return struct {
        const Self = @This();

        of: *T,
        shared: *Shared,
        arena: std.heap.ArenaAllocator,
        page: Page,

        /// Don't move it after this, or `of`. What's in `options` must last as long.
        pub fn open(x: *Self, shared: *Shared, of: *T, options: W.DockPanelOptions) void {
            x.* = .{ .of = of, .shared = shared, .arena = .init(shared.a), .page = .{ .key = options.key.slice(), .title = options.title.slice(), .icon = options.icon.slice(), .document = options.document } };
            shared.following.append(shared.a, .{ .ctx = x, .follow = follow, .changed = again }) catch return;
            x.page.panel = shared.tool.add(options, .init(x, build));
        }

        pub fn close(x: *Self) void {
            x.shared.left(x);
            x.shared.forget(&x.page);
            x.page.panel.drop();
            x.page.panel = .none;
            x.arena.deinit();
        }

        pub fn changed(x: *Self) void {
            if (x.page.panel.table != null) x.page.panel.changed();
        }

        /// The count next to its title.
        pub fn count(x: *Self, n: ?usize) void {
            if (std.meta.eql(x.page.count, n) or x.page.panel.table == null) return;
            x.page.count = n;
            x.page.panel.setCount(if (n) |some| some else null);
        }

        fn again(ctx: *anyopaque) void {
            const x: *Self = @ptrCast(@alignCast(ctx));
            x.changed();
        }

        fn follow(ctx: *anyopaque) void {
            const x: *Self = @ptrCast(@alignCast(ctx));
            if (!x.page.isSeen()) return;
            if (@hasDecl(T, "used")) if (x.page.panel.isUsed()) x.of.used();
            if (@hasDecl(T, "seen")) x.of.seen();
        }

        fn build(x: *Self, ui: Ui.View) void {
            _ = x.arena.reset(.retain_capacity);
            x.of.build(x.arena.allocator(), ui) catch ui.with(.{ .tone = .danger }).text("Out of memory.");
        }
    };
}
