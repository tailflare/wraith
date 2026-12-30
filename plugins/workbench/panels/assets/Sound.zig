//! Shows an asset's sound: its waveform with a playhead to drag, and controls to play and export it. One with layers has a wave and a volume for each.

const std = @import("std");
const lib_view = @import("lib_view");
const disk = @import("../../disk.zig");
const ids = @import("ids.zig");
const units = @import("../../units.zig");
const Code = @import("../../places/Code.zig");
const Facts = @import("../../places/Facts.zig");
const Ghost = @import("../../Ghost.zig");
const Shared = @import("../../Shared.zig");
const Text = lib_view.Text;
const Ui = @import("wraith_ui").Wraith.Ui;
const Vec2f = @import("wraith_math").Wraith.Math.Vec2f;
const wraith = @import("wraith");
const W = wraith.Wraith;
const Skry = wraith.Skry;
const skry = wraith.skry;
const fixed = lib_view.keys.fixed;
const press = lib_view.handlers.press;

const Sound = @This();

const io = @import("shared_builtin").io;
const status_h = 22;

/// How many frames are read at a time.
const part = 32 << 10;

/// How far the arrow keys go, in seconds.
const step = 5;

shared: *Shared,
group: W.TaskGroup,

/// The file name to export, without its ending.
name: Text = .{},

/// The frame it's at, or starts from.
at: u64 = 0,

/// Where the playhead's being dragged.
dragged: ?u64 = null,

/// As the player chose for it.
loops: ?bool = null,

/// Over what the tasks and the panel both have.
lock: std.Io.Mutex = .init,

/// What's to be shown, and what was last tried.
asked: ?File = null,
tried: ?File = null,
working: bool = false,

/// Null until it's open.
info: ?W.SoundInfo = null,

/// That one's, which its own goes before.
codec: Text = .{},

layers: []Layer = &.{},

/// How loud each of `layers` is, 0 if it's off.
heard: []f32 = &.{},

/// Why it can't be read or played, or empty.
problem: Text = .{},

exporting: ?Export = null,

/// How the last export went, and where that is if it did.
told: Text = .{},
saved: Text = .{},

pub const File = struct {
    number: u32,

    /// For one of several in it, from `Assets.items`.
    item: u64,

    /// How many times it's been shown.
    turn: u32,
};

const Export = struct {
    as: enum { wav, original },
    of: File,

    /// Owned.
    volumes: []const f32,
};

/// One of the recordings the game mixes.
const Layer = struct {
    /// The game starts with only the first.
    on: bool,

    volume: f32 = 1,
    wave: Wave = .{},
};

/// The loudest and quietest of each part of a sound.
const Wave = struct {
    parts: []Peak = &.{},

    const Peak = struct { least: f32 = 0, most: f32 = 0 };

    const most_parts = 4096;

    /// Silent until it's added to.
    fn start(w: *Wave, a: std.mem.Allocator, length: u64) !void {
        const n: usize = @intCast(@min(length, most_parts));
        if (w.parts.len != n) {
            const parts = try a.alloc(Peak, n);
            a.free(w.parts);
            w.parts = parts;
        }
        @memset(w.parts, .{});
    }

    fn deinit(w: *Wave, a: std.mem.Allocator) void {
        a.free(w.parts);
    }

    /// From frame `at` of `length`, the `wide` channels from `first` of each.
    fn add(w: *Wave, at: u64, length: u64, samples: []align(1) const f32, channels: usize, first: usize, wide: usize) void {
        for (0..samples.len / channels) |i| {
            const to = &w.parts[@intCast(@min((at + i) * w.parts.len / length, w.parts.len - 1))];
            for (samples[i * channels + first ..][0..wide]) |x| {
                to.least = @min(to.least, x);
                to.most = @max(to.most, x);
            }
        }
    }

    /// Of column `x` of `wide`.
    fn column(w: *const Wave, x: usize, wide: usize) Peak {
        const from = x * w.parts.len / wide;
        const to = @max((x + 1) * w.parts.len / wide, from + 1);
        var out: Peak = .{};
        for (w.parts[from..to]) |p| out = .{ .least = @min(out.least, p.least), .most = @max(out.most, p.most) };
        return .{ .least = @max(out.least, -1), .most = @min(out.most, 1) };
    }
};

pub fn init(shared: *Shared) Sound {
    return .{ .shared = shared, .group = shared.api.tasks().group() };
}

