//! Small pictures of the game's textures, each read as it comes into view, one a frame at most.

const std = @import("std");
const rt = @import("skry_rt_zig");
const Shared = @import("../../Shared.zig");
const units = @import("../../units.zig");
const Ui = @import("wraith_ui").Wraith.Ui;
const Vec2f = @import("wraith_math").Wraith.Math.Vec2f;
const W = @import("wraith").Wraith;

const Small = @This();

const io = @import("shared_builtin").io;

/// The longest side of one, in pixels.
const side = 64;

/// How long one that changes is good for.
const lasts_ns = 5 * std.time.ns_per_s;

/// More than this many, those not drawn for a while go.
const most = 256;
const unused_ns = 10 * std.time.ns_per_s;

/// A read of a frame's that never comes is given up.
const within: std.Io.Timeout = .{ .duration = .{ .raw = .fromMilliseconds(2000), .clock = .awake } };

shared: *Shared,
group: W.TaskGroup,

/// Over everything below, but which there are.
lock: std.Io.Mutex = .init,
asked: std.ArrayList(*One) = .empty,
working: bool = false,

/// By their rows' keys. Only the tool's thread adds or frees one.
all: std.hash_map.Auto(u64, *One) = .empty,

pub const One = struct {
    of: *Small,
    what: W.SeenTexture,
    picture: Ui.Picture = .none,
    state: enum { new, asked, there, failed } = .new,

    /// As it was when it was last read.
    writes: u32 = 0,
    read_at: u64 = 0,
    drawn_at: u64 = 0,

    /// Reads it again if the game's changed it since.
    fn isDue(x: *const One, now: u64) bool {
        return switch (x.state) {
            .new => true,
            .asked, .failed => false,
            .there => (x.what.target or x.what.writes != x.writes) and now -| x.read_at >= lasts_ns,
        };
    }

    pub fn draw(x: *One, d: Ui.Draw, all: Vec2f) void {
        const s = x.of;
        s.lock.lockUncancelable(io);
        defer s.lock.unlock(io);
        const now = units.nanos(s.shared.api);
        x.drawn_at = now;
        if (x.isDue(now)) s.ask(x);
        d.rect(.zero, all, 0x202020FF, 2, 0);
        if (x.picture.table == null) return;
        const size = x.picture.size();
        if (size.x < 1 or size.y < 1) return;
        const drawn = size.scale(@min(all.x / size.x, all.y / size.y));
        d.picture(x.picture, all.sub(drawn).scale(0.5), drawn, 0xFFFFFFFF, false);
    }
};

pub fn init(shared: *Shared) Small {
    return .{ .shared = shared, .group = shared.api.tasks().group() };
}

pub fn deinit(s: *Small) void {
    // Waits for the one it's reading
    s.group.drop();
    var it = s.all.valueIterator();
    while (it.next()) |x| s.free(x.*);
    s.all.deinit(s.shared.a);
    s.asked.deinit(s.shared.a);
}

fn free(s: *Small, x: *One) void {
    x.picture.drop();
    s.shared.a.destroy(x);
}

/// Whether the game's API gives them. The others need to be told how each is laid out.
pub fn works(api: ?W.GraphicsApi) bool {
    return switch (api orelse return false) {
        .d3d8, .d3d9, .d3d10, .d3d11, .opengl => true,
        else => false,
    };
}

/// The one for `what`, whose row is `key`. Good until the panel's next built.
pub fn get(s: *Small, key: u64, what: *const W.SeenTexture) ?*One {
    const entry = s.all.getOrPut(s.shared.a, key) catch return null;
    if (!entry.found_existing) {
        const x = s.shared.a.create(One) catch {
            _ = s.all.remove(key);
            return null;
        };
        x.* = .{ .of = s, .what = what.*, .drawn_at = units.nanos(s.shared.api) };
        entry.value_ptr.* = x;
        return x;
    }
    const x = entry.value_ptr.*;
    s.lock.lockUncancelable(io);
    defer s.lock.unlock(io);
    x.what = what.*;
    return x;
}

/// Frees those not seen lately, if there are many. As the panel's built, before `get`.
pub fn tidy(s: *Small) void {
    if (s.all.count() <= most) return;
    const now = units.nanos(s.shared.api);
    s.lock.lockUncancelable(io);
    defer s.lock.unlock(io);
    while (true) {
        var it = s.all.iterator();
        const key = while (it.next()) |e| {
            const x = e.value_ptr.*;
            if (x.state != .asked and now -| x.drawn_at > unused_ns) break e.key_ptr.*;
        } else return;
        s.free(s.all.fetchRemove(key).?.value);
    }
}

/// Under `lock`.
fn ask(s: *Small, x: *One) void {
    if (s.group.table == null) return;
    s.asked.append(s.shared.a, x) catch return;
    x.state = .asked;
    if (!s.working) s.working = s.group.start(.init(s, work));
}

// In its task

fn work(s: *Small) void {
    s.shared.api.tasks().blocking(.init(s, run));
}

fn run(s: *Small) void {
    while (s.next()) |x| {
        const what = what: {
            s.lock.lockUncancelable(io);
            defer s.lock.unlock(io);
            break :what x.what;
        };
        const made = s.read(&what);
        s.lock.lockUncancelable(io);
        defer s.lock.unlock(io);
        x.read_at = units.nanos(s.shared.api);
        x.writes = what.writes;
        const picture = made catch {
            // The last one's still right enough
            x.state = if (x.picture.table != null) .there else .failed;
            continue;
        };
        x.picture.drop();
        x.picture = picture;
        x.state = .there;
    }
}

/// The last asked for, as that's likely still in view.
fn next(s: *Small) ?*One {
    s.lock.lockUncancelable(io);
    defer s.lock.unlock(io);
    const now = units.nanos(s.shared.api);
    while (s.asked.pop()) |x| {
        // Scrolled past
        if (now -| x.drawn_at < std.time.ns_per_s) return x;
        x.state = if (x.picture.table != null) .there else .new;
    }
    s.working = false;
    return null;
}

fn read(s: *Small, what: *const W.SeenTexture) !Ui.Picture {
    const image = try rt.awaitFor(io, s.shared.api.graphics().read(.{ .handle = what.handle, .seen = true, .largest = side }), within);
    defer image.drop();
    const size = image.info().size;
    const longest = @max(size.width, size.height);
    // One with no smaller levels
    const small = if (longest > side * 2) try image.resized(.{ .width = @max(size.width * side / longest, 1), .height = @max(size.height * side / longest, 1) }) else W.Image.none;
    defer small.drop();
    // What's in alpha is often something else
    const solid = try (if (small.table != null) small else image).edited(.{ .alpha = false });
    defer solid.drop();
    return solid.picture();
}
