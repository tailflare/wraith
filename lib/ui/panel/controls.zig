//! Controls with their labels. Show the player's change until a build handles it.

const std = @import("std");
const c = @import("lib_imgui").c;
const looks = @import("looks.zig");
const Painting = @import("Painting.zig");
const Tree = @import("Tree.zig");
const Lit = @import("../widgets/Lit.zig");
const Toolbar = @import("../widgets/Tools.zig");
const Widgets = @import("../widgets/Widgets.zig");
const paint = @import("../draw/paint.zig");
const Rect = paint.Rect;
const Node = Tree.Node;

pub fn slider(x: *Painting, n: *const Node, r: Rect, v: @FieldType(Tree.What, "slider")) void {
    const value = if (x.unanswered(n)) |now| now.value else v.value;
    if (x.w.slider("slider", x.w.labelled(r, n.tool, v.label), v.range, value)) |to| x.say(n, .{ .value = to });
}

pub fn number(x: *Painting, n: *const Node, r: Rect, v: @FieldType(Tree.What, "number")) void {
    const inside = n.beside or n.tool;
    const at = boxed(if (inside) r else x.w.labelled(r, n.tool, v.label));
    const value = if (x.unanswered(n)) |now| now.number else v.value;
    if (x.w.number("number", at, .{ .range = v.range, .tag = if (inside) v.label else "", .tint = looks.tint(x.w, n) }, value)) |to| x.say(n, .{ .number = to });
}

pub fn stepper(x: *Painting, n: *const Node, r: Rect, v: @FieldType(Tree.What, "stepper")) void {
    const value = if (x.unanswered(n)) |now| now.number else v.value;
    if (x.w.stepper("stepper", boxed(x.w.labelled(r, n.tool, v.label)), v.range, value)) |to| x.say(n, .{ .number = to });
}

pub fn numbers(x: *Painting, n: *const Node, r: Rect, v: @FieldType(Tree.What, "numbers")) void {
    const inside = n.beside or n.tool;
    const at = boxed(if (inside) r else x.w.labelled(r, n.tool, v.label));
    if (v.values.len == 0) {
        _ = x.w.number("number", at, .{ .range = v.range, .tag = if (inside) v.label else "", .tint = looks.tint(x.w, n), .differ = true }, 0);
        return;
    }
    const said = if (x.unanswered(n)) |now| now.several else null;
    const differ = if (said != null and said.?.typed) false else for (v.values[1..]) |one| {
        // No more than rounding apart
        if (@abs(one - v.values[0]) > 1e-4) break true;
    } else false;
    const value = if (said) |now| now.first else v.values[0];
    if (x.w.number("number", at, .{ .range = v.range, .tag = if (inside) v.label else "", .tint = looks.tint(x.w, n), .differ = differ }, value)) |to| x.say(n, .{ .several = .{ .first = to, .typed = x.w.typed } });
}

pub fn color(x: *Painting, n: *const Node, r: Rect, v: @FieldType(Tree.What, "color")) void {
    const at = boxed(x.w.labelled(r, n.tool, v.label));
    const now = if (x.unanswered(n)) |now| now.color else for (v.values) |one| {
        if (!std.meta.eql(one, v.values[0])) break null;
    } else if (v.values.len > 0) v.values[0] else null;
    if (x.w.colored("color", at, now, v.is_hdr)) |to| x.say(n, .{ .color = to });
}

/// For things shorter than a slider.
fn boxed(r: Rect) Rect {
    const edge = @max(@round((r.h - 28) / 2), 0);
    return .{ .x = r.x, .y = r.y + edge, .w = r.w, .h = r.h - 2 * edge };
}

pub fn choice(x: *Painting, n: *const Node, r: Rect, v: @FieldType(Tree.What, "choice")) void {
    const at = x.w.labelled(r, n.tool, v.label);
    const picked = if (x.unanswered(n)) |now| now.picked else v.picked;
    const names = x.w.scratch().alloc([]const u8, if (Widgets.isChoosing("choice")) v.options.len else 0) catch return;
    for (names, 0..) |*to, i| to.* = v.options[i];
    switch (x.w.choice("choice", at, .{
        .label = if (picked < v.options.len) v.options[picked] else "",
        .list = .{ .names = names, .now = picked, .big = true },
        .small = n.size == .small or n.tool,
        .on = n.on,
    }) orelse return) {
        .one => |i| if (i != picked) x.say(n, .{ .picked = @intCast(i) }),
        .typed, .opened => {},
    }
}

