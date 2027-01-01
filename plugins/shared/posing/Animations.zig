//! The selection's animations: a row per slot, and a search for what to play. Tool's thread only.

const std = @import("std");
const wraith = @import("wraith");
const math = @import("wraith_math").Wraith.Math;
const pose = @import("../scene/pose.zig");
const Steps = @import("../Steps.zig");
const Ui = @import("wraith_ui").Wraith.Ui;
const W = wraith.Wraith;
const skry = wraith.skry;

const Animations = @This();

a: std.mem.Allocator,
api: W.Api,

/// Opens a clip's file.
tool: W.Tool,

selection: W.Selection,
steps: *Steps,

chooser: W.Chooser = .none,

/// The clips' icons, by asset number plus 1.
pictures: W.PictureCache = .none,

/// The slot the search is open for.
target: ?Target = null,

/// The picked one of a clip's names, by its `keyOf`.
named: std.hash_map.Auto(W.PartId, u64) = .empty,

/// Times are in frames, not seconds.
in_frames: bool,

/// Empty slots the player added.
added: std.ArrayList(Place) = .empty,

/// Holds what the last build showed.
arena: std.heap.ArenaAllocator,

rows: std.ArrayList(*Row) = .empty,

const Place = struct {
    entity: W.EntityId,

    /// Null for the whole body.
    slot: ?W.PartId,
};

const Row = struct {
    of: *Animations,
    place: Place,
    name: []const u8,
    play: ?W.AnimationPlay = null,

    clip: Clip = .{},

    /// What the game plays there, also under ours.
    game: ?Game = null,

    /// Played to its end, and doesn't loop.
    is_over: bool = false,

    fn pictureKey(row: *const Row) u64 {
        return if (row.play != null) row.clip.picture else if (row.game) |game| game.picture else 0;
    }
};

const Game = struct {
    clip: W.PartId,
    picture: u64,
    loops: bool,

    /// Frames a second.
    rate: f64,
};

const Clip = struct {
    id: ?W.PartId = null,
    length: f64 = 0,
    picture: u64 = 0,

    /// Its file's `Asset.number`, if found.
    file: ?u32 = null,

    /// Frames a second.
    rate: f64 = 30,

    /// Rounding error in a time, in frames.
    const slack = 0.001;

    /// The frame shown at `at` seconds.
    fn frameAt(clip: *const Clip, at: f64) f64 {
        return @floor(at * clip.rate + slack);
    }

    /// The start of the next or previous frame, within the clip.
    fn beside(clip: *const Clip, at: f64, is_next: bool) f64 {
        const to = if (is_next) clip.frameAt(at) + 1 else @ceil(at * clip.rate - slack) - 1;
        return std.math.clamp(to / clip.rate, 0, clip.length);
    }
};

const Target = struct {
    place: Place,

    /// What played when the search opened.
    before: ?W.AnimationPlay,

    clip: ?W.PartId,

    /// Each item's clip, by `keyOf`.
    clips: std.hash_map.Auto(u64, W.PartId),
};

const name_w = 76;
const time_w = 56;

pub fn init(a: std.mem.Allocator, api: W.Api, tool: W.Tool, selection: W.Selection, steps: *Steps) Animations {
    return .{ .a = a, .api = api, .tool = tool, .selection = selection, .steps = steps, .in_frames = api.settings().of(W.AnimationTimes).get().frames, .arena = .init(a) };
}

pub fn deinit(x: *Animations) void {
    x.chooser.drop();
    x.pictures.drop();
    x.forget();
    x.named.deinit(x.a);
    x.added.deinit(x.a);
    x.arena.deinit();
}

/// Closes the search, leaving the picked clip playing.
pub fn leave(x: *Animations) void {
    if (x.chooser.table != null) x.chooser.close();
    x.forget();
}

fn forget(x: *Animations) void {
    if (x.target) |*t| t.clips.deinit(x.a);
    x.target = null;
}