pub fn deinit(s: *Sound) void {
    s.clear();
    // Waits for what's running
    s.group.drop();
    s.freeLayers();
    inline for (.{ &s.name, &s.codec, &s.problem, &s.told, &s.saved }) |text| text.deinit();
}

fn freeLayers(s: *Sound) void {
    const a = s.shared.a;
    for (s.layers) |*l| l.wave.deinit(a);
    a.free(s.layers);
    a.free(s.heard);
    s.layers = &.{};
    s.heard = &.{};
}

/// Silent waves for each. Under `lock`.
fn makeLayers(s: *Sound, count: u32, length: u64) !void {
    s.freeLayers();
    errdefer s.freeLayers();
    const a = s.shared.a;
    s.heard = try a.alloc(f32, count);
    s.layers = try a.alloc(Layer, count);
    for (s.layers, s.heard, 0..) |*l, *heard, i| {
        l.* = .{ .on = i == 0 };
        heard.* = if (l.on) 1 else 0;
    }
    for (s.layers) |*l| try l.wave.start(a, length);
}

/// How loud each layer's to be. Valid until another's shown.
pub fn volumes(s: *const Sound) []const f32 {
    return s.heard;
}

/// Shows nothing, and stops it.
pub fn clear(s: *Sound) void {
    s.shared.player.drop(s);
    s.at = 0;
    s.dragged = null;
    s.loops = null;
    s.lock.lockUncancelable(io);
    defer s.lock.unlock(io);
    s.asked = null;
    s.info = null;
    inline for (.{ &s.codec, &s.problem, &s.told, &s.saved }) |text| text.clear();
}

pub fn show(s: *Sound, number: u32, item: u64, name: []const u8) void {
    s.clear();
    s.name.set(s.shared.a, name) catch s.name.clear();
    s.lock.lockUncancelable(io);
    defer s.lock.unlock(io);
    s.asked = .{ .number = number, .item = item, .turn = if (s.tried) |x| x.turn +% 1 else 0 };
    if (!s.working and s.group.table != null) s.working = s.group.start(.init(s, work));
}

/// What `item` of an asset is exported as, in `a`. Empty for a sound alone.
pub fn nameOf(a: std.mem.Allocator, all: []const W.AssetId, item: []const u8) []const u8 {
    const stem = std.fs.path.stem(ids.nameOf(a, all));
    return if (item.len > 0) units.say(a, "{s}_{s}", .{ stem, item }) else stem;
}

/// Null while there's none.
pub fn file(s: *Sound) ?File {
    s.lock.lockUncancelable(io);
    defer s.lock.unlock(io);
    return s.asked;
}

/// By the player's choice, or if the game repeats part of it.
pub fn isLooping(s: *Sound) bool {
    if (s.loops) |on| return on;
    const info = s.infoNow() orelse return false;
    return info.loop.get() != null;
}

fn infoNow(s: *Sound) ?W.SoundInfo {
    s.lock.lockUncancelable(io);
    defer s.lock.unlock(io);
    return s.info;
}

/// It couldn't be played.
pub fn failed(s: *Sound, why: []const u8) void {
    s.lock.lockUncancelable(io);
    defer s.lock.unlock(io);
    s.problem.set(s.shared.a, why) catch {};
}

// In its task

fn work(s: *Sound) void {
    while (true) {
        const want = want: {
            s.lock.lockUncancelable(io);
            defer s.lock.unlock(io);
            if (s.asked == null or std.meta.eql(s.asked, s.tried)) {
                s.working = false;
                return;
            }
            s.tried = s.asked;
            break :want s.asked.?;
        };
        s.read(want) catch |err| {
            const why = s.shared.why(err);
            s.lock.lockUncancelable(io);
            defer s.lock.unlock(io);
            if (std.meta.eql(s.asked, @as(?File, want))) s.problem.set(s.shared.a, why) catch {};
        };
    }
}

