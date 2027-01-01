//! A drawer's value. Lasts while the view has its handlers.

const std = @import("std");
const atomic = @import("lib_atomic");
const handlers = @import("lib_view").handlers;
const W = @import("wraith").Wraith;

/// `Of` is the drawer. It has a `refs`, a `release` and `ones`, a `Pool` of these.
pub fn Field(comptime Of: type, comptime T: type) type {
    return struct {
        const Self = @This();

        of: *Of,
        value: W.Shown(T),
        arena: std.heap.ArenaAllocator,
        refs: atomic.RefCount(u32) = .init(1),

        /// Call `letGo` once it's drawn.
        pub fn create(x: *Of, value: W.Shown(T)) ?*Self {
            const o = x.ones.take() catch return null;
            x.refs.retain();
            o.* = .{ .of = x, .value = value, .arena = o.arena };
            return o;
        }

        pub fn letGo(o: *Self) void {
            if (!o.refs.release()) return;
            const x = o.of;
            x.ones.give(o);
            x.release();
        }

        /// A handler, with this as the first argument.
        pub fn held(o: *Self, comptime function: anytype) Handler(@TypeOf(function)) {
            o.refs.retain();
            return .owned(o, function, letGo);
        }
    };
}

/// The handler type for `F`: for choices, a press, a pick or text.
fn Handler(comptime F: type) type {
    const f = @typeInfo(F).@"fn";
    if (f.return_type.? != void) return handlers.Offered;
    if (f.param_types.len == 1) return handlers.Press;
    return if (f.param_types[1].? == i64) handlers.Found else handlers.Typed;
}