/// Changes with what's shown, except times. Each frame.
pub fn changes(x: *const Animations) u64 {
    var h: std.hash.Wyhash = .init(0);
    const scene = x.api.scene();
    std.hash.autoHash(&h, scene.components(W.AnimationOverride).applied());
    const v = scene.view();
    if (v.table == null) return 0;
    defer v.drop();
    for (v.having(W.AnimationClips)) |entity| {
        if (!x.isPicked(scene, v, entity)) continue;
        std.hash.autoHash(&h, @backingInt(entity));
        if (scene.components(W.AnimationClips).read(v, entity)) |all| std.hash.autoHash(&h, .{ all.clips.len, @intFromPtr(all.clips.slice().ptr) });
        if (scene.components(W.AnimationSlots).read(v, entity)) |all| std.hash.autoHash(&h, all.slots.len);
        for (playsOf(scene, v, entity)) |p| {
            std.hash.autoHash(&h, .{ idOf(p.slot.get()), @backingInt(p.clip), p.loops, p.source });
            for ([_]f64{ p.at, p.rate, p.since.get() orelse -1 }) |n| std.hash.autoHash(&h, @as(u64, @bitCast(n)));
        }
        if (gamesOf(scene, v, entity)) |all| {
            std.hash.autoHash(&h, all.len);
            for (all) |*p| std.hash.autoHash(&h, .{ idOf(p.slot.get()), @backingInt(p.clip) });
        }
    }
    for (x.rows.items) |row| std.hash.autoHash(&h, x.isOver(row));
    return h.final();
}

/// Null if the game can't say.
fn gamesOf(scene: W.Scene, v: W.SceneView, entity: W.EntityId) ?[]const W.GamePlay {
    return (scene.components(W.GameAnimations).read(v, entity) orelse return null).plays.items();
}

fn idOf(slot: ?W.PartId) u64 {
    return if (slot) |id| @backingInt(id) else 0;
}

fn isOver(x: *const Animations, row: *const Row) bool {
    const p = row.play orelse return false;
    return !p.loops and p.since.get() != null and row.clip.length > 0 and x.api.scene().played(row.place.entity, p) >= row.clip.length;
}

fn isPicked(x: *const Animations, scene: W.Scene, v: W.SceneView, entity: W.EntityId) bool {
    const top = pose.topOf(scene, v, entity);
    return for (x.selection.all()) |pick| {
        if (pose.topOf(scene, v, pick.entity) == top) break true;
    } else false;
}

pub fn build(x: *Animations, in: Ui.View) void {
    x.describe(in) catch |err| std.log.warn("can't show the animations: {t}", .{err});
}

fn describe(x: *Animations, in: Ui.View) !void {
    x.rows = .empty;
    _ = x.arena.reset(.retain_capacity);
    const a = x.arena.allocator();
    const ui = in.with(.{ .spacing = 12 }).column();
    const scene = x.api.scene();
    switch (scene.components(W.AnimationOverride).applied()) {
        .yes => {},
        .unneeded => return ui.with(.{ .tone = .quiet }).text("This game has no animations to play."),
        else => return ui.with(.{ .tone = .quiet }).text("Playing animations isn't supported in this game."),
    }
    const v = scene.view();
    if (v.table == null) return;
    defer v.drop();
    var count: usize = 0;
    var is_target_here = false;
    for (v.having(W.AnimationClips)) |entity| {
        if (!x.isPicked(scene, v, entity)) continue;
        const clips = (scene.components(W.AnimationClips).read(v, entity) orelse continue).clips.slice();
        if (clips.len == 0) continue;
        count += 1;
        const slots = if (scene.components(W.AnimationSlots).read(v, entity)) |all| all.slots.slice() else &.{};
        try x.shown(ui.with(.{ .key = .from(try std.fmt.allocPrint(a, "{d}", .{@backingInt(entity)})), .spacing = 8 }).column(), scene, v, entity, clips, slots, playsOf(scene, v, entity), gamesOf(scene, v, entity));
        if (x.target) |t| is_target_here = is_target_here or t.place.entity == entity;
    }
    if (x.target != null and !is_target_here) x.leave();
    if (count == 0) ui.with(.{ .tone = .quiet }).text(if (x.selection.all().len == 0) "Nothing selected." else "No animations.");
}

