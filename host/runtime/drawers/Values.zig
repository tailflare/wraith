//! Shows any value in a panel: a row per field, with nested fields that open. Uses the type's drawer if there is one.

const std = @import("std");
const os = @import("lib_os");
const dyn = @import("skry_dyn");
const lang = @import("skry_lang");
const Drawers = @import("Drawers.zig");
const Difference = @import("../scene/Difference.zig");
const Field = @import("../settings/Field.zig");
const PluginDrawers = @import("PluginDrawers.zig");
const Panel = @import("lib_ui").Panel;
const Relay = @import("Relay.zig");
const list = @import("../collections/list.zig");
const Scene = @import("../scene/Scene.zig");
const Stored = @import("../scene/Stored.zig");
const Picking = @import("../files/Picking.zig");
const Things = @import("../Things.zig");
const Checked = @import("../PluginSkry.zig").Checked;
const wraith = @import("wraith");
const Ui = @import("wraith_ui").Wraith.Ui;
const W = wraith.Wraith;
const Skry = wraith.Skry;
const skry = wraith.skry;
const Unit = lang.Unit;
const Allocator = std.mem.Allocator;

pub const Source = struct {
    ctx: *anyopaque,

    /// In `a` or its `view`. Null if there's none now.
    now: *const fn (ctx: *anyopaque, a: Allocator) error{OutOfMemory}!?Now,

    /// `edit`'s label is for the history.
    alter: *const fn (ctx: *anyopaque, edit: *const Edit) void,

    drop: *const fn (ctx: *anyopaque) void,
};

pub const Now = struct {
    value: dyn.Value,

    /// What a reset restores now.
    start: ?dyn.Value = null,

    /// For the reset button. Null if it can't be reset.
    start_is: ?[]const u8 = null,

    can_set: bool = true,

    /// Items can be added and removed, as nothing else has the lists' memory.
    can_resize: bool = false,

    /// From other objects edited with it. Differences are marked.
    others: []const dyn.Value = &.{},

    /// Game units per metre.
    metre: f64 = 1,

    /// Has the value's type, with a reference for the caller. Null for the API's types.
    checked: ?*const Checked = null,

    /// What isn't in `a` lasts until this is closed.
    view: ?struct { scene: *Scene, epoch: u64 } = null,

    /// Fields the game lacks, which aren't shown.
    lacks: []const []const u8 = &.{},

    /// Only the values' types can be used after.
    fn close(n: *Now) void {
        if (n.view) |v| v.scene.close(v.epoch);
        n.view = null;
        n.others = &.{};
    }

    pub fn release(n: *Now) void {
        n.close();
        if (n.checked) |c| c.unref();
    }
};

pub const Edit = struct {
    label: []const u8,
    of: Stored.Type,
    path: []const u32,
    to: To,

    /// Dragging moves the others by the same amount.
    dragged: bool = false,

    pub const To = union(enum) {
        setting: struct { as: *const Field, value: W.SettingValue },

        /// A value with the same layout as the original.
        value: dyn.Value,

        back: dyn.Value,

        none,
        some,

        /// Adds an item at the end.
        add,

        /// Removes the item at the path.
        remove,

        /// For the value, then its `others`. `from` is what was shown.
        each: struct { from: []const dyn.Value, to: []const dyn.Value },
    };

    /// An edited copy of `x`, in `a`. Unchanged parts may still point into `x`.
    pub fn apply(e: *const Edit, a: Allocator, x: dyn.Value) error{ OutOfMemory, Invalid }!dyn.Value {
        return e.applyTo(a, x, 0);
    }

    /// `x` is item `i` of `each`.
    pub fn applyTo(e: *const Edit, a: Allocator, x: dyn.Value, i: usize) error{ OutOfMemory, Invalid }!dyn.Value {
        // Its type was reloaded since
        if (x.unit != e.of.unit or x.type != e.of.type or x.variant != e.of.variant) return error.Invalid;
        const out = (dyn.copy.copy(a, x, .{}) catch |err| return if (err == error.OutOfMemory) error.OutOfMemory else error.Invalid).value;
        const at = walk(out, e.path) orelse return error.Invalid;
        const failed = struct {
            fn failed(err: anyerror) error{ OutOfMemory, Invalid } {
                return if (err == error.OutOfMemory) error.OutOfMemory else error.Invalid;
            }
        }.failed;
        switch (e.to) {
            .setting => |s| {
                @memset(bytesOf(at), 0);
                try s.as.edit(a, at, s.value);
            },
            .value, .back => |v| {
                // Copied, as its memory may be freed later
                const from = bytesOf((dyn.copy.copy(a, v, .{}) catch |err| return failed(err)).value);
                const to = bytesOf(at);
                if (from.len != to.len) return error.Invalid;
                @memcpy(to, from);
            },
            .each => |all| {
                if (i >= all.to.len) return error.Invalid;
                const was = all.from[i];
                if (was.size() != at.size()) return error.Invalid;
                const now: dyn.Value = .at(was.unit, was.variant, was.type, at.ptr);
                @memcpy(bytesOf(at), bytesOf(try Difference.along(a, now, was, all.to[i], false)));
            },
            .none => at.setNone() catch return error.Invalid,
            .some => begin(a, at.setSome() catch return error.Invalid) catch |err| return failed(err),
            .add => add(a, at) catch |err| return failed(err),
            .remove => {
                if (e.path.len == 0) return error.Invalid;
                const last = e.path.len - 1;
                remove(walk(out, e.path[0..last]) orelse return error.Invalid, e.path[last]) catch |err| return failed(err);
            },
        }
        return out;
    }
};

fn bytesOf(x: dyn.Value) []u8 {
    return x.ptr[0..@intCast(x.size())];
}