pub fn pick(x: *Painting, n: *const Node, r: Rect, v: @FieldType(Tree.What, "pick")) void {
    const value = if (x.unanswered(n)) |now| now.choice else v.value;
    const label = for (v.choices) |one| {
        if (one.value == value) break one.label;
    } else null;
    _ = valued(x, n, x.w.labelled(r, n.tool, v.label), v.choices, value, label);
}

/// Asks for its choices when it opens.
pub fn find(x: *Painting, n: *const Node, r: Rect, v: @FieldType(Tree.What, "find")) void {
    const all: []const Tree.Choice = if (x.p.found) |*f| if (f.id == n.id) f.all else &.{} else &.{};
    if (valued(x, n, x.w.labelled(r, n.tool, v.label), all, v.value, v.now)) _ = x.p.say(n.id, .asked, false);
}

/// True when it opens. Null `label` if the value isn't in `all`.
fn valued(x: *Painting, n: *const Node, at: Rect, all: []const Tree.Choice, value: i64, label: ?[]const u8) bool {
    const a = x.w.scratch();
    const count = if (Widgets.isChoosing("choice")) all.len else 0;
    const names = a.alloc([]const u8, count) catch return false;
    const values = a.alloc(i64, count) catch return false;
    const notes = a.alloc([]const u8, count) catch return false;
    const has_notes = for (all) |*one| {
        if (one.note != null) break true;
    } else false;
    var now: ?usize = null;
    for (names, values, notes, 0..) |*name, *one, *note, i| {
        name.* = all[i].label;
        note.* = all[i].note orelse "";
        one.* = all[i].value;
        if (one.* == value) now = now orelse i;
    }
    var buf: [24]u8 = undefined;
    const digits = std.fmt.bufPrint(&buf, "{d}", .{value}) catch unreachable;
    const to = switch (x.w.choice("choice", at, .{
        .label = label orelse digits,
        .list = .{ .names = names, .values = if (has_notes) null else values, .notes = if (has_notes) notes else null, .now = now, .big = true },
        .typed = if (has_notes) null else digits,
        .small = n.size == .small or n.tool,
        .on = n.on,
    }) orelse return false) {
        .one => |i| values[i],
        .typed => |text| std.fmt.parseInt(i64, std.mem.trim(u8, text, " "), 0) catch return false,
        .opened => return true,
    };
    if (to != value) x.say(n, .{ .choice = to });
    return false;
}

pub fn chord(x: *Painting, n: *const Node, r: Rect, v: @FieldType(Tree.What, "chord")) void {
    const all = x.w.labelled(r, n.tool, v.label);
    const high: f32 = @min(all.h, if (n.tool) @as(f32, Toolbar.tool_h) else Widgets.filter_h);
    const k = x.l.state(n.id) orelse return;
    const was = k.asked;
    // Listens without a click, and reports empty if left
    if (n.on and !was) {
        k.asked = true;
        x.w.takeKey("chord");
    }
    if (x.w.chord("chord", .{ .x = all.x, .y = all.y + @round((all.h - high) / 2), .w = all.w, .h = high }, v.now, n.tip.len == 0)) |text| {
        x.say(n, .{ .text = text });
    } else if (n.on and was and x.w.chords != null and x.unanswered(n) == null and !x.w.takesKey("chord")) x.say(n, .{ .text = "" });
}

pub fn search(x: *Painting, n: *const Node, r: Rect, v: @FieldType(Tree.What, "search")) void {
    c.ImGui_PushID("field");
    defer c.ImGui_PopID();
    const text = typedText(x, n, v.text) orelse return;
    takesKeys(x, n);
    if (Toolbar.searchIn(x.w, "##text", boxed(r), v.hint, text)) x.say(n, .{ .text = text.get() });
    hasKeys(x, n);
}

const finder_h = 30;
pub const finder_top = finder_h + 8;

/// Around a row's contents.
pub const finder_edge = 12;

