//! The box for adding a field or enum member, or changing a field's type. Shows errors and stays open until it's valid or cancelled. Tool thread only.

const std = @import("std");
const lib_view = @import("lib_view");
const Facts = @import("../../places/Facts.zig");
const shaping = @import("shaping.zig");
const units = @import("../../units.zig");
const Building = @import("Building.zig");
const Inspector = @import("Inspector.zig");
const Rows = @import("Rows.zig");
const Ui = @import("wraith_ui").Wraith.Ui;
const handlers = lib_view.handlers;
const Text = lib_view.Text;

const NewField = @This();

/// Has what `asked` is of.
arena: std.heap.ArenaAllocator,
asked: ?Asked = null,
name: Text = .{},
type: Text = .{},

/// The offset for a struct's field, or empty to put it last.
offset: Text = .{},

/// A member's, empty for one past the last.
value: Text = .{},

/// Why the typed text isn't valid, or empty.
problem: Text = .{},

/// How many times it's been opened. Focuses the first box, or the type's after an error.
times: u64 = 0,

/// Types matching the typed text, and the memory for its rows, until the next build.
fits: []const []const u8 = &.{},
made: std.mem.Allocator = undefined,

pub const What = enum { field, member, type };

const Asked = struct {
    what: What,
    of: Building.Of,
    row: Rows.Row,
    has_offset: bool,
};

const wide = 460;

/// As much of the types that fit is seen at once.
const listed_h = 168;
const listed_row = 24;

pub fn deinit(n: *NewField) void {
    for ([_]*Text{ &n.name, &n.type, &n.offset, &n.value, &n.problem }) |t| t.deinit();
    n.arena.deinit();
}

/// Asks for what `row` adds to `of`, or replaces, with its starting name and value.
pub fn ask(n: *NewField, what: What, row: Rows.Row, of: Building.Of, name: []const u8, is: []const u8) !void {
    const a = n.arena.child_allocator;
    n.asked = null;
    _ = n.arena.reset(.retain_capacity);
    const k = n.arena.allocator();
    try n.name.set(a, name);
    try n.type.set(a, is);
    try n.value.set(a, "");
    try n.problem.set(a, "");
    var buf: [16]u8 = undefined;
    try n.offset.set(a, if (of.offset) |at| std.fmt.bufPrint(&buf, "0x{X}", .{at}) catch unreachable else "");
    n.asked = .{
        .what = what,
        .of = .{ .file = try k.dupe(u8, of.file), .type = try k.dupe(u8, of.type), .name = try k.dupe(u8, of.name), .next_at = of.next_at },
        .row = .{ .key = row.key, .what = row.what, .name = "", .in = row.in },
        .has_offset = what == .field and (row.what == .gap or row.places),
    };
    n.times += 1;
}

/// Over everything in the window, while it's asking.
pub fn build(n: *NewField, x: *Inspector, a: std.mem.Allocator, ui: Ui.View) !void {
    n.fits = &.{};
    n.made = a;
    const asked = n.asked orelse return;
    const d = ui.with(.{ .key = .from("new field"), .width = wide, .spacing = 8 }).dialog(switch (asked.what) {
        .field => "NEW FIELD",
        .member => "NEW MEMBER",
        .type => "CHANGE TYPE",
    }, .init(n, cancel));
    const f: Facts = .init(d, a, x.shared, null);
    const problem = n.problem.get();
    const at_type = asked.what == .type or (problem.len > 0 and asked.what == .field);
    if (asked.what != .type) try n.box(x, &f, "Name", "", &n.name, !at_type);
    if (asked.what == .member) try n.box(x, &f, "Value", "Next value", &n.value, false) else {
        try n.box(x, &f, "Type", "Like f32 or *Enemy", &n.type, at_type);
        n.fits = try fitting(a, try shaping.types(a, &x.known), trimmed(&n.type));
        if (n.fits.len > 0) d.with(.{ .key = .from("types") }).scroll(listed_h).list(n.fits.len, listed_row, .init(n, typeRow));
    }
    if (asked.has_offset) try n.box(x, &f, "Offset", "At the end", &n.offset, false);
    if (problem.len > 0) f.note(.danger, problem);
    const answers = d.with(.{ .key = .from("answers"), .spacing = 6 }).row();
    answers.gap();
    answers.with(.{ .tone = .main, .enabled = n.isReady() }).button(if (asked.what == .type) "Change" else "Add", try handlers.press(a, finish, .{ n, x }));
    answers.button("Cancel", .init(n, cancel));
}

