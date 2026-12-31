//! The view the workbench adds for one kind of thing, and those open in it, the last used getting what's opened next. `View` has:
//!
//!     const subject, its `W.NamedSubject.kind`
//!     const label, on its tab, and icon
//!     const To, what to show in it
//!     fn open(v, in: *Opened, to: ?To) !void
//!     fn close(v) void
//!     fn build(v, a, ui, tools) !void
//!
//! Optional: `follow` each frame, `seen` each it's visible, `used` each it's in use, and `details(v, a, ui)` with `hasDetails`.

const std = @import("std");
const wraith = @import("wraith");
const Opened = @import("Opened.zig");
const Shared = @import("Shared.zig");
const Ui = @import("wraith_ui").Wraith.Ui;
const W = wraith.Wraith;
const skry = wraith.skry;

pub fn Views(comptime View: type) type {
    return struct {
        const Self = @This();
        pub const Of = View;

        shared: *Shared,
        adding: wraith.Skry.Owned,

        /// The last used at the end.
        all: std.ArrayList(*One) = .empty,

        /// What's to be opened by the end of the frame, whose text lasts as long.
        asked: ?struct { name: []const u8, to: View.To } = null,

        const One = struct {
            of: *Self,
            in: Opened,
            view: View,

            /// For its details.
            told: std.heap.ArenaAllocator,

            pub fn build(one: *One, ui: Ui.View, tools: Ui.View) void {
                _ = one.in.arena.reset(.retain_capacity);
                one.view.build(one.in.arena.allocator(), ui, tools) catch failed(ui);
            }

            pub fn seen(one: *One) void {
                if (@hasDecl(View, "seen")) one.view.seen();
            }

            pub fn hasDetails(one: *One) bool {
                return if (@hasDecl(View, "hasDetails")) one.view.hasDetails() else @hasDecl(View, "details");
            }

            pub fn details(one: *One, ui: Ui.View) void {
                _ = one.told.reset(.retain_capacity);
                if (@hasDecl(View, "details")) one.view.details(one.told.allocator(), ui) catch failed(ui);
            }

            pub fn drop(one: *One) void {
                const s = one.of;
                if (std.mem.findScalar(*One, s.all.items, one)) |i| _ = s.all.orderedRemove(i);
                s.shared.left(one);
                one.view.close();
                one.destroy();
            }

            fn destroy(one: *One) void {
                const a = one.of.shared.a;
                one.in.page.drop();
                one.in.arena.deinit();
                one.told.deinit();
                a.free(one.in.name);
                a.destroy(one);
            }

            fn followed(ctx: *anyopaque) void {
                const one: *One = @ptrCast(@alignCast(ctx));
                if (@hasDecl(View, "used")) if (one.in.isUsed()) one.view.used();
            }

            fn changed(ctx: *anyopaque) void {
                const one: *One = @ptrCast(@alignCast(ctx));
                one.in.changed();
            }
        };

        fn failed(ui: Ui.View) void {
            ui.with(.{ .tone = .danger }).text("Out of memory.");
        }

        pub fn open(s: *Self, shared: *Shared) void {
            s.* = .{ .shared = shared, .adding = .none };
            s.adding = shared.api.tools().addSubjectView(View.subject, .{ .title = .from(View.label), .tools = .from(&[_]skry.String{.from("workbench")}) }, .init(s, opens));
        }

        /// Its tool's thread has ended.
        pub fn close(s: *Self) void {
            s.adding.drop();
            s.all.deinit(s.shared.a);
        }

        fn opens(s: *Self, page: W.ToolPage, name: []const u8) W.ToolView {
            return .from(s.make(page, name) catch {
                page.drop();
                return .none;
            });
        }

        /// It has `page` unless this fails.
        fn make(s: *Self, page: W.ToolPage, name: []const u8) !*One {
            const a = s.shared.a;
            try s.all.ensureUnusedCapacity(a, 1);
            try s.shared.following.ensureUnusedCapacity(a, 1);
            const copy = try a.dupe(u8, name);
            errdefer a.free(copy);
            const one = try a.create(One);
            errdefer a.destroy(one);
            one.* = .{ .of = s, .in = .{ .shared = s.shared, .page = page, .name = copy, .arena = .init(a) }, .view = undefined, .told = .init(a) };
            const to: ?View.To = if (s.asked) |x| (if (std.mem.eql(u8, x.name, name)) x.to else null) else null;
            try one.view.open(&one.in, to);
            s.shared.following.appendAssumeCapacity(.{ .ctx = one, .follow = One.followed, .changed = One.changed });
            s.all.appendAssumeCapacity(one);
            return one;
        }

        /// Each frame.
        pub fn follow(s: *Self) void {
            s.asked = null;
            if (@hasDecl(View, "follow")) for (s.all.items) |one| one.view.follow();
            for (s.all.items, 0..) |one, i| {
                if (!one.in.isUsed()) continue;
                _ = s.all.orderedRemove(i);
                return s.all.appendAssumeCapacity(one);
            }
        }

        pub fn named(s: *const Self, name: []const u8) ?*View {
            for (s.all.items) |one| if (std.mem.eql(u8, one.in.name, name)) return &one.view;
            return null;
        }

        /// The last used one.
        pub fn last(s: *const Self) ?*View {
            return if (s.all.items.len > 0) &s.all.items[s.all.items.len - 1].view else null;
        }

        /// The last used one that follows stopped threads, or null.
        pub fn following(s: *const Self) ?*View {
            var i = s.all.items.len;
            while (i > 0) {
                i -= 1;
                const view = &s.all.items[i].view;
                if (view.follows) return view;
            }
            return null;
        }

        /// The one `of` is already shown in, or null.
        pub fn find(s: *const Self, of: anytype) ?*View {
            for (s.all.items) |one| if (one.view.shows(of)) return &one.view;
            return null;
        }

        /// `name`, or with the first number after it that isn't open. In `a`.
        pub fn free(s: *const Self, a: std.mem.Allocator, name: []const u8) error{OutOfMemory}![]const u8 {
            if (s.named(name) == null) return name;
            var n: usize = 2;
            while (true) : (n += 1) {
                const one = try std.fmt.allocPrint(a, "{s} {d}", .{ name, n });
                if (s.named(one) == null) return one;
            }
        }

        /// In the last used one, or a new one if there's none or it's to be `new`. For one that's named after its kind.
        pub fn goTo(s: *Self, a: std.mem.Allocator, to: View.To, new: bool) !void {
            if (!new) if (s.last()) |v| {
                v.show(to);
                return v.in.focus();
            };
            s.ask(try s.free(a, View.label), "", to);
        }

        /// Opens one that isn't yet, by the end of the frame. What's in it has to last as long.
        pub fn ask(s: *Self, name: []const u8, title: []const u8, to: View.To) void {
            s.asked = .{ .name = name, .to = to };
            s.shared.tool.openDocument(.of(.{ .named = .{ .kind = .from(View.subject), .name = .from(name), .title = .from(title), .icon = .from(View.icon) } }));
        }
    };
}
