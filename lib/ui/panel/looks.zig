//! Converts a panel's nodes to the widgets' styles.

const Tree = @import("Tree.zig");
const Widgets = @import("../widgets/Widgets.zig");
const paint = @import("../draw/paint.zig");
const Node = Tree.Node;

/// The gap above a section's contents, and between things side by side.
pub const gap = 10;

pub const card_edge = 16;

/// Beside what scrolls, for its bar.
pub const bar = 12;

pub fn style(w: *const Widgets, n: *const Node) paint.Style {
    const plain = unmarked(w, n);
    return if (n.marked) w.marked(plain) else plain;
}

fn unmarked(w: *const Widgets, n: *const Node) paint.Style {
    const t = &w.theme.colors;
    return switch (n.what) {
        .title => if (n.size == .big) w.bigTitle() else w.title(),
        .heading => w.heading(switch (n.size) {
            .small => 14,
            .big => 22,
            else => 16,
        }),
        else => (if (n.tool) w.body(14) else switch (n.size) {
            .small => w.mono(12),
            .big => w.body(19),
            else => w.body(16),
        }).in(switch (n.tone) {
            .danger => t.dangerLight,
            .quiet => t.dim,
            else => tint(w, n) orelse t.text,
        }),
    };
}

/// Its tone's colour, null for one with none.
pub fn tint(w: *const Widgets, n: *const Node) ?paint.Color {
    const t = &w.theme.colors;
    return switch (n.tone) {
        .main => t.accent,
        .second => t.secondLight,
        .danger => t.danger,
        .success => t.success,
        .warning => t.warn,
        .changed => t.changed,
        .added => t.added,
        .soft => t.soft,
        else => null,
    };
}

pub fn kind(n: *const Node) Widgets.Kind {
    return switch (n.tone) {
        .main => if (n.size == .big) .play else .main,
        .second => .edge,
        .danger => .danger,
        else => .plain,
    };
}
