//! A detour taking a value before the hooked function's arguments.

const std = @import("std");
const builtin = @import("builtin");
const native = if (builtin.cpu.arch == .x86) @import("x86.zig") else @import("x64.zig");

/// How a function is called, which says where its arguments are.
pub const Shape = struct {
    convention: Convention = .c,
    params: []const Value,
    result: Value = .{ .kind = .none, .size = 0 },
    variadic: bool = false,
};

pub const Convention = enum { c, stdcall, thiscall, fastcall, vectorcall };

pub const Value = struct {
    kind: enum { none, int, float, aggregate },
    size: u32,

    /// Whether a result of this comes back through a pointer the caller passes first.
    pub fn hidden(v: Value) bool {
        return v.kind == .aggregate and switch (v.size) {
            1, 2, 4, 8 => false,
            else => true,
        };
    }
};

pub const Context = struct {
    /// Passed first.
    value: usize,

    plan: native.Plan,

    pub fn init(value: usize, shape: Shape) error{Unsupported}!Context {
        if (shape.variadic) return error.Unsupported;
        return .{ .value = value, .plan = try native.plan(shape) };
    }
};