/// A row for each slot that's always shown, was played in or added.
fn shown(x: *Animations, ui: Ui.View, scene: W.Scene, v: W.SceneView, entity: W.EntityId, clips: []const W.AnimationClip, slots: []const W.AnimationSlot, plays: []const W.AnimationPlay, games: ?[]const W.GamePlay) !void {
    const a = x.arena.allocator();
    const counts = try a.alloc(usize, slots.len);
    @memset(counts, 0);
    var anywhere: usize = 0;
    var has_numbers = false;
    for (clips) |clip| {
        has_numbers = has_numbers or clip.number.get() != null;
        const id = clip.slot.get() orelse {
            anywhere += 1;
            continue;
        };
        for (slots, counts) |slot, *n| if (slot.id == id) {
            n.* += 1;
            break;
        }
    }
    const first = x.rows.items.len;
    if (slots.len == 0 or anywhere > 0) _ = try x.rowOf(.{ .entity = entity, .slot = null }, "Whole body", clips, plays, games);
    var left: std.ArrayList(*Row) = .empty;
    var left_counts: std.ArrayList(usize) = .empty;
    for (slots, counts) |slot, n| {
        const place: Place = .{ .entity = entity, .slot = slot.id };
        const row = try x.rowOf(place, slot.name.slice(), clips, plays, games);
        if (slot.isMain or row.play != null or x.isAdded(place)) continue;
        if (row.game != null) {
            // Stays, or the rows would jump as the game plays
            try x.added.append(x.a, place);
            continue;
        }
        _ = x.rows.pop();
        if (n + anywhere == 0) continue;
        try left.append(a, row);
        try left_counts.append(a, n + anywhere);
    }
    const rows = x.rows.items[first..];

    const all = try a.create(All);
    all.* = .{ .of = x, .entity = entity };
    const runs = for (plays) |p| {
        if (p.since.get() != null) break true;
    } else false;
    const top = ui.with(.{ .key = .from("all"), .spacing = 4 }).row();
    top.with(.{ .grow = 1, .cut = true }).heading(if (scene.components(W.Name).read(v, entity)) |name| name.text.slice() else "Model");
    top.with(.{ .key = .from("play"), .size = .small, .enabled = plays.len > 0, .icon = .from(if (runs) "pause" else "play"), .tip = .from(if (runs) "Pause all" else "Play all") }).button("", .init(all, All.toggle));
    top.with(.{ .key = .from("again"), .size = .small, .enabled = plays.len > 0, .icon = .from("skip-back"), .tip = .from("All from their start") }).button("", .init(all, All.restart));
    top.with(.{ .key = .from("stop"), .size = .small, .enabled = plays.len > 0, .icon = .from("rotate-ccw"), .tip = .from("All back to the game's") }).button("", .init(all, All.stop));

    for (rows) |row| try x.slotRow(ui.with(.{ .key = .from(try std.fmt.allocPrint(a, "slot {d}", .{idOf(row.place.slot)})), .spacing = 4 }).column(), row, clips, has_numbers, games != null);
    if (left.items.len == 0) return;
    const menu = ui.with(.{ .key = .from("add"), .icon = .from("plus"), .size = .small, .tip = .from("Play something in another slot") }).menu("Add");
    for (left.items, left_counts.items) |row, n| menu.with(.{ .key = .from(row.name) }).command(try std.fmt.allocPrint(a, "{s} ({d})", .{ row.name, n }), &.{}, .init(row, add));
}

fn rowOf(x: *Animations, place: Place, name: []const u8, clips: []const W.AnimationClip, plays: []const W.AnimationPlay, games: ?[]const W.GamePlay) !*Row {
    const a = x.arena.allocator();
    const row = try a.create(Row);
    row.* = .{ .of = x, .place = place, .name = try a.dupe(u8, name) };
    for (plays) |p| {
        const at = x.indexOf(clips, p.clip) orelse continue;
        if ((p.slot.get() orelse clips[at].slot.get()) != place.slot) continue;
        row.play = p;
        row.clip = .{ .id = p.clip, .length = clips[at].length, .picture = x.pictureOf(&clips[at]), .file = x.fileOf(&clips[at]), .rate = if (clips[at].frameRate > 0) clips[at].frameRate else 30 };
        break;
    }
    for (games orelse &.{}) |*p| {
        if (p.slot.get() != place.slot) continue;
        const clip = &clips[placeOf(clips, p.clip, null) orelse continue];
        row.game = .{
            .clip = p.clip,
            .picture = x.pictureOf(clip),
            .loops = clip.loops,
            .rate = if (clip.frameRate > 0) clip.frameRate else 30,
        };
        break;
    }
    row.is_over = x.isOver(row);
    try x.rows.append(a, row);
    return row;
}

/// With its version. Valid while the view is open.
fn nameOf(a: std.mem.Allocator, clip: *const W.AnimationClip) ![]const u8 {
    return if (clip.version.len > 0) std.fmt.allocPrint(a, "{s}, {s}", .{ clip.name.slice(), clip.version.slice() }) else clip.name.slice();
}

fn isAdded(x: *const Animations, place: Place) bool {
    return for (x.added.items) |one| {
        if (std.meta.eql(one, place)) break true;
    } else false;
}

/// By the picked name, if it has several.
fn indexOf(x: *const Animations, clips: []const W.AnimationClip, id: W.PartId) ?usize {
    return placeOf(clips, id, x.named.get(id));
}

