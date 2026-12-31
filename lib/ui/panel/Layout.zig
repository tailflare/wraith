//! Lays out a panel. Each place is given its width, and returns its height.

const std = @import("std");
const controls = @import("controls.zig");
const Laid = @import("Laid.zig");
const looks = @import("looks.zig");
const tables = @import("tables.zig");
const Tree = @import("Tree.zig");
const Table = @import("../widgets/Table.zig");
const Toolbar = @import("../widgets/Tools.zig");
const Widgets = @import("../widgets/Widgets.zig");
const Node = Tree.Node;

const Layout = @This();

/// Either end of a toolbar.
const tool_edge = 8;

/// The gap between floating content and the edges.
const over_edge = 5;

const over_gap = 8;

/// The least height for something that scrolls in the remaining space.
const least_lines = 120;

/// The least size of each part of a split, if there's space.
const least_part = 80;

/// Likewise across.
const least_side = 120;

/// A table's at least as high as this many rows, if it has them.
const least_rows = 4;

l: *Laid,
w: *const Widgets,

/// As wide as it would like to be.
pub fn natural(x: *const Layout, n: *const Node) f32 {
    if (n.width > 0) return n.width;
    if (n.header) switch (n.what) {
        .menu => |label| return x.w.menuNameWidth(label),
        .tabs => |v| return x.w.headerTabsWidth(v.labels),
        .button => if (n.tone == .quiet) return Widgets.header_h,
        else => {},
    };
    if (n.tool) switch (n.what) {
        .button => |b| return if (n.tone == .quiet) quietWidth(x.w, b.label) else Toolbar.buttonWidth(x.w, b.label),
        .action => |b| return Toolbar.buttonWidth(x.w, b.label),
        .menu => |label| return if (n.tone == .quiet) quietWidth(x.w, label) else Toolbar.buttonWidth(x.w, label),
        .popup => |v| return Toolbar.buttonWidth(x.w, v.label),
        .toggle => |v| return Toolbar.tickWidth(x.w, v.label),
        .choice => |v| return x.w.labelWidth(v.label) + x.w.filterWidth(true, if (v.picked < v.options.len) v.options[v.picked] else ""),
        .find => |v| return x.w.labelWidth(v.label) + x.w.filterWidth(true, v.now),
        else => {},
    };
    return switch (n.what) {
        // It has what the rest leave
        .text => |text| if (n.cut and n.grow > 0) 0 else @ceil(looks.style(x.w, n).measure(.{}, text).x),
        .link => |l| @ceil(looks.style(x.w, n).measure(.{}, l.label).x),
        .title, .heading => |text| @ceil(looks.style(x.w, n).measure(.{}, text).x),
        .tag => |text| x.w.tagSize(n.size == .small, text).x,
        .button => |b| buttonWidth(x.w, n, b.label),
        .action => |b| buttonWidth(x.w, n, b.label),
        .menu => |label| buttonWidth(x.w, n, label),
        .popup => |v| buttonWidth(x.w, n, v.label),
        .toggle => |v| if (n.size == .small) Toolbar.tickWidth(x.w, v.label) else x.w.labelWidth(v.label) + Widgets.switch_w,
        .slider => |v| x.w.labelWidth(v.label) + Widgets.slider_w,
        inline .number, .numbers => |v| if (n.beside or n.tool) Widgets.named_number_w else x.w.labelWidth(v.label) + Widgets.number_w,
        .stepper => |v| x.w.labelWidth(v.label) + Widgets.stepper_w,
        .color => |v| x.w.labelWidth(v.label) + @as(f32, if (v.is_hdr) Widgets.hdr_w else Widgets.colored_w),
        .search => Toolbar.search_w,
        .bar => 60,
        .field => Widgets.field_w,
        .choice => |v| x.w.labelWidth(v.label) + if (n.size == .small) x.w.filterWidth(true, if (v.picked < v.options.len) v.options[v.picked] else "") else Widgets.choice_w,
        .pick => |v| x.w.labelWidth(v.label) + Widgets.choice_w,
        .find => |v| x.w.labelWidth(v.label) + Widgets.choice_w,
        .chord => |v| x.w.labelWidth(v.label) + Widgets.chord_w,
        .tabs => |v| x.w.tabsWidth(v.labels),
        .gap, .command, .commands, .line, .press, .doubled, .typed, .dialog, .aside, .backdrop, .corner, .over => 0,
        .grid, .list, .finder, .table, .lines, .editor, .canvas => 240,
        .card, .box, .column => x.widest(n) + 2 * edgeOf(n),
        .section, .split => x.widest(n),
        .scroll => x.widest(n) + looks.bar,
        .live => |v| if (v.part) |part| x.widest(&part.root) else 0,
        .row, .flow, .toolbar, .named => sum: {
            var sum: f32 = if (n.what == .named) x.w.labelWidth(n.what.named) else 0;
            var it = Tree.laid(n.first);
            while (it) |child| : (it = Tree.laid(child.next)) sum += x.natural(child) + if (child != n.first) n.spacing else 0;
            break :sum sum + 2 * if (n.what == .toolbar) tool_edge else edgeOf(n);
        },
    };
}