/// `x` is a slice.
fn add(a: Allocator, x: dyn.Value) dyn.fill.Error!void {
    const child = switch (x.unit.resolved(x.type)) {
        .slice => |s| s.child,
        else => return error.WrongKind,
    };
    const n = try x.len();
    const to = try dyn.fill.items(a, x, child, n + 1);
    const size: usize = @intCast(x.unit.mem(child, x.variant).size);
    const all = to[0 .. size * @as(usize, @intCast(n + 1))];
    if (n > 0) @memcpy(all[0 .. all.len - size], (try x.element(0)).ptr);
    try x.setSlice(@intFromPtr(to), n + 1);
    try begin(a, try x.element(n));
}

fn remove(x: dyn.Value, i: u64) dyn.Value.Error!void {
    if (x.kind() != .slice) return error.WrongKind;
    const n = try x.len();
    const at = bytesOf(try x.element(i));
    const rest = at.len * @as(usize, @intCast(n - i - 1));
    @memmove(at.ptr[0..rest], at.ptr[at.len..][0..rest]);
    try x.setSlice(if (n == 1) 0 else x.word(0), n - 1);
}

/// A path's step to a struct's base.
const base_step = std.math.maxInt(u32);

/// `path` has one index per step.
pub fn walk(x: dyn.Value, path: []const u32) ?dyn.Value {
    var at = x;
    for (path) |i| at = if (list.elementOf(at, i)) |item| item else switch (at.kind()) {
        .optional => (at.some() catch null) orelse return null,
        .array, .slice => at.element(i) catch return null,
        .@"struct", .@"union" => if (i == base_step) (at.base() catch null) orelse return null else at.field(i) catch return null,
        .thin => at.inner() catch return null,
        .any => {
            const in = (at.held() catch null) orelse return null;
            if (heldStep(in) != i) return null;
            at = in;
            continue;
        },
        else => return null,
    };
    return at;
}

/// A path's step into an `any`. Uses its type, so the path ends if that changes.
pub fn heldStep(in: dyn.Value) u32 {
    return @truncate(in.unit.decl(in.decl().?).hash);
}

/// Sets `x`, zeroed, to its defaults.
pub fn begin(a: Allocator, x: dyn.Value) dyn.fill.Error!void {
    switch (x.kind()) {
        .@"struct" => {
            if (try x.base()) |b| try begin(a, b);
            for (try x.fields(), 0..) |f, i| if (f.only.contains(x.variant) and f.type != null) {
                const at = try x.field(@intCast(i));
                if (f.default) |d| try dyn.fill.fill(a, at, d) else try begin(a, at);
            }
        },
        .array => for (0..@intCast(try x.len())) |i| try begin(a, try x.element(i)),
        else => {},
    }
}

/// A value shown in one place in a panel. Lasts while the panel can use it.
pub const Root = struct {
    /// For `name`.
    arena: std.heap.ArenaAllocator,

    drawers: *Drawers,

    /// The panel's plugin, which can't unload before this.
    things: *Things,

    source: Source,

    /// The full name, like `Wraith.Speed`, or empty.
    name: []const u8,

    /// Refresh interval, or 0 for never.
    ms: u32,

    refs: os.atomic.RefCount(u32) = .init(1),

    /// `source` is dropped once the panel is done with it, or now on failure.
    pub fn show(d: *Drawers, things: *Things, ui: Ui.View, source: Source, name: []const u8, ms: u32) error{OutOfMemory}!void {
        errdefer source.drop(source.ctx);
        const r = try d.roots.take();
        errdefer d.roots.give(r);
        const named = try r.arena.allocator().dupe(u8, name);
        r.* = .{ .arena = r.arena, .drawers = d, .things = things, .source = source, .name = named, .ms = ms };
        things.begin();
        _ = d.shown.fetchAdd(1, .monotonic);
        ui.live(ms, .owned(r, describe, release));
    }

    fn release(r: *Root) void {
        if (!r.refs.release()) return;
        const things = r.things;
        const drawers = r.drawers;
        r.source.drop(r.source.ctx);
        drawers.roots.give(r);
        drawers.hidden();
        things.finish();
    }

    fn describe(r: *Root, ui: Ui.View) void {
        const b = r.begin() catch return;
        defer b.end();
        b.all(ui) catch ui.with(.{ .tone = .danger }).text("Out of memory to show this");
    }

    /// `end` after.
    fn begin(r: *Root) error{OutOfMemory}!*Build {
        const b = try r.drawers.builds.take();
        r.refs.retain();
        b.* = .{ .root = r, .arena = b.arena };
        return b;
    }

    /// The value at `p` now. The caller closes the `Now`.
    fn read(r: *Root, a: Allocator, of: *const Now, p: *const Build.Place) error{OutOfMemory}!?struct { Now, dyn.Value } {
        var now = try r.source.now(r.source.ctx, a) orelse return null;
        const x = p.in(&now, of) orelse {
            now.release();
            return null;
        };
        return .{ now, x };
    }
};