/// By any name, if it lacks that one.
fn placeOf(clips: []const W.AnimationClip, id: W.PartId, name: ?u64) ?usize {
    var first: ?usize = null;
    for (clips, 0..) |*clip, i| if (clip.id == id) {
        if (name == null or keyOf(clip) == name) return i;
        first = first orelse i;
    }
    return first;
}

/// By clip and name, as a clip can have several. Stays the same as the game's list changes.
fn keyOf(clip: *const W.AnimationClip) u64 {
    var h: std.hash.Wyhash = .init(@backingInt(clip.id));
    h.update(clip.name.slice());
    h.update(&.{0});
    h.update(clip.version.slice());
    return h.final();
}

fn slotRow(x: *Animations, ui: Ui.View, row: *Row, clips: []const W.AnimationClip, has_numbers: bool, is_told: bool) !void {
    const a = x.arena.allocator();
    const top = ui.with(.{ .key = .from("top"), .spacing = 4 }).row();
    top.with(.{ .width = name_w, .cut = true, .tone = .quiet }).text(row.name);
    const at = if (row.clip.id) |id| x.indexOf(clips, id) else null;
    const games = if (row.game) |game| if (placeOf(clips, game.clip, null)) |i| &clips[i] else null else null;
    const theirs = if (row.play == null) games else null;
    if (row.pictureKey() != 0) top.with(.{ .key = .from("picture"), .width = 24 }).canvas(24, .init(row, drawPicture));
    const label = if (at) |i| try nameOf(a, &clips[i]) else if (theirs) |clip| try nameOf(a, clip) else if (is_told) "Nothing" else "Game's";
    const is_open = if (x.target) |t| x.isOpen() and std.meta.eql(t.place, row.place) else false;
    const number = if (at) |i| if (clips[i].number.get()) |number| try std.fmt.allocPrint(a, "{d}", .{number}) else "" else "";
    var tip: std.ArrayList(u8) = .empty;
    if (at) |i| {
        // The button may cut it off
        try tip.appendSlice(a, label);
        if (clips[i].file.len > 0) try tip.print(a, "\n{s}", .{clips[i].file.slice()});
    } else if (theirs) |clip| {
        try tip.print(a, "The game plays {s}", .{label});
        if (clip.file.len > 0) try tip.print(a, "\n{s}", .{clip.file.slice()});
    }
    if (number.len > 0) try tip.appendSlice(a, if (tip.items.len > 0) try std.fmt.allocPrint(a, "  {s}", .{number}) else number);
    if (tip.items.len > 0) try tip.append(a, '\n');
    try tip.appendSlice(a, if (has_numbers) "Click to choose what to play, or Ctrl or Shift click to type its ID" else "Choose what to play");
    const place = top.with(.{ .key = .from("clip"), .grow = 1 }).row();
    if (has_numbers) place.typed(number, .init(row, playNumber));
    place.with(.{ .key = .from("name"), .grow = 1, .cut = true, .on = is_open, .tone = if (at == null) .quiet else .plain, .tip = .from(tip.items) }).button(label, .init(row, search));
    if (theirs != null) {
        top.with(.{ .key = .from("game time"), .width = time_w }).live(1, .init(row, gameTime));
        top.with(.{ .key = .from("take"), .size = .small, .icon = .from("hand"), .tip = .from("Take over, from where it is now") }).button("", .init(row, takeOver));
    }
    if (row.play) |*p| {
        const runs = p.since.get() != null and !row.is_over;
        top.with(.{ .key = .from("stop"), .size = .small, .icon = .from("x"), .tip = .from(if (games) |clip| try std.fmt.allocPrint(a, "Back to the game's: {s}", .{try nameOf(a, clip)}) else "Back to the game's") }).button("", .init(row, stop));
        const has_length = row.clip.length > 0;
        const through = ui.with(.{ .key = .from("through"), .spacing = 4 }).row();
        through.with(.{ .key = .from("back"), .size = .small, .enabled = has_length, .icon = .from("chevron-left"), .tip = .from("The frame before") }).button("", .init(row, stepBack));
        through.with(.{ .key = .from("time"), .grow = 1 }).live(1, .init(row, time));
        through.with(.{ .key = .from("next"), .size = .small, .enabled = has_length, .icon = .from("chevron-right"), .tip = .from("The next frame") }).button("", .init(row, stepOn));
        const how = ui.with(.{ .key = .from("how"), .spacing = 4 }).row();
        how.with(.{ .key = .from("play"), .size = .small, .icon = .from(if (runs) "pause" else "play"), .tip = .from(if (runs) "Pause" else "Play") }).button("", .init(row, toggle));
        how.with(.{ .key = .from("loops"), .size = .small, .icon = .from("repeat"), .on = p.loops, .tip = .from("Loop") }).button("", .init(row, setLoops));
        how.with(.{ .key = .from("real"), .size = .small, .icon = .from("clock"), .on = p.source == .real, .tip = .from("Play on while the game is paused or slowed") }).button("", .init(row, setReal));
        how.with(.{ .key = .from("frames"), .size = .small, .icon = .from("film"), .on = x.in_frames, .tip = .from("Time in frames") }).button("", .init(x, setFrames));
        how.with(.{ .key = .from("file"), .size = .small, .enabled = row.clip.file != null, .icon = .from("file-symlink"), .tip = .from("Open its file") }).button("", .init(row, openFile));
        how.with(.{ .key = .from("rate"), .width = 64, .tip = .from("Speed") }).number("", p.rate, .{ .min = 0, .max = 4, .step = 0.05, .unit = .from("x"), .speed = 0.01 }, .init(row, setRate));
    }
    if (is_open) {
        x.target.?.clip = row.clip.id;
        x.chooser.show(ui.with(.{ .key = .from("search") }), if (at) |i| keyOf(&clips[i]) else null);
    }
}

