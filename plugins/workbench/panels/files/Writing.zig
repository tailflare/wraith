//! Details' Edit tab: what's written for a tweak or group, changed in its file. Tool thread only.

const std = @import("std");
const copied = @import("lib_memory").copied;
const lib_view = @import("lib_view");
const skry = @import("wraith_ui").skry;
const attributes = @import("attributes.zig");
const Building = @import("../declarations/Building.zig");
const Facts = @import("plugins_shared").Facts;
const Shared = @import("../../Shared.zig");
const units = @import("plugins_shared").units;
const Ui = @import("wraith_ui").Wraith.Ui;
const W = @import("wraith").Wraith;
const Text = lib_view.Text;
const handlers = lib_view.handlers;

const Writing = @This();

shared: *Shared,
building: Building,

/// The tweak's id, and where it's written.
id: Text = .{},
file: Text = .{},

/// Holds the rest, from the project as of `changes`.
arena: std.heap.ArenaAllocator,
changes: ?u32 = null,
text: []const u8 = "",
part: ?W.SyntaxPart = null,

/// Where the namespace it's in starts, or null for the file.
in: ?u32 = null,
its: []const W.SyntaxPart = &.{},

/// What's being typed, and its text so far.
typing: ?Cell = null,
typed: Text = .{},

/// The value with all its settings shown, by name.
open: Text = .{},

/// Why the last change failed, or empty.
problem: Text = .{},

/// It was renamed, so `id` is another.
renamed: bool = false,

const follows = [_][]const u8{ "both", "on", "off", "none" };

/// The tweak's own, or the `at`th thing in it, from 1.
const Cell = struct { at: usize, which: Which };

const Which = union(enum) { name, type, attribute: attributes.Which };

const Adding = enum { value, patch, inject, js, lua, tweak, group, beside };

pub fn init(shared: *Shared) Writing {
    return .{ .shared = shared, .building = .{ .shared = shared }, .arena = .init(shared.a) };
}

pub fn deinit(w: *Writing) void {
    for ([_]*Text{ &w.id, &w.file, &w.typed, &w.open, &w.problem }) |t| t.deinit();
    w.building.deinit();
    w.arena.deinit();
}

/// Writes what's being typed, before something else is shown.
pub fn leave(w: *Writing) void {
    if (w.typing) |cell| w.finish(cell, false);
}

/// Shows another tweak.
pub fn show(w: *Writing, t: *const W.TweakInfo) void {
    const file = if (t.places.len > 0) t.places.slice()[0].file.slice() else "";
    if (std.mem.eql(u8, w.id.get(), t.id.slice()) and std.mem.eql(u8, w.file.get(), file)) return;
    w.leave();
    w.id.set(w.shared.a, t.id.slice()) catch return;
    w.file.set(w.shared.a, file) catch return;
    w.open.clear();
    w.problem.clear();
    w.changes = null;
}

/// Shows all of a value's settings.
pub fn opens(w: *Writing, name: []const u8) void {
    w.open.set(w.shared.a, name) catch {};
}

fn syntax(w: *const Writing) W.Syntax {
    return w.shared.api.syntax();
}

/// Reads it again if the project has changed.
fn read(w: *Writing) !void {
    const project = w.shared.api.project();
    const now = project.changes();
    if (w.changes == now) return;
    w.changes = now;
    _ = w.arena.reset(.retain_capacity);
    w.part = null;
    w.its = &.{};
    w.text = "";
    const a = w.arena.allocator();
    w.text = try a.dupe(u8, try project.read(w.file.get()));
    // A group's id has no file
    const id = w.id.get();
    const path = w.file.get();
    const name = try a.dupe(u8, std.mem.trimStart(u8, if (std.mem.startsWith(u8, id, path)) id[path.len..] else id, "/"));
    std.mem.replaceScalar(u8, name, '/', '.');
    if (!try w.find(a, null, name)) return;
    if (w.part.?.kind == .namespace) w.its = try copied(a, try w.syntax().inside(w.text, w.part.?.start));
}

/// The project's as it was read.
fn isFresh(w: *const Writing) bool {
    return w.changes == w.shared.api.project().changes();
}

