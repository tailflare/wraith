//! Copies of borrowed values, with Skry's types or Zig's.

const std = @import("std");

/// `x`, and what its text and lists point at, with `a`. What other pointers do isn't.
pub fn copied(a: std.mem.Allocator, x: anytype) error{OutOfMemory}!@TypeOf(x) {
    const T = @TypeOf(x);
    switch (@typeInfo(T)) {
        .pointer => |p| {
            if (p.size != .slice) return x;
            const to = try a.dupe(p.child, x);
            for (to) |*item| item.* = try copied(a, item.*);
            return to;
        },
        .optional => return if (x) |y| try copied(a, y) else null,
        .@"struct" => {},
        else => return x,
    }
    if (@hasDecl(T, "slice")) {
        // Null isn't empty
        if (x.optional() == null) return x;
        const Elem = std.meta.Elem(@TypeOf(x.slice()));
        const to = try a.dupe(Elem, x.slice());
        if (@typeInfo(Elem) == .@"struct") for (to) |*item| {
            item.* = try copied(a, item.*);
        };
        return .from(to);
    }
    // A union holds what its tag says
    if (@hasDecl(T, "Value")) switch (x.get() orelse return x) {
        inline else => |held, tag| return if (@TypeOf(held) == void) x else .of(@unionInit(T.Value, @tagName(tag), try copied(a, held))),
    };
    var out = x;
    inline for (@typeInfo(T).@"struct".field_names) |name| @field(out, name) = try copied(a, @field(x, name));
    return out;
}

const tests = struct {
    const Text = struct {
        ptr: ?[*]const u8,
        len: usize,

        pub fn from(x: []const u8) Text {
            return .{ .ptr = x.ptr, .len = x.len };
        }

        pub fn slice(x: Text) []const u8 {
            return x.optional() orelse "";
        }

        pub fn optional(x: Text) ?[]const u8 {
            return if (x.ptr) |p| p[0..x.len] else null;
        }
    };

    const Held = struct {
        is: Value,

        pub const Value = union(enum) { text: Text, none };

        pub fn get(x: Held) ?Value {
            return x.is;
        }

        pub fn of(x: Value) Held {
            return .{ .is = x };
        }
    };

    test copied {
        var arena: std.heap.ArenaAllocator = .init(std.testing.allocator);
        defer arena.deinit();
        var buf = "before".*;
        const One = struct { name: Text, none: Text, held: Held, other: Held, n: u32 };
        const x = try copied(arena.allocator(), One{ .name = .from(&buf), .none = .{ .ptr = null, .len = 0 }, .held = .{ .is = .{ .text = .from(&buf) } }, .other = .{ .is = .none }, .n = 3 });
        buf = "after!".*;
        try std.testing.expectEqualStrings("before", x.name.slice());
        try std.testing.expectEqualStrings("before", x.held.is.text.slice());
        try std.testing.expectEqual(null, x.none.optional());
        try std.testing.expect(x.other.is == .none and x.n == 3);

        const names: []const Text = &.{.from(&buf)};
        const many = try copied(arena.allocator(), @as(?[]const Text, names));
        buf = "again!".*;
        try std.testing.expectEqualStrings("after!", many.?[0].slice());
    }
};

test {
    _ = tests;
}