/// All of it, unless another's asked for.
fn read(s: *Sound, want: File) !void {
    const sound = try s.shared.api.assets().sound(want.number, want.item);
    defer sound.drop();
    const info = sound.info();
    if (info.channels == 0 or info.rate == 0 or info.layers == 0 or info.channels < info.layers) return error.Unsupported;
    {
        s.lock.lockUncancelable(io);
        defer s.lock.unlock(io);
        if (!std.meta.eql(s.asked, @as(?File, want))) return;
        try s.makeLayers(info.layers, info.length);
        try s.codec.set(s.shared.a, info.codec.slice());
        s.info = info;
    }
    const wide = info.channels / info.layers;
    var at: u64 = 0;
    while (at < info.length) {
        const blob = try sound.read(at, part);
        defer blob.owner.drop();
        const all = blob.bytes.slice();
        const samples = std.mem.bytesAsSlice(f32, all[0 .. all.len - all.len % @sizeOf(f32)]);
        const frames = samples.len / info.channels;
        if (frames == 0) return;
        s.lock.lockUncancelable(io);
        defer s.lock.unlock(io);
        if (!std.meta.eql(s.asked, @as(?File, want))) return;
        for (s.layers, 0..) |*l, i| l.wave.add(at, info.length, samples, info.channels, i * wide, wide);
        at += frames;
    }
}

// Building

/// Its controls go after the ones in `tools`.
pub fn build(s: *Sound, a: std.mem.Allocator, ui: Ui.View, tools: Ui.View) !void {
    const player = &s.shared.player;
    if (player.position(s)) |at| s.at = at;
    const info = s.infoNow();
    const is_playing = player.isPlaying(s);
    tools.with(.{ .key = .from("play"), .size = .small, .enabled = info != null, .icon = .from(if (is_playing) "pause" else "play"), .tip = .from(if (is_playing) "Pause" else "Play") }).button("", .init(s, toggle));
    if (info) |x| tools.with(.{ .key = .from("at"), .width = 90, .tip = .from("Position in seconds") }).number("", secondsOf(s.at, x.rate), .{ .min = 0, .max = secondsOf(x.length, x.rate), .speed = 0.05, .unit = .from("s") }, .init(s, setSeconds));
    const loops = s.isLooping();
    tools.with(.{ .key = .from("loops"), .size = .small, .enabled = info != null, .icon = .from("repeat"), .on = loops, .tip = .from(if (info != null and info.?.loop.get() != null) "Loop the marked part" else "Loop") }).button("", .init(s, toggleLoops));
    const now = player.saved();
    tools.with(.{ .key = .from("volume"), .width = 190 }).slider("Volume", @round(@as(f64, now.volume) * 100), .{ .min = 0, .max = loudest * 100, .step = 1, .unit = .from("%") }, .init(player, setVolume));
    tools.with(.{ .key = .from("mutes"), .size = .small, .tip = .from("Mutes the game while this plays") }).toggle("Mute the game", now.mutesGame, .init(player, @TypeOf(player.*).setMutesGame));

    s.lock.lockUncancelable(io);
    defer s.lock.unlock(io);
    const menu = tools.with(.{ .key = .from("export"), .size = .small, .enabled = s.asked != null and s.exporting == null }).menu("Export");
    const is_mixed = info != null and s.layers.len > 1;
    menu.with(.{ .key = .from("wav"), .enabled = info != null, .tip = .from(if (is_mixed) "16-bit, with each layer as loud as it is here" else "16-bit") }).command(if (is_mixed) "Mix as WAV..." else "WAV...", &.{}, try press(a, exportAs, .{ s, .wav }));
    menu.with(.{ .tip = .from("As the game has it, unchanged") }).command("Original...", &.{}, try press(a, exportAs, .{ s, .original }));

    if (info != null and s.layers.len > 1) {
        const row = ui.with(.{ .key = .from("layers"), .padding = 5, .spacing = 14 }).flow();
        for (s.layers, 0..) |*l, i| {
            const one = row.with(.{ .key = .from(std.mem.asBytes(&i)), .spacing = 6 }).row();
            one.with(.{ .key = .from("on"), .size = .small, .tip = .from("Play this layer") }).toggle(units.say(a, "Layer {d}", .{i + 1}), l.on, try lib_view.handlers.toggled(a, setOn, .{ s, i }));
            one.with(.{ .key = .from("volume"), .width = 130, .enabled = l.on }).slider("", @round(@as(f64, l.volume) * 100), .{ .min = 0, .max = 100, .step = 1, .unit = .from("%") }, try lib_view.handlers.slid(a, setLayerVolume, .{ s, i }));
        }
    }
    if (s.problem.get().len > 0) {
        const row = ui.with(.{ .key = .from("problem"), .padding = 4 }).row();
        row.with(.{ .tone = .danger, .grow = 1 }).text(try a.dupe(u8, s.problem.get()));
    }
    if (s.told.get().len > 0) {
        const row = ui.with(.{ .key = .from("told"), .padding = 4, .spacing = 8 }).row();
        row.with(.{ .tone = .soft, .grow = 1, .cut = true }).text(try a.dupe(u8, s.told.get()));
        if (s.saved.get().len > 0) row.with(.{ .size = .small }).button("Show", .init(s, showSaved));
        row.with(.{ .size = .small, .icon = .from("x"), .tone = .quiet }).button("", .init(s, hideTold));
    }
}