fn find(w: *Writing, a: std.mem.Allocator, in: ?u32, name: []const u8) !bool {
    const all = try copied(a, try w.syntax().inside(w.text, in));
    for (all) |one| {
        const its = one.name.slice();
        if (std.mem.eql(u8, its, name) and attributes.kindOf(&one) != null) {
            w.part = one;
            w.in = in;
            return true;
        }
        if (one.kind == .namespace and name.len > its.len and std.mem.startsWith(u8, name, its) and name[its.len] == '.' and try w.find(a, one.start, name)) return true;
    }
    return false;
}

fn at(w: *const Writing, i: usize) ?*const W.SyntaxPart {
    if (i == 0) return if (w.part) |*part| part else null;
    return if (i <= w.its.len) &w.its[i - 1] else null;
}

/// Puts `edits` in the file as one step. Each is made from what the last left.
fn write(w: *Writing, what: []const u8, name: []const u8, edits: anytype) void {
    w.problem.clear();
    w.tryWrite(what, name, edits) catch |err| w.problem.set(w.shared.a, w.building.why(err)) catch {};
}

fn tryWrite(w: *Writing, what: []const u8, name: []const u8, edits: anytype) !void {
    var arena: std.heap.ArenaAllocator = .init(w.shared.a);
    defer arena.deinit();
    const a = arena.allocator();
    var text = w.text;
    inline for (edits) |one| {
        const e: W.SyntaxEdit = try @call(.auto, @field(W.Syntax, @tagName(one[0])), .{ w.syntax(), text } ++ one[1]);
        text = try std.mem.concat(a, u8, &.{ text[0..e.start], e.text.slice(), text[e.end..] });
    }
    try w.put(what, name, text);
}

fn put(w: *Writing, what: []const u8, name: []const u8, text: []const u8) !void {
    try w.building.write(w.file.get(), w.text, text);
    w.building.step(what, name);
}

fn finish(w: *Writing, cell: Cell, escaped: bool) void {
    const now = w.typing orelse return;
    if (!std.meta.eql(now, cell)) return;
    w.typing = null;
    if (!escaped) w.take(cell, std.mem.trim(u8, w.typed.get(), " \t"));
}

/// Writes `to` as `cell`.
fn take(w: *Writing, cell: Cell, to: []const u8) void {
    // Something else could be there now
    if (cell.at > 0 and !w.isFresh()) return;
    w.read() catch return;
    const part = w.at(cell.at) orelse return;
    const name = attributes.shortOf(part.name.slice());
    switch (cell.which) {
        .name => {
            if (to.len == 0 or std.mem.eql(u8, to, name)) return;
            w.write("Rename", name, .{.{ .setName, .{ part.start, to } }});
            if (w.problem.get().len > 0) return;
            if (cell.at == 0) w.move(to) catch {} else if (std.mem.eql(u8, w.open.get(), name)) w.opens(to);
        },
        .type => if (to.len > 0 and !std.mem.eql(u8, to, part.type.slice())) w.write("Change the type of", name, .{.{ .setType, .{ part.start, to } }}),
        .attribute => |which| w.attribute(part, which, to),
    }
}

fn attribute(w: *Writing, part: *const W.SyntaxPart, which: attributes.Which, to: []const u8) void {
    w.problem.clear();
    w.tryAttribute(part, which, to) catch |err| w.problem.set(w.shared.a, if (err == error.NotANumber) "not a number" else w.building.why(err)) catch {};
}

fn tryAttribute(w: *Writing, part: *const W.SyntaxPart, which: attributes.Which, to: []const u8) !void {
    var arena: std.heap.ArenaAllocator = .init(w.shared.a);
    defer arena.deinit();
    const a = arena.allocator();
    const e = try attributes.edit(a, w.syntax(), w.text, part, which, to) orelse return;
    try w.put("Change", attributes.shortOf(part.name.slice()), try std.mem.concat(a, u8, &.{ w.text[0..e.start], e.text.slice(), w.text[e.end..] }));
}

/// Its id has the name last.
fn move(w: *Writing, name: []const u8) !void {
    const a = w.shared.a;
    const id = w.id.get();
    const start = if (std.mem.findScalarLast(u8, id, '/')) |i| i + 1 else 0;
    const to = try std.mem.concat(a, u8, &.{ id[0..start], name });
    defer a.free(to);
    try w.id.set(a, to);
    w.changes = null;
    w.renamed = true;
}