fn quietWidth(w: *const Widgets, label: []const u8) f32 {
    return @max(18, @ceil(w.body(13).width(label)) + 4);
}

fn buttonWidth(w: *const Widgets, n: *const Node, label: []const u8) f32 {
    return if (n.size == .small) w.filterWidth(false, label) else w.buttonWidth(n.size == .big, looks.kind(n), label);
}

/// The width it needs before wrapping to the next line.
fn needs(x: *const Layout, n: *const Node) f32 {
    return if ((n.what == .field or n.what == .search) and n.width == 0) Widgets.least_field_w else x.natural(n);
}

fn widest(x: *const Layout, n: *const Node) f32 {
    var most: f32 = 0;
    var it = n.first;
    while (it) |child| : (it = child.next) most = @max(most, if (child.set) |r| r.x + if (r.w > 0) r.w else x.natural(child) else x.natural(child));
    return most;
}

/// Places the contents of `n`, `wide` wide. Returns the height.
pub fn place(x: *const Layout, n: *Node, all: f32) f32 {
    const edge = edgeOf(n);
    const wide = @max(all - 2 * edge, 1);
    if (n.header) switch (n.what) {
        .menu, .tabs => return Widgets.header_h,
        .button => if (n.tone == .quiet) return Widgets.header_h,
        else => {},
    };
    if (n.tool) switch (n.what) {
        .button, .action, .menu, .popup, .toggle, .choice, .pick, .find, .chord, .number, .stepper, .numbers, .color, .search, .field, .slider => return Toolbar.tool_h,
        else => {},
    };
    const high: f32 = switch (n.what) {
        .text => |text| if (n.cut) looks.style(x.w, n).height() else looks.style(x.w, n).measure(.{ .room = wide, .fit = .wrap }, text).y,
        .link => |l| looks.style(x.w, n).measure(.{ .room = wide, .fit = .wrap }, l.label).y,
        .title, .heading => |text| if (n.cut) looks.style(x.w, n).height() else looks.style(x.w, n).measure(.{ .room = wide, .fit = .wrap }, text).y,
        .tag => |text| x.w.tagSize(n.size == .small, text).y,
        .button, .action, .menu, .popup => switch (n.size) {
            .small => Widgets.filter_h,
            .big => Widgets.big_button_h,
            else => Widgets.button_h,
        },
        .number, .stepper, .numbers, .color, .search => if (n.size == .small) Toolbar.tool_h else Widgets.control_h,
        .choice => if (n.size == .small) Widgets.filter_h else Widgets.control_h,
        .toggle => if (n.size == .small) Toolbar.tool_h else Widgets.control_h,
        .slider, .field, .pick, .find, .chord, .tabs => Widgets.control_h,
        .bar => Widgets.progress_h,
        .gap => looks.gap,
        .command, .commands, .line, .press, .doubled, .typed, .dialog, .aside, .backdrop, .corner => 0,
        .table => |*v| Table.height(tables.sizeOf(n, v), @min(v.keys.len, least_rows)),
        .lines => least_lines,
        .editor => |v| if (v.height > 0) @min(v.of.height(), v.height) else least_lines,
        // With nothing in it there's no bar
        .toolbar => if (Tree.laid(n.first) == null) 0 else toolbar: {
            const high = x.flow(n, @max(wide - 2 * tool_edge, 1));
            // More lines of them make it higher by as much
            const all_h = Toolbar.along_h + @max(high - Toolbar.tool_h, 0);
            var it = Tree.laid(n.first);
            while (it) |child| : (it = Tree.laid(child.next)) {
                child.at.x += tool_edge;
                child.at.y += @round((all_h - 1 - high) / 2);
            }
            break :toolbar all_h;
        },
        .canvas => |v| if (n.aspect > 0) @round(wide / n.aspect) else v.height,
        .row => row: {
            join(n);
            break :row @max(x.across(n, n.first, null, 0, wide), x.put(n, 0, 0));
        },
        .named => |label| named: {
            const left = x.w.labelRoom(n.tool, wide, label);
            const high = @max(x.across(n, n.first, null, 0, @max(wide - left, 1)), x.rowHeight(n));
            break :named x.centred(n.first, left, 0, high);
        },
        .flow => @max(x.flow(n, wide), x.put(n, 0, 0)),
        .column, .card, .box, .over => x.down(n, 0, 0, wide),
        .scroll => |most| scroll: {
            n.content = x.down(n, 0, 0, wide - looks.bar);
            if (n.content < most and anyFills(n.first)) {
                share(n, most);
                n.content = most;
            }
            break :scroll @min(n.content, if (most > 0) most else least_lines);
        },
        .split => |*v| split: {
            v.now = (if (x.l.state(n.id)) |k| k.part else null) orelse v.part;
            const first = Tree.laid(n.first);
            const room = wide - Widgets.divider_h;
            const left = if (v.beside and first != null and Tree.laid(first.?.next) != null) std.math.clamp(@round(room * v.now), @min(least_side, room / 2), @max(room - least_side, room / 2)) else wide;
            var it = first;
            while (it) |child| : (it = Tree.laid(child.next)) {
                const w = if (child == first or !v.beside) left else @max(room - left, 1);
                child.at = .{ .x = if (child == first) 0 else wide - w, .y = 0, .w = w, .h = x.place(child, w) };
            }
            const high = 2 * least_part + Widgets.divider_h;
            divide(n, high);
            break :split high;
        },
        .section => section: {
            const k = x.l.state(n.id) orelse break :section Widgets.section_h;
            const folded = k.folded orelse n.folded;
            const open = if (k.open) |was| x.w.ease(was, !folded) else @as(f32, if (folded) 0 else 1);
            k.open = open;
            n.unfolded = open == 1;
            const top = x.titled(n, wide);
            const apart: f32 = if (n.size == .small) 4 else looks.gap;
            const left: f32 = if (n.size == .small) Widgets.fold_inset else 0;
            if (open == 0 or Tree.laid(n.first) == null) break :section top;
            break :section top + Widgets.smooth(open) * (apart + x.down(n, left, top + apart, @max(wide - left, 1)));
        },
        .grid => |least| @max(x.grid(n, least, wide), x.put(n, 0, 0)),
        .live => |v| if (v.part) |part| x.down(&part.root, 0, 0, wide) else 0,
        .list => |v| list: {
            x.rowsIn(v, 0, wide);
            break :list @floatCast(@as(f64, @floatFromInt(v.count)) * v.height);
        },
        .finder => |v| finder: {
            x.rowsIn(v, controls.finder_edge, wide - looks.bar);
            const seen: f32 = @floatFromInt(if (v.seen == 0) 3 else if (v.full) v.seen else std.math.clamp(v.count, 1, v.seen));
            break :finder controls.finder_top + seen * v.height;
        },
    };
    if (edge > 0) {
        var it = n.first;
        while (it) |child| : (it = child.next) {
            child.at.x += edge;
            child.at.y += edge;
        }
    }
    return high + 2 * edge;
}

