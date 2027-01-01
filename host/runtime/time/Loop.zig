//! Counts and times frames of the game or a tool, for `Wraith.Frames`.

const os = @import("lib_os");
const usage = @import("lib_usage");
const wraith = @import("wraith");
const Answers = @import("../game/Answers.zig");
const FrameStats = @import("../graphics/FrameStats.zig");
const W = wraith.Wraith;
const skry = wraith.skry;

const Loop = @This();

/// The top of its frames' timings.
node: *usage.timing.Node,

record: FrameStats = .{},

/// Counts its frames, if `record` doesn't.
counted: ?*const os.atomic.Value(u64) = null,

/// When the last frame was shown, in nanoseconds.
last: os.atomic.Value(u64) = .init(0),

messages: os.atomic.Value(u64) = .init(0),

/// Call as a frame is shown, on its thread.
pub fn shown(l: *Loop) void {
    const now = os.time.nanos();
    l.last.store(now, .monotonic);
    if (l.record.record(now)) |ns| l.node.tally.add(ns);
}

/// Any thread.
pub fn info(l: *Loop, messages: u64) W.FrameLoop {
    const of = l.node.record;
    return .{
        .timing = l.node.id,
        .owner = .from(of.owner),
        .title = .from(of.name),
        .frames = .from(l),
        .isDrawing = os.time.nanos() -| l.last.load(.monotonic) < 1_000_000_000,
        .messages = messages,
    };
}

/// Call when frames pause, so the gap doesn't count as one. Its own thread only.
pub fn pause(l: *Loop) void {
    l.record.last_ns = 0;
}

// `Wraith.Frames`

pub fn count(l: *Loop) u64 {
    return (l.counted orelse &l.record.count).load(.monotonic);
}

pub fn stats(l: *Loop) W.FrameStats {
    return l.record.get(os.time.nanos());
}

pub fn times(l: *Loop) skry.ConstSlice(f64) {
    const a = Answers.fresh() catch return .empty;
    return .from(l.record.recent(a) catch return .empty);
}

pub fn reset(l: *Loop) void {
    l.record.reset();
}

pub fn tune(l: *Loop, window: f64, hitch_factor: f64) void {
    l.record.tune(window, hitch_factor);
}
