//! Shared code for the built-in plugins: allocators, scopes, logging and panics.

const std = @import("std");
const wraith = @import("wraith");
const W = wraith.Wraith;

/// For the root of each.
pub const panic = @import("shared_crash").panic;

/// An allocator over one of a plugin's heaps.
pub const Heap = struct {
    heap: W.Heap,

    pub fn allocator(h: *Heap) std.mem.Allocator {
        return .{ .ptr = h, .vtable = &.{ .alloc = alloc, .resize = resize, .remap = remap, .free = free } };
    }

    fn of(ctx: *anyopaque) W.Heap {
        return @as(*Heap, @ptrCast(@alignCast(ctx))).heap;
    }

    fn alloc(ctx: *anyopaque, len: usize, alignment: std.mem.Alignment, _: usize) ?[*]u8 {
        return @ptrCast(of(ctx).alloc(len, alignment.toByteUnits()));
    }

    fn resize(ctx: *anyopaque, memory: []u8, alignment: std.mem.Alignment, to: usize, _: usize) bool {
        return of(ctx).resize(memory.ptr, memory.len, alignment.toByteUnits(), to);
    }

    fn remap(ctx: *anyopaque, memory: []u8, alignment: std.mem.Alignment, to: usize, _: usize) ?[*]u8 {
        return @ptrCast(of(ctx).remap(memory.ptr, memory.len, alignment.toByteUnits(), to));
    }

    fn free(ctx: *anyopaque, memory: []u8, alignment: std.mem.Alignment, _: usize) void {
        of(ctx).free(memory.ptr, memory.len, alignment.toByteUnits());
    }
};

/// A heap for each of `Name`. `main` is the plugin's unnamed one. Don't move it while they're in use.
pub fn Heaps(comptime Name: type) type {
    return struct {
        all: std.EnumArray(Name, Heap),

        pub fn init(api: W.Api) @This() {
            var h: @This() = .{ .all = undefined };
            for (std.enums.values(Name)) |name| h.all.set(name, .{ .heap = if (name == .main) api.heap() else api.scope(.from(@tagName(name))).heap() });
            return h;
        }

        pub fn get(h: *@This(), name: Name) std.mem.Allocator {
            return h.all.getPtr(name).allocator();
        }
    };
}

/// A scope for each of `Name`.
pub fn Scopes(comptime Name: type) type {
    return struct {
        all: std.EnumArray(Name, W.Scope),

        pub fn init(api: W.Api) @This() {
            var s: @This() = .{ .all = undefined };
            for (std.enums.values(Name)) |name| s.all.set(name, api.scope(.from(@tagName(name))));
            return s;
        }

        /// `leave` it.
        pub fn enter(s: *const @This(), name: Name) In {
            return .enter(s.all.get(name));
        }
    };
}

/// This task's turn in a scope.
pub const In = struct {
    scope: W.Scope,
    entered: W.Entered,

    pub fn enter(scope: W.Scope) In {
        return .{ .scope = scope, .entered = scope.enter() };
    }

    pub fn leave(in: In) void {
        in.scope.leave(in.entered);
    }
};

/// Where `logFn` writes: the plugin's own, from its `start`.
pub var log: W.Log = .none;

/// For formatting log lines. Set with `log`.
pub var log_a: std.mem.Allocator = undefined;

/// For `std_options`.
pub fn logFn(comptime level: std.log.Level, comptime _: @EnumLiteral(), comptime fmt: []const u8, args: anytype) void {
    if (log.table == null) return;
    print(log_a, log, switch (level) {
        .err => .err,
        .warn => .warn,
        .info => .info,
        .debug => .debug,
    }, fmt, args);
}

/// Formats a line into `to`, with `a`.
pub fn print(a: std.mem.Allocator, to: W.Log, level: W.Level, comptime fmt: []const u8, args: anytype) void {
    const message = std.fmt.allocPrint(a, fmt, args) catch return to.write(level, .from("out of memory for a line of the log"));
    defer a.free(message);
    to.write(level, .from(message));
}