/// Allocates in `a`, until it's drawn.
pub fn draw(s: *Sound, a: std.mem.Allocator, d: Ui.Draw, all: Vec2f) void {
    const colors = d.colors();
    const room: Vec2f = .{ .x = all.x, .y = all.y - status_h };
    if (room.x < 8 or room.y < 8) return;
    const info = s.infoNow() orelse {
        s.lock.lockUncancelable(io);
        defer s.lock.unlock(io);
        // Its problem's above it
        if (s.problem.get().len == 0) Ghost.draw(d, all, units.say(a, "Opening {s}", .{s.name.get()}));
        return;
    };
    if (info.length == 0) {
        _ = d.text(.{ .x = 8, .y = 8 }, "Empty.", .{ .color = colors.dim });
        return;
    }
    if (d.pressed(fixed("Space").slice())) s.toggle();
    if (d.pressed(fixed("Left").slice())) s.seek(s.at -| step * @as(u64, info.rate));
    if (d.pressed(fixed("Right").slice())) s.seek(s.at + step * @as(u64, info.rate));
    if (d.pressed(fixed("Home").slice())) s.seek(0);

    if (s.shared.player.position(s)) |at| s.at = at;
    const area = d.area(1, .zero, room);
    if (area.held) {
        s.dragged = frameAt(area.at.x, room.x, info.length);
    } else if (s.dragged) |to| {
        s.dragged = null;
        s.seek(to);
    }
    const at = @min(s.dragged orelse s.at, info.length);
    const playhead = placeOf(at, info.length, room.x);

    d.rect(.zero, room, colors.well, 0, 0);
    if (info.loop.get()) |loop| {
        const from = placeOf(loop.start, info.length, room.x);
        const to = placeOf(loop.end, info.length, room.x);
        const color = if (s.isLooping()) colors.third else colors.mute;
        d.rect(.{ .x = from, .y = 0 }, .{ .x = to - from, .y = room.y }, Code.faded(color, 0.12), 0, 0);
        for ([_]f32{ @max(from, 1), @min(to, room.x - 1) }) |x| d.line(.{ .x = x, .y = 0 }, .{ .x = x, .y = room.y }, color, 1);
    }
    s.drawWaves(a, d, room, playhead);
    d.line(.{ .x = playhead, .y = 0 }, .{ .x = playhead, .y = room.y }, colors.text, 2);
    const now = units.say(a, "{s} of {s}   {s} Hz, {s}", .{ clock(a, at, info.rate), clock(a, info.length, info.rate), units.count(a, info.rate), channelsOf(a, info) });
    _ = d.text(.{ .x = 8, .y = room.y + 4 }, now, .{ .font = .code, .size = 12, .color = colors.dim, .room = @max(all.x - 16, 1), .fit = .cut });
}

/// A lane for each layer, with a line for each pixel across. Those before `playhead` are lit.
fn drawWaves(s: *Sound, a: std.mem.Allocator, d: Ui.Draw, room: Vec2f, playhead: f32) void {
    const wide: usize = @trunc(room.x);
    const colors = d.colors();
    const heard = @min(@as(usize, @trunc(@max(playhead, 0))), wide) * 2;
    s.lock.lockUncancelable(io);
    defer s.lock.unlock(io);
    const high = room.y / @as(f32, @floatFromInt(@max(s.layers.len, 1)));
    const half = high / 2;
    for (s.layers, 0..) |*l, n| {
        if (l.wave.parts.len == 0) continue;
        const points = a.alloc(Vec2f, wide * 2) catch return;
        const top = high * @as(f32, @floatFromInt(n));
        for (0..wide) |i| {
            const peak = l.wave.column(i, wide);
            const x = @as(f32, @floatFromInt(i)) + 0.5;
            // Silence is still a line
            points[i * 2] = .{ .x = x, .y = top + half - @max(peak.most * half, 0.5) };
            points[i * 2 + 1] = .{ .x = x, .y = top + half - @min(peak.least * half, -0.5) };
        }
        if (n > 0) d.line(.{ .x = 0, .y = top }, .{ .x = room.x, .y = top }, colors.line, 1);
        if (heard > 0) d.lines(@as([]const Vec2f, points[0..heard]), if (l.on) colors.accent else colors.mute, 1);
        if (heard < points.len) d.lines(@as([]const Vec2f, points[heard..]), if (l.on) colors.soft else colors.mute, 1);
    }
}

