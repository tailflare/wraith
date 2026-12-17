//! Any number of one kind of document, with the last used one getting what's opened next. `View` has a `view`, which is `Described`, and:
//!
//!     fn open(v, shared) void
//!     fn close(v) void
//!
//! An optional `label` names it, numbered after the first.

const std = @import("std");
const Shared = @import("Shared.zig");

pub fn Views(comptime View: type) type {
    return struct {
        const Self = @This();

        shared: *Shared,

        /// The last used at the end.
        all: std.ArrayList(*One) = .empty,

        const One = struct {
            of: *Self,
            view: View,

            /// Its number, the first free one when it opened, and its title from that.
            nth: usize,
            title: [32]u8 = undefined,

            /// By its x.
            fn closed(one: *One) void {
                const all = &one.of.all;
                _ = all.orderedRemove(std.mem.findScalar(*One, all.items, one).?);
                one.free();
            }

            fn free(one: *One) void {
                const shared = one.of.shared;
                shared.gone(&one.view);
                one.view.close();
                shared.a.destroy(one);
            }
        };

        pub fn open(s: *Self, shared: *Shared) void {
            s.* = .{ .shared = shared };
        }

        pub fn close(s: *Self) void {
            for (s.all.items) |one| one.free();
            s.all.deinit(s.shared.a);
        }

        /// Each frame.
        pub fn follow(s: *Self) void {
            for (s.all.items, 0..) |one, i| {
                const panel = one.view.view.page.panel;
                if (panel.table == null or !panel.isUsed()) continue;
                if (i + 1 == s.all.items.len) return;
                _ = s.all.orderedRemove(i);
                return s.all.appendAssumeCapacity(one);
            }
        }

        /// The last used one, or null if there are none.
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

        fn free(s: *const Self) usize {
            var n: usize = 1;
            while (for (s.all.items) |one| {
                if (one.nth == n) break true;
            } else false) n += 1;
            return n;
        }

        /// Open, and in use.
        pub fn add(s: *Self) error{OutOfMemory}!*View {
            const a = s.shared.a;
            try s.all.ensureUnusedCapacity(a, 1);
            const one = try a.create(One);
            one.* = .{ .of = s, .view = undefined, .nth = s.free() };
            one.view.open(s.shared);
            // One that isn't named after its contents
            if (@hasDecl(View, "label") and one.nth > 1) one.view.view.page.entitle(std.fmt.bufPrint(&one.title, View.label ++ " {d}", .{one.nth}) catch View.label);
            const panel = one.view.view.page.panel;
            if (panel.table != null) panel.closing(.init(one, One.closed));
            s.all.appendAssumeCapacity(one);
            return &one.view;
        }
    };
}