/// One build of the value, or a row of its lists. Lasts until the panel releases its handlers, which only hold paths or copies.
pub const Build = struct {
    root: *Root,
    refs: os.atomic.RefCount(u32) = .init(1),

    /// Building thread only.
    arena: std.heap.ArenaAllocator,

    now: Now = undefined,
    is_there: bool = false,

    fn end(b: *Build) void {
        if (b.is_there) b.now.close();
        b.release();
    }

    pub fn release(b: *Build) void {
        if (!b.refs.release()) return;
        const r = b.root;
        if (b.is_there) b.now.release();
        r.drawers.builds.give(b);
        r.release();
    }

    const Error = dyn.fill.Error;

    fn rangeOf(b: *const Build, p: *const Place, whole: bool) Ui.Range {
        var out = rangeIn(p.value.unit, p.attributes, whole);
        if (p.value.unit.attribute(p.attributes, "Wraith.Length") != null) out.speed = length_speed * b.now.metre;
        return out;
    }

    fn all(b: *Build, ui: Ui.View) error{OutOfMemory}!void {
        b.now = try b.root.source.now(b.root.source.ctx, b.arena.allocator()) orelse return;
        b.is_there = true;
        const x = b.now.value;
        const p: Place = .{ .path = &.{}, .attributes = &.{}, .as = .{ .name = "", .label = "", .help = "", .hidden = false, .default = null }, .name = b.root.name, .value = x, .start = b.now.start };
        (blk: {
            if (b.root.drawers.find(.of(x))) |d| {
                defer d.leave();
                _ = b.draw(ui, d, &p);
                // On its own, show all the fields too
                if (b.root.name.len > 0 and hasFields(x)) break :blk b.fields(ui.with(.{ .size = .small, .folded = true }).section("Fields"), &p);
                break :blk;
            }
            break :blk b.fields(ui, &p);
        }) catch |err| if (err == error.OutOfMemory) return error.OutOfMemory;
    }

    const Place = struct {
        path: []const u32,
        attributes: []const Unit.Attribute,
        as: Field,

        /// The full name, like `Wraith.ActiveCamera.camera`.
        name: []const u8,

        value: dyn.Value,
        start: ?dyn.Value,

        /// In an optional, so it can be cleared.
        in_optional: bool = false,

        /// In a list, so it can be removed.
        in_list: bool = false,

        /// The selected things have different values here.
        differs: bool = false,

        /// Null if it's gone, or its type was reloaded since `was`.
        fn in(p: *const Place, now: *const Now, was: *const Now) ?dyn.Value {
            const x = now.value;
            if (x.unit != was.value.unit or x.type != was.value.type or x.variant != was.value.variant) return null;
            return p.typed(walk(x, p.path) orelse return null);
        }

        fn typed(p: *const Place, x: dyn.Value) dyn.Value {
            return .at(p.value.unit, p.value.variant, p.value.type, x.ptr);
        }
    };

    fn isLacking(b: *const Build, name: []const u8) bool {
        const whole = b.root.name.len + 1;
        if (name.len <= whole) return false;
        for (b.now.lacks) |x| if (std.mem.eql(u8, x, name[whole..])) return true;
        return false;
    }

    fn step(b: *Build, p: *const Place, i: u32) error{OutOfMemory}![]const u32 {
        return std.mem.concat(b.arena.allocator(), u32, &.{ p.path, &.{i} });
    }

    fn fields(b: *Build, ui: Ui.View, p: *const Place) Error!void {
        const a = b.arena.allocator();
        const x = p.value;
        if (list.lenOf(x)) |n| {
            if (n > many) return b.listed(ui, p, n);
            for (0..n) |i| try b.item(ui, try b.element(p, i));
            return;
        }
        switch (x.kind()) {
            .@"struct" => {
                if (try x.base()) |from| try b.fields(ui, &.{ .path = try b.step(p, base_step), .attributes = &.{}, .as = p.as, .name = p.name, .value = from, .start = if (p.start) |s| s.base() catch null else null });
                const all_of = try x.fields();
                for (try inOrder(a, x.unit, all_of)) |i| {
                    const f = &all_of[i];
                    if (!f.only.contains(x.variant) or f.type == null or x.unit.attribute(f.attributes, "Wraith.Hidden") != null) continue;
                    const name = try std.mem.join(a, ".", &.{ p.name, f.name });
                    if (b.isLacking(name)) continue;
                    try b.item(ui, try b.place(p, @intCast(i), .{ .name = f.name, .doc = f.doc, .attributes = f.attributes, .type = f.type.?, .default = f.default, .entities = true }, name, try x.field(@intCast(i)), if (p.start) |s| s.field(@intCast(i)) catch null else null));
                }
            },
            .@"union" => {
                const tag = try x.base() orelse return b.say(ui, "One of several types, unknown which");
                const i = try x.fieldIndex(try tag.member() orelse return) orelse return;
                const f = &(try x.fields())[i];
                if (f.type == null) return b.say(ui.named(try Field.labelOf(a, x.unit, f.attributes, f.name)), "");
                try b.item(ui, try b.place(p, i, .{ .name = f.name, .doc = f.doc, .attributes = f.attributes, .type = f.type.?, .default = null, .entities = true }, try std.mem.join(a, ".", &.{ p.name, f.name }), try x.field(i), null));
            },
            .bitfield => for (try x.fields(), 0..) |f, i| if (f.only.contains(x.variant)) {
                const n = try x.bits(@intCast(i));
                const is_flag = if (f.type) |t| x.unit.resolved(t) == .bool else true;
                b.say(ui.named(try Field.labelOf(a, x.unit, f.attributes, f.name)), if (is_flag) (if (n != 0) "Yes" else "No") else try std.fmt.allocPrint(a, "{d}", .{n}));
            },
            .array, .slice => {
                const n = try x.len();
                // Editable items show their fields too
                if (n > many and (!b.now.can_set or b.isLine(try x.element(0)))) return b.listed(ui, p, n);
                for (0..@intCast(n)) |i| try b.item(ui, try b.element(p, i));
            },
            .any => {
                const in = try x.held() orelse return b.say(ui, try b.brief(x));
                const at = heldStep(in);
                try b.fields(ui, &.{ .path = try b.step(p, at), .attributes = &.{}, .as = p.as, .name = p.name, .value = in, .start = if (p.start) |s| walk(s, &.{at}) else null });
            },
            else => b.say(ui, try b.brief(x)),
        }
    }

    /// Indexes in display order.
    fn inOrder(a: Allocator, u: *const Unit, of: []const Unit.Field) error{OutOfMemory}![]const u32 {
        const out = try a.alloc(u32, of.len);
        for (out, 0..) |*to, i| to.* = @intCast(i);
        const By = struct { u: *const Unit, of: []const Unit.Field };
        std.mem.sort(u32, out, By{ .u = u, .of = of }, struct {
            fn before(by: By, x: u32, y: u32) bool {
                return Field.orderOf(by.u, by.of[x].attributes) < Field.orderOf(by.u, by.of[y].attributes);
            }
        }.before);
        return out;
    }

    /// Longer lists are built as they scroll.
    const many = 32;

    /// Rows are built as they scroll into view.
    fn listed(b: *Build, ui: Ui.View, p: *const Place, n: u64) Error!void {
        const l = try b.arena.allocator().create(List);
        l.* = .{ .b = b, .p = p.* };
        b.refs.retain();
        ui.list(n, 24, .owned(l, List.row, List.drop));
    }

    const List = struct {
        b: *Build,
        p: Place,

        fn drop(l: *List) void {
            l.b.release();
        }

        fn row(l: *List, ui: Ui.View, i: u64) void {
            l.put(ui, i) catch {};
        }

        fn put(l: *List, row_: Ui.View, i: u64) Error!void {
            const r = l.b.root;
            const b = try r.begin();
            defer b.end();
            b.now = try r.source.now(r.source.ctx, b.arena.allocator()) orelse return;
            b.is_there = true;
            var of = l.p;
            of.value = l.p.in(&b.now, &l.b.now) orelse return;
            of.start = if (b.now.start) |s| if (walk(s, of.path)) |x| of.typed(x) else null else null;
            const ui = row_.with(.{ .grow = 1 }).column();
            const p = try b.element(&of, i);
            if (!hasFields(p.value)) return b.item(ui, p);
            const said = if (b.root.drawers.find(.of(p.value))) |d| said: {
                defer d.leave();
                break :said try b.summary(d, p.value);
            } else null;
            const text = if (said) |x| (if (x.len > 0) x else null) else null;
            const shown = text orelse try b.brief(p.value);
            ui.named(p.as.label).with(.{ .tone = .quiet, .grow = 1, .cut = true, .tip = .from(shown) }).text(shown);
        }
    };

    fn element(b: *Build, p: *const Place, i: u64) Error!Place {
        const a = b.arena.allocator();
        const x = list.elementOf(p.value, i) orelse try p.value.element(i);
        const name = try std.fmt.allocPrint(a, "{s}[{d}]", .{ p.name, i });
        const start: ?dyn.Value = if (p.start) |s| s.element(i) catch null else null;
        var out = try b.place(p, std.math.cast(u32, i) orelse return error.OutOfRange, .{ .name = name, .doc = null, .attributes = p.attributes, .type = x.type, .default = null, .entities = true }, name, x, start);
        out.as.label = try std.fmt.allocPrint(a, "{d}", .{i});
        out.in_list = b.canResize(p.value);
        return out;
    }

    fn place(b: *Build, p: *const Place, i: u32, said: Field.Said, name: []const u8, x: dyn.Value, start: ?dyn.Value) Error!Place {
        return .{ .path = try b.step(p, i), .attributes = said.attributes, .as = try .of(b.arena.allocator(), x.unit, x.variant, said), .name = name, .value = x, .start = start };
    }

    fn canResize(b: *const Build, x: dyn.Value) bool {
        return b.now.can_set and b.now.can_resize and x.kind() == .slice and list.lenOf(x) == null;
    }

    fn item(b: *Build, ui: Ui.View, given: Place) Error!void {
        const a = b.arena.allocator();
        var p = given;
        p.differs = b.differs(&p);
        // By name, so it keeps its state when others are added or removed
        const at = ui.with(.{ .key = .from(p.as.name), .tip = .from(p.as.help) });
        const label: skry.String = .from(p.as.label);
        if (p.value.kind() == .optional and p.as.kind != .choice and p.as.kind != .text) {
            const in = try p.value.some() orelse {
                const row = at.with(.{ .key = .from(p.as.name), .tip = .from(p.as.help), .spacing = 4 }).named(label.slice());
                const as = try a.create(Field);
                as.* = p.as;
                try b.box(row, &p, false, if (as.start()) |s| .{ .setting = .{ .as = as, .value = s } } else .some);
                row.with(.{ .grow = 1, .tone = .quiet }).text(nothingOf(&p) orelse "None");
                return b.ends(row, &p, true);
            };
            const start = if (p.start) |s| s.some() catch null else null;
            const help = p.as.help;
            p = .{ .path = try b.step(&p, 0), .attributes = p.attributes, .as = try .of(a, in.unit, in.variant, .{ .name = p.as.name, .doc = help, .attributes = p.attributes, .type = in.type, .default = null, .entities = true }), .name = p.name, .value = in, .start = start, .in_optional = true, .in_list = p.in_list, .differs = p.differs };
        }
        var retyped = true;
        if (sameAs(&p)) |t| {
            if (Stored.sameLayout(.of(p.value), t)) {
                p.value = .at(t.unit, t.variant, t.type, p.value.ptr);
                if (p.start) |s| p.start = .at(t.unit, t.variant, t.type, s.ptr);
            } else retyped = false;
        }
        const x = p.value;
        const section = ui.with(.{ .key = .from(p.as.name), .tip = .from(p.as.help), .size = .small, .folded = !b.canResize(x) and !p.in_list });
        if (b.root.drawers.find(.of(x))) |d| {
            defer d.leave();
            const summed = try b.summary(d, x);
            const said = summed orelse {
                const row = at.with(.{ .key = .from(p.as.name), .tip = .from(p.as.help), .spacing = 4 }).named(label.slice());
                if (p.in_optional) try b.box(row, &p, true, .none);
                if (b.draw(row, d, &p)) p.differs = false;
                return b.ends(row, &p, true);
            };
            const in = section.section(label.slice());
            const corner = in.with(.{ .spacing = 4 }).corner();
            if (p.in_optional) try b.box(corner, &p, true, .none);
            corner.with(.{ .tone = .quiet, .grow = 1, .cut = true }).text(if (said.len > 0) said else try b.brief(x));
            try b.ends(corner, &p, false);
            _ = b.draw(in, d, &p);
            if (hasFields(x)) try b.fields(in.with(.{ .size = .small, .folded = true }).section("Fields"), &p);
            return;
        }
        if (p.as.kind == null and hasFields(x)) {
            const in = section.section(label.slice());
            const corner = in.with(.{ .spacing = 4 }).corner();
            if (p.in_optional) try b.box(corner, &p, true, .none);
            if (retyped) corner.with(.{ .tone = .quiet, .grow = 1, .cut = true }).text(try b.brief(x)) else corner.with(.{ .tone = .warning, .grow = 1 }).text("Its layout doesn't match its SameAs type");
            try b.ends(corner, &p, false);
            return b.fields(in, &p);
        }
        const row = at.with(.{ .key = .from(p.as.name), .tip = .from(p.as.help), .spacing = 4 }).named(label.slice());
        if (p.in_optional) try b.box(row, &p, true, .none);
        if (try b.control(row.with(.{ .grow = 1 }), &p)) p.differs = false;
        try b.ends(row, &p, true);
    }

    fn differs(b: *const Build, p: *const Place) bool {
        for (b.now.others) |x| if (!(dyn.equal(p.value, walk(x, p.path) orelse return true) catch true)) return true;
        return false;
    }

    /// Whether an optional has a value. A click sets `to`.
    fn box(b: *Build, row: Ui.View, p: *const Place, on: bool, to: Edit.To) Error!void {
        const x = try b.acting(p);
        x.to = to;
        row.with(.{ .key = .from("box"), .size = .small, .enabled = b.now.can_set }).toggle("", on, .owned(x, Act.ticked, Act.drop));
    }

    /// A row's reset, add and remove buttons. With `is_steady` reset is always there, so drags don't move things.
    fn ends(b: *Build, row: Ui.View, p: *const Place, is_steady: bool) Error!void {
        if (p.differs) row.with(.{ .key = .from("differs"), .tone = .quiet, .icon = .from("equal-not"), .tip = .from("The selected items have different values") }).text("");
        if (!b.now.can_set) return;
        if (b.now.start_is) |start_is| {
            const is_changed = if (p.start) |start| !(dyn.equal(p.value, start) catch true) else false;
            if (is_changed or is_steady) row.with(.{ .key = .from("back"), .enabled = is_changed }).reset(start_is, if (p.start) |start| try b.act(p, .{ .back = start }) else .none);
        }
        if (b.canResize(p.value)) row.with(.{ .key = .from("add"), .tone = .quiet, .icon = .from("plus"), .tip = .from("Add") }).button("", try b.act(p, .add));
        if (p.in_list) row.with(.{ .key = .from("remove"), .tone = .quiet, .icon = .from("x"), .tip = .from("Remove") }).button("", try b.act(p, .remove));
    }

    /// Copies of this and the values edited with it, or only this if any is missing.
    fn everyones(b: *Build, p: *const Place) error{OutOfMemory}![]const dyn.Value {
        const a = b.arena.allocator();
        const out = try a.alloc(dyn.Value, 1 + b.now.others.len);
        out[0] = try PluginDrawers.copied(a, p.value);
        for (out[1..], b.now.others) |*to, other| to.* = try PluginDrawers.copied(a, p.typed(walk(other, p.path) orelse return out[0..1]));
        return out;
    }

    /// For values without parts. True if it shows differences itself.
    fn control(b: *Build, ui: Ui.View, p: *const Place) Error!bool {
        const value = p.as.shown(p.value);
        const alias = try b.aliasOf(p.attributes, p.value);
        if (value == null or !b.now.can_set) {
            const in = if (alias != null) ui.with(.{ .spacing = 6 }).row() else ui;
            if (alias) |x| in.with(.{ .key = .from("alias") }).text(x);
            b.say(if (alias != null) in.with(.{ .key = .from("name"), .tone = .quiet, .grow = 1, .cut = true }) else in, try b.brief(p.value));
            return false;
        }
        const using = try b.acting(p);
        switch (value.?.get() orelse {
            using.drop();
            return false;
        }) {
            .toggle => |on| ui.toggle("", on, .owned(using, Act.toggled, Act.drop)),
            .number => |n| {
                const range = b.rangeOf(p, p.as.whole);
                using.all = try b.everyones(p);
                if (using.all.len > 1) {
                    const each = try b.arena.allocator().alloc(f64, using.all.len);
                    for (each, using.all) |*to, x| to.* = if (p.as.shown(x)) |s| if (s.get()) |y| y.number else n else n;
                    ui.numbers("", @as([]const f64, each), range, .owned(using, Act.numberedAll, Act.drop));
                    return true;
                }
                switch (Field.lookOf(p.as.control, range.max > range.min and std.math.isFinite(range.max - range.min))) {
                    .slider => ui.slider("", n, range, .owned(using, Act.slid, Act.drop)),
                    .stepper => ui.stepper("", n, range, .owned(using, Act.numbered, Act.drop)),
                    else => ui.number("", n, range, .owned(using, Act.numbered, Act.drop)),
                }
            },
            .choice => |i| {
                const options = try b.arena.allocator().alloc(skry.String, p.as.choices.len);
                for (options, p.as.choices) |*o, c| o.* = .from(c);
                ui.choice("", options, i, .owned(using, Act.picked, Act.drop));
            },
            .text => |t| {
                // Even without an alias, as typing can give it one
                const is_name = p.value.unit.attribute(p.attributes, "Wraith.Aliased") != null;
                const in = if (p.as.path == null and !is_name) ui else ui.with(.{ .spacing = 4 }).row();
                if (alias) |x| in.with(.{ .key = .from("alias") }).text(x);
                in.with(.{ .key = .from("text"), .grow = 1 }).field(if (p.as.optional) nothingOf(p) orelse "" else "", t.slice(), .owned(using, Act.typed, Act.drop), .none, .none);
                if (p.as.path != null) in.with(.{ .key = .from("pick"), .tone = .quiet, .icon = .from("folder"), .tip = .from("Browse") }).button("", .owned(try b.acting(p), Act.pick, Act.drop));
            },
            .keys, .entity, .none => {
                using.drop();
                b.say(ui, try b.brief(p.value));
            },
        }
        return false;
    }

    fn say(_: *Build, ui: Ui.View, text: []const u8) void {
        ui.text(text);
    }

    fn isLine(b: *Build, x: dyn.Value) bool {
        if (b.root.drawers.find(.of(x))) |d| {
            defer d.leave();
            return !hasFields(x);
        }
        return !hasFields(x) and x.kind() != .optional;
    }

    /// For names with one. `attributes` are its field's.
    fn aliasOf(b: *Build, attributes: []const Unit.Attribute, x: dyn.Value) Error!?[]const u8 {
        const said = x.unit.attribute(attributes, "Wraith.Aliased") orelse return null;
        const set = switch (Field.argument(said, 0) orelse return null) {
            .name => |n| x.unit.decl(n.decl).name,
            else => return null,
        };
        const text = if (x.kind() == .optional) try x.some() orelse return null else x;
        if (text.kind() != .string) return null;
        return b.root.things.display.aliases.find(b.arena.allocator(), set, try text.text() orelse return null);
    }

    fn brief(b: *Build, x: dyn.Value) Error![]const u8 {
        var out: std.Io.Writer.Allocating = .init(b.arena.allocator());
        b.words(&out.writer, x) catch |err| return if (err == error.WriteFailed) error.OutOfMemory else @errorCast(err);
        return out.written();
    }

    fn words(b: *Build, w: *std.Io.Writer, x: dyn.Value) (Error || error{WriteFailed})!void {
        if (list.lenOf(x)) |n| return w.print("{d} items", .{n});
        switch (x.kind()) {
            .bool => try w.writeAll(if (try x.boolean()) "Yes" else "No"),
            .float => {
                const n = try x.decimal();
                if (n == @round(n) and @abs(n) < 1e15) try w.print("{d}", .{n}) else try w.print("{d:.3}", .{n});
            },
            .int, .thin => try w.print("{d}", .{x.int() catch return b.json(w, x)}),
            .@"enum", .error_set => if (try x.member()) |m| try w.writeAll(try Field.labelOf(b.arena.allocator(), x.unit, &.{}, m)) else try w.print("{d}", .{try x.int()}),
            .string => try w.writeAll(try x.text() orelse ""),
            .optional => if (try x.some()) |y| try b.words(w, y) else try w.writeAll("None"),
            .any => {
                const name = try x.heldName() orelse return w.writeAll("None");
                const last = name[if (std.mem.findScalarLast(u8, name, '.')) |i| i + 1 else 0..];
                const in = try x.held() orelse return w.print("{s}, from a plugin that isn't loaded", .{last});
                try w.writeAll(try Field.labelOf(b.arena.allocator(), in.unit, in.unit.decl(in.decl().?).attributes, last));
            },
            .array, .slice => {
                const n = try x.len();
                if (n == 0 or n > many or hasFields(try x.element(0))) return w.print("{d} items", .{n});
                for (0..@intCast(n)) |i| {
                    if (i > 0) try w.writeAll(", ");
                    try b.words(w, try x.element(i));
                }
            },
            .@"struct" => {
                var any = false;
                for (try x.fields(), 0..) |f, i| if (f.only.contains(x.variant) and f.type != null and x.unit.attribute(f.attributes, "Wraith.Hidden") == null) {
                    const y = try x.field(@intCast(i));
                    if (any) try w.writeAll(", ");
                    any = true;
                    if (y.kind() == .@"struct") {
                        try w.writeAll("(");
                        try b.words(w, y);
                        try w.writeAll(")");
                    } else if (try b.aliasOf(f.attributes, y)) |alias| {
                        try w.print("{s} ({s})", .{ alias, try y.text() orelse "" });
                    } else try b.words(w, y);
                }
            },
            else => try b.json(w, x),
        }
    }

    fn json(_: *Build, w: *std.Io.Writer, x: dyn.Value) (Error || error{WriteFailed})!void {
        return dyn.json.write(w, x, .{});
    }

    // Drawers

    /// Null for drawers that fill the row themselves.
    fn summary(b: *Build, d: *Drawers.Added, x: dyn.Value) Error!?[]const u8 {
        const C = struct { b: *Build, d: *Drawers.Added, x: dyn.Value, out: error{OutOfMemory}!?[]const u8 };
        var c: C = .{ .b = b, .d = d, .x = x, .out = null };
        d.handle.of.things.tasks.runInGame(&c, struct {
            fn run(y: *C) void {
                const given = &y.d.uses.func;
                const said = given.table.?.summary(given.self, @ptrCast(y.x.ptr));
                const copy: []const u8 = y.b.arena.allocator().dupe(u8, said.optional() orelse return) catch {
                    y.out = error.OutOfMemory;
                    return;
                };
                y.out = copy;
            }
        }.run);
        return c.out;
    }

    /// True if the drawer takes every value, so it shows differences.
    fn draw(b: *Build, ui: Ui.View, d: *Drawers.Added, p: *const Place) bool {
        const s = b.arena.allocator().create(Shown) catch return false;
        s.* = .{ .b = b, .p = p.*, .every = b.everyones(p) catch return false };
        s.p.value = s.every[0];
        const C = struct { b: *Build, d: *Drawers.Added, ui: Ui.View, s: *Shown };
        d.handle.of.things.tasks.runInGame(C{ .b = b, .d = d, .ui = ui, .s = s }, struct {
            fn run(c: C) void {
                const h = c.d.handle;
                const given = &c.d.uses.func;
                var call: Relay.Call = .init(c.b.root.drawers, c.b, h.of.things);
                defer call.deinit();
                const view = call.view(c.ui);
                if (view.table == null) return;
                given.table.?.draw(given.self, view, .{ .self = c.s, .table = &Shown.table });
            }
        }.run);
        return s.shows_all;
    }

    // Changes

    fn alter(b: *Build, p: *const Place, path: []const u32, to: Edit.To) void {
        const source = b.root.source;
        source.alter(source.ctx, &.{ .label = p.as.label, .of = .of(b.now.value), .path = path, .to = to, .dragged = Panel.dragged.load(.acquire) });
    }

    fn acting(b: *Build, p: *const Place) error{OutOfMemory}!*Act {
        const x = try b.arena.allocator().create(Act);
        x.* = .{ .b = b, .p = p.*, .to = undefined };
        b.refs.retain();
        return x;
    }

    fn act(b: *Build, p: *const Place, to: Edit.To) error{OutOfMemory}!Clicked {
        const x = try b.acting(p);
        x.to = to;
        return .owned(x, Act.clicked, Act.drop);
    }
};