/// For a list or finder, with `edge` on each side of its rows.
fn rowsIn(x: *const Layout, v: anytype, edge: f32, wide: f32) void {
    const part = v.part orelse return;
    var i = v.span.from;
    var it = part.root.first;
    while (it) |row| : (it = row.next) {
        row.at = .{ .x = 0, .y = @floatCast(@as(f64, @floatFromInt(i)) * v.height), .w = wide, .h = v.height };
        const high = x.across(row, row.first, null, 0, @max(wide - 2 * edge, 1));
        middle(row.first, null, @round((v.height - high) / 2), high);
        var in = row.first;
        while (in) |child| : (in = child.next) child.at.x += edge;
        i += 1;
    }
}

/// Joins a big main button to the menu right beside it.
fn join(n: *Node) void {
    if (n.spacing > 2) return;
    var it = Tree.laid(n.first);
    while (it) |one| : (it = Tree.laid(one.next)) {
        const next = Tree.laid(one.next) orelse return;
        if (one.what != .button or next.what != .menu or looks.kind(one) != .play or looks.kind(next) != .play) continue;
        one.joined = next;
        next.joined = one;
    }
}

/// Places a section's title and what's beside it. Returns the height.
fn titled(x: *const Layout, n: *Node, wide: f32) f32 {
    const least = if (n.size == .small) x.rowHeight(n) else Widgets.section_h;
    const corner = n.corner orelse return least;
    corner.spacing = if (n.tool) @min(corner.spacing, Toolbar.gap) else corner.spacing;
    const left = if (n.size == .small) x.w.labelRoom(n.tool, wide, n.what.section) + @as(f32, if (n.tool) 0 else Widgets.fold_inset + 4) else @max(wide - x.total(corner), x.w.labelWidth(n.what.section) + 20);
    const room = @max(wide - left, 1);
    const high = @max(x.across(corner, corner.first, null, 0, room), least);
    _ = x.centred(corner.first, 0, 0, high);
    corner.at = .{ .x = left, .y = 0, .w = room, .h = high };
    return high;
}

