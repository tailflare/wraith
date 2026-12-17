//! An editor in a panel: the widget, and reports to its handlers.

const std = @import("std");
const Painting = @import("Painting.zig");
const Tree = @import("Tree.zig");
const Menu = @import("../widgets/Menu.zig");
const Rect = @import("../draw/paint.zig").Rect;
const Node = Tree.Node;

pub fn paint(x: *Painting, n: *const Node, r: Rect, v: @FieldType(Tree.What, "editor")) void {
    const e = v.of;
    e.lock.lock();
    defer e.lock.unlock();
    const code = &e.code;
    code.enters = v.entered.table != null;
    code.steps = v.stepped.table != null;
    code.completing.on = v.completes.table != null;
    if (n.on) if (x.l.state(n.id)) |k| if (!k.asked) {
        code.focus = true;
        k.asked = code.active;
    };
    const is_changed = code.draw(x.w, "editor", r);
    const colors = &x.w.theme.colors;
    x.w.p.outline(.rect(r), if (code.active) colors.accent else colors.line, 1);
    if (is_changed) heard(x, n);
    if (code.escaped) x.escaped = true;
    code.escaped = false;
    if (code.stepped) |by| x.say(n, .{ .stepped = by });
    code.stepped = null;
    if (code.entered) |at| x.say(n, .{ .ran = .{ .at = at, .text = code.buffer.text.items } });
    code.entered = null;
    if (code.completing.wanted) x.say(n, .completing);
    code.completing.wanted = false;
}

fn heard(x: *Painting, n: *const Node) void {
    const v = n.what.editor;
    v.of.moveMarks();
    const run = v.of.code.buffer.run;
    if (v.changed.table != null) x.say(n, .{ .typed = run == v.of.said });
    v.of.said = run;
}

/// Undo, copying and such.
pub fn commands(x: *Painting, n: *const Node, m: *Menu) void {
    const e = n.what.editor.of;
    e.lock.lock();
    defer e.lock.unlock();
    const before = e.code.buffer.changes;
    e.code.commands(m);
    if (e.code.buffer.changes != before) heard(x, n);
}
