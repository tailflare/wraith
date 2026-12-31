//! Pictures of the game's textures, now or as a step ends, for as long as they're drawn here.

const std = @import("std");
const io = @import("shared_builtin").io;
const Shared = @import("../../Shared.zig");
const listing = @import("plugins_shared").Rows;
const names = @import("names.zig");
const units = @import("plugins_shared").units;
const Ui = @import("wraith_ui").Wraith.Ui;
const Vec2f = @import("wraith_math").Wraith.Math.Vec2f;
const W = @import("wraith").Wraith;

const Small = @This();

/// The longest side of one, in pixels. A step's are shown larger.
const side = 128;
const step_side = 256;

/// With more textures than this, their pictures start again.
const most = 4096;

/// A large one that hasn't been drawn for this long goes.
const unused_ns = 10 * std.time.ns_per_s;

shared: *Shared,

/// Of textures as the game has them.
textures: Pictures = .{},

/// Of what steps left, made again for each frame.
steps: Pictures = .{},

/// What `steps` are of.
frame: ?W.DrawnFrame = null,

/// By what they're of.
large: std.hash_map.Auto(u64, Large) = .empty,

/// A texture as a pass left it, and which copy has that.
pub const After = struct { pass: u32, handle: u64, copy: ?u32 };

pub const What = union(enum) {
    /// A texture as the game has it.
    now: *const W.SeenTexture,

    after: After,

    /// The same for steps that left a texture as it was.
    fn key(x: What) u64 {
        return switch (x) {
            .now => |t| names.keyOf(t),
            .after => |t| listing.keyOf(.{ t.handle, t.copy orelse std.math.maxInt(u32) }),
        };
    }
};

/// Pictures, and what they're of by the same keys.
const Pictures = struct {
    small: *Small = undefined,
    cache: W.PictureCache = .none,

    lock: std.Io.Mutex = .init,

    /// The pass isn't used for a texture as it is now.
    all: std.hash_map.Auto(u64, struct { handle: u64, pass: ?u32 }) = .empty,

    fn draw(p: *Pictures, d: Ui.Draw, all: Vec2f, what: What) void {
        const a = p.small.shared.a;
        if (p.all.count() > most) p.clear();
        if (p.cache.table == null) p.cache = p.small.shared.api.images().pictureCache(.init(p, load));
        if (p.cache.table == null) return;
        const key = what.key();
        {
            p.lock.lockUncancelable(io);
            defer p.lock.unlock(io);
            p.all.put(a, key, switch (what) {
                .now => |t| .{ .handle = t.handle, .pass = null },
                .after => |t| .{ .handle = t.handle, .pass = t.pass },
            }) catch return;
        }
        _ = p.cache.draw(d, key, .zero, all);
    }

    /// In a task.
    fn load(p: *Pictures, key: u64) Ui.Picture {
        const of = of: {
            p.lock.lockUncancelable(io);
            defer p.lock.unlock(io);
            break :of p.all.get(key) orelse return .none;
        };
        const pass = of.pass orelse return p.small.shared.api.graphics().preview(of.handle, side);
        return if (p.small.frame) |f| f.previewAfter(pass, of.handle, step_side) else .none;
    }

    /// Waits for one that's loading.
    fn clear(p: *Pictures) void {
        p.cache.drop();
        p.cache = .none;
        p.all.clearRetainingCapacity();
    }
};

/// At its full size, and live.
const Large = struct {
    view: W.TextureView,
    drawn_at: u64,
};

/// `s` can't move after.
pub fn start(s: *Small, shared: *Shared) void {
    s.* = .{ .shared = shared };
    s.textures.small = s;
    s.steps.small = s;
}

pub fn deinit(s: *Small) void {
    s.follow(null);
    s.textures.clear();
    for ([_]*Pictures{ &s.textures, &s.steps }) |p| p.all.deinit(s.shared.a);
    s.large.deinit(s.shared.a);
}

pub fn draw(s: *Small, d: Ui.Draw, all: Vec2f, what: What) void {
    d.rect(.zero, all, d.colors().well, 2, 0);
    (switch (what) {
        .now => &s.textures,
        .after => &s.steps,
    }).draw(d, all, what);
}

pub fn drawLarge(s: *Small, d: Ui.Draw, all: Vec2f, what: What) void {
    d.rect(.zero, all, d.colors().well, 2, 0);
    const now = units.nanos(s.shared.api);
    s.tidy(now);
    const entry = s.large.getOrPut(s.shared.a, what.key()) catch return;
    if (!entry.found_existing) entry.value_ptr.view = switch (what) {
        .now => |t| s.shared.api.graphics().view(t.handle, .{}),
        .after => |t| if (s.frame) |f| f.viewAfter(t.pass, t.handle) else .none,
    };
    entry.value_ptr.drawn_at = now;
    const view = entry.value_ptr.view;
    if (view.table == null) return;
    const info = view.info();
    const size: Vec2f = if (info) |i| .{ .x = @floatFromInt(i.size.width), .y = @floatFromInt(i.size.height) } else .{ .x = 1, .y = 1 };
    const drawn = size.scale(@min(all.x / size.x, all.y / size.y));
    // Drawing it is what asks for it
    view.draw(d, all.sub(drawn).scale(0.5), drawn, .{ .alpha = false, .isStretched = if (info) |i| i.data else false }, false);
}

/// What steps are of from here. Before the one it was is dropped.
pub fn follow(s: *Small, frame: ?W.DrawnFrame) void {
    s.steps.clear();
    var it = s.large.valueIterator();
    while (it.next()) |x| x.view.drop();
    s.large.clearRetainingCapacity();
    s.frame = frame;
}

/// Drops large ones that aren't drawn any more.
fn tidy(s: *Small, now: u64) void {
    while (true) {
        var it = s.large.iterator();
        const key = while (it.next()) |x| {
            if (now -| x.value_ptr.drawn_at > unused_ns) break x.key_ptr.*;
        } else return;
        s.large.fetchRemove(key).?.value.view.drop();
    }
}