/// Places floating content in the corners of `n`.
pub fn placeOver(x: *const Layout, n: *const Node) void {
    var it = n.over;
    while (it) |one| : (it = one.next) if (one.what == .over) {
        const wide = x.widest(one) + 2 * over_edge;
        const high = x.place(one, wide);
        const at = one.what.over;
        one.at = .{
            .x = if (at == .topRight or at == .bottomRight) n.at.w - wide - over_gap else over_gap,
            .y = if (at == .bottomLeft or at == .bottomRight) n.at.h - high - over_gap else over_gap,
            .w = wide,
            .h = high,
        };
    };
}

/// The width its contents want, side by side.
pub fn total(x: *const Layout, n: *const Node) f32 {
    var out: f32 = 0;
    var it = Tree.laid(n.first);
    while (it) |child| : (it = Tree.laid(child.next)) out += x.natural(child) + if (child != n.first) n.spacing else 0;
    return out;
}

fn rowHeight(_: *const Layout, n: *const Node) f32 {
    return if (n.tool) Toolbar.tool_h else Widgets.control_h;
}

/// Moves a line's contents `left` across and centers them in `high`, which it returns.
fn centred(_: *const Layout, first: ?*Node, left: f32, top: f32, high: f32) f32 {
    var it = Tree.laid(first);
    while (it) |child| : (it = Tree.laid(child.next)) {
        child.at.x += left;
        child.at.y = top + if (child.top) 0 else @round((high - child.at.h) / 2);
    }
    return high;
}

/// Gives the unused height `more` to whatever fills `n`.
pub fn stretch(n: *Node, more: f32) void {
    n.at.h += more;
    const in = switch (n.what) {
        .column, .card, .box, .section, .aside => n,
        .live => |v| &(v.part orelse return).root,
        .split => return divide(n, n.at.h),
        .row => {
            var it = Tree.laid(n.first);
            while (it) |child| : (it = Tree.laid(child.next)) if (fills(child)) {
                const top = edgeOf(n);
                stretch(child, n.at.h - 2 * top - child.at.h);
                child.at.y = top;
            };
            return;
        },
        else => return,
    };
    share(in, n.at.h);
}

/// Makes what fills `in` as tall as it can be, for all of it to be `high`.
fn share(in: *Node, high: f32) void {
    var count: f32 = 0;
    var low: f32 = 0;
    var it = Tree.laid(in.first);
    while (it) |child| : (it = Tree.laid(child.next)) {
        count += if (fills(child)) 1 else 0;
        low = child.at.bottom() + edgeOf(in);
    }
    // What's put exactly somewhere can go lower than the rest, which still have all of it
    const each = @floor(@max(high - low, 0) / @max(count, 1));
    var lower: f32 = 0;
    it = Tree.laid(in.first);
    while (it) |child| : (it = Tree.laid(child.next)) {
        child.at.y += lower;
        if (!fills(child)) continue;
        stretch(child, each);
        lower += each;
    }
}

