//! `Wraith.Collections.List` for any item type, and lists inside values that are read repeatedly.

const std = @import("std");
const dyn = @import("skry_dyn");
const lang = @import("skry_lang");
const usage = @import("lib_usage");
const wraith = @import("wraith");
const Unit = lang.Unit;
const Skry = wraith.Skry;
const skry = wraith.skry;
const Allocator = std.mem.Allocator;

/// For lists that aren't part of a result.
pub const gpa = usage.heap.named("lists");

/// One of any type, as every one has the same table.
pub const Any = wraith.Wraith.Collections.List(Skry.AnyValue);

/// The alignment of every list's items, so only their size matters.
pub const alignment: std.mem.Alignment = .@"16";

pub const List = struct {
    a: Allocator,

    /// Each item's.
    size: usize,

    ptr: ?[*]u8 = null,
    len: usize = 0,
    capacity: usize = 0,

    /// Someone reads it, so it's not to change.
    is_shut: bool = false,

    pub fn object(l: *List) Any {
        return .{ .self = l, .table = &lent };
    }

    pub fn bytes(l: *const List) []u8 {
        return if (l.ptr) |p| p[0 .. l.len * l.size] else &.{};
    }

    fn room(l: *const List) []u8 {
        return if (l.ptr) |p| p[0 .. l.capacity * l.size] else &.{};
    }

    pub fn resize(l: *List, n: usize) error{ OutOfMemory, Shut }!void {
        if (l.is_shut) return error.Shut;
        if (n > l.capacity) {
            // As many as are asked for at first, as most stay as long as they start
            const capacity = if (l.capacity == 0) n else @max(n, l.capacity +| l.capacity / 2);
            const all = std.math.mul(usize, capacity, l.size) catch return error.OutOfMemory;
            const was = l.room();
            const to = if (was.len > 0) l.a.rawRemap(was, alignment, all, @returnAddress()) else null;
            l.ptr = to orelse new: {
                const new = l.a.rawAlloc(all, alignment, @returnAddress()) orelse return error.OutOfMemory;
                @memcpy(new[0 .. l.len * l.size], l.bytes());
                l.free();
                break :new new;
            };
            l.capacity = capacity;
        }
        l.len = n;
    }

    pub fn append(l: *List, item: [*]const u8) error{ OutOfMemory, Shut }!void {
        const at = l.len * l.size;
        try l.resize(l.len + 1);
        @memcpy(l.ptr.?[at..][0..l.size], item[0..l.size]);
    }

    /// Frees its memory. Don't use it after.
    fn free(l: *const List) void {
        const was = l.room();
        if (was.len > 0) l.a.rawFree(was, alignment, @returnAddress());
    }

    pub fn deinit(l: *List) void {
        l.free();
        l.* = undefined;
    }

    /// For lists the holder doesn't own.
    const lent: Any.Table = tableWith(dropLent);

    fn dropLent(_: ?*anyopaque) callconv(.c) void {}

    /// A table whose drop calls `drop` with the `List`.
    pub fn tableWith(drop: *const fn (?*anyopaque) callconv(.c) void) Any.Table {
        return .{ .Owned = .{ .drop = drop }, .items = tableItems, .resize = tableResize, .append = tableAppend };
    }

    fn given(self: ?*anyopaque) *List {
        return @ptrCast(@alignCast(self));
    }

    fn tableItems(self: ?*anyopaque) callconv(.c) skry.Slice(Skry.AnyValue) {
        const l = given(self);
        return .{ .ptr = @ptrCast(l.ptr), .len = l.len };
    }

    fn tableResize(self: ?*anyopaque, n: usize) callconv(.c) bool {
        given(self).resize(n) catch return false;
        return true;
    }

    fn tableAppend(self: ?*anyopaque, value: *const Skry.AnyValue) callconv(.c) bool {
        given(self).append(@ptrCast(value)) catch return false;
        return true;
    }
};

/// A list in a struct's field.
pub const Field = struct {
    offset: usize,

    /// Of each of its items, which are plain.
    size: usize,

    pub fn in(f: Field, x: [*]u8) *Any {
        return @ptrCast(@alignCast(x + f.offset));
    }
};

/// The item type of `t`, if it's a list.
pub fn itemOf(u: *const Unit, t: Unit.TypeId) ?Unit.TypeId {
    return switch (u.resolved(t)) {
        .decl => |d| itemOfDecl(u, u.decl(d)),
        else => null,
    };
}