pub fn build(w: *Writing, a: std.mem.Allocator, ui: Ui.View) !void {
    const f: Facts = .init(ui, a, &w.shared.common, null);
    if (w.read()) {} else |err| return f.note(.quiet, units.say(a, "Fix the file's errors to edit it here: {s}", .{w.shared.why(err)}));
    const part = w.at(0) orelse return f.note(.quiet, "It isn't in the file any more.");
    if (w.problem.get().len > 0) f.note(.danger, w.problem.get());
    const kind = attributes.kindOf(part) orelse return;
    const is_group = std.mem.eql(u8, kind, "Group");
    try w.box(&f, f.room("Title"), 0, .{ .attribute = .title }, attributes.shortOf(part.name.slice()));
    try w.box(&f, f.ui.with(.{ .spacing = 4, .tip = .from("Its name in code. Renaming it resets the player's key and values.") }).named("Name"), 0, .name, "");
    const kinds = f.room("Kind");
    if (part.kind == .namespace) {
        kinds.with(.{ .key = .from("kind"), .grow = 1 }).choice("", &[_]skry.String{ .from("Tweak"), .from("Group") }, @intFromBool(is_group), .init(w, setGroup));
    } else kinds.with(.{ .tone = .soft }).text(kind);
    if (is_group) {
        const labels = [_]skry.String{ .from("Turns them on and off"), .from("Only turns them on"), .from("Only turns them off"), .from("Leaves them alone") };
        const now = try attributes.now(a, part, .children);
        const i = for (follows, 0..) |one, i| {
            if (std.mem.eql(u8, one, attributes.shortOf(now))) break i;
        } else 0;
        f.ui.with(.{ .spacing = 4, .tip = .from("What its switch does to the tweaks in it") }).named("Its tweaks").with(.{ .key = .from("children"), .grow = 1 }).choice("", &labels, @intCast(i), .init(w, setChildren));
    }
    if (!is_group) {
        const once = isOnce(try attributes.now(a, part, .mode));
        f.ui.with(.{ .spacing = 4, .tip = .from("Once runs it, then undoes everything it did") }).named("Mode").with(.{ .key = .from("mode"), .grow = 1 }).choice("", &[_]skry.String{ .from("Toggle"), .from("Once") }, @intFromBool(once), .init(w, setMode));
        if (once and w.onlyPatches()) f.note(.quiet, "It only has patches, which are undone right away. Add a script, or use Toggle.");
    }
    const key = try attributes.now(a, part, .key);
    f.ui.with(.{ .spacing = 4, .tip = .from("The player can change it") }).named("Default key").with(.{ .key = .from("key"), .grow = 1 }).chord("", key, try handlers.chorded(a, setKey, .{w}));
    try w.box(&f, f.room("Help"), 0, .{ .attribute = .doc }, "What it does");
    if (part.kind == .namespace) {
        try w.values(&f, is_group);
        try w.code(&f);
        try w.others(&f, is_group);
    }
    const last = ui.with(.{ .key = .from("last"), .spacing = 6 }).row();
    last.with(.{ .icon = .from("plus"), .tip = .from("In the same file, beside this one") }).button("New tweak", try handlers.press(a, add, .{ w, Adding.beside }));
    last.gap();
    last.with(.{ .tone = .danger, .icon = .from("trash") }).button("Delete", try handlers.press(a, remove, .{ w, @as(usize, 0) }));
}

