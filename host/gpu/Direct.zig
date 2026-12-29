//! Writes down what a game's context does as it's called. Under the taking's lock.

const std = @import("std");
const gpu = @import("lib_gpu");
const Frame = @import("Frame.zig");
const W = @import("wraith").Wraith;

const none = Frame.none;

/// A level of a texture that's read or written.
pub const Place = struct { handle: u64, level: u32 = 0, layer: u32 = 0 };

/// `Uses` has `taking`, `a` and `copyOf`, and can have `markOn` for a clock on another context and `submit`, which runs what's been called.
pub fn Direct(comptime Uses: type, comptime Taking: type, comptime Context: type) type {
    return struct {
        const Self = @This();

        frame: ?*Frame = null,

        /// The game's names for what it's in, the innermost last.
        names: std.ArrayList([]const u8) = .empty,

        /// The first command of those like the last, whose time's being told, or `none`.
        run: u32 = none,

        /// Leaves `frame`.
        pub fn clear(l: *Self, a: std.mem.Allocator) void {
            for (l.names.items) |n| a.free(n);
            l.names.deinit(a);
            l.* = .{};
        }

        /// Not all of it's known.
        pub fn lose(l: *Self) void {
            l.frame.?.missed += 1;
        }

        /// Its textures are the frame's from `first` on. `time` it once the rest is filled in.
        pub fn note(l: *Self, u: *Uses, context: Context, it: W.DrawnCommand, targets: []const W.DrawnTarget, first: usize) !*Frame.Command {
            const f = l.frame.?;
            const c = try f.commands.addOne(f.arena.allocator());
            errdefer _ = f.commands.pop();
            c.* = .{
                .it = it,
                .textures = .{ .first = @intCast(first), .count = @intCast(f.textures.items.len - first) },
                .targets = try f.intoOf(targets),
                .name = try l.name(),
                .rate = std.time.ns_per_s,
            };
            l.copyAfter(u, context, 1);
            // Another's are copied as it's run
            if (f == u.taking.frame) l.copyReads(u, context, f.commands.items.len - 1);
            return c;
        }

        /// Copies what its commands from `first` on read, before they're done.
        pub fn copyReads(l: *Self, u: *Uses, context: Context, first: usize) void {
            const s = if (u.taking.saving) |*x| x else return;
            s.copyReads(u.a, l.frame.?, first, &u.of().seen, Reads{ .l = l, .u = u, .context = context }) catch l.lose();
        }

        const Reads = struct {
            l: *Self,
            u: *Uses,
            context: Context,

            pub fn copy(r: Reads, s: *Taking.Saving, handle: u64, level: u32, layer: u32, why: *gpu.Unsupported) gpu.Error!*gpu.Shared {
                // So copying isn't in its time
                if (r.l.run != none) {
                    r.l.endRun(r.u, r.context);
                    r.l.submit(r.u, r.context);
                }
                return r.u.copyOf(s, r.context, &.{ .handle = handle, .level = level, .layer = layer, .size = .{ .width = 0, .height = 0 }, .format = .from("") }, why);
            }
        };

        /// One that isn't a draw.
        pub fn noteMove(l: *Self, u: *Uses, context: Context, it: W.DrawnCommand, targets: []const W.DrawnTarget, read: ?Place, written: ?Place) !void {
            const f = l.frame.?;
            const first = f.textures.items.len;
            if (read) |x| try f.textures.append(f.arena.allocator(), .{ .handle = x.handle, .level = x.level });
            if (written) |x| try f.textures.append(f.arena.allocator(), .{ .handle = x.handle, .level = x.level, .written = true });
            _ = try l.note(u, context, it, targets, first);
            l.time(u, context);
        }

        /// Copies what a pass left, if it ended before the last `after` commands.
        pub fn copyAfter(l: *Self, u: *Uses, context: Context, after: usize) void {
            const s = if (u.taking.saving) |*x| x else return;
            if (!s.pictures) return;
            const f = l.frame.?;
            const had = f.ended(after) catch return;
            if (had.len == 0) return;
            const all = f.arena.allocator().alloc(Frame.Copy, had.len) catch return;
            // So copying isn't in its time
            l.endRun(u, context);
            l.submit(u, context);
            for (all, had) |*to, *t| {
                var copy: Taking.Copy = .{ .it = undefined };
                copy.it = if (Taking.Saving.room()) u.copyOf(s, context, t, &copy.why) else |err| err;
                to.* = .{ .handle = t.handle, .level = t.level, .layer = t.layer, .number = s.add(u.a, copy) };
            }
            f.commands.items[f.commands.items.len - after - 1].copies = all;
        }

        /// Copied, unless the last command has it too.
        fn name(l: *const Self) ![]const u8 {
            const its = l.names.getLastOrNull() orelse return "";
            const all = l.frame.?.commands.items;
            if (all.len > 1 and std.mem.eql(u8, all[all.len - 2].name, its)) return all[all.len - 2].name;
            return l.frame.?.arena.allocator().dupe(u8, its);
        }

        /// Has the last command timed, together with those like it right before.
        pub fn time(l: *Self, u: *Uses, context: Context) void {
            const clock = u.taking.clock orelse return;
            const all = l.frame.?.commands.items;
            const last = &all[all.len - 1];
            if (l.run != none) {
                const r = &all[l.run];
                if (r.targets == last.targets and r.program == last.program and r.it.kind == last.it.kind) return;
            } else l.submit(u, context);
            last.begin = mark(clock, context);
            if (l.run != none) all[l.run].end = last.begin;
            l.run = @intCast(all.len - 1);
        }

        pub fn endRun(l: *Self, u: *Uses, context: Context) void {
            const clock = u.taking.clock orelse return;
            if (l.run != none) l.frame.?.commands.items[l.run].end = mark(clock, context);
            l.run = none;
        }

        fn mark(clock: anytype, context: Context) u32 {
            return (if (@hasDecl(Uses, "markOn")) Uses.markOn(clock, context) else clock.mark(context)) orelse none;
        }

        /// Around a run, or the GPU can get its first mark early and count its wait.
        fn submit(l: *const Self, u: *Uses, context: Context) void {
            if (@hasDecl(Uses, "submit")) u.submit(l, context);
        }

        pub fn push(l: *Self, a: std.mem.Allocator, text: []const u8) error{OutOfMemory}!void {
            const its = try a.dupe(u8, text);
            errdefer a.free(its);
            try l.names.append(a, its);
        }

        pub fn pushWide(l: *Self, a: std.mem.Allocator, wide: []const u16) error{OutOfMemory}!void {
            const its = std.unicode.utf16LeToUtf8Alloc(a, wide) catch |err| switch (err) {
                error.OutOfMemory => return error.OutOfMemory,
                else => return l.push(a, ""),
            };
            errdefer a.free(its);
            try l.names.append(a, its);
        }

        pub fn pop(l: *Self, a: std.mem.Allocator) void {
            // It can have begun before the frame did
            a.free(l.names.pop() orelse return);
        }
    };
}
