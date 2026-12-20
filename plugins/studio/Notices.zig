//! Says over the picture what this game can't do, until each is closed.

const atomic = @import("lib_atomic");
const wraith = @import("wraith");
const Studio = @import("wraith_studio").Wraith.Studio;
const Ui = @import("wraith_ui").Wraith.Ui;
const W = wraith.Wraith;

const Notices = @This();

api: W.Api,

/// Read on the window's thread.
closed: Studio.ClosedNotices = .{},

/// A bit for each of `lines` that's shown, from `follow`.
now: atomic.Value(u8) = .init(0),

/// Each field of `ClosedNotices`, by whether it's lacking.
const lines = .{
    .{ "camera", lacksCamera, "Camera isn't supported" },
    .{ "posing", unapplied(W.SkeletonOverride), "Posing isn't supported" },
    .{ "blendShapes", unapplied(W.BlendShapesOverride), "Blend shapes aren't supported" },
    .{ "speed", unapplied(W.Speed), "Speed isn't supported" },
};

fn unapplied(comptime T: type) fn (W.Scene) bool {
    return struct {
        fn lacks(scene: W.Scene) bool {
            return scene.components(T).applied() == .no;
        }
    }.lacks;
}

/// The game has a camera that can't be moved.
fn lacksCamera(scene: W.Scene) bool {
    const v = scene.view();
    if (v.table == null) return false;
    defer v.drop();
    const active = scene.components(W.ActiveCamera).read(v, W.game_entity) orelse return false;
    return !scene.components(W.Transform).canSet(active.camera);
}

/// Call as the settings change.
pub fn read(n: *Notices) void {
    n.closed = n.api.settings().of(Studio.ClosedNotices).get();
}

/// Whether what's shown changed. On the window's thread.
pub fn follow(n: *Notices) bool {
    const scene = n.api.scene();
    var now: u8 = 0;
    inline for (lines, 0..) |l, i| if (!@field(n.closed, l[0]) and l[1](scene)) {
        now |= 1 << i;
    };
    return n.now.swap(now, .acq_rel) != now;
}

pub fn isAnyClosed(n: *const Notices) bool {
    const closed = n.api.settings().of(Studio.ClosedNotices).get();
    inline for (lines) |l| if (@field(closed, l[0])) return true;
    return false;
}

pub fn build(n: *Notices, ui: Ui.View) void {
    const now = n.now.load(.acquire);
    if (now == 0) return;
    const card = ui.with(.{ .key = .from("notices"), .spacing = 2 }).card();
    inline for (lines, 0..) |l, i| if (now & (1 << i) != 0) {
        const row = card.with(.{ .key = .from(l[0]), .spacing = 4 }).row();
        row.with(.{ .tone = .warning, .size = .small }).text(.from(l[2]));
        row.with(.{ .size = .small, .tone = .quiet, .icon = .from("x"), .tip = .from("Hide in this game") }).button(.empty, .init(n, closes(l[0])));
    };
}

fn closes(comptime field: []const u8) fn (*Notices) void {
    return struct {
        fn close(n: *Notices) void {
            var now = n.api.settings().of(Studio.ClosedNotices).get();
            @field(now, field) = true;
            n.api.settings().of(Studio.ClosedNotices).set(now);
        }
    }.close;
}

pub fn showAll(n: *Notices) void {
    n.api.settings().of(Studio.ClosedNotices).set(.{});
}