const Clicked = @typeInfo(@TypeOf(Ui.View.button)).@"fn".param_types[2].?;

const Act = struct {
    b: *Build,
    p: Build.Place,
    to: Edit.To,

    /// For a number several selected things have.
    all: []const dyn.Value = &.{},

    fn drop(x: *Act) void {
        x.b.release();
    }

    fn set(x: *Act, value: W.SettingValue) void {
        x.make(.{ .setting = .{ .as = &x.p.as, .value = value } });
    }

    fn make(x: *Act, to: Edit.To) void {
        // Clear the optional that contains it
        const path = if (to == .none) x.p.path[0 .. x.p.path.len - 1] else x.p.path;
        x.b.alter(&x.p, path, to);
    }

    fn clicked(x: *Act) void {
        x.make(x.to);
    }

    fn ticked(x: *Act, _: bool) void {
        x.make(x.to);
    }

    fn toggled(x: *Act, on: bool) void {
        x.set(.of(.{ .toggle = on }));
    }

    fn slid(x: *Act, to: f64) void {
        x.set(.of(.{ .number = to }));
    }

    fn numbered(x: *Act, to: f64) void {
        x.set(.of(.{ .number = to }));
    }

    fn numberedAll(x: *Act, to: []const f64) void {
        x.eachNumber(to) catch |err| std.log.warn("can't change {s}: {t}", .{ x.p.as.label, err });
    }

    fn eachNumber(x: *Act, to: []const f64) !void {
        if (to.len != x.all.len) return;
        const scratch = &x.b.root.drawers.scratch;
        const room = try scratch.take();
        defer scratch.give(room);
        const a = room.arena.allocator();
        const values = try a.alloc(dyn.Value, to.len);
        const range = x.b.rangeOf(&x.p, x.p.as.whole);
        for (values, x.all, to) |*value, was, n| {
            value.* = try dyn.fill.make(a, was.unit, was.variant, was.type);
            try x.p.as.edit(a, value.*, .of(.{ .number = if (range.max > range.min) std.math.clamp(n, range.min, range.max) else n }));
        }
        x.make(.{ .each = .{ .from = x.all, .to = values } });
    }

    fn picked(x: *Act, i: u32) void {
        x.set(.of(.{ .choice = i }));
    }

    fn typed(x: *Act, text: []const u8) void {
        x.set(.of(.{ .text = .from(text) }));
    }

    /// With a file picker.
    fn pick(x: *Act) void {
        x.b.refs.retain();
        x.startPick() catch |err| {
            x.drop();
            if (err != error.Closing) std.log.warn("can't pick {s}: {t}", .{ x.p.as.label, err });
        };
    }

    fn startPick(x: *Act) !void {
        const scratch = &x.b.root.drawers.scratch;
        const room = try scratch.take();
        defer scratch.give(room);
        const extensions = try room.arena.allocator().alloc(skry.String, x.p.as.extensions.len);
        for (extensions, x.p.as.extensions) |*to, e| to.* = .from(e);
        const kinds = [_]W.FileKind{.{ .extensions = .from(extensions) }};
        var whole, const at = try x.b.root.read(room.arena.allocator(), &x.b.now, &x.p) orelse return x.drop();
        defer whole.release();
        const now = if (x.p.as.shown(at)) |v| v.get() else null;
        try Picking.start(x.b.root.things, .{
            .what = if (x.p.as.path == .folder) .folder else .open,
            .kinds = if (extensions.len > 0) .from(&kinds) else .empty,
            .start = if (now) |v| v.text else .empty,
            .tag = .from(x.p.name),
        }, .{ .ctx = x, .func = pickedPath });
    }

    fn pickedPath(ctx: *anyopaque, how: Picking.How) void {
        const x: *Act = @ptrCast(@alignCast(ctx));
        defer x.drop();
        if (how == .picked) if (how.picked) |path| x.typed(path);
    }
};

