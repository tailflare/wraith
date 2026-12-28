//! Pictures of the game's textures, now or as a step ends, for as long as they're drawn here.

const std = @import("std");
const Shared = @import("../../Shared.zig");
const units = @import("../../units.zig");
const Ui = @import("wraith_ui").Wraith.Ui;
const Vec2f = @import("wraith_math").Wraith.Math.Vec2f;
const W = @import("wraith").Wraith;

const Small = @This();

/// The longest side of one, in pixels. A step's are shown larger.
const side = 128;
const step_side = 256;

/// More than this many, those not drawn for a while go.
const most = 256;
const unused_ns = 10 * std.time.ns_per_s;

shared: *Shared,

/// By their rows' keys.
all: std.hash_map.Auto(u64, *One) = .empty,

/// What steps are of, and which one it is.
frame: ?W.DrawnFrame = null,
turn: u32 = 0,

/// A texture as a pass left it, and which copy has that.
pub const After = struct { pass: u32, handle: u64, copy: ?u32 };

pub const What = union(enum) {
    /// A texture as the game has it.
    now: u64,

    after: After,

    fn isSame(x: What, y: What) bool {
        // Most steps leave most textures as they were
        if (x == .after and y == .after) return x.after.handle == y.after.handle and std.meta.eql(x.after.copy, y.after.copy);
        return std.meta.eql(x, y);
    }
};

pub const One = struct {
    of: *Small,
    what: What,
    picture: Ui.Picture = .none,

    /// In place of `picture`, for one that's drawn large, at its full size and live.
    view: W.TextureView = .none,

    is_large: bool = false,

    /// The frame's it was made for.
    turn: u32 = 0,

    drawn_at: u64 = 0,

    fn forget(x: *One) void {
        x.picture.drop();
        x.picture = .none;
        x.view.drop();
        x.view = .none;
    }

    pub fn draw(x: *One, d: Ui.Draw, all: Vec2f) void {
        const s = x.of;
        x.drawn_at = units.nanos(s.shared.api);
        // Another frame's step is another picture
        if (x.what == .after and x.turn != s.turn) x.forget();
        x.turn = s.turn;
        if (x.is_large) return x.drawLarge(d, all);
        if (x.picture.table == null) x.picture = switch (x.what) {
            .now => |handle| s.shared.api.graphics().preview(handle, side),
            .after => |t| if (s.frame) |f| f.previewAfter(t.pass, t.handle, step_side) else .none,
        };
        d.rect(.zero, all, d.colors().well, 2, 0);
        if (x.picture.table == null) return;
        const size = x.picture.size();
        if (size.x < 1 or size.y < 1) return;
        const drawn = size.scale(@min(all.x / size.x, all.y / size.y));
        d.picture(x.picture, all.sub(drawn).scale(0.5), drawn, 0xFFFFFFFF, false);
    }

    fn drawLarge(x: *One, d: Ui.Draw, all: Vec2f) void {
        const s = x.of;
        if (x.view.table == null) x.view = switch (x.what) {
            .now => |handle| s.shared.api.graphics().view(handle, .{}),
            .after => |t| if (s.frame) |f| f.viewAfter(t.pass, t.handle) else .none,
        };
        d.rect(.zero, all, d.colors().well, 2, 0);
        if (x.view.table == null) return;
        const info = x.view.info();
        const size: Vec2f = if (info) |i| .{ .x = @floatFromInt(i.size.width), .y = @floatFromInt(i.size.height) } else .{ .x = 1, .y = 1 };
        const drawn = size.scale(@min(all.x / size.x, all.y / size.y));
        // Drawing it is what asks for it
        x.view.draw(d, all.sub(drawn).scale(0.5), drawn, .{ .alpha = false, .isStretched = if (info) |i| i.data else false }, false);
    }
};

pub fn init(shared: *Shared) Small {
    return .{ .shared = shared };
}

pub fn deinit(s: *Small) void {
    var it = s.all.valueIterator();
    while (it.next()) |x| s.free(x.*);
    s.all.deinit(s.shared.a);
}

fn free(s: *Small, x: *One) void {
    x.forget();
    s.shared.a.destroy(x);
}

/// The one for `what`, whose row is `key`. Good until the panel's next built.
pub fn get(s: *Small, key: u64, what: *const W.SeenTexture) ?*One {
    return s.find(key, .{ .now = what.handle });
}

/// The one of what a pass leaves, whose `key` is the same in the next frame.
pub fn after(s: *Small, key: u64, what: After) ?*One {
    return s.find(key, .{ .after = what });
}

/// What `after` is of from here. Before the one it was is dropped.
pub fn follow(s: *Small, frame: ?W.DrawnFrame) void {
    s.frame = frame;
    s.turn +%= 1;
}

fn find(s: *Small, key: u64, what: What) ?*One {
    const entry = s.all.getOrPut(s.shared.a, key) catch return null;
    if (!entry.found_existing) {
        const x = s.shared.a.create(One) catch {
            _ = s.all.remove(key);
            return null;
        };
        x.* = .{ .of = s, .what = what, .drawn_at = units.nanos(s.shared.api) };
        entry.value_ptr.* = x;
        return x;
    }
    const x = entry.value_ptr.*;
    // Another texture's the same row's now
    if (!x.what.isSame(what)) x.forget();
    x.what = what;
    return x;
}

/// Frees those not seen lately, if there are many. As the panel's built, before `get`.
pub fn tidy(s: *Small) void {
    if (s.all.count() <= most) return;
    const now = units.nanos(s.shared.api);
    while (true) {
        var it = s.all.iterator();
        const key = while (it.next()) |e| {
            if (now -| e.value_ptr.*.drawn_at > unused_ns) break e.key_ptr.*;
        } else return;
        s.free(s.all.fetchRemove(key).?.value);
    }
}
