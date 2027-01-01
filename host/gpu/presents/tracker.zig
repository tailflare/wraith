//! Picks which surface a path reports, and reports it.

const std = @import("std");
const os = @import("lib_os");
const window = @import("lib_window");
const StringPool = @import("lib_memory").StringPool;
const root = @import("../root.zig");
const presents = @import("root.zig");

const log = std.log.scoped(.presents);

/// How often to read the display's SDR white again, as the window or setting can change.
const white_ns = 2 * std.time.ns_per_s;

/// Tracks which swap chain is the game's.
/// `Source` has `Key`, `noun`, `windowOf`, `attach` (takes references), `measure` (each frame), `describe` (once) and `release`.
pub fn Tracker(comptime Source: type) type {
    const Key = Source.Key;
    return struct {
        const Self = @This();

        listener: presents.Listener,
        source: Source,

        /// Strings for frames, valid as long as the path.
        names: StringPool,

        frame: ?presents.Frame = null,

        key: Key = undefined,

        /// The last surface we couldn't attach to, so it isn't tried every frame.
        refused: ?Key = null,

        /// Hooks run right away, but nothing is reported until this is set.
        enabled: os.atomic.Value(bool) = .init(false),

        white_at: u64 = 0,

        white_for: presents.ColorSpace = .srgb,

        pub fn enable(t: *Self) void {
            t.enabled.store(true, .release);
        }

        /// True if it was reported, and then the caller must call `shown`. Others can present in between.
        pub fn present(t: *Self, key: Key) bool {
            if (!t.enabled.load(.acquire)) return false;
            if (t.listener.presented) |p| p(t.listener.ctx);
            const f = t.track(key) orelse return false;
            t.measure(key, f);
            // So what's drawn on it isn't taken for the game's
            _ = root.ours.enter();
            defer _ = root.ours.leave();
            t.listener.frame(t.listener.ctx, f);
            return true;
        }

        /// Call once a frame `present` reported has been shown.
        pub fn shown(t: *Self) void {
            _ = root.ours.enter();
            defer _ = root.ours.leave();
            t.listener.shown(t.listener.ctx, &(t.frame orelse return));
        }

        /// Call before its buffers are resized or reset.
        pub fn resize(t: *Self, key: Key) void {
            if (t.current(key)) |f| t.listener.resize(t.listener.ctx, f);
        }

        /// Null if `key` isn't the one being reported.
        pub fn current(t: *Self, key: Key) ?*presents.Frame {
            const f = &(t.frame orelse return null);
            return if (t.key == key) f else null;
        }

        /// Frees it without calling `detach`.
        pub fn deinit(t: *Self) void {
            if (t.frame) |*f| Source.release(f);
            t.frame = null;
            t.names.deinit();
        }

        /// Call when `key` is destroyed. Calls `detach` if it was reported, so the next to present takes over.
        pub fn remove(t: *Self, key: Key) void {
            if (t.refused == key) t.refused = null;
            if (t.current(key) != null) t.detach();
        }

        fn detach(t: *Self) void {
            const f = &(t.frame orelse return);
            t.listener.detach(t.listener.ctx, f);
            Source.release(f);
            t.frame = null;
        }

        fn measure(t: *Self, key: Key, f: *presents.Frame) void {
            t.source.measure(key, f);
            f.dpiScale = window.dpiScale(presents.windowOf(f));
            const now = os.time.nanos();
            if (t.white_at != 0 and t.white_for == f.colorSpace and now -| t.white_at < white_ns) return;
            f.sdrWhite = window.display.of(presents.windowOf(f)).sdr_white;
            t.white_at = now;
            t.white_for = f.colorSpace;
        }

        fn track(t: *Self, key: Key) ?*presents.Frame {
            if (t.current(key)) |f| return f;
            const w = t.source.windowOf(key);
            if (w) |x| if (presents.our_windows.contains(x)) return null;
            if (t.frame) |*f| {
                // Only switch to it if it's on the same window
                if (w != presents.windowOf(f)) return null;
                t.detach();
            }

            if (t.refused == key) return null;
            t.frame = t.source.attach(key) catch |err| {
                if (err == error.NotReady) return null;
                log.err("can't attach to " ++ Source.noun ++ " 0x{x}: {t}", .{ @intFromPtr(key), err });
                t.refused = key;
                return null;
            };
            t.key = key;
            t.refused = null;
            t.white_at = 0;
            const f = &t.frame.?;
            t.source.describe(key, f, &t.names) catch |err| log.warn("can't tell what it draws with: {t}", .{err});
            t.measure(key, f);
            log.info("attached to {t} " ++ Source.noun ++ " 0x{x}, window 0x{x}", .{ f.device.tag, @intFromPtr(key), f.window });
            _ = root.ours.enter();
            defer _ = root.ours.leave();
            t.listener.attach(t.listener.ctx, f);
            return f;
        }
    };
}
