//! What the keyboard and the menu do to a file's text.

const std = @import("std");
const c = @import("lib_imgui").c;
const imgui = @import("lib_imgui");
const Menu = @import("../widgets/Menu.zig");
const Buffer = @import("Buffer.zig");
const CodeEditor = @import("CodeEditor.zig");
const fixed = @import("lib_view").keys.fixed;

const Error = error{OutOfMemory};

fn pressed(key: c.ImGuiKey) bool {
    return c.ImGui_IsKeyPressed(key);
}

/// True if it moved the caret or changed the text.
pub fn hear(e: *CodeEditor) Error!bool {
    const b = &e.buffer;
    const io = c.ImGui_GetIO();
    const ctrl = io.*.KeyCtrl and !io.*.KeyAlt;
    const shift = io.*.KeyShift;
    const cursor = b.cursor;
    const changes = b.changes;
    if (pressed(c.ImGuiKey_LeftArrow)) b.left(ctrl, shift);
    if (pressed(c.ImGuiKey_RightArrow)) b.right(ctrl, shift);
    const x = &e.completing;
    // The arrows are the list's while it's there, and Enter once they've gone through it
    const going = x.shown() and x.at != null;
    for ([_]struct { c.ImGuiKey, i32 }{ .{ c.ImGuiKey_UpArrow, -1 }, .{ c.ImGuiKey_DownArrow, 1 } }) |key| if (pressed(key[0])) {
        const edge: usize = if (key[1] < 0) 0 else b.lines.items.len - 1;
        if (x.shown() and !ctrl and !shift) x.step(key[1]) else if (e.steps and !ctrl and !shift and b.lineOf(b.cursor) == edge) e.stepped = key[1] else b.vertical(key[1], shift);
    };
    const page: i32 = @intCast(e.page);
    if (pressed(c.ImGuiKey_PageUp)) b.vertical(-page, shift);
    if (pressed(c.ImGuiKey_PageDown)) b.vertical(page, shift);
    if (pressed(c.ImGuiKey_Home)) if (ctrl) b.move(0, shift) else b.home(shift);
    if (pressed(c.ImGuiKey_End)) if (ctrl) b.move(b.len(), shift) else b.toEnd(shift);
    if (pressed(c.ImGuiKey_F3) and e.finding.go(b, shift)) return true;
    if (pressed(c.ImGuiKey_Escape)) {
        if (x.shown()) x.close() else if (e.finding.open) e.finding.open = false else if (b.anchor != b.cursor) b.anchor = b.cursor else e.escaped = true;
    }
    if (ctrl) {
        if (pressed(c.ImGuiKey_A)) b.selectAll();
        if (pressed(c.ImGuiKey_F)) e.finding.start(b);
        if (pressed(c.ImGuiKey_C) or pressed(c.ImGuiKey_Insert)) copy(b);
        if (pressed(c.ImGuiKey_X)) try cut(e);
    }
    if (!e.read_only) {
        if ((ctrl and pressed(c.ImGuiKey_V)) or (shift and pressed(c.ImGuiKey_Insert))) try paste(b);
        if (ctrl and pressed(c.ImGuiKey_Z)) if (shift) try b.redoOnce() else try b.undoOnce();
        if (ctrl and pressed(c.ImGuiKey_Y)) try b.redoOnce();
        if (pressed(c.ImGuiKey_Backspace)) try b.backspace(ctrl);
        if (pressed(c.ImGuiKey_Delete)) try b.delete(ctrl);
        if (!ctrl and (pressed(c.ImGuiKey_Enter) or pressed(c.ImGuiKey_KeypadEnter))) {
            if (going) try e.complete(x.at.?) else if (e.enters and !shift) e.entered = b.cursor else try b.newline();
        }
        if (pressed(c.ImGuiKey_Tab) and !ctrl) if (x.shown() and !shift) try e.complete(x.at orelse 0) else try b.tab(shift);
        if (ctrl and pressed(c.ImGuiKey_Space)) x.ask();
        const typing = b.changes;
        if (!ctrl) for (imgui.items(io.*.InputQueueCharacters)) |letter| {
            if (letter < 0x20 or letter == 0x7F) continue;
            var buf: [4]u8 = undefined;
            const n = std.unicode.utf8Encode(@intCast(letter), &buf) catch continue;
            try b.typed(buf[0..n]);
        };
        // Typing opens the list, and so does deleting while it's open. Anything else closes it
        if (b.changes != typing or (x.open and b.changes != changes and pressed(c.ImGuiKey_Backspace))) x.typed(e.word()) else if (b.changes != changes) x.close();
    }
    return b.cursor != cursor or b.changes != changes;
}

fn copy(b: *const Buffer) void {
    const picked = b.selected();
    if (picked.len == 0) return;
    const text = b.a.dupeSentinel(u8, picked, 0) catch return;
    defer b.a.free(text);
    c.ImGui_SetClipboardText(text);
}

fn cut(e: *CodeEditor) Error!void {
    copy(&e.buffer);
    if (!e.read_only and e.buffer.selected().len > 0) try e.buffer.insert("", .other);
}

/// Pastes over the selection, without carriage returns, which lines here don't have.
fn paste(b: *Buffer) Error!void {
    const text = std.mem.span(c.ImGui_GetClipboardText() orelse return);
    const clean = try b.a.alloc(u8, text.len);
    defer b.a.free(clean);
    const less = std.mem.replace(u8, text, "\r", "", clean);
    try b.insert(clean[0 .. text.len - less], .other);
}

pub fn commands(e: *CodeEditor, m: *Menu) Error!void {
    const b = &e.buffer;
    const any = b.selected().len > 0;
    const can = !e.read_only;
    const cursor = b.cursor;
    const changes = b.changes;
    if (b.undoes) try undoing(e, m);
    if (m.command(.{ .label = "Cut", .keys = fixed("Ctrl+X"), .enabled = can and any })) try cut(e);
    if (m.command(.{ .label = "Copy", .keys = fixed("Ctrl+C"), .enabled = any })) copy(b);
    if (m.command(.{ .label = "Paste", .keys = fixed("Ctrl+V"), .enabled = can })) try paste(b);
    if (m.command(.{ .label = "Select all", .keys = fixed("Ctrl+A") })) b.selectAll();
    m.line();
    if (m.command(.{ .label = "Find", .keys = fixed("Ctrl+F") })) e.finding.start(b);
    if (b.cursor == cursor and b.changes == changes) return;
    e.follow = true;
    e.focus = true;
}

fn undoing(e: *CodeEditor, m: *Menu) Error!void {
    const b = &e.buffer;
    if (m.command(.{ .label = "Undo", .keys = fixed("Ctrl+Z"), .enabled = !e.read_only and b.undo.items.len > 0 })) try b.undoOnce();
    if (m.command(.{ .label = "Redo", .keys = fixed("Ctrl+Y"), .enabled = !e.read_only and b.redo.items.len > 0 })) try b.redoOnce();
    m.line();
}