/// Each frame.
fn time(row: *Row, ui: Ui.View) void {
    const p = row.play orelse return;
    var buffer: [64]u8 = undefined;
    const clip = &row.clip;
    const played = row.of.api.scene().played(row.place.entity, p);
    const in = ui.with(.{ .key = .from(if (row.of.in_frames) "frames" else "seconds"), .enabled = clip.length > 0 });
    if (row.of.in_frames) {
        const last = clip.frameAt(clip.length);
        const unit = std.fmt.bufPrint(&buffer, " / {d} f", .{last}) catch unreachable;
        return in.slider("", clip.frameAt(played), .{ .min = 0, .max = last, .step = 1, .unit = .from(unit) }, .init(row, seekFrame));
    }
    const unit = std.fmt.bufPrint(&buffer, " / {d:.2} s", .{clip.length}) catch unreachable;
    in.slider("", @round(played * 100) / 100, .{ .min = 0, .max = clip.length, .step = 0.01, .unit = .from(unit) }, .init(row, seek));
}

/// Each frame.
fn gameTime(row: *Row, ui: Ui.View) void {
    const p = row.of.gamePlayOf(row) orelse return;
    var buffer: [64]u8 = undefined;
    const said = if (row.of.in_frames) std.fmt.bufPrint(&buffer, "{d} f", .{@floor(p.time * row.game.?.rate + Clip.slack)}) else std.fmt.bufPrint(&buffer, "{d:.2} s", .{p.time});
    ui.with(.{ .tone = .quiet }).text(said catch unreachable);
}

/// Null once it plays something else.
fn gamePlayOf(x: *const Animations, row: *const Row) ?W.GamePlay {
    const game = row.game orelse return null;
    const scene = x.api.scene();
    const v = scene.view();
    if (v.table == null) return null;
    defer v.drop();
    return for (gamesOf(scene, v, row.place.entity) orelse return null) |p| {
        if (p.slot.get() == row.place.slot and p.clip == game.clip) break p;
    } else null;
}

/// Plays the game's clip as ours.
fn takeOver(row: *Row) void {
    const x = row.of;
    const p = x.gamePlayOf(row) orelse return;
    x.put(row.place, null, .{
        .slot = p.slot,
        .clip = p.clip,
        .loops = row.game.?.loops,
        .at = p.time,
        .rate = p.rate,
        .since = .from(x.api.time().now(row.place.entity, .simulation)),
    }, "Take over animation");
}

fn setFrames(x: *Animations) void {
    x.in_frames = !x.in_frames;
    x.api.settings().of(W.AnimationTimes).set(.{ .frames = x.in_frames });
}

fn fileOf(x: *const Animations, clip: *const W.AnimationClip) ?u32 {
    if (clip.file.len == 0) return null;
    return x.api.assets().withId(.{ .kind = .path, .scope = .empty, .text = clip.file, .value = 0 });
}

fn openFile(row: *Row) void {
    row.of.tool.openDocument(.of(.{ .asset = .{ .asset = row.clip.file orelse return, .item = .none } }));
}

fn drawPicture(row: *Row, d: Ui.Draw, size: math.Vec2f) void {
    const x = row.of;
    if (x.pictures.table == null) x.pictures = x.api.images().pictureCache(.init(x, loadPicture));
    if (x.pictures.table != null) _ = x.pictures.draw(d, row.pictureKey(), .{ .x = 0, .y = 0 }, size);
}

