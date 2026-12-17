//! Edits a field's or variable's label, default, range and step in the file's text, at the cursor.

const std = @import("std");
const lib_view = @import("lib_view");
const handlers = lib_view.handlers;
const Facts = @import("../../places/Facts.zig");
const Cursor = @import("Cursor.zig");
const Shared = @import("../../Shared.zig");
const Source = @import("Source.zig");
const Ui = @import("wraith_ui").Wraith.Ui;
const W = @import("wraith").Wraith;
const Text = lib_view.Text;

const Written = @This();

shared: *Shared,

/// The part being typed, and its text so far.
typing: ?Part = null,
text: Text = .{},

/// Frames since it was last visible. Typing ends when it's hidden.
unseen: u8 = 0,

/// Why the last change failed, or empty.
problem: Text = .{},

pub const Part = enum { label, start, least, most, step };

pub fn deinit(x: *Written) void {
    x.text.deinit();
    x.problem.deinit();
}

/// For another.
pub fn clear(x: *Written) void {
    x.typing = null;
    x.problem.clear();
}

/// It's being typed in, so it has to stay.
pub fn isBusy(x: *const Written) bool {
    return x.typing != null and x.unseen <= 2;
}

/// Whether `part` has anything to show.
pub fn has(part: *const W.SyntaxPart) bool {
    return (part.kind == .variable or part.kind == .field) and part.value.get() != null;
}

/// `cursor` gets what's typed for `part`, which must be where it is.
pub fn build(x: *Written, f: *const Facts, part: *const W.SyntaxPart, cursor: *Cursor) !void {
    x.unseen = 0;
    const value = part.value.get() orelse return;
    // Apart from the tweak's own
    const s = f.head("written", shortOf(part.name.slice()));
    s.ui.corner().with(.{ .tone = .quiet }).text(.from("at the cursor"));
    if (x.problem.get().len > 0) s.note(.danger, x.problem.get());
    try box(cursor, part, &s, s.room("Label"), .label, "");
    try box(cursor, part, &s, s.room("Default"), .start, "");
    if (value.quoted or !isNumber(value.text.slice())) return;
    const ends = s.room("Range");
    try box(cursor, part, &s, ends, .least, "Min");
    ends.with(.{ .tone = .quiet }).text(.from("to"));
    try box(cursor, part, &s, ends, .most, "Max");
    try box(cursor, part, &s, s.room("Step"), .step, "");
}

fn box(cursor: *Cursor, part: *const W.SyntaxPart, f: *const Facts, ui: Ui.View, which: Part, hint: []const u8) !void {
    const x = &cursor.written;
    const now = if (x.typing == which) x.text.get() else isNow(part, which);
    ui.with(.{ .key = .from(@tagName(which)), .grow = 1 }).field(.from(hint), .from(now), try handlers.typed(f.a, type_, .{ x, which }), .none, try handlers.finished(f.a, finish, .{ cursor, which }));
}

fn finish(cursor: *Cursor, which: Part, escaped: bool) void {
    const x = &cursor.written;
    if (x.typing != which) return;
    x.typing = null;
    if (!escaped) cursor.typed(which, std.mem.trim(u8, x.text.get(), " "));
}

fn type_(x: *Written, which: Part, text: []const u8) void {
    x.text.set(x.shared.a, text) catch return;
    x.typing = which;
}

/// As written now.
fn isNow(part: *const W.SyntaxPart, which: Part) []const u8 {
    return switch (which) {
        .label => argument(part, "Label", "", 0),
        .start => if (part.value.get()) |v| v.text.slice() else "",
        .least => argument(part, "Range", "min", 0),
        .most => argument(part, "Range", "max", 1),
        .step => argument(part, "Step", "by", 0),
    };
}

/// Writes `to` in place of `part`'s text. True if it changed `b`.
pub fn set(x: *Written, b: *Source, part: *const W.SyntaxPart, which: Part, to: []const u8) bool {
    if (std.mem.eql(u8, to, isNow(part, which))) return false;
    switch (which) {
        .label => return x.attribute(b, part, "Label", if (to.len > 0) &.{.{ .value = .{ .text = .from(to), .quoted = true } }} else &.{}),
        .start => return x.did(b, x.shared.api.syntax().setValue(.from(b.text.items), part.start, .{ .text = .from(to), .quoted = (part.value.get() orelse return false).quoted })),
        .least => return x.range(b, part, to, isNow(part, .most)),
        .most => return x.range(b, part, isNow(part, .least), to),
        .step => {
            if (to.len > 0 and !x.numbers(&.{to})) return false;
            return x.attribute(b, part, "Step", if (to.len > 0) &.{.{ .value = .{ .text = .from(to) } }} else &.{});
        },
    }
}