fn values(w: *Writing, f: *const Facts, is_group: bool) !void {
    const s = f.head("values", if (is_group) "Shared values" else "Values");
    s.ui.corner().with(.{ .icon = .from("plus"), .tone = .quiet, .tip = .from("Add a value") }).button("", try handlers.press(f.a, add, .{ w, Adding.value }));
    var any = false;
    for (w.its, 1..) |*one, i| {
        if (one.kind != .variable) continue;
        any = true;
        const name = attributes.shortOf(one.name.slice());
        const is_open = std.mem.eql(u8, name, w.open.get());
        const label = try attributes.now(f.a, one, .label);
        const row = s.ui.with(.{ .key = .from(name), .spacing = 4 }).row();
        try w.goes(f.a, row, i, "Go to it", if (label.len > 0) label else name, one.type.slice());
        row.with(.{ .key = .from("more"), .icon = .from("sliders-horizontal"), .tone = .quiet, .on = is_open, .tip = .from("Label, range and more") }).button("", try handlers.press(f.a, turn, .{ w, i }));
        try w.removes(f.a, row, i);
        const its = s.under(units.say(f.a, "settings {s}", .{name}));
        try w.box(&its, its.room("Name"), i, .name, "");
        try w.box(&its, its.room("Type"), i, .type, "");
        // A place in the game has none
        if (one.value.get() != null) try w.box(&its, its.room("Default"), i, .{ .attribute = .start }, "");
        if (is_open) try w.settings(&its, one, i);
    }
    if (!any) s.note(.quiet, "None. Add one for the player to change, or for its code to use.");
}

fn settings(w: *Writing, more: *const Facts, one: *const W.SyntaxPart, i: usize) !void {
    try w.box(more, more.room("Label"), i, .{ .attribute = .label }, attributes.shortOf(one.name.slice()));
    try w.box(more, more.room("Help"), i, .{ .attribute = .doc }, "What it does");
    const value = one.value.get() orelse return;
    if (value.quoted or !attributes.isNumber(value.text.slice())) return;
    const ends = more.room("Range");
    try w.box(more, ends, i, .{ .attribute = .least }, "Min");
    ends.with(.{ .tone = .quiet }).text("to");
    try w.box(more, ends, i, .{ .attribute = .most }, "Max");
    try w.box(more, more.room("Step"), i, .{ .attribute = .step }, "");
    try w.box(more, more.room("Unit"), i, .{ .attribute = .unit }, "Like % or ms");
    try w.box(more, more.room("Choices"), i, .{ .attribute = .choices }, "Like Off, On or 5: Five");
}

fn code(w: *Writing, f: *const Facts) !void {
    const s = f.head("code", "Code");
    const menu = s.ui.corner().with(.{ .key = .from("add"), .icon = .from("plus"), .tone = .quiet, .tip = .from("Add code") }).menu("");
    inline for (.{ .{ "Patch", Adding.patch }, .{ "Inject", Adding.inject }, .{ "JavaScript", Adding.js }, .{ "Lua", Adding.lua } }) |x| menu.command(x[0], &.{}, try handlers.press(f.a, add, .{ w, x[1] }));
    var any = false;
    for (w.its, 1..) |*one, i| {
        if (one.kind != .code) continue;
        any = true;
        const patch = attributes.patchOf(one);
        const row = s.ui.with(.{ .key = .from(std.mem.asBytes(&i)), .spacing = 4 }).row();
        try w.goes(f.a, row, i, "Go to its code", patch orelse "Script", one.name.slice());
        try w.removes(f.a, row, i);
        const which = patch orelse continue;
        const more = s.under(units.say(f.a, "settings {d}", .{i}));
        try w.box(&more, more.room("Address"), i, .{ .attribute = .at }, "Like game.exe+0x1234 or Sig(\"48 8B\")");
        if (!std.mem.eql(u8, which, "Patch")) continue;
        try w.box(&more, more.room("Expects"), i, .{ .attribute = .expect }, "The bytes or asm there now");
        try w.box(&more, more.room("Size"), i, .{ .attribute = .size }, "Bytes, or as needed");
    }
    if (!any) s.note(.quiet, "None. A patch or script here is active while it's on.");
}

/// What's in it that isn't a value or code: a group's tweaks, and any types and functions.
fn others(w: *Writing, f: *const Facts, is_group: bool) !void {
    const count = for (w.its) |*one| {
        if (one.kind != .variable and one.kind != .code) break true;
    } else false;
    if (!count and !is_group) return;
    const s = f.head("others", if (is_group) "In this group" else "Also in it");
    if (is_group) {
        const menu = s.ui.corner().with(.{ .key = .from("add"), .icon = .from("plus"), .tone = .quiet, .tip = .from("Add to the group") }).menu("");
        menu.command("Tweak", &.{}, try handlers.press(f.a, add, .{ w, Adding.tweak }));
        menu.command("Group", &.{}, try handlers.press(f.a, add, .{ w, Adding.group }));
    }
    for (w.its, 1..) |*one, i| {
        if (one.kind == .variable or one.kind == .code) continue;
        const row = s.ui.with(.{ .key = .from(std.mem.asBytes(&i)), .spacing = 4 }).row();
        const title = if (attributes.kindOf(one) != null) try attributes.now(f.a, one, .title) else "";
        try w.goes(f.a, row, i, "Go to it", if (title.len > 0) title else attributes.shortOf(one.name.slice()), attributes.kindOf(one) orelse @tagName(one.kind));
        try w.removes(f.a, row, i);
    }
}

