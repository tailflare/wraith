//! Details of the selected entry in the address list, where each part can be edited.

const std = @import("std");
const lib_view = @import("lib_view");
const Facts = @import("../../places/Facts.zig");
const Uses = @import("../../places/Uses.zig");
const kinds = @import("../../kinds.zig");
const units = @import("../../units.zig");
const Listing = @import("Listing.zig");
const Ui = @import("wraith_ui").Wraith.Ui;
const skry = @import("wraith").skry;
const handlers = lib_view.handlers;

const Inspector = @This();

list: *Listing,

/// Whose it shows. 0 for nothing.
id: u64 = 0,

/// The part being typed.
typing: ?Part = null,
typed: lib_view.Text = .{},

/// The part to focus next, and how many times that's happened.
starting: ?Part = null,
asked: u64 = 0,

const Part = enum { label, name, location, length, value };

pub fn deinit(x: *Inspector) void {
    x.typed.deinit();
}

/// Starts typing `part` of the selected one.
pub fn start(x: *Inspector, part: Part) void {
    x.starting = part;
    x.asked += 1;
}

pub fn build(x: *Inspector, a: std.mem.Allocator, ui_: Ui.View) !void {
    const l = x.list;
    const now_id = if (l.one()) |row| row.entry.id else 0;
    if (now_id != x.id) {
        x.finish();
        x.id = now_id;
    }
    const row = l.rowOf(x.id) orelse {
        x.typing = null;
        const none = if (l.chosen.items.len > 1) "Select just one to change it." else "Select one to change it.";
        return ui_.with(.{ .tone = .quiet }).text(none);
    };
    const e = &row.entry;
    const ui = ui_.with(.{ .key = .from(std.mem.asBytes(&x.id)), .spacing = 4 }).column();
    const f: Facts = .init(ui, a, l.shared, null);
    _ = f.heading(if (e.group) "Address group" else "Address", Listing.titleOf(row));
    try x.box(&f, "Label", .label, e.label.slice(), "");
    try x.box(&f, "Name", .name, e.name.slice(), if (e.group) "player" else "health");
    if (e.name.slice().len > 0 and row.fullName.slice().len > e.name.slice().len) f.say("", .main, row.fullName.slice());
    if (e.group) return;
    try x.box(&f, "Address", .location, e.location.slice(), "game.exe+0x10");
    const labels = try a.alloc(skry.String, kinds.all.len);
    for (labels, kinds.all) |*to, k| to.* = .from(k.label);
    f.room("Kind").with(.{ .key = .from("kind") }).choice("", @as([]const skry.String, labels), @intCast(kinds.at(e.kind)), .init(x, setKind));
    if (kinds.isWhole(e.kind)) {
        f.room("Display as").with(.{ .key = .from("look") }).choice("", &[_]skry.String{ .from("number"), .from("hex") }, @intFromBool(e.hex), .init(x, setLook));
    } else if (!kinds.isNumber(e.kind)) try x.box(&f, "Bytes", .length, units.say(a, "{d}", .{kinds.lengthOf(e)}), "");
    if (kinds.hasOrder(e.kind)) f.room("").with(.{ .key = .from("order"), .size = .small, .tip = .from("Its bytes are stored the other way round") }).toggle("Big endian", e.bigEndian, .init(x, setOrder));
    // Its text is valid until the next call
    const now = l.shared.api.addressList().read(e.id);
    const problem = try a.dupe(u8, now.problem.slice());
    const at = now.address.get();
    try x.box(&f, "Value", .value, if (problem.len > 0) "" else now.text.slice(), "");
    if (at) |to| f.say("Address", .soft, units.say(a, "0x{X}", .{to}));
    if (problem.len > 0 and e.location.slice().len > 0) f.note(.danger, problem);
    if (at) |to| try Uses.ofMemory(&f, to, kinds.sizeOf(e), e.kind, e.bigEndian);
}

/// Shows `shown` until it's typed over.
fn box(x: *Inspector, f: *const Facts, label: []const u8, part: Part, shown: []const u8, hint: []const u8) !void {
    const starts = x.starting == part;
    const key = if (starts) units.say(f.a, "{t} {d}", .{ part, x.asked }) else @tagName(part);
    const text = if (x.typing == part) x.typed.get() else shown;
    f.room(label).with(.{ .key = .from(key), .grow = 1, .on = starts }).field(hint, text, try handlers.typed(f.a, type_, .{ x, part }), .none, .init(x, done));
}

fn type_(x: *Inspector, part: Part, text: []const u8) void {
    x.typing = part;
    x.typed.set(x.list.shared.a, text) catch {};
}

fn done(x: *Inspector, escaped: bool) void {
    if (escaped) x.typing = null else x.finish();
}

/// Applies the typed text.
fn finish(x: *Inspector) void {
    const part = x.typing orelse return;
    x.typing = null;
    const l = x.list;
    const row = l.rowOf(x.id) orelse return;
    var to = row.entry;
    const text = x.typed.get();
    const bare = std.mem.trim(u8, text, " ");
    switch (part) {
        .label => to.label = .from(text),
        .name => to.name = .from(bare),
        .location => to.location = .from(bare),
        .length => to.length = std.fmt.parseInt(u32, bare, 0) catch return,
        .value => return l.setValue(x.id, text),
    }
    l.update(to);
}

fn setKind(x: *Inspector, i: u32) void {
    var to = (x.list.rowOf(x.id) orelse return).entry;
    to.kind = kinds.all[i].is;
    x.list.update(to);
}

fn setOrder(x: *Inspector, on: bool) void {
    var to = (x.list.rowOf(x.id) orelse return).entry;
    to.bigEndian = on;
    x.list.update(to);
}

fn setLook(x: *Inspector, i: u32) void {
    var to = (x.list.rowOf(x.id) orelse return).entry;
    to.hex = i == 1;
    x.list.update(to);
}
