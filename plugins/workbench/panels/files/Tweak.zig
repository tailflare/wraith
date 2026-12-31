//! The selected tweak or group: Edit changes what's written, and Play is what the player gets.

const std = @import("std");
const skry = @import("wraith_ui").skry;
const handlers = @import("lib_view").handlers;
const Tweaks = @import("shared_tweaks");
const Facts = @import("plugins_shared").Facts;
const Shared = @import("../../Shared.zig");
const units = @import("plugins_shared").units;
const Ui = @import("wraith_ui").Wraith.Ui;
const W = @import("wraith").Wraith;

const Writing = @import("Writing.zig");

const Tweak = @This();

shared: *Shared,
writing: Writing,
play: Tweaks.Play,

/// When its data was last looked at.
looked: ?u64 = null,

/// Nanoseconds between looks at its data, which the game may change.
const every = 200 * std.time.ns_per_ms;

pub fn init(shared: *Shared) Tweak {
    return .{ .shared = shared, .writing = .init(shared), .play = .{ .a = shared.a, .api = shared.api } };
}

pub fn deinit(p: *Tweak) void {
    p.writing.deinit();
    p.play.deinit();
}

/// Shows the tweak with this id.
pub fn show(p: *Tweak, id: []const u8) void {
    if (std.mem.eql(u8, p.play.id.get(), id)) return;
    p.writing.leave();
    p.writing.renamed = false;
    p.play.show(id);
}

pub fn shown(p: *const Tweak) ?*const W.TweakInfo {
    return p.shared.tweaks.of(p.play.id.get());
}

/// Adds its commands, wherever it's shown. `a` lasts until the next build.
pub fn put(p: *Tweak, a: std.mem.Allocator, ui: Ui.View, t: *const W.TweakInfo) !void {
    try p.play.put(a, ui, t, p.shared.keys.panel.now.turn.slice(), listen, p);
    const files = try a.alloc([]const u8, t.places.len);
    for (files, t.places.slice()) |*to, at| to.* = try a.dupe(u8, at.file.slice());
    ui.with(.{ .enabled = t.on or t.isPartOn, .tip = .from("Restart its active tweaks with the changes") }).command("Run again", &.{}, try handlers.press(a, again, .{ p, files }));
}

fn again(p: *Tweak, files: []const []const u8) void {
    for (files) |path| p.shared.running.scripts.run(path);
}

/// The next key pressed is its.
fn listen(p: *Tweak, id: []const u8) void {
    p.show(id);
    p.setPlays(1);
    p.play.ask(id);
    p.shared.opens_details = true;
}

/// Its shortcut as written, or empty, in `a`.
pub fn keyOf(p: *const Tweak, a: std.mem.Allocator, t: *const W.TweakInfo) []const u8 {
    return Tweaks.keyOf(a, p.shared.api.input(), t);
}

pub fn build(p: *Tweak, a: std.mem.Allocator, ui: Ui.View) !void {
    // It has another id once it's renamed
    if (p.writing.renamed) {
        p.writing.renamed = false;
        p.play.show(p.writing.id.get());
    }
    const t = p.shown() orelse return ui.with(.{ .tone = .quiet }).text("Select a tweak in Project to change it.");
    const id = try a.dupe(u8, t.id.slice());
    const values = t.values.slice();
    const now = units.nanos(p.shared.api);
    if (values.len > 0 and (p.looked == null or now - p.looked.? > every)) {
        p.looked = now;
        p.shared.tweaks.stale = true;
    }
    // Text typed for one isn't for the next
    const f: Facts = .init(ui.with(.{ .key = .from(id), .spacing = 4 }).column(), a, &p.shared.common, null);
    // Only the project's can be written
    const writes = t.plugin.len == 0 and t.places.len > 0;
    if (writes) f.ui.tabs(&[_]skry.String{ .from("Edit"), .from("Play") }, @intFromBool(p.shared.plays), .init(p, setPlays));
    const edits = writes and !p.shared.plays;
    try p.heading(&f, t, edits);
    if (edits) {
        p.writing.show(t);
        try p.writing.build(a, f.ui);
        return p.put(a, ui, t);
    }
    try p.play.build(a, f.ui, t);
    const in = f.head("written", "Written in");
    for (t.places.slice(), 0..) |at, i| {
        const to = in.room(if (i == 0) "File" else "").with(.{ .key = .from(std.mem.asBytes(&i)), .grow = 1, .tip = .from("Go there") }).row();
        to.with(.{ .tone = .main, .grow = 1, .cut = true }).text(units.say(a, "{s}:{d}", .{ std.fs.path.basenamePosix(at.file.slice()), at.line }));
        to.press(try handlers.press(a, goTo, .{ p, try a.dupe(u8, at.file.slice()), at.line }));
    }
    try p.put(a, ui, t);
}

fn setPlays(p: *Tweak, to: u32) void {
    p.writing.leave();
    p.shared.plays = to == 1;
}

fn goTo(p: *Tweak, path: []const u8, line: u32) void {
    p.shared.edit = .{ .path = path, .problem = .{ .file = .from(path), .line = line, .message = .empty } };
}

fn heading(p: *Tweak, f: *const Facts, t: *const W.TweakInfo, edits: bool) !void {
    const kind = if (t.kind == .group) "Group" else "Tweak";
    const file = if (t.places.len == 1) std.fs.path.basenamePosix(t.places.slice()[0].file.slice()) else units.say(f.a, "{d} files", .{t.places.len});
    const in = if (p.shared.tweaks.of(t.parent.slice())) |g| g.title.slice() else "";
    const place = units.say(f.a, "in {s}{s}{s}", .{ file, if (in.len > 0) ", " else "", in });
    // Its title and help are boxes when it's edited
    const tools = if (edits) f.heading(place, kind) else f.heading(units.say(f.a, "{s} {s}", .{ kind, place }), t.title.slice());
    try p.play.switchIn(f.a, tools, t);
    // Play says these itself
    if (!edits) return;
    if (t.onBy.len > 0) f.note(.soft, units.say(f.a, "Turned on by {s}", .{t.onBy.slice()}));
    p.play.problems(f.ui, t);
}