/// Splits `high` between the two sides, or gives each all of it if they're side by side.
fn divide(n: *Node, high: f32) void {
    if (n.what.split.beside) {
        var it = Tree.laid(n.first);
        while (it) |child| : (it = Tree.laid(child.next)) stretch(child, high - child.at.h);
        return;
    }
    const first = Tree.laid(n.first) orelse return;
    const second = Tree.laid(first.next) orelse return stretch(first, high - first.at.h);
    const room = high - Widgets.divider_h;
    const top = @min(std.math.clamp(@round(room * n.what.split.now), least_part, @max(room - least_part, least_part)), whole(first));
    stretch(first, top - first.at.h);
    second.at.y = top + Widgets.divider_h;
    stretch(second, room - top - second.at.h);
}

/// How high it'd be with all of it seen.
fn whole(n: *const Node) f32 {
    const in = switch (n.what) {
        .table => |*v| return if (v.keys.len > 0) Table.height(tables.sizeOf(n, v), v.keys.len) else std.math.inf(f32),
        .scroll => |most| return if (most == 0) n.content else n.at.h,
        .column => n,
        .live => |v| &(v.part orelse return n.at.h).root,
        else => return if (fills(n)) std.math.inf(f32) else n.at.h,
    };
    var out = 2 * edgeOf(in);
    var it = Tree.laid(in.first);
    while (it) |child| : (it = Tree.laid(child.next)) out += whole(child) + if (Tree.laid(child.next) != null) in.spacing else 0;
    return out;
}

/// It has something that takes what height there is.
pub fn fills(n: *const Node) bool {
    return switch (n.what) {
        .table, .lines, .split => true,
        .scroll => |most| most == 0,
        .finder => |v| v.seen == 0,
        .editor => |v| v.height == 0,
        .canvas => |v| v.height == 0 and n.aspect == 0,
        .column, .card, .box, .row => anyFills(n.first),
        .section => n.unfolded and anyFills(n.first),
        .live => |v| anyFills((v.part orelse return false).root.first),
        else => false,
    };
}

fn anyFills(first: ?*Node) bool {
    var it = first;
    while (Tree.laid(it)) |child| : (it = child.next) if (fills(child)) return true;
    return false;
}

/// The margin around its contents.
fn edgeOf(n: *const Node) f32 {
    return switch (n.what) {
        .card, .box => n.padding + looks.card_edge,
        .row, .flow, .column, .grid => n.padding,
        .over => over_edge,
        else => 0,
    };
}

pub fn down(x: *const Layout, n: *Node, left: f32, top: f32, wide: f32) f32 {
    var y: f32 = 0;
    var it = Tree.laid(n.first);
    while (it) |child| {
        const fits = switch (child.what) {
            // As wide as their text
            .button, .action, .menu, .popup, .tag => child.grow == 0,
            .dialog => unreachable,
            else => child.width > 0,
        };
        const w = if (fits) @min(x.natural(child), wide) else wide;
        child.at = .{ .x = left, .y = top + y, .w = w, .h = x.place(child, w) };
        y += child.at.h;
        it = Tree.laid(child.next);
        if (it != null) y += n.spacing;
    }
    return @max(y, x.put(n, left, top));
}

/// Puts what `With.at` places exactly there in `n`, from `left` and `top`. Returns how far down it goes.
fn put(x: *const Layout, n: *Node, left: f32, top: f32) f32 {
    var low: f32 = 0;
    var it = n.first;
    while (it) |child| : (it = child.next) {
        const r = child.set orelse continue;
        if (!child.isSeen()) continue;
        const w = if (r.w > 0) r.w else x.natural(child);
        const needed = x.place(child, w);
        child.at = .{ .x = left + r.x, .y = top + r.y, .w = w, .h = needed };
        if (r.h > 0 and fills(child)) stretch(child, @max(r.h - needed, 0));
        if (r.h > 0) child.at.h = r.h;
        low = @max(low, r.y + child.at.h);
    }
    return low;
}