/// 0 for none.
fn pictureOf(x: *const Animations, clip: *const W.AnimationClip) u64 {
    return if (x.api.assets().withId(clip.icon.get() orelse return 0)) |number| @as(u64, number) + 1 else 0;
}

/// In a task.
fn loadPicture(x: *Animations, key: u64) Ui.Picture {
    const image = x.api.assets().picture(@intCast(key - 1), 0, 0) catch return .none;
    defer image.drop();
    return image.picture() catch .none;
}

fn playsOf(scene: W.Scene, v: W.SceneView, entity: W.EntityId) []const W.AnimationPlay {
    return (scene.components(W.AnimationOverride).read(v, entity) orelse return &.{}).plays.slice();
}

// The search

fn isOpen(x: *const Animations) bool {
    return x.chooser.table != null and x.chooser.isOpen();
}

/// Or closes it if it's open for this row.
fn search(row: *Row) void {
    const x = row.of;
    if (x.target) |t| if (x.isOpen() and std.meta.eql(t.place, row.place)) return x.leave();
    x.open(row) catch |err| std.log.warn("can't open the search: {t}", .{err});
}

fn open(x: *Animations, row: *Row) !void {
    x.leave();
    if (x.chooser.table == null) x.chooser = x.api.choosers().make(.{ .key = .from("animations"), .hint = .from("Search animations") }, .init(x, picked), .init(x, loadPicture));
    if (x.chooser.table == null) return error.Closing;
    const scene = x.api.scene();
    const v = scene.view();
    if (v.table == null) return error.Closing;
    defer v.drop();
    const clips = (scene.components(W.AnimationClips).read(v, row.place.entity) orelse return).clips.slice();
    var temp: std.heap.ArenaAllocator = .init(x.a);
    defer temp.deinit();
    const a = temp.allocator();
    var items: std.ArrayList(W.ChooserItem) = try .initCapacity(a, clips.len);
    var ids: std.hash_map.Auto(u64, W.PartId) = .empty;
    errdefer ids.deinit(x.a);
    for (clips) |*clip| {
        if (clip.slot.get()) |slot| if (slot != row.place.slot) continue;
        const key = keyOf(clip);
        try ids.put(x.a, key, clip.id);
        items.appendAssumeCapacity(.{
            .id = key,
            .name = clip.name,
            .version = clip.version,
            .kind = clip.kind,
            .groups = clip.groups,
            .about = clip.file,
            .number = if (clip.number.get()) |number| .from(try std.fmt.allocPrint(a, "{d}", .{number})) else .empty,
            .words = clip.words,
            .detail = if (clip.length > 0) .from(try std.fmt.allocPrint(a, "{d:.2} s", .{clip.length})) else .empty,
            .picture = x.pictureOf(clip),
            .isMinor = clip.isUnnamed,
        });
    }
    x.target = .{ .place = row.place, .before = row.play, .clip = row.clip.id, .clips = ids };
    x.chooser.open(row.name, items.items);
}

fn picked(x: *Animations, to: ?u64) void {
    const t = if (x.target) |*t| t else return;
    const key = to orelse return x.put(t.place, t.clip, t.before, "Put animation back");
    const clip = t.clips.get(key) orelse return;
    x.playClip(t.place, t.clip, clip, key);
    t.clip = clip;
}

/// From its start, with the slot's current settings. `was` is the slot's clip, and `name` the picked one's `keyOf`.
fn playClip(x: *Animations, place: Place, was: ?W.PartId, clip: W.PartId, name: u64) void {
    x.named.put(x.a, clip, name) catch {};
    const now = x.playIn(place, was);
    const source: W.TimeSource = if (now) |p| p.source else .simulation;
    x.put(place, was, .{
        .slot = if (place.slot) |slot| .from(slot) else .none,
        .clip = clip,
        .loops = if (now) |p| p.loops else true,
        .rate = if (now) |p| p.rate else 1,
        .since = .from(x.api.time().now(place.entity, source)),
        .source = source,
    }, "Play animation");
}

