//! Picks which surface a path reports, and reports it.

const std = @import("std");
const os = @import("lib_os");
const window = @import("lib_window");
const StringPool = @import("lib_memory").StringPool;
const gfx = @import("root.zig");

const log = std.log.scoped(.gfx);

/// How often the display's SDR white is read again, as the window can move and the setting change.
const white_ns = 2 * std.time.ns_per_s;

/// Tracks which swap chain is the game's.
/// `Source` has `Key`, `noun`, `windowOf`, `attach` (holds references), `measure` (each frame), `describe` (once) and `release`.
pub fn Tracker(comptime Source: type) type {
    const Key = Source.Key;
    return struct {
        const Self = @This();

        listener: gfx.Listener,
        source: Source,

        /// Text for frames, which lasts as long as the path.
        names: StringPool,

        frame: ?gfx.Frame = null,

        /// What `frame`'s of.
        key: Key = undefined,

        /// The last there was no attaching to, so it isn't tried every frame.
        refused: ?Key = null,

        /// Hooks run right away, but nothing is reported until this is set.
        enabled: os.atomic.Value(bool) = .init(false),

        /// When SDR white was last read, and for which color space.
        white_at: u64 = 0,

        white_for: gfx.ColorSpace = .srgb,

        pub fn enable(t: *Self) void {
            t.enabled.store(true, .release);
        }

        /// True if it was reported, so the caller has to call `shown` after. Others can present meanwhile.
        pub fn present(t: *Self, key: Key) bool {
            if (!t.enabled.load(.acquire)) return false;
            if (t.listener.presented) |p| p(t.listener.ctx);
            const f = t.track(key) orelse return false;
            t.measure(key, f);
            if (t.listener.resources) |r| r.endFrame();
            // What's drawn on it isn't the game's
            _ = gfx.Resources.ours.enter();
            defer _ = gfx.Resources.ours.leave();
            t.listener.frame(t.listener.ctx, f);
            return true;
        }

        /// Once what `present` reported has gone out.
        pub fn shown(t: *Self) void {
            _ = gfx.Resources.ours.enter();
            defer _ = gfx.Resources.ours.leave();
            t.listener.shown(t.listener.ctx, &(t.frame orelse return));
        }

        /// Its buffers are about to be resized or reset.
        pub fn resize(t: *Self, key: Key) void {
            if (t.current(key)) |f| t.listener.resize(t.listener.ctx, f);
        }

        /// The frame for `key`, if it's the reported one.
        pub fn current(t: *Self, key: Key) ?*gfx.Frame {
            const f = &(t.frame orelse return null);
            return if (t.key == key) f else null;
        }

        /// Frees it without calling `detach`.
        pub fn deinit(t: *Self) void {
            if (t.frame) |*f| Source.release(f);
            t.frame = null;
            t.names.deinit();
        }

        /// Call when `key` is destroyed. Sends `detach` if it was reported, so the next one to present takes over.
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

        fn measure(t: *Self, key: Key, f: *gfx.Frame) void {
            t.source.measure(key, f);
            f.dpiScale = window.dpiScale(gfx.windowOf(f));
            const now = os.time.nanos();
            if (t.white_at != 0 and t.white_for == f.colorSpace and now -| t.white_at < white_ns) return;
            f.sdrWhite = window.display.of(gfx.windowOf(f)).sdr_white;
            t.white_at = now;
            t.white_for = f.colorSpace;
        }

        fn track(t: *Self, key: Key) ?*gfx.Frame {
            if (t.current(key)) |f| return f;
            const w = t.source.windowOf(key);
            if (w) |x| if (gfx.our_windows.contains(x)) return null;
            if (t.frame) |*f| {
                // Only followed if it took over from ours on the same window
                if (w != gfx.windowOf(f)) return null;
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
            _ = gfx.Resources.ours.enter();
            defer _ = gfx.Resources.ours.leave();
            t.listener.attach(t.listener.ctx, f);
            return f;
        }
    };
}
