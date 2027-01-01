//! The player's saved tweaks by id: which turn on as the game starts, and their keys, values and order.

const std = @import("std");
const Chosen = @import("../player/Chosen.zig");
const Allocator = std.mem.Allocator;

const Saved = @This();

arena: std.heap.ArenaAllocator,
all: All = .{},

pub const Values = std.json.ArrayHashMap(std.json.Value);
pub const Ids = []const []const u8;

/// The file's format.
pub const All = struct {
    /// In the order they turn on.
    atLaunch: Ids = &.{},

    /// Like `Ctrl+F8`, or empty for no key. Ids not here use their file's key.
    keys: std.json.ArrayHashMap([]const u8) = .{},

    values: std.json.ArrayHashMap(Values) = .{},

    /// The player's order for each group. The top level is under an empty id.
    order: std.json.ArrayHashMap(Ids) = .{},
};

/// Reads it from `chosen`. If that fails, `is_right` is false and it's empty.
pub fn read(gpa: Allocator, chosen: *Chosen, is_right: *bool) error{OutOfMemory}!Saved {
    var s: Saved = .{ .arena = .init(gpa) };
    errdefer s.arena.deinit();
    const a = s.arena.allocator();
    s.all = try allIn(a, chosen, is_right);
    return s;
}

pub fn deinit(s: *Saved) void {
    s.arena.deinit();
}

/// A copy to change and `write`, in `a`.
pub fn allIn(a: Allocator, chosen: *Chosen, is_right: *bool) error{OutOfMemory}!All {
    is_right.* = true;
    const text = try chosen.read(a, .tweaks) orelse return .{};
    return std.json.parseFromSliceLeaky(All, a, text, .{ .ignore_unknown_fields = true }) catch |err| {
        if (err == error.OutOfMemory) return error.OutOfMemory;
        is_right.* = false;
        return .{};
    };
}

/// `chosen` then reports the change, and it's read again.
pub fn write(a: Allocator, chosen: *Chosen, all: All) error{OutOfMemory}!void {
    if (all.atLaunch.len == 0 and all.keys.map.count() == 0 and all.values.map.count() == 0 and all.order.map.count() == 0) return chosen.write(.tweaks, null);
    return chosen.write(.tweaks, try std.json.Stringify.valueAlloc(a, all, .{}));
}

pub fn isAtLaunch(s: *const Saved, id: []const u8) bool {
    for (s.all.atLaunch) |x| if (std.mem.eql(u8, x, id)) return true;
    return false;
}

pub fn key(s: *const Saved, id: []const u8) ?[]const u8 {
    return s.all.keys.map.get(id);
}

/// As JSON, in `a`. Null for its default.
pub fn value(s: *const Saved, a: Allocator, id: []const u8, name: []const u8) error{OutOfMemory}!?[]const u8 {
    const values = s.all.values.map.getPtr(id) orelse return null;
    return try std.json.Stringify.valueAlloc(a, values.map.get(name) orelse return null, .{});
}

pub fn hasValue(s: *const Saved, id: []const u8, name: []const u8) bool {
    const values = s.all.values.map.getPtr(id) orelse return false;
    return values.map.contains(name);
}

/// `id`'s position in `parent`, or last if the player never moved it.
pub fn place(s: *const Saved, parent: []const u8, id: []const u8) usize {
    const order = s.all.order.map.get(parent) orelse return std.math.maxInt(usize);
    for (order, 0..) |x, i| if (std.mem.eql(u8, x, id)) return i;
    return std.math.maxInt(usize);
}