/// By a typed number, in its own slot if this one can't play it.
fn playNumber(row: *Row, text: []const u8) void {
    const x = row.of;
    const typed = std.mem.trim(u8, text, " \t#");
    if (typed.len == 0) return;
    const scene = x.api.scene();
    const v = scene.view();
    if (v.table == null) return;
    defer v.drop();
    const clips = (scene.components(W.AnimationClips).read(v, row.place.entity) orelse return).clips.slice();
    const at = numbered(clips, std.fmt.parseInt(u64, typed, 10) catch null) orelse {
        const said = std.fmt.allocPrint(x.a, "No animation has the ID {s}.", .{typed}) catch return;
        defer x.a.free(said);
        _ = x.api.toasts().push(.{ .title = .from("Animations"), .text = .from(said) });
        return;
    };
    const clip = &clips[at];
    const place: Place = .{ .entity = row.place.entity, .slot = clip.slot.get() orelse row.place.slot };
    const was = for (x.rows.items) |one| {
        if (std.meta.eql(one.place, place)) break one.clip.id;
    } else null;
    x.playClip(place, was, clip.id, keyOf(clip));
}

fn numbered(clips: []const W.AnimationClip, number: ?u64) ?usize {
    const wanted = number orelse return null;
    return for (clips, 0..) |*clip, i| {
        if (clip.number.get() == wanted) break i;
    } else null;
}

fn add(row: *Row) void {
    row.of.added.append(row.of.a, row.place) catch return;
    search(row);
}

fn toggle(row: *Row) void {
    const x = row.of;
    var p = x.playIn(row.place, row.clip.id) orelse return;
    const was_over = x.isOver(row);
    x.pause(row.place.entity, &p, p.since.get() != null and !was_over);
    if (was_over) p.at = 0;
    x.put(row.place, row.clip.id, p, if (p.since.get() == null) "Pause animation" else "Play animation");
}

/// At the time it has reached.
fn pause(x: *Animations, entity: W.EntityId, p: *W.AnimationPlay, on: bool) void {
    p.at = x.api.scene().played(entity, p.*);
    p.since = if (on) .none else .from(x.api.time().now(entity, p.source));
}

fn stop(row: *Row) void {
    row.of.put(row.place, row.clip.id, null, "Stop animation");
}

fn seek(row: *Row, to: f64) void {
    const x = row.of;
    var p = x.playIn(row.place, row.clip.id) orelse return;
    x.pause(row.place.entity, &p, p.since.get() == null);
    p.at = to;
    // Shown before the next build
    row.play = p;
    x.put(row.place, row.clip.id, p, "Animation time");
}

fn seekFrame(row: *Row, to: f64) void {
    seek(row, @min(to / row.clip.rate, row.clip.length));
}

fn stepBack(row: *Row) void {
    row.of.step(row, false);
}

fn stepOn(row: *Row) void {
    row.of.step(row, true);
}

/// Pauses it a frame on or back.
fn step(x: *Animations, row: *Row, is_next: bool) void {
    var p = x.playIn(row.place, row.clip.id) orelse return;
    x.pause(row.place.entity, &p, true);
    p.at = row.clip.beside(p.at, is_next);
    row.play = p;
    x.put(row.place, row.clip.id, p, "Animation time");
}

fn setRate(row: *Row, to: f64) void {
    const x = row.of;
    var p = x.playIn(row.place, row.clip.id) orelse return;
    x.pause(row.place.entity, &p, p.since.get() == null);
    p.rate = to;
    x.put(row.place, row.clip.id, p, "Animation speed");
}

fn setLoops(row: *Row) void {
    const x = row.of;
    var p = x.playIn(row.place, row.clip.id) orelse return;
    x.pause(row.place.entity, &p, p.since.get() == null);
    p.loops = !p.loops;
    x.put(row.place, row.clip.id, p, "Animation loop");
}

fn setReal(row: *Row) void {
    const x = row.of;
    var p = x.playIn(row.place, row.clip.id) orelse return;
    const is_paused = p.since.get() == null;
    p.at = x.api.scene().played(row.place.entity, p);
    p.source = if (p.source == .real) .simulation else .real;
    if (!is_paused) p.since = .from(x.api.time().now(row.place.entity, p.source));
    x.put(row.place, row.clip.id, p, "Animation clock");
}

/// A play without a slot uses its clip's, so `clip` is what this slot plays.
fn find(plays: []const W.AnimationPlay, place: Place, clip: ?W.PartId) ?usize {
    return for (plays, 0..) |p, i| {
        if (p.slot.get()) |slot| {
            if (slot == place.slot) break i;
        } else if (p.clip == clip) break i;
    } else null;
}

fn playIn(x: *Animations, place: Place, clip: ?W.PartId) ?W.AnimationPlay {
    const scene = x.api.scene();
    const v = scene.view();
    if (v.table == null) return null;
    defer v.drop();
    const plays = playsOf(scene, v, place.entity);
    return plays[find(plays, place, clip) orelse return null];
}

