//! A `Live`'s textures for APIs without a shared lock. Each frame is only passed on once the GPU has finished copying it.

const root = @import("root.zig");
const Live = @import("Live.zig");

/// `T` is one texture, with `arrived`, whether the GPU has finished the last copy, and `deinit`.
pub fn Awaited(comptime T: type) type {
    return struct {
        const Self = @This();

        textures: [Live.most]T,

        /// The copy in progress to each.
        coming: [Live.most]?Live.Sent = @splat(null),

        given: Live.Given,

        /// The last one copied to, and the newest finished one.
        last: u8 = 0,
        newest: ?u8 = null,

        /// Nothing's been asked of the last copy yet, which can't be done so soon.
        fresh: bool = false,

        /// `with.texture(handle)` makes each, and sets what others open it by.
        pub fn init(with: anytype) root.Error!Self {
            var s: Self = .{ .textures = undefined, .given = .init() };
            var n: usize = 0;
            errdefer for (s.textures[0..n]) |t| t.deinit();
            while (n < Live.most) : (n += 1) s.textures[n] = try with.texture(&s.given.handles[n]);
            return s;
        }

        pub fn deinit(s: *Self) void {
            for (s.textures) |t| t.deinit();
        }

        /// Takes one to copy to, then call `sent`. Null if each is the newest, still being copied, or being read.
        pub fn take(s: *Self, reading: [Live.most]bool) ?*T {
            for (1..Live.most + 1) |i| {
                const p: u8 = @intCast((s.last + i) % Live.most);
                if (s.newest == p or s.coming[p] != null or reading[p]) continue;
                s.last = p;
                return &s.textures[p];
            }
            return null;
        }

        pub fn sent(s: *Self, what: Live.Sent) void {
            s.coming[s.last] = what;
            s.fresh = true;
        }

        /// The newest that can be read, once.
        pub fn arrived(s: *Self) root.Error!?Live.Arrived {
            if (s.fresh) {
                s.fresh = false;
                return null;
            }
            var out: ?Live.Arrived = null;
            for (&s.textures, &s.coming, 0..) |*t, *c, i| {
                const what = c.* orelse continue;
                if (!try t.arrived()) continue;
                c.* = null;
                if (out == null or out.?.sent.number < what.number) out = .{ .place = @intCast(i), .sent = what };
            }
            if (out) |o| s.newest = o.place;
            return out;
        }
    };
}
