//! Hooks on the game's own stack. `without` is what's lost if one fails, for the log.

const sdk = @import("root.zig");
const wraith = @import("wraith");
const W = wraith.Wraith;

pub const Options = struct {
    /// If false, off until `setEnabled`.
    enabled: bool = true,
};

/// Hooks `at` with `detour`, like `.init(x, spawned)` for `fn spawned(x: *Spawns, id: u32) void`. False if it fails.
pub fn add(comptime Fn: type, at: ?*const Fn, detour: wraith.skry.FnOf(Fn), into: *W.Detour(Fn), comptime without: []const u8, options: Options) bool {
    into.* = .{ .hook = .none, .original = undefined };
    sdk.api.hooks().add(Fn, at, detour, into, .{ .direct = true, .enabled = options.enabled, .without = .from(without) }) catch return false;
    return true;
}

/// Calls `callback` when the game reaches `at`, like `.init(x, reached)`.
pub fn mid(at: ?*const anyopaque, callback: Callback, comptime without: []const u8, options: Options) W.Hook {
    return sdk.api.hooks().mid(@ptrCast(@constCast(at)), callback, .{ .direct = true, .enabled = options.enabled, .without = .from(without) }) catch .none;
}

const Callback = @typeInfo(@TypeOf(W.Hooks.mid)).@"fn".param_types[2].?;

pub fn FnOf(comptime Found: type) type {
    return @typeInfo(@typeInfo(Found).optional.child).pointer.child;
}