/// A link to where it's written, with `about` after it.
fn goes(w: *Writing, a: std.mem.Allocator, row: Ui.View, i: usize, tip: []const u8, name: []const u8, about: []const u8) !void {
    const said = row.with(.{ .key = .from("go"), .grow = 1, .spacing = 6, .tip = .from(tip) }).row();
    said.with(.{ .tone = .main }).text(name);
    said.with(.{ .tone = .quiet, .grow = 1, .cut = true }).text(about);
    said.press(try handlers.press(a, goTo, .{ w, i }));
}

fn removes(w: *Writing, a: std.mem.Allocator, row: Ui.View, i: usize) !void {
    row.with(.{ .key = .from("remove"), .icon = .from("trash"), .tone = .quiet, .tip = .from("Delete") }).button("", try handlers.press(a, remove, .{ w, i }));
}

fn box(w: *Writing, f: *const Facts, ui: Ui.View, i: usize, which: Which, hint: []const u8) !void {
    const cell: Cell = .{ .at = i, .which = which };
    const part = w.at(i).?;
    const now = if (w.typing != null and std.meta.eql(w.typing.?, cell)) w.typed.get() else switch (which) {
        .name => attributes.shortOf(part.name.slice()),
        .type => part.type.slice(),
        .attribute => |x| try attributes.now(f.a, part, x),
    };
    const key = switch (which) {
        .attribute => |x| @tagName(x),
        else => @tagName(which),
    };
    ui.with(.{ .key = .from(key), .grow = 1 }).field(hint, now, try handlers.typed(f.a, type_, .{ w, cell }), .none, try handlers.finished(f.a, finish, .{ w, cell }));
}

fn type_(w: *Writing, cell: Cell, text: []const u8) void {
    w.typed.set(w.shared.a, text) catch return;
    w.typing = cell;
}

/// Shows a value's settings, or hides them.
fn turn(w: *Writing, i: usize) void {
    const name = attributes.shortOf((w.at(i) orelse return).name.slice());
    if (std.mem.eql(u8, name, w.open.get())) w.open.clear() else w.opens(name);
}

fn setKey(w: *Writing, text: []const u8) void {
    w.take(.{ .at = 0, .which = .{ .attribute = .key } }, std.mem.trim(u8, text, " "));
}

fn setChildren(w: *Writing, i: u32) void {
    w.take(.{ .at = 0, .which = .{ .attribute = .children } }, if (i == 0) "" else follows[i]);
}

fn isOnce(mode: []const u8) bool {
    return std.mem.eql(u8, attributes.shortOf(mode), "once");
}

fn setMode(w: *Writing, i: u32) void {
    w.take(.{ .at = 0, .which = .{ .attribute = .mode } }, if (i == 0) "" else "once");
}

/// Whether it has code, and it's all patches and injects.
fn onlyPatches(w: *const Writing) bool {
    var any = false;
    for (w.its) |*one| if (one.kind == .code) {
        if (attributes.patchOf(one) == null) return false;
        any = true;
    };
    return any;
}

fn setGroup(w: *Writing, to: u32) void {
    w.read() catch return;
    const part = w.at(0) orelse return;
    const now = attributes.kindOf(part) orelse return;
    const wanted: []const u8 = if (to == 1) "Group" else "Tweak";
    if (std.mem.eql(u8, now, wanted)) return;
    // A group has no mode
    const said = attributes.find(part, now).?.arguments.slice();
    var title = said[0..@min(said.len, 1)];
    if (title.len > 0 and std.mem.eql(u8, title[0].name.slice(), "mode")) title = said[1..];
    const start = part.start;
    const name = attributes.shortOf(part.name.slice());
    const made: W.SyntaxAttribute = .{ .name = .from(wanted), .arguments = .from(title) };
    // Only a group has it
    if (attributes.find(part, "Children") != null) {
        w.write("Change", name, .{ .{ .setAttribute, .{ start, made } }, .{ .removeAttribute, .{ start, now } }, .{ .removeAttribute, .{ start, "Children" } } });
    } else w.write("Change", name, .{ .{ .setAttribute, .{ start, made } }, .{ .removeAttribute, .{ start, now } } });
}

