//! Edits a declaration's label, default, range and step in the text, at the cursor.

const std = @import("std");
const lib_view = @import("lib_view");
const handlers = lib_view.handlers;
const attributes = @import("attributes.zig");
const Facts = @import("plugins_shared").Facts;
const Cursor = @import("Cursor.zig");
const Shared = @import("../../Shared.zig");
const Source = @import("Source.zig");
const Ui = @import("wraith_ui").Wraith.Ui;
const W = @import("wraith").Wraith;
const Text = lib_view.Text;

const Which = attributes.Which;

const Written = @This();

shared: *Shared,

typing: ?Which = null,
text: Text = .{},

/// Frames since it was visible. Typing ends when hidden.
unseen: u8 = 0,

problem: Text = .{},

pub fn deinit(x: *Written) void {
    x.text.deinit();
    x.problem.deinit();
}

/// Call before showing another.
pub fn clear(x: *Written) void {
    x.typing = null;
    x.problem.clear();
}

/// Being typed in, so it has to stay.
pub fn isBusy(x: *const Written) bool {
    return x.typing != null and x.unseen <= 2;
}

pub fn has(part: *const W.SyntaxPart) bool {
    return (part.kind == .variable or part.kind == .field) and part.value.get() != null;
}

/// `cursor` gets what's typed. `part` must be the one there.
pub fn build(x: *Written, f: *const Facts, part: *const W.SyntaxPart, cursor: *Cursor) !void {
    x.unseen = 0;
    const value = part.value.get() orelse return;
    const s = f.head("written", attributes.shortOf(part.name.slice()));
    s.ui.corner().with(.{ .tone = .quiet }).text("at the cursor");
    if (x.problem.get().len > 0) s.note(.danger, x.problem.get());
    try box(cursor, part, &s, s.room("Label"), .label, "");
    try box(cursor, part, &s, s.room("Default"), .start, "");
    if (value.quoted or !attributes.isNumber(value.text.slice())) return;
    const ends = s.room("Range");
    try box(cursor, part, &s, ends, .least, "Min");
    ends.with(.{ .tone = .quiet }).text("to");
    try box(cursor, part, &s, ends, .most, "Max");
    try box(cursor, part, &s, s.room("Step"), .step, "");
}

fn box(cursor: *Cursor, part: *const W.SyntaxPart, f: *const Facts, ui: Ui.View, which: Which, hint: []const u8) !void {
    const x = &cursor.written;
    const now = if (x.typing == which) x.text.get() else try attributes.now(f.a, part, which);
    ui.with(.{ .key = .from(@tagName(which)), .grow = 1 }).field(hint, now, try handlers.typed(f.a, type_, .{ x, which }), .none, try handlers.finished(f.a, finish, .{ cursor, which }));
}

fn finish(cursor: *Cursor, which: Which, escaped: bool) void {
    const x = &cursor.written;
    if (x.typing != which) return;
    x.typing = null;
    if (!escaped) cursor.typed(which, std.mem.trim(u8, x.text.get(), " "));
}

fn type_(x: *Written, which: Which, text: []const u8) void {
    x.text.set(x.shared.a, text) catch return;
    x.typing = which;
}

/// True if it changed `b`.
pub fn set(x: *Written, b: *Source, part: *const W.SyntaxPart, which: Which, to: []const u8) bool {
    x.problem.clear();
    return x.trySet(b, part, which, to) catch |err| {
        x.problem.set(x.shared.a, x.shared.why(err)) catch {};
        return false;
    };
}

/// The caret stays on the same text.
fn trySet(x: *Written, b: *Source, part: *const W.SyntaxPart, which: Which, to: []const u8) !bool {
    var arena: std.heap.ArenaAllocator = .init(x.shared.a);
    defer arena.deinit();
    const edit = try attributes.edit(arena.allocator(), x.shared.api.syntax(), b.text.items, part, which, to) orelse return false;
    try b.replace(edit.start, edit.end, edit.text.slice());
    return true;
}