/// Lines of them, as many on each as fit.
fn flow(x: *const Layout, n: *Node, wide: f32) f32 {
    var y: f32 = 0;
    var first = Tree.laid(n.first);
    while (first) |one| {
        var left = wide - x.needs(one);
        var end = Tree.laid(one.next);
        while (end) |next| : (end = Tree.laid(next.next)) {
            left -= n.spacing + x.needs(next);
            if (left < 0) break;
        }
        if (first != Tree.laid(n.first)) y += n.spacing;
        y += x.across(n, one, end, y, wide);
        first = end;
    }
    return y;
}

/// How narrow missing space makes anything.
const least_w = 20;

/// Lays out items `first` to `end` on one line of `in`. Extra space goes to those that grow. Missing space comes from what may be cut first, then the rest that shrink.
pub fn across(x: *const Layout, in: *const Node, first: ?*Node, end: ?*Node, top: f32, wide: f32) f32 {
    var left = wide + in.spacing;
    var grow: f32 = 0;
    var spare: f32 = 0;
    var soft: f32 = 0;
    var it = Tree.laid(first);
    while (it != end) : (it = Tree.laid(it.?.next)) {
        const child = it.?;
        child.beside = true;
        child.at.w = @min(x.natural(child), wide);
        left -= child.at.w + in.spacing;
        grow += grows(child);
        if (!shrinks(child)) continue;
        if (child.cut) spare += @max(child.at.w - least_w, 0) else soft += child.at.w;
    }
    const from_cut = @min(@max(-left, 0), spare);
    const from_rest = @max(-left, 0) - from_cut;
    var at: f32 = 0;
    var high: f32 = 0;
    it = Tree.laid(first);
    while (it != end) : (it = Tree.laid(it.?.next)) {
        const child = it.?;
        if (left > 0 and grow > 0) child.at.w += left * grows(child) / grow;
        if (shrinks(child)) {
            if (!child.cut) {
                if (from_rest > 0) child.at.w = @max(child.at.w * (1 - from_rest / soft), @min(child.at.w, least_w));
            } else if (spare > 0) child.at.w -= from_cut * @max(child.at.w - least_w, 0) / spare;
        }
        child.at = .{ .x = at, .y = 0, .w = child.at.w, .h = if (child.what == .gap) 0 else x.place(child, child.at.w) };
        at += child.at.w + in.spacing;
        high = @max(high, child.at.h);
    }
    middle(first, end, top, high);
    return high;
}

fn grows(n: *const Node) f32 {
    return if (n.what == .gap and n.grow == 0 and n.width == 0) 1 else n.grow;
}

fn shrinks(n: *const Node) bool {
    return n.width == 0 and switch (n.what) {
        .button, .action, .menu, .popup => n.cut,
        .title, .tag, .toggle, .gap => false,
        .tabs => !n.header,
        else => true,
    };
}

/// Centers a line's contents, except cards, which stretch, and some that stay at the top.
fn middle(first: ?*Node, end: ?*Node, top: f32, high: f32) void {
    var it = Tree.laid(first);
    while (it != end) : (it = Tree.laid(it.?.next)) {
        const child = it.?;
        if (child.what == .card or child.what == .box) child.at.h = high;
        child.at.y = top + if (child.top) 0 else @round((high - child.at.h) / 2);
    }
}

fn grid(x: *const Layout, n: *Node, least: f32, wide: f32) f32 {
    const columns = @max(@floor((wide + n.spacing) / (@max(least, 1) + n.spacing)), 1);
    const w = @floor((wide - n.spacing * (columns - 1)) / columns);
    var y: f32 = 0;
    var at: f32 = 0;
    var high: f32 = 0;
    var first = Tree.laid(n.first);
    var it = first;
    while (it) |child| : (it = Tree.laid(child.next)) {
        if (at == columns) {
            level(first, child, high);
            first = child;
            y += high + n.spacing;
            at = 0;
            high = 0;
        }
        child.at = .{ .x = at * (w + n.spacing), .y = y, .w = w, .h = x.place(child, w) };
        high = @max(high, child.at.h);
        at += 1;
    }
    level(first, null, high);
    return y + high;
}

/// Cards on one line are as tall as each other.
fn level(first: ?*Node, end: ?*Node, high: f32) void {
    var it = first;
    while (it != end) : (it = it.?.next) if (it.?.what == .card or it.?.what == .box) {
        it.?.at.h = high;
    };
}
