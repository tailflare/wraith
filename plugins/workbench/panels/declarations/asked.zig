//! Looks up the game's types, each once in its own task, as that can take a while.

const std = @import("std");
const atomic = @import("lib_atomic");
const copied = @import("lib_memory").copied;
const wraith = @import("wraith");
const rt = @import("skry_rt_zig");
const keyOf = @import("../Rows.zig").keyOf;
const W = wraith.Wraith;
const skry = wraith.skry;

pub const Outlines = Asked(W.TypeOutline, W.Types.outline);
pub const Addresses = Asked(usize, W.Types.address);

/// The tool's thread's.
fn Asked(comptime T: type, comptime ask: fn (W.Types, skry.String, skry.String) skry.Result(W.TypeError, T)) type {
    return struct {
        const Self = @This();

        pub const Answer = struct {
            api: W.Api,
            arena: std.heap.ArenaAllocator,
            source: []const u8 = "",
            name: []const u8 = "",
            done: atomic.Value(bool) = .init(false),

            /// Null if there's a `problem`.
            is: ?T = null,
            problem: []const u8 = "",

            fn run(x: *Answer) void {
                defer x.done.store(true, .release);
                const a = x.arena.allocator();
                if (ask(x.api.types(), .from(x.source), .from(x.name)).get()) |got| {
                    x.is = copied(a, got) catch null;
                    if (x.is == null) x.problem = "out of memory";
                } else |err| {
                    const why = rt.explanation(x.api.runtime(), err);
                    x.problem = a.dupe(u8, if (why.len > 0) why else @errorName(err)) catch @errorName(err);
                }
            }

            fn free(x: *Answer, gpa: std.mem.Allocator) void {
                x.arena.deinit();
                gpa.destroy(x);
            }
        };

        a: std.mem.Allocator,
        api: W.Api,
        all: std.hash_map.Auto(u64, *Answer) = .empty,

        /// Forgotten, but still being answered.
        leaving: std.ArrayList(*Answer) = .empty,

        /// Their tasks have ended.
        pub fn deinit(s: *Self) void {
            var it = s.all.valueIterator();
            while (it.next()) |x| x.*.free(s.a);
            for (s.leaving.items) |x| x.free(s.a);
            s.all.deinit(s.a);
            s.leaving.deinit(s.a);
        }

        /// Starts the lookup if needed. Null until it's done.
        pub fn get(s: *Self, group: W.TaskGroup, source: []const u8, name: []const u8) ?*const Answer {
            return s.found(source, name) orelse {
                s.start(group, source, name) catch {};
                return null;
            };
        }

        /// The last answer, without asking again.
        pub fn found(s: *const Self, source: []const u8, name: []const u8) ?*const Answer {
            const x = s.all.get(keyOf(.{ source, name })) orelse return null;
            return if (x.done.load(.acquire)) x else null;
        }

        fn start(s: *Self, group: W.TaskGroup, source: []const u8, name: []const u8) !void {
            const slot = try s.all.getOrPut(s.a, keyOf(.{ source, name }));
            if (slot.found_existing) return;
            errdefer s.all.removeByPtr(slot.key_ptr);
            const x = try s.a.create(Answer);
            x.* = .{ .api = s.api, .arena = .init(s.a) };
            errdefer x.free(s.a);
            x.source = try x.arena.allocator().dupe(u8, source);
            x.name = try x.arena.allocator().dupe(u8, name);
            if (!group.start(.init(x, Answer.run))) return error.Closing;
            slot.value_ptr.* = x;
        }

        /// Every answer from a source `stays` is false for, so it's asked again.
        pub fn forget(s: *Self, ctx: anytype, comptime stays: fn (@TypeOf(ctx), source: []const u8) bool) void {
            var i: usize = 0;
            while (i < s.leaving.items.len) {
                const x = s.leaving.items[i];
                if (x.done.load(.acquire)) s.leaving.swapRemove(i).free(s.a) else i += 1;
            }
            var it = s.all.iterator();
            while (it.next()) |e| {
                const x = e.value_ptr.*;
                if (stays(ctx, x.source)) continue;
                // If out of memory it can't be dropped, so nothing changes
                s.leaving.append(s.a, x) catch continue;
                s.all.removeByPtr(e.key_ptr);
            }
        }
    };
}
