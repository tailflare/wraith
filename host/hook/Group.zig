//! Hooks that go in and out together, on functions found as the game makes the objects that have them.

const std = @import("std");
const os = @import("lib_os");
const Hook = @import("Hook.zig");

const log = std.log.scoped(.hook);

/// How many addresses one function can have, like one for each kind of D3D11 context.
const max = 8;

/// `list` is a struct of named `Heard`s and `Around`s, which take `Context`.
pub fn Group(comptime Context: type, comptime options: Hook.Options, comptime list: anytype) type {
    return struct {
        const Self = @This();
        pub const names = @typeInfo(@TypeOf(list)).@"struct".field_names;

        pub fn has(comptime name: []const u8) bool {
            return @hasField(@TypeOf(list), name);
        }

        const Found = struct {
            at: [max]usize = undefined,
            len: usize = 0,

            fn has(f: *const Found, address: usize) bool {
                return std.mem.indexOfScalar(usize, f.at[0..f.len], address) != null;
            }
        };

        /// Guards the fields below. Never hold it while waiting for calls to leave, as they take it.
        lock: os.sync.Mutex = .{},

        found: [names.len]Found = @splat(.{}),
        in: bool = false,

        /// The hooks are out for good. Under `lock`.
        closed: bool = false,

        /// Adds an address, hooked if the others are. Does nothing if it's known.
        pub fn find(g: *Self, ctx: Context, comptime name: []const u8, address: usize) void {
            if (address == 0) return;
            const i = comptime indexOf(name);
            g.lock.lock();
            defer g.lock.unlock();
            const f = &g.found[i];
            if (f.has(address) or f.len == max) return;
            f.at[f.len] = address;
            f.len += 1;
            if (g.in) add(ctx, name, address);
        }

        /// Hooks everything found so far, and anything found later.
        pub fn enter(g: *Self, ctx: Context) void {
            g.lock.lock();
            defer g.lock.unlock();
            if (g.in or g.closed) return;
            g.in = true;
            inline for (names, &g.found) |name, *f| for (f.at[0..f.len]) |address| add(ctx, name, address);
        }

        /// Waits for running calls. False if one is stuck. One thread at a time.
        pub fn leave(g: *Self) bool {
            {
                g.lock.lock();
                defer g.lock.unlock();
                if (!g.in) return true;
                g.in = false;
            }
            var clear = true;
            inline for (names) |name| {
                if (!@field(list, name).remove()) clear = false;
            }
            return clear;
        }

        /// Like `leave`, for good.
        pub fn close(g: *Self) bool {
            {
                g.lock.lock();
                defer g.lock.unlock();
                g.closed = true;
            }
            return g.leave();
        }

        fn add(ctx: Context, comptime name: []const u8, address: usize) void {
            const added = @field(list, name).add(ctx, address, options) catch |err| switch (err) {
                // A driver's stub for something unsupported, which several functions can share
                error.FunctionTooSmall => return log.debug(name ++ " at 0x{x} does nothing, so it isn't hooked", .{address}),
                else => return log.warn("can't hook " ++ name ++ " at 0x{x}: {t}", .{ address, err }),
            };
            if (added) log.debug("hooked " ++ name ++ " at 0x{x}", .{address});
        }

        fn indexOf(comptime name: []const u8) usize {
            for (names, 0..) |n, i| if (std.mem.eql(u8, n, name)) return i;
            @compileError("no hook named " ++ name);
        }
    };
}
