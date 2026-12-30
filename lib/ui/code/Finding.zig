//! Text looked for in a file, and a bar over its top right corner to do it with.

const std = @import("std");
const c = @import("lib_imgui").c;
const paint = @import("../draw/paint.zig");
const icon = @import("../draw/icon.zig");
const Widgets = @import("../widgets/Widgets.zig");
const Buffer = @import("Buffer.zig");
const Rect = paint.Rect;

const Finding = @This();

a: std.mem.Allocator,
open: bool = false,

/// Focuses it when it's next drawn.
focus: bool = false,

text: Widgets.Text = .{},

/// Where each starts, in order, as of `changes`.
found: std.ArrayList(u32) = .empty,
changes: ?u32 = null,

pub const high = 30;

pub fn deinit(f: *Finding) void {
    f.text.deinit();
    f.found.deinit(f.a);
}

/// Starts with the selected text, if it's on one line.
pub fn start(f: *Finding, b: *const Buffer) void {
    const picked = b.selected();
    if (picked.len > 0 and std.mem.findScalar(u8, picked, '\n') == null) f.text.set(f.a, picked) catch {};
    f.open = true;
    f.focus = true;
    f.changes = null;
}

pub fn follow(f: *Finding, b: *const Buffer) void {
    if (!f.open or f.changes == b.changes) return;
    f.look(b.text.items) catch f.found.clearRetainingCapacity();
    f.changes = b.changes;
}

fn look(f: *Finding, text: []const u8) error{OutOfMemory}!void {
    f.found.clearRetainingCapacity();
    const want = f.text.get();
    if (want.len == 0) return;
    var at: usize = 0;
    while (std.ascii.findIgnoreCasePos(text, at, want)) |i| : (at = i + want.len) try f.found.append(f.a, @intCast(i));
}

/// Selects the next match after the selection, or the previous, wrapping around. False if there are none.
pub fn go(f: *Finding, b: *Buffer, back: bool) bool {
    f.follow(b);
    const all = f.found.items;
    if (all.len == 0) return false;
    const s = b.selection();
    const next = std.sort.lowerBound(u32, all, if (back or s.start == s.end) s.start else s.start + 1, order);
    const i = if (back) (next + all.len - 1) % all.len else next % all.len;
    b.move(all[i], false);
    b.move(all[i] + @as(u32, @intCast(f.text.get().len)), true);
    return true;
}

fn order(at: u32, with: u32) std.math.Order {
    return std.math.order(at, with);
}

pub const Done = enum { none, moved, closed };

/// In `r`'s corner.
pub fn draw(f: *Finding, w: *Widgets, r: Rect, b: *Buffer) Done {
    if (!f.open) return .none;
    const t = &w.theme.colors;
    const bar: Rect = .{ .x = r.right() - @min(330, r.w - 8) - 12, .y = r.y, .w = @min(330, r.w - 8), .h = high };
    // Over the text, which has the mouse under it otherwise
    c.ImGui_SetCursorScreenPos(.{ .x = bar.x, .y = bar.y });
    c.ImGui_PushStyleVarImVec2(c.ImGuiStyleVar_WindowPadding, .{ .x = 0, .y = 0 });
    _ = c.ImGui_BeginChild("find", .{ .x = bar.w, .y = bar.h }, 0, c.ImGuiWindowFlags_NoScrollbar | c.ImGuiWindowFlags_NoScrollWithMouse | w.inputFlags());
    c.ImGui_PopStyleVar();
    const back = w.p;
    w.p = w.painter(c.ImGui_GetWindowDrawList().?);
    defer {
        c.ImGui_EndChild();
        w.p = back;
    }
    w.p.fill(bar, t.card);
    w.p.outline(.rect(bar), t.lineStrong, 1);

    var done: Done = .none;
    var buttons: Rect = .{ .x = bar.right() - 26, .y = bar.y + 4, .w = 22, .h = 22 };
    if (press(w, "close", buttons, "x")) done = .closed;
    buttons.x -= 24;
    const down = press(w, "next", buttons, "chevron-down");
    buttons.x -= 24;
    const up = press(w, "before", buttons, "chevron-up");
    const count: Rect = .{ .x = buttons.x - 66, .y = bar.y, .w = 62, .h = bar.h };

    if (f.focus) c.ImGui_SetKeyboardFocusHere();
    f.focus = false;
    const changed = w.line("##find", .{ .x = bar.x + 4, .y = bar.y + 4, .w = count.x - bar.x - 8, .h = bar.h - 8 }, .{ .small = true, .hint = "Find", .flags = c.ImGuiInputTextFlags_AutoSelectAll }, &f.text);
    if (changed) {
        f.changes = null;
        b.move(b.selection().start, false);
        if (f.go(b, false)) done = .moved;
    }
    if (Widgets.entered()) {
        if (f.go(b, c.ImGui_GetIO().*.KeyShift)) done = .moved;
        f.focus = true;
    }
    if (down and f.go(b, false)) done = .moved;
    if (up and f.go(b, true)) done = .moved;
    if (c.ImGui_IsWindowFocused(0) and c.ImGui_IsKeyPressed(c.ImGuiKey_Escape)) done = .closed;

    f.follow(b);
    var buf: [32]u8 = undefined;
    const all = f.found.items;
    const at = std.sort.lowerBound(u32, all, b.selection().start, order);
    const on = at < all.len and all[at] == b.selection().start and b.selected().len == f.text.get().len;
    const said = if (f.text.get().len == 0) "" else if (all.len == 0) "None" else if (on) std.fmt.bufPrint(&buf, "{d} of {d}", .{ at + 1, all.len }) catch "" else std.fmt.bufPrint(&buf, "{d}", .{all.len}) catch "";
    w.p.textIn(w.mono(11).in(if (all.len == 0) t.dangerLight else t.dim), count, .right, said);
    if (done == .closed) f.open = false;
    return done;
}

fn press(w: *Widgets, id: [*:0]const u8, r: Rect, comptime of: []const u8) bool {
    const s = w.item(id, r, false);
    w.icon(r, 13, paint.mix(w.theme.colors.dim, w.theme.colors.accent, s.hover), icon.named(of));
    return s.clicked;
}

const tests = struct {
    const testing = std.testing;

    test "goes to each in turn and round" {
        var f: Finding = .{ .a = testing.allocator, .open = true };
        defer f.deinit();
        var b: Buffer = .init(testing.allocator);
        defer b.deinit();
        try b.set("Car car\nscar");
        try f.text.set(testing.allocator, "car");
        for ([_]u32{ 0, 4, 9, 0 }) |at| {
            try testing.expect(f.go(&b, false));
            try testing.expectEqual(at, b.selection().start);
            try testing.expectEqual(at + 3, b.cursor);
        }
        try testing.expect(f.go(&b, true));
        try testing.expectEqual(9, b.selection().start);
        try b.set("none");
        try testing.expect(!f.go(&b, false));
    }
};

test {
    _ = tests;
}