pub fn itemOfDecl(u: *const Unit, d: *const Unit.Decl) ?Unit.TypeId {
    const instance = d.instance orelse return null;
    if (!std.mem.eql(u8, u.decl(instance.of).name, "Wraith.Collections.List")) return null;
    return instance.args[0].type;
}

/// How many items `x` has, or null if it isn't a list.
pub fn lenOf(x: dyn.Value) ?usize {
    if (itemOf(x.unit, x.type) == null) return null;
    const l: *const Any = @ptrCast(@alignCast(x.ptr));
    return if (l.table == null) 0 else l.items().len;
}

/// Item `i` of `x`, in place. Null if it isn't a list or is too short.
pub fn elementOf(x: dyn.Value, i: u64) ?dyn.Value {
    const item = itemOf(x.unit, x.type) orelse return null;
    if (i >= lenOf(x).?) return null;
    const l: *const Any = @ptrCast(@alignCast(x.ptr));
    const first: [*]u8 = @ptrCast(l.items().ptr);
    return .at(x.unit, x.variant, item, first + @as(usize, @intCast(i * x.unit.mem(item, x.variant).size)));
}

/// The lists inside values, with their memory reused between reads.
pub const Rooms = struct {
    /// `each` lists per value. They don't move until `fit`.
    all: std.ArrayList(List) = .empty,

    each: usize = 0,

    pub fn deinit(r: *Rooms, a: Allocator) void {
        r.clear();
        r.all.deinit(a);
    }

    fn clear(r: *Rooms) void {
        for (r.all.items) |*l| l.deinit();
        r.all.clearRetainingCapacity();
    }

    /// For `n` values with `fields`, never fewer than there were.
    pub fn fit(r: *Rooms, a: Allocator, fields: []const Field, n: usize) error{OutOfMemory}!void {
        if (!r.isFor(fields)) {
            r.clear();
            r.each = fields.len;
        }
        const had = r.all.items.len;
        if (n * fields.len <= had) return;
        try r.all.ensureTotalCapacity(a, n * fields.len);
        for (had..n * fields.len) |i| r.all.appendAssumeCapacity(.{ .a = gpa, .size = fields[i % fields.len].size });
    }

    pub fn isFor(r: *const Rooms, fields: []const Field) bool {
        if (r.each != fields.len) return false;
        if (r.all.items.len > 0) for (r.all.items[0..r.each], fields) |l, f| if (l.size != f.size) return false;
        return true;
    }

    /// Empties the lists of value `i`, at `x`, so they can be filled.
    pub fn open(r: *const Rooms, i: usize, fields: []const Field, x: [*]u8) void {
        for (fields, r.all.items[i * r.each ..][0..r.each]) |f, *l| {
            l.len = 0;
            l.is_shut = false;
            f.in(x).* = l.object();
        }
    }

    /// Puts our lists back, in case the caller replaced them.
    pub fn shut(r: *const Rooms, i: usize, fields: []const Field, x: [*]u8) void {
        for (fields, r.all.items[i * r.each ..][0..r.each]) |f, *l| {
            l.is_shut = true;
            f.in(x).* = l.object();
        }
    }
};

/// Copies the lists in `x`, which are Wraith's, into `a`, which is freed all at once.
pub fn copy(a: Allocator, fields: []const Field, x: [*]u8) error{OutOfMemory}!void {
    for (fields) |f| {
        const at = f.in(x);
        const was = at.items();
        const l = try a.create(List);
        l.* = .{ .a = a, .size = f.size };
        l.resize(was.len) catch return error.OutOfMemory;
        if (was.len > 0) @memcpy(l.bytes(), @as([*]const u8, @ptrCast(was.ptr))[0 .. l.len * l.size]);
        at.* = l.object();
    }
}

const tests = struct {
    const testing = std.testing;

    test "a list grows, has what it had, and is used again" {
        var l: List = .{ .a = testing.allocator, .size = 8 };
        defer l.deinit();
        const x = skry.cast(wraith.Wraith.Collections.List(u64), l.object());
        for (0..100) |i| try testing.expect(x.append(i));
        for (x.items(), 0..) |at, i| try testing.expectEqual(i, at);
        const was = l.ptr;
        try testing.expect(x.resize(3) and x.resize(100));
        try testing.expectEqual(was, l.ptr);
        l.is_shut = true;
        try testing.expect(!x.resize(0) and !x.append(1));
        try testing.expectEqual(100, x.items().len);
    }
};

test {
    _ = tests;
}