/// Null gives the slot back to the game.
fn put(x: *Animations, place: Place, clip: ?W.PartId, p: ?W.AnimationPlay, title: []const u8) void {
    var plays = x.copyOf(place.entity) catch return;
    defer plays.deinit(x.a);
    if (find(plays.items, place, clip)) |i| {
        if (p) |to| plays.items[i] = to else _ = plays.orderedRemove(i);
    } else plays.append(x.a, p orelse return) catch return;
    x.set(place.entity, plays.items, title);
}

/// The caller frees it.
fn copyOf(x: *Animations, entity: W.EntityId) !std.ArrayList(W.AnimationPlay) {
    const scene = x.api.scene();
    const v = scene.view();
    if (v.table == null) return error.Closing;
    defer v.drop();
    var out: std.ArrayList(W.AnimationPlay) = .empty;
    try out.appendSlice(x.a, playsOf(scene, v, entity));
    return out;
}

/// As an undo step.
fn set(x: *Animations, entity: W.EntityId, plays: []const W.AnimationPlay, title: []const u8) void {
    const override = x.api.scene().components(W.AnimationOverride);
    if (plays.len == 0) {
        override.remove(entity) catch |err| if (err != error.NotFound) std.log.warn("can't stop the animations: {t}", .{err});
    } else override.set(entity, .{ .plays = .from(plays) }) catch |err| std.log.warn("can't play the animation: {t}", .{err});
    x.steps.did(title);
}

/// Every slot at once.
const All = struct {
    of: *Animations,
    entity: W.EntityId,

    fn toggle(all: *All) void {
        all.change(.toggle);
    }

    fn restart(all: *All) void {
        all.change(.restart);
    }

    fn stop(all: *All) void {
        all.of.set(all.entity, &.{}, "Stop animations");
    }

    fn change(all: *All, how: enum { toggle, restart }) void {
        const x = all.of;
        var plays = x.copyOf(all.entity) catch return;
        defer plays.deinit(x.a);
        const runs = for (plays.items) |p| {
            if (p.since.get() != null) break true;
        } else false;
        for (plays.items) |*p| switch (how) {
            .toggle => x.pause(all.entity, p, runs),
            .restart => {
                p.at = 0;
                if (p.since.get() != null) p.since = .from(x.api.time().now(all.entity, p.source));
            },
        };
        x.set(all.entity, plays.items, if (how == .restart) "Restart animations" else if (runs) "Pause animations" else "Play animations");
    }
};

const tests = struct {
    const testing = std.testing;

    test "a clip's found by the name it was picked by, though the list's changed since" {
        const clip = struct {
            fn make(id: u64, name: []const u8) W.AnimationClip {
                var one: W.AnimationClip = undefined;
                one.id = @fromBackingInt(id);
                one.version = .empty;
                one.name = .from(name);
                return one;
            }
        }.make;
        const second = clip(1, "Second");
        const name = keyOf(&second);
        try testing.expectEqual(2, placeOf(&.{ clip(1, "First"), clip(2, "Other"), second }, second.id, name));
        try testing.expectEqual(3, placeOf(&.{ clip(3, "New"), clip(1, "First"), clip(2, "Other"), second }, second.id, name));
        // That name is gone
        try testing.expectEqual(1, placeOf(&.{ clip(2, "Other"), clip(1, "First") }, second.id, name));
        try testing.expectEqual(null, placeOf(&.{clip(2, "Other")}, second.id, name));
    }

    test "a frame's gone to and shown as itself, however its time's rounded" {
        const clip: Clip = .{ .length = @as(f32, 58.0 / 30.0), .rate = 30 };
        try testing.expectEqual(58, clip.frameAt(clip.length));
        var at: f64 = 0;
        for (1..59) |frame| {
            at = @as(f32, @floatCast(clip.beside(at, true)));
            try testing.expectEqual(@as(f64, @floatFromInt(frame)), clip.frameAt(at));
        }
        try testing.expectEqual(clip.length, clip.beside(at, true));
        at = clip.beside(at, false);
        try testing.expectEqual(57, clip.frameAt(at));
        // Between two frames
        try testing.expectEqual(12, clip.frameAt(12.5 / 30.0));
        try testing.expectApproxEqAbs(12.0 / 30.0, clip.beside(12.5 / 30.0, false), 1e-9);
        try testing.expectApproxEqAbs(13.0 / 30.0, clip.beside(12.5 / 30.0, true), 1e-9);
        try testing.expectEqual(0, clip.beside(0, false));
    }
};

test {
    _ = tests;
}