fn add(w: *Writing, what: Adding) void {
    w.problem.clear();
    w.tryAdd(what) catch |err| w.problem.set(w.shared.a, w.building.why(err)) catch {};
}

fn tryAdd(w: *Writing, what: Adding) !void {
    try w.read();
    const part = w.at(0) orelse return;
    var arena: std.heap.ArenaAllocator = .init(w.shared.a);
    defer arena.deinit();
    const a = arena.allocator();
    const start = if (what == .beside) w.in else part.start;
    const there = if (what == .beside) try copied(a, try w.syntax().inside(w.text, w.in)) else w.its;
    const name = try unused(a, there, switch (what) {
        .value => "value",
        .group => "NewGroup",
        else => "NewTweak",
    });
    const written = switch (what) {
        .value => try std.fmt.allocPrint(a, "static {s}: i32 = 1;", .{name}),
        .patch => "[Patch(\"\")]\ncode asm {\n    nop\n}",
        .inject => "[Inject(\"\")]\ncode asm {\n    nop\n}",
        .js => "code js {\n    print(\"on\");\n}",
        .lua => "code lua {\n    print(\"on\")\n}",
        .group => try std.fmt.allocPrint(a, "[Group(\"New group\")]\nnamespace {s} {{\n}}", .{name}),
        .tweak, .beside => try std.fmt.allocPrint(a, "[Tweak(\"New tweak\")]\nnamespace {s} {{\n}}", .{name}),
    };
    const e: W.SyntaxEdit = try w.syntax().add(w.text, start, written);
    const place = e.start + @as(u32, @intCast(std.mem.findNone(u8, e.text.slice(), " \t\r\n") orelse 0));
    try w.put("Add", if (what == .value or what == .group or what == .tweak or what == .beside) name else @tagName(what), try std.mem.concat(a, u8, &.{ w.text[0..e.start], e.text.slice(), w.text[e.end..] }));
    switch (what) {
        .value => w.opens(name),
        // Its address is next
        .patch, .inject => {},
        else => w.shared.edit = .{ .path = w.file.get(), .place = place },
    }
}

/// `name`, with a number if something there has it.
fn unused(a: std.mem.Allocator, all: []const W.SyntaxPart, name: []const u8) ![]const u8 {
    var out = name;
    var n: usize = 2;
    while (true) : (n += 1) {
        for (all) |*one| {
            if (std.mem.eql(u8, attributes.shortOf(one.name.slice()), out)) break;
        } else return out;
        out = try std.fmt.allocPrint(a, "{s}{d}", .{ name, n });
    }
}

fn remove(w: *Writing, i: usize) void {
    w.typing = null;
    if (!w.isFresh()) return;
    const part = w.at(i) orelse return;
    w.write("Delete", attributes.shortOf(part.name.slice()), .{.{ .removeDeclaration, .{part.start} }});
}

fn goTo(w: *Writing, i: usize) void {
    const part = w.at(i) orelse return;
    w.shared.edit = .{ .path = w.file.get(), .place = part.start };
}

const tests = struct {
    test unused {
        var arena: std.heap.ArenaAllocator = .init(std.testing.allocator);
        defer arena.deinit();
        const all = [_]W.SyntaxPart{ .{ .kind = .variable, .name = .from("A.value"), .doc = .empty, .start = 0, .end = 0, .attributes = .empty, .value = .none }, .{ .kind = .variable, .name = .from("A.value2"), .doc = .empty, .start = 0, .end = 0, .attributes = .empty, .value = .none } };
        try std.testing.expectEqualStrings("value3", try unused(arena.allocator(), &all, "value"));
        try std.testing.expectEqualStrings("speed", try unused(arena.allocator(), &all, "speed"));
    }
};

test {
    _ = tests;
    _ = attributes;
}
