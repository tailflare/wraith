//! A workbench panel built with a `Ui.View`. `T` has:
//!
//!     fn build(*T, Allocator, Ui.View) !void
//!
//! The allocator lasts until the next build. Optional: `fn seen(*T) void`, each frame it's visible, and `fn used(*T) void`, when it gets the focus.

const std = @import("std");
const Shared = @import("Shared.zig");
const Ui = @import("wraith_ui").Wraith.Ui;
const W = @import("wraith").Wraith;

/// How often the contents are refreshed, in milliseconds.
pub const often = 500;

/// What panels that link to it use.
pub const Page = struct {
    panel: W.DockPanel = .none,
    key: []const u8,

    /// Owned by whoever set it.
    title: []const u8,
    icon: []const u8,
    document: bool,
    count: ?usize = null,

    /// Sets its title, which must last until the next one.
    pub fn entitle(p: *Page, title: []const u8) void {
        p.title = title;
        if (p.panel.table != null) p.panel.setTitle(title);
    }

    pub fn isSeen(p: *const Page) bool {
        return p.panel.table != null and p.panel.isSeen();
    }
};

/// Called each frame, before any's built.
pub const Following = struct { ctx: *anyopaque, func: *const fn (ctx: *anyopaque) void, page: *Page };

pub fn Described(comptime T: type) type {
    return struct {
        const Self = @This();

        of: *T,
        shared: *Shared,
        arena: std.heap.ArenaAllocator,
        page: Page,
        options: W.DockPanelOptions,

        /// Don't move it after this, or `of`. What's in `options` must last as long.
        pub fn open(x: *Self, shared: *Shared, of: *T, options: W.DockPanelOptions) void {
            x.* = .{ .of = of, .shared = shared, .arena = .init(shared.a), .page = .{ .key = options.key.slice(), .title = options.title.slice(), .icon = options.icon.slice(), .document = options.document }, .options = options };
            shared.following.append(shared.a, .{ .ctx = x, .func = follow, .page = &x.page }) catch return;
            x.page.panel = shared.tool.add(options, .init(x, build));
        }

        pub fn close(x: *Self) void {
            x.shared.left(&x.page, x);
            x.page.panel.drop();
            x.page.panel = .none;
            x.arena.deinit();
        }

        /// Whether the tool has it at all.
        pub fn setThere(x: *Self, on: bool) void {
            const panel = x.page.panel;
            if ((panel.table != null) == on) return;
            if (on) {
                x.page.panel = x.shared.tool.add(x.options, .init(x, build));
                return;
            }
            x.page.panel = .none;
            x.page.count = null;
            panel.drop();
            x.shared.gone(x.of);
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