/// What it is, for the Inspector.
pub fn inspect(s: *Sound, a: std.mem.Allocator, f: Facts) void {
    const info = s.infoNow() orelse return;
    const is = f.head("sound", "Sound");
    {
        s.lock.lockUncancelable(io);
        defer s.lock.unlock(io);
        is.say("Codec", .plain, a.dupe(u8, s.codec.get()) catch "");
    }
    is.say("Length", .plain, clock(a, info.length, info.rate));
    is.say("Frames", .plain, units.count(a, info.length));
    is.say("Rate", .plain, units.say(a, "{s} Hz", .{units.count(a, info.rate)}));
    is.say("Channels", .plain, channelsOf(a, info));
    if (info.loop.get()) |loop| is.say("Loop", .plain, units.say(a, "{s} to {s}", .{ clock(a, loop.start, info.rate), clock(a, loop.end, info.rate) }));
}

/// Of each layer.
fn channelsOf(a: std.mem.Allocator, info: W.SoundInfo) []const u8 {
    const n = info.channels / @max(info.layers, 1);
    const each = switch (n) {
        1 => "mono",
        2 => "stereo",
        else => units.say(a, "{d} channels", .{n}),
    };
    return if (info.layers > 1) units.say(a, "{d} layers in {s}", .{ info.layers, each }) else each;
}

/// Like `4:05.120`.
fn clock(a: std.mem.Allocator, frame: u64, rate: u32) []const u8 {
    const ms = @as(u128, frame) * 1000 / rate;
    const seconds = ms / 1000;
    if (seconds < 3600) return units.say(a, "{d}:{d:0>2}.{d:0>3}", .{ seconds / 60, seconds % 60, ms % 1000 });
    return units.say(a, "{d}:{d:0>2}:{d:0>2}.{d:0>3}", .{ seconds / 3600, (seconds / 60) % 60, seconds % 60, ms % 1000 });
}

fn secondsOf(frame: u64, rate: u32) f64 {
    return @as(f64, @floatFromInt(frame)) / @as(f64, @floatFromInt(rate));
}

fn frameAt(x: f32, wide: f32, length: u64) u64 {
    return @trunc(std.math.clamp(@as(f64, x) / wide, 0, 1) * @as(f64, @floatFromInt(length)));
}

fn placeOf(frame: u64, length: u64, wide: f32) f32 {
    return @floatCast(@as(f64, @floatFromInt(@min(frame, length))) / @as(f64, @floatFromInt(length)) * wide);
}

// Actions

fn toggle(s: *Sound) void {
    const player = &s.shared.player;
    if (player.isPlaying(s)) return player.pause();
    if (s.infoNow()) |info| if (s.at >= info.length) {
        s.at = 0;
    };
    player.play(s);
}

fn seek(s: *Sound, to: u64) void {
    const info = s.infoNow() orelse return;
    s.at = @min(to, info.length);
    s.shared.player.seek(s, s.at);
}

fn setSeconds(s: *Sound, to: f64) void {
    const info = s.infoNow() orelse return;
    s.seek(@trunc(std.math.clamp(to, 0, secondsOf(info.length, info.rate)) * @as(f64, @floatFromInt(info.rate))));
}

fn toggleLoops(s: *Sound) void {
    const on = !s.isLooping();
    s.loops = on;
    s.shared.player.setLoops(s, on);
}

fn setOn(s: *Sound, i: usize, on: bool) void {
    s.lock.lockUncancelable(io);
    defer s.lock.unlock(io);
    if (i >= s.layers.len) return;
    s.layers[i].on = on;
    s.hear(i);
}

fn setLayerVolume(s: *Sound, i: usize, to: f64) void {
    s.lock.lockUncancelable(io);
    defer s.lock.unlock(io);
    if (i >= s.layers.len) return;
    s.layers[i].volume = @floatCast(std.math.clamp(to / 100, 0, 1));
    s.hear(i);
}

