//! Log lines in a panel: the widget with a toolbar on top, given new lines each visible frame.

const std = @import("std");
const Painting = @import("Painting.zig");
const Tree = @import("Tree.zig");
const Lines = @import("../widgets/Lines.zig");
const Rect = @import("../draw/paint.zig").Rect;
const Node = Tree.Node;

/// Its state between frames.
pub const State = struct {
    lines: Lines,

    /// Where the next ones start.
    next: u64 = 0,

    pub fn destroy(s: *State, a: std.mem.Allocator) void {
        s.lines.deinit();
        a.destroy(s);
    }
};

/// Pages it takes at once, so a lot of them are read over a few frames.
const pages = 8;

pub fn paint(x: *Painting, n: *const Node, r: Rect, v: @FieldType(Tree.What, "lines")) void {
    const k = x.l.state(n.id) orelse return;
    if (k.lines == null) {
        const s = x.l.a.create(State) catch return;
        s.* = .{ .lines = .init(x.l.a) };
        k.lines = s;
    }
    const s = k.lines.?;
    s.lines.setLimit(std.math.cast(usize, v.limit) orelse std.math.maxInt(usize));
    if (v.since.table != null) for (0..pages) |_| {
        const page = v.since.call(.{s.next});
        s.next = page.next;
        if (page.lines.len == 0) break;
        for (page.lines.slice()) |*one| s.lines.add(.of(one));
    };
    const any = s.lines.all.items.len > 0;
    s.lines.drawWhole(x.w, r, v.none, null);
    if (any and s.lines.all.items.len == 0) x.say(n, .clicked);
}
