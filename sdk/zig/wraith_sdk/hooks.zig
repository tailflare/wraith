//! Hooks on the game's own stack, with what's lost without them for the log.

const sdk = @import("root.zig");
const W = @import("wraith").Wraith;

pub const Options = struct {
    /// Off until `setEnabled`.
    enabled: bool = true,
};

/// Hooks `at` with `detour`. False if it can't.
pub fn add(comptime Fn: type, at: ?*const Fn, comptime detour: *const Fn, into: *W.Detour(Fn), comptime without: []const u8, options: Options) bool {
    into.* = .{ .hook = .none, .original = undefined };
    sdk.api.hooks().add(Fn, at, .from(detour.*), into, .{ .direct = true, .enabled = options.enabled, .without = .from(without) }) catch return false;
    return true;
}

/// Calls `callback` as the game gets to `at`.
pub fn mid(at: ?*const anyopaque, comptime callback: *const fn (cpu: *W.Cpu) callconv(.c) void, comptime without: []const u8, options: Options) W.Hook {
    return sdk.api.hooks().mid(@ptrCast(@constCast(at)), .from(callback.*), .{ .direct = true, .enabled = options.enabled, .without = .from(without) }) catch .none;
}

/// What a `?*const fn` points at.
pub fn FnOf(comptime Found: type) type {
    return @typeInfo(@typeInfo(Found).optional.child).pointer.child;
}