fn range(x: *Written, b: *Source, part: *const W.SyntaxPart, min: []const u8, max: []const u8) bool {
    if (!x.numbers(&.{ min, max })) return false;
    const least: W.SyntaxValue = .{ .text = .from(min) };
    const most: W.SyntaxValue = .{ .text = .from(max) };
    if (min.len > 0 and max.len > 0) return x.attribute(b, part, "Range", &.{ .{ .value = least }, .{ .value = most } });
    if (min.len > 0) return x.attribute(b, part, "Range", &.{.{ .name = .from("min"), .value = least }});
    return x.attribute(b, part, "Range", if (max.len > 0) &.{.{ .name = .from("max"), .value = most }} else &.{});
}

/// Each is a number, or empty.
fn numbers(x: *Written, all: []const []const u8) bool {
    for (all) |text| if (text.len > 0 and !isNumber(text)) {
        x.problem.set(x.shared.a, "not a number") catch {};
        return false;
    };
    return true;
}

/// With no arguments, it's taken away.
fn attribute(x: *Written, b: *Source, part: *const W.SyntaxPart, name: []const u8, arguments: []const W.SyntaxArgument) bool {
    const syntax = x.shared.api.syntax();
    const text: @TypeOf(part.name) = .from(b.text.items);
    if (arguments.len > 0) return x.did(b, syntax.setAttribute(text, part.start, .{ .name = .from(name), .arguments = .from(arguments) }));
    return attributeOf(part, name) != null and x.did(b, syntax.removeAttribute(text, part.start, .from(name)));
}

/// Makes the edit, and keeps the caret on the same text.
fn did(x: *Written, b: *Source, result: anytype) bool {
    x.problem.clear();
    const edit: W.SyntaxEdit = result.get() catch |err| {
        x.problem.set(x.shared.a, x.shared.why(err)) catch {};
        return false;
    };
    b.replace(edit.start, edit.end, edit.text.slice()) catch return false;
    return true;
}

fn attributeOf(part: *const W.SyntaxPart, name: []const u8) ?*const W.SyntaxAttribute {
    for (part.attributes.slice()) |*one| if (std.mem.eql(u8, shortOf(one.name.slice()), name)) return one;
    return null;
}

/// An argument's text, by its name or position. Empty if it's missing.
fn argument(part: *const W.SyntaxPart, of: []const u8, name: []const u8, place: usize) []const u8 {
    const all = (attributeOf(part, of) orelse return "").arguments.slice();
    for (all) |*one| if (name.len > 0 and std.mem.eql(u8, one.name.slice(), name)) return one.value.text.slice();
    return if (place < all.len and all[place].name.len == 0) all[place].value.text.slice() else "";
}

fn isNumber(text: []const u8) bool {
    if (std.fmt.parseFloat(f64, text)) |n| return std.math.isFinite(n) else |_| {}
    _ = std.fmt.parseInt(i128, text, 0) catch return false;
    return true;
}

pub fn shortOf(name: []const u8) []const u8 {
    return if (std.mem.findScalarLast(u8, name, '.')) |i| name[i + 1 ..] else name;
}

test argument {
    const eql = std.testing.expectEqualStrings;
    const one = struct {
        fn of(name: []const u8, text: []const u8) W.SyntaxArgument {
            return .{ .name = .from(name), .value = .{ .text = .from(text) } };
        }
    }.of;
    var part: W.SyntaxPart = .{ .kind = .variable, .name = .from("A.b"), .doc = .empty, .start = 0, .end = 0, .attributes = .from(&[_]W.SyntaxAttribute{.{ .name = .from("Wraith.Range"), .arguments = .from(&[_]W.SyntaxArgument{ one("", "5"), one("", "9") }) }}), .value = .none };
    try eql("5", argument(&part, "Range", "min", 0));
    try eql("9", argument(&part, "Range", "max", 1));
    try eql("", argument(&part, "Step", "by", 0));
    part.attributes = .from(&[_]W.SyntaxAttribute{.{ .name = .from("Range"), .arguments = .from(&[_]W.SyntaxArgument{one("max", "9")}) }});
    try eql("", argument(&part, "Range", "min", 0));
    try eql("9", argument(&part, "Range", "max", 1));
}