fn box(n: *NewField, x: *Inspector, f: *const Facts, label: []const u8, hint: []const u8, text: *Text, has_keys: bool) !void {
    // Its own each time it's asked, so it has the keyboard again
    const key = if (has_keys) units.say(f.a, "{s} {d}", .{ label, n.times }) else label;
    f.room(label).with(.{ .key = .from(key), .grow = 1, .on = has_keys }).field(hint, text.get(), try handlers.typed(f.a, setText, .{ n, text }), try handlers.typed(f.a, entered, .{ n, x }), .none);
}

fn setText(n: *NewField, text: *Text, to: []const u8) void {
    text.set(n.arena.child_allocator, to) catch {};
}

fn entered(n: *NewField, x: *Inspector, _: []const u8) void {
    if (n.isReady()) n.finish(x);
}

/// The ones containing `typed`, or none once it matches one.
fn fitting(a: std.mem.Allocator, all: []const []const u8, typed: []const u8) ![]const []const u8 {
    var out: std.ArrayList([]const u8) = .empty;
    for (all) |one| {
        if (std.mem.eql(u8, one, typed)) return &.{};
        if (std.ascii.findIgnoreCase(one, typed) != null) try out.append(a, one);
    }
    return out.items;
}

fn typeRow(n: *NewField, ui: Ui.View, i: u64) void {
    if (i >= n.fits.len) return;
    const one = n.fits[@intCast(i)];
    ui.with(.{ .tone = .main, .grow = 1, .cut = true }).text(one);
    lib_view.parts.option(ui, false, handlers.press(n.made, setText, .{ n, &n.type, one }) catch return);
}

fn isReady(n: *const NewField) bool {
    const asked = n.asked orelse return false;
    return trimmed(&n.name).len > 0 and (asked.what == .member or trimmed(&n.type).len > 0);
}

fn cancel(n: *NewField) void {
    n.asked = null;
}

fn finish(n: *NewField, x: *Inspector) void {
    const asked = n.asked orelse return;
    n.put(x, asked) catch |err| {
        n.problem.set(n.arena.child_allocator, units.say(n.made, "{s}.", .{x.building.why(err)})) catch {};
        n.times += 1;
        return;
    };
    x.pick(if (asked.what == .type) asked.row.key else Rows.beside(asked.row, trimmed(&n.name)));
    n.asked = null;
}

fn put(n: *NewField, x: *Inspector, asked: Asked) !void {
    var of = asked.of;
    if (asked.what == .type) return x.building.retype(of, trimmed(&n.type));
    of.name = trimmed(&n.name);
    if (asked.what == .member) return x.building.addMember(of, trimmed(&n.value));
    const offset = trimmed(&n.offset);
    if (asked.has_offset and offset.len > 0) of.offset = try Building.bytesIn(offset);
    try x.building.addField(of, trimmed(&n.type));
}

fn trimmed(t: *const Text) []const u8 {
    return std.mem.trim(u8, t.get(), " ");
}

const tests = struct {
    test fitting {
        var arena: std.heap.ArenaAllocator = .init(std.testing.allocator);
        defer arena.deinit();
        const all = [_][]const u8{ "i32", "u32", "Enemy", "*Enemy" };
        try std.testing.expectEqual(2, (try fitting(arena.allocator(), &all, "enem")).len);
        try std.testing.expectEqual(4, (try fitting(arena.allocator(), &all, "")).len);
        try std.testing.expectEqual(0, (try fitting(arena.allocator(), &all, "Enemy")).len);
    }
};

test {
    _ = tests;
}