/// Layer `i` has changed. Under `lock`.
fn hear(s: *Sound, i: usize) void {
    const l = &s.layers[i];
    s.heard[i] = if (l.on) l.volume else 0;
    s.shared.player.setLayers(s, s.heard);
}

/// How far up the volume goes, for quiet sounds.
const loudest = 3;

fn setVolume(player: *@FieldType(Shared, "player"), to: f64) void {
    player.setVolume(@floatCast(std.math.clamp(to / 100, 0, loudest)));
}

fn exportAs(s: *Sound, as: @FieldType(Export, "as")) void {
    s.lock.lockUncancelable(io);
    defer s.lock.unlock(io);
    if (s.exporting != null or s.group.table == null) return;
    s.told.clear();
    s.saved.clear();
    const of = s.asked orelse return;
    s.exporting = .{ .as = as, .of = of, .volumes = s.shared.a.dupe(f32, s.heard) catch return };
    if (s.group.start(.init(s, save))) return;
    s.shared.a.free(s.exporting.?.volumes);
    s.exporting = null;
}

/// In a task of its own.
fn save(s: *Sound) void {
    var arena: std.heap.ArenaAllocator = .init(s.shared.a);
    defer arena.deinit();
    const x = x: {
        s.lock.lockUncancelable(io);
        defer s.lock.unlock(io);
        break :x s.exporting.?;
    };
    const a = arena.allocator();
    defer s.shared.a.free(x.volumes);
    const path = s.write(a, x);
    const why = if (path) |_| "" else |err| a.dupe(u8, s.shared.why(err)) catch "Out of memory.";
    s.lock.lockUncancelable(io);
    defer s.lock.unlock(io);
    s.exporting = null;
    if (why.len > 0) return s.told.set(s.shared.a, why) catch {};
    // Null if it's cancelled
    const to = (path catch null) orelse return;
    s.saved.set(s.shared.a, to) catch {};
    s.told.set(s.shared.a, units.say(a, "Saved as {s}", .{to})) catch {};
}

/// Asks where, and writes it there.
fn write(s: *Sound, a: std.mem.Allocator, x: Export) !?[]const u8 {
    const api = s.shared.api;
    const blob = switch (x.as) {
        .wav => try s.encoded(x.of, x.volumes),
        .original => try s.original(x.of),
    };
    defer blob.owner.drop();
    const bytes = blob.bytes.slice();
    const ending = endingOf(bytes) orelse try s.givenEnding(a, x.of.number);
    const name = name: {
        s.lock.lockUncancelable(io);
        defer s.lock.unlock(io);
        break :name try std.fmt.allocPrint(a, "{s}{s}{s}", .{ s.name.get(), if (ending.len > 0) "." else "", ending });
    };
    const path = try api.files().pickPath(.{
        .what = .save,
        .title = .from("Export sound"),
        .kinds = if (ending.len > 0) .from(&[_]W.FileKind{.{ .name = .from("Sounds"), .extensions = .from(&[_]skry.String{.from(ending)}) }}) else .empty,
        .start = .from(name),
        .tag = .from("sound export"),
    });
    if (path.len == 0) return null;
    const to = try a.dupe(u8, path);
    try disk.write(api.files(), to, bytes);
    return to;
}

fn encoded(s: *Sound, of: File, levels: []const f32) !Skry.Blob {
    const api = s.shared.api;
    const sound = try api.assets().sound(of.number, of.item);
    defer sound.drop();
    return api.audio().encode(sound, levels);
}

/// The sound's own file if its plugin gives that, or else the asset.
fn original(s: *Sound, of: File) !Skry.Blob {
    const assets = s.shared.api.assets();
    return assets.readItem(of.number, of.item) catch |err| if (err == error.Unsupported) assets.read(of.number) else err;
}

/// By what a sound's file starts with.
fn endingOf(bytes: []const u8) ?[]const u8 {
    for ([_][]const u8{ "RIFF", "OggS", "HCA\x00", "\xC8\xC3\xC1\x00", "fLaC", "ID3", "\x30\x26\xB2\x75" }, [_][]const u8{ "wav", "ogg", "hca", "hca", "flac", "mp3", "wma" }) |starts, ending| if (std.mem.startsWith(u8, bytes, starts)) return ending;
    if (bytes.len >= 8 and std.mem.eql(u8, bytes[4..8], "ftyp")) return "m4a";
    // An MPEG frame, whose layer is 0 only for AAC
    if (bytes.len >= 2 and bytes[0] == 0xFF and bytes[1] & 0xE0 == 0xE0) return if (bytes[1] & 0x06 == 0) "aac" else "mp3";
    return null;
}