/// A `Wraith.Shown`. Only the drawer's plugin may know the type.
pub const Shown = struct {
    b: *Build,
    p: Build.Place,

    /// This, then others edited with it.
    every: []const dyn.Value,

    /// The drawer asked for every value.
    shows_all: bool = false,

    const table: W.Shown(Skry.AnyValue).Table = .{ .get = get, .canSet = canSet, .set = set, .all = all, .setAll = setAll, .range = range, .name = name, .has = has, .isHdr = isHdr };

    fn given(self: ?*anyopaque) *Shown {
        return @ptrCast(@alignCast(self));
    }

    fn canSet(self: ?*anyopaque) callconv(.c) bool {
        return given(self).b.now.can_set;
    }

    fn set(self: ?*anyopaque, value: *const Skry.AnyValue) callconv(.c) void {
        const s = given(self);
        const x = s.p.value;
        if (s.b.now.can_set) s.b.alter(&s.p, s.p.path, .{ .value = .at(x.unit, x.variant, x.type, @ptrCast(@constCast(value))) });
    }

    fn all(self: ?*anyopaque) callconv(.c) skry.ConstSlice(Skry.AnyValue) {
        return given(self).side() catch .empty;
    }

    /// Copied side by side.
    fn side(s: *Shown) error{OutOfMemory}!skry.ConstSlice(Skry.AnyValue) {
        s.shows_all = true;
        const size: usize = @intCast(s.p.value.size());
        const out = try s.b.arena.allocator().alignedAlloc(u8, .@"16", size * s.every.len);
        for (s.every, 0..) |x, i| @memcpy(out[i * size ..][0..size], bytesOf(x));
        return .{ .ptr = @ptrCast(out.ptr), .len = s.every.len };
    }

    fn setAll(self: ?*anyopaque, values: skry.ConstSlice(Skry.AnyValue)) callconv(.c) void {
        const s = given(self);
        if (!s.b.now.can_set or !s.shows_all or values.len != s.every.len) return;
        const from: [*]const u8 = @ptrCast(values.ptr);
        const x = s.p.value;
        const scratch = &s.b.root.drawers.scratch;
        const room = scratch.take() catch return;
        defer scratch.give(room);
        const to = room.arena.allocator().alloc(dyn.Value, s.every.len) catch return;
        for (to, 0..) |*one, i| one.* = .at(x.unit, x.variant, x.type, @constCast(from + i * @as(usize, @intCast(x.size()))));
        s.b.alter(&s.p, s.p.path, .{ .each = .{ .from = s.every, .to = to } });
    }

    fn range(self: ?*anyopaque) callconv(.c) Ui.Range {
        const s = given(self);
        return s.b.rangeOf(&s.p, false);
    }

    fn name(self: ?*anyopaque) callconv(.c) skry.String {
        return .from(given(self).p.name);
    }

    fn has(self: ?*anyopaque) callconv(.c) skry.ConstSlice(skry.String) {
        return given(self).needed() catch .empty;
    }

    fn isHdr(self: ?*anyopaque) callconv(.c) bool {
        const p = &given(self).p;
        return p.value.unit.attribute(p.attributes, "Wraith.Hdr") != null;
    }

    fn get(self: ?*anyopaque, out: *Skry.AnyValue) callconv(.c) void {
        const s = given(self);
        const to = @as([*]u8, @ptrCast(out))[0..@intCast(s.p.value.size())];
        @memcpy(to, bytesOf(s.p.value));
        // Nested pointers only last for that build
        if (!dyn.copy.plain(s.p.value.unit, s.p.value.type)) return;
        const scratch = &s.b.root.drawers.scratch;
        const room = scratch.take() catch return;
        defer scratch.give(room);
        var now, const at = (s.b.root.read(room.arena.allocator(), &s.b.now, &s.p) catch null) orelse return;
        defer now.release();
        @memcpy(to, bytesOf(at));
    }

    /// While drawing, on the building thread.
    fn needed(s: *Shown) error{OutOfMemory}!skry.ConstSlice(skry.String) {
        const a = s.b.arena.allocator();
        const names = try Field.namesOf(a, s.p.value.unit, s.p.attributes, "Wraith.Has");
        const out = try a.alloc(skry.String, names.len);
        for (out, names) |*to, one| to.* = .from(one);
        return .from(out);
    }
};