pub fn finder(x: *Painting, n: *Node, r: Rect, v: @FieldType(Tree.What, "finder")) void {
    const k = x.l.state(n.id) orelse return;
    c.ImGui_PushID("finder");
    defer c.ImGui_PopID();
    const text = typedText(x, n, v.text) orelse return;
    const answered = k.n <= x.p.answered;
    takesKeys(x, n);
    if (k.clicked and !c.ImGui_IsAnyItemActive() and !c.ImGui_IsPopupOpen(null, c.ImGuiPopupFlags_AnyPopupId)) {
        c.ImGui_SetKeyboardFocusHere();
        x.is_asking = true;
    }
    const changed = x.w.line("##text", .{ .x = r.x, .y = r.y, .w = r.w, .h = finder_h }, .{ .left = 10, .size = 13, .small = true, .hint = v.hint }, text);
    Lit.claim();
    const typing = c.ImGui_IsItemActive() or Widgets.entered();
    if (c.ImGui_IsItemActive()) k.clicked = false;
    hasKeys(x, n);
    if (changed) x.say(n, .{ .text = text.get() });
    if (k.lit == null) k.lit = .{ .at = @intCast(v.at), .reveal = true };
    const lit = &k.lit.?;
    if (answered and lit.at != v.at) lit.* = .{ .at = @intCast(v.at), .reveal = true };
    if (changed) lit.reveal = true;
    const area: Rect = .{ .x = r.x, .y = r.y + finder_top, .w = r.w, .h = @max(r.h - finder_top, 1) };
    const colors = &x.w.theme.colors;
    x.w.p.fill(area, colors.well);
    if (v.count == 0) return x.w.p.textIn(x.w.body(14).in(colors.dim), .{ .x = area.x + finder_edge, .y = area.y, .w = area.w - 2 * finder_edge, .h = @min(v.height, area.h) }, .left, v.none);

    const count: usize = @intCast(v.count);
    lit.at = @min(lit.at, count - 1);
    const was = lit.at;
    const entered = typing and lit.keys(count, area.h, v.height);
    if (lit.at != was) x.say(n, .{ .lit = lit.at });
    const ctrl = c.ImGui_GetIO().*.KeyCtrl;
    if (entered) x.say(n, .{ .taken = .{ .at = lit.at, .clicked = false, .ctrl = ctrl } });
    const held = x.open("rows", area);
    if (c.ImGui_IsMouseClicked(c.ImGuiMouseButton_Left)) k.clicked = x.over;
    const high = @as(f32, @floatCast(@as(f64, @floatFromInt(v.count)) * v.height));
    defer x.close(held, high);
    var seen = lit.rows(x.w, area, held.from.y, count, v.height);
    while (seen.next()) |row| {
        if (row.clicked) x.say(n, .{ .taken = .{ .at = row.i, .clicked = true, .ctrl = ctrl } });
        if (row.i == lit.at) {
            x.w.p.fill(row.r, colors.selected);
            x.w.p.fill(.{ .x = row.r.x, .y = row.r.y, .w = 2, .h = row.r.h }, colors.accent);
        } else if (row.over) x.w.p.fill(row.r, paint.fade(colors.second, 0.12));
    }
    x.rows(n, .{ .x = area.x, .y = held.from.y, .w = area.w, .h = high }, v);
}

/// Updated to `has` once the handler ran. In the field's ID.
fn typedText(x: *Painting, n: *const Node, has: []const u8) ?*Widgets.Text {
    const k = x.l.state(n.id) orelse return null;
    if (k.text == null) k.text = .{};
    const text = &k.text.?;
    if (k.n <= x.p.answered and !std.mem.eql(u8, text.get(), has)) {
        text.set(x.l.a, has) catch return null;
        c.wraith_text_changed(c.ImGui_GetID("##text"));
    }
    return text;
}

/// Focuses an active field, once. Before it.
fn takesKeys(x: *Painting, n: *const Node) void {
    if (n.on) if (x.l.state(n.id)) |k| if (!k.asked) {
        c.ImGui_SetKeyboardFocusHere();
        x.is_asking = true;
    }
}

/// It got the keyboard. After it, as its window may take a frame or two to open.
fn hasKeys(x: *Painting, n: *const Node) void {
    if (n.on and c.ImGui_GetIO().*.WantTextInput and c.ImGui_IsAnyItemActive()) if (x.l.state(n.id)) |k| {
        k.asked = true;
    }
}

pub fn field(x: *Painting, n: *const Node, r: Rect, v: @FieldType(Tree.What, "field")) void {
    // In a row, the label goes inside
    const named = !n.beside;
    const at = if (named) x.w.labelled(r, n.tool, v.label) else r;
    c.ImGui_PushID("field");
    defer c.ImGui_PopID();
    const text = typedText(x, n, v.text) orelse return;
    takesKeys(x, n);
    if (x.w.field("##text", at, if (named) "" else v.label, text)) x.say(n, .{ .text = text.get() });
    const entered = Widgets.entered();
    const done = c.ImGui_IsItemDeactivated();
    hasKeys(x, n);
    if (entered and v.entered.table != null) x.say(n, .{ .entered = text.get() });
    if (done and v.done.table != null) x.say(n, .{ .done = c.ImGui_IsKeyPressedEx(c.ImGuiKey_Escape, false) });
}