fn givenEnding(s: *Sound, a: std.mem.Allocator, number: u32) ![]const u8 {
    const all = s.shared.api.assets().get(&[_]u32{number});
    if (all.len == 0) return "";
    return a.dupe(u8, ids.typeOf(all[0].type.slice(), all[0].ids.slice()));
}

fn showSaved(s: *Sound) void {
    disk.show(s.shared.api.files(), s.saved.get()) catch |err| std.log.err("can't show {s}: {s}", .{ s.saved.get(), s.shared.why(err) });
}

fn hideTold(s: *Sound) void {
    s.lock.lockUncancelable(io);
    defer s.lock.unlock(io);
    s.told.clear();
    s.saved.clear();
}

const tests = struct {
    const testing = std.testing;

    test "a wave has the ends of each part, in any channel, however it's read" {
        const a = testing.allocator;
        const length = Wave.most_parts * 2;
        const samples = try a.alloc(f32, length * 2);
        defer a.free(samples);
        @memset(samples, 0);
        // Frames 2 and 3 are the second part
        samples[2 * 2] = -0.5;
        samples[3 * 2 + 1] = 2;
        samples[(length - 1) * 2] = 0.25;
        var w: Wave = .{};
        defer w.deinit(a);
        try w.start(a, length);
        w.add(0, length, samples[0..6], 2, 0, 2);
        w.add(3, length, samples[6..], 2, 0, 2);
        try testing.expectEqual(Wave.Peak{}, w.parts[0]);
        try testing.expectEqual(Wave.Peak{ .least = -0.5, .most = 2 }, w.parts[1]);
        try testing.expectEqual(Wave.Peak{ .most = 0.25 }, w.parts[Wave.most_parts - 1]);
        // Only its own channel
        var second: Wave = .{};
        defer second.deinit(a);
        try second.start(a, length);
        second.add(0, length, samples, 2, 1, 1);
        try testing.expectEqual(Wave.Peak{ .most = 2 }, second.parts[1]);
        // As loud as it goes, and nothing's missed between columns
        try testing.expectEqual(Wave.Peak{ .least = -0.5, .most = 1 }, w.column(0, 100));
        try testing.expectEqual(0.25, w.column(99, 100).most);
        try testing.expectEqual(0.25, w.column(9999, 10000).most);
        // Another one's starts silent
        try w.start(a, 3);
        try testing.expectEqualSlices(Wave.Peak, &.{ .{}, .{}, .{} }, w.parts);
        try testing.expectEqual(Wave.Peak{}, w.column(7, 8));
    }

    test "a place across is the frame there" {
        try testing.expectEqual(500, frameAt(50, 100, 1000));
        try testing.expectEqual(0, frameAt(-5, 100, 1000));
        try testing.expectEqual(1000, frameAt(300, 100, 1000));
        try testing.expectEqual(25, placeOf(250, 1000, 100));
        try testing.expectEqual(100, placeOf(2000, 1000, 100));
    }

    test clock {
        var arena: std.heap.ArenaAllocator = .init(testing.allocator);
        defer arena.deinit();
        for ([_]u64{ 0, 48_024, 48_000 * 245, 48_000 * 3661 }, [_][]const u8{ "0:00.000", "0:01.000", "4:05.000", "1:01:01.000" }) |frame, text| try testing.expectEqualStrings(text, clock(arena.allocator(), frame, 48_000));
    }

    test endingOf {
        try testing.expectEqualStrings("ogg", endingOf("OggS\x00").?);
        try testing.expectEqualStrings("hca", endingOf("\xC8\xC3\xC1\x00\x02").?);
        try testing.expectEqualStrings("m4a", endingOf("\x00\x00\x00\x18ftypmp42").?);
        try testing.expectEqualStrings("aac", endingOf("\xFF\xF1\x50").?);
        try testing.expectEqualStrings("mp3", endingOf("\xFF\xFB\x90").?);
        try testing.expectEqual(null, endingOf("SEDB"));
    }
};

test {
    _ = tests;
}