/// Metres per pixel dragged.
const length_speed = 0.002;

fn rangeIn(u: *const Unit, attributes: []const Unit.Attribute, whole: bool) Ui.Range {
    var out: Ui.Range = .{ .step = if (whole) 1 else 0 };
    if (u.attribute(attributes, "Wraith.Range")) |r| {
        out.min = Field.number(r, 0) orelse -std.math.inf(f64);
        out.max = Field.number(r, 1) orelse std.math.inf(f64);
    }
    if (u.attribute(attributes, "Wraith.Step")) |s| if (Field.number(s, 0)) |by| {
        out.step = by;
    }
    if (u.attribute(attributes, "Wraith.Unit")) |x| if (Field.string(x, 0)) |text| {
        out.unit = .from(text);
    }
    return out;
}

/// Shown in an empty field.
fn nothingOf(p: *const Build.Place) ?[]const u8 {
    return Field.string(p.value.unit.attribute(p.attributes, "Wraith.Nothing") orelse return null, 0);
}

/// The type to show it as, if it says.
fn sameAs(p: *const Build.Place) ?Stored.Type {
    const u = p.value.unit;
    const said = u.attribute(p.attributes, "Wraith.SameAs") orelse u.attribute(u.decl(p.value.decl() orelse return null).attributes, "Wraith.SameAs") orelse return null;
    const named = switch (Field.argument(said, 0) orelse return null) {
        .name => |n| n,
        else => return null,
    };
    return .{ .unit = u, .variant = p.value.variant, .type = u.decl(named.decl).type orelse return null };
}

fn hasFields(x: dyn.Value) bool {
    return switch (x.kind()) {
        .@"struct", .@"union", .bitfield, .array, .slice => true,
        .any => (x.held() catch null) != null,
        else => list.lenOf(x) != null,
    };
}
