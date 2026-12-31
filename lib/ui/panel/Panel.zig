//! A panel built with `Wraith.Ui.View`. `run` builds it and calls handlers on the plugin's side, and `show` draws it on the drawing thread. They only wait for each other to swap in a new build.

const std = @import("std");
const os = @import("lib_os");
const skry = @import("wraith_ui").skry;
const Skry = @import("wraith_ui").Skry;
const Ui = @import("wraith_ui").Wraith.Ui;
const Editor = @import("Editor.zig");
const Laid = @import("Laid.zig");
const Rect = @import("../draw/paint.zig").Rect;
const Tree = @import("Tree.zig");
const Widgets = @import("../widgets/Widgets.zig");
const Color = @import("lib_math").Color;
const Vec2f = @import("lib_math").Vec2f;
const Menu = @import("../widgets/Menu.zig");
const Tools = @import("../widgets/Tools.zig");
const Id = Tree.Id;

/// Has the commands of something else in the menu `ui` is for.
pub const addCommands = @import("Builder.zig").addCommands;
pub const addTabs = @import("Builder.zig").addTabs;

/// One thing in a panel, as described.
pub const Node = Tree.Node;

const log = std.log.scoped(.ui);

const Panel = @This();

pub const Options = struct {
    /// Any thread's.
    a: std.mem.Allocator,

    /// Describes it. Dropped with the panel.
    build: Tree.Build,

    wake: Wake,

    /// The margin around its contents, which scrolls with them.
    padding: Vec2f = .zero,

    look: Tree.Look = .usual,

    /// Whoever shows it has its corner and commands, with `corner` and `commands`.
    docked: bool = false,

    open: bool = true,
};

/// Called as `run` has something to do, on any thread. It's not to call into the panel.
pub const Wake = struct {
    ctx: *anyopaque,
    func: *const fn (ctx: *anyopaque) void,

    fn call(w: Wake) void {
        w.func(w.ctx);
    }
};

a: std.mem.Allocator,
build: Tree.Build,
padding: Vec2f,
look: Tree.Look,
docked: bool,
bell: *Bell,

/// Built again before anything else.
due: os.atomic.Value(bool) = .init(true),

open: os.atomic.Value(bool) = .init(true),
top: os.atomic.Value(bool) = .init(false),

/// Guards `tree`, which only `run` changes, and `said`.
lock: os.sync.Mutex = .{},

tree: ?*Tree = null,

/// What `show` has for `run`, in order, and how many there have been.
said: std.ArrayList(Said) = .empty,
count: u64 = 0,

/// The options from the last one that asked when opened. Guarded by `lock`.
found: ?Found = null,

/// The last report handled before `tree` was built.
answered: u64 = 0,

// `run`'s

heard: u64 = 0,
from: Tree.Maker,
busy: std.ArrayList(Busy) = .empty,
asked: std.ArrayList(Asked) = .empty,

// `show`'s

laid: Laid,

/// Whether the number a handler is getting was dragged rather than typed. One for every panel, as there's one player.
pub var dragged: os.atomic.Value(bool) = .init(false);

/// Something the player did, or that scrolled into view.
pub const Said = struct {
    n: u64,
    id: Id,
    what: What,
    dragged: bool,

    pub const What = union(enum) {
        clicked,
        on: bool,
        value: f64,
        picked: u32,

        /// A tab was dragged off the others.
        torn: u32,

        number: f64,

        /// The first number's new value. If `typed`, the others get the same value, or else they move by the same amount.
        several: struct { first: f64, typed: bool },

        color: Color,

        /// The highlighted row of a finder, and a chosen one.
        lit: u64,
        taken: Ui.FinderPick,

        /// The chosen value.
        choice: i64,

        /// It opened and needs its options.
        asked,

        /// The panel's allocator's, as `keys` are.
        text: []const u8,

        /// With Enter, likewise.
        entered: []const u8,

        /// A field or an aside is done, by Escape or not.
        done: bool,

        /// An editor's text changed: which one, and whether it continues the last change.
        typed: bool,

        /// Enter was pressed here in an editor, with this text.
        ran: struct { at: u32, text: []const u8 },

        /// Up or Down was pressed at an end of it.
        stepped: i32,

        /// What the word at its caret could be is wanted.
        completing,

        /// Every selected row of a table.
        keys: []const u64,

        sorted: Ui.Sort,

        /// The row the mouse is on now.
        hovered: ?u64,

        opened: u64,
        folded: struct { key: u64, open: bool },
        dragged: struct { key: u64, to: u64, place: Ui.RowPlace },

        /// A live part's due.
        live,

        rows: Tree.Span,

        fn copy(w: What, a: std.mem.Allocator) error{OutOfMemory}!What {
            return switch (w) {
                inline .text, .entered => |t, tag| @unionInit(What, @tagName(tag), try a.dupe(u8, t)),
                .ran => |x| .{ .ran = .{ .at = x.at, .text = try a.dupe(u8, x.text) } },
                .keys => |k| .{ .keys = try a.dupe(u64, k) },
                else => w,
            };
        }

        fn free(w: What, a: std.mem.Allocator) void {
            switch (w) {
                .text, .entered => |t| a.free(t),
                .ran => |x| a.free(x.text),
                .keys => |k| a.free(k),
                else => {},
            }
        }
    };
};

const Found = struct {
    id: Id,
    arena: std.heap.ArenaAllocator,
    all: []const Tree.Choice,
};

const Busy = struct { id: Id, done: Skry.Done };

const Completions = Skry.Promise(skry.Slice(Ui.Completion));

/// Completions requested for an editor, which this holds a reference to, at this change count.
const Asked = struct {
    of: *Editor,
    changes: u32,
    promise: Completions,

    fn cancel(x: Asked) void {
        _ = x.promise.cancel();
        x.of.release();
    }
};

/// What an action's promise signals when it's done, which can be after the panel is gone.
const Bell = struct {
    a: std.mem.Allocator,
    refs: os.atomic.RefCount(u32) = .init(1),
    lock: os.sync.Mutex = .{},
    wake: ?Wake,

    fn ring(b: *Bell) void {
        b.lock.lock();
        defer b.lock.unlock();
        if (b.wake) |w| w.call();
    }

    fn release(b: *Bell) void {
        if (b.refs.release()) b.a.destroy(b);
    }
};

pub fn create(options: Options) error{OutOfMemory}!*Panel {
    const a = options.a;
    const p = try a.create(Panel);
    errdefer a.destroy(p);
    const bell = try a.create(Bell);
    bell.* = .{ .a = a, .wake = options.wake };
    p.* = .{ .a = a, .build = options.build, .padding = options.padding, .look = options.look, .docked = options.docked, .from = .init(a), .bell = bell, .open = .init(options.open), .laid = .init(a) };
    return p;
}

/// Call when neither side uses it.
pub fn destroy(p: *Panel) void {
    p.bell.lock.lock();
    p.bell.wake = null;
    p.bell.lock.unlock();
    p.bell.release();
    for (p.busy.items) |b| b.done.drop();
    p.busy.deinit(p.a);
    for (p.asked.items) |x| x.cancel();
    p.asked.deinit(p.a);
    p.forget();
    if (p.found) |*f| f.arena.deinit();
    p.said.deinit(p.a);
    p.from.deinit();
    p.laid.deinit();
    p.build.drop();
    p.a.destroy(p);
}

/// What it shows has changed. Any thread.
pub fn changed(p: *Panel) void {
    if (!p.due.swap(true, .acq_rel) and p.open.load(.acquire)) p.bell.ring();
}

/// It's shown from its top again, once it's built again. Any thread.
pub fn toTop(p: *Panel) void {
    p.top.store(true, .release);
}

/// A closed panel frees its description, but remembers what's folded, and isn't built. Any thread.
pub fn setOpen(p: *Panel, open: bool) void {
    // Set due first, or a run already in progress could build it in between
    if (open and !p.open.load(.acquire)) p.due.store(true, .release);
    if (p.open.swap(open, .acq_rel) != open) p.bell.ring();
}

// The plugin's side

/// Builds it and calls its handlers, until there's nothing left to do.
pub fn run(p: *Panel) void {
    while (true) {
        p.finish();
        p.answer();
        if (!p.open.load(.acquire)) return p.forget();
        if (p.due.swap(false, .acq_rel)) p.rebuild();
        const said = p.next() orelse return;
        p.told(said);
        said.what.free(p.a);
    }
}

fn forget(p: *Panel) void {
    p.lock.lock();
    const tree = p.tree;
    p.tree = null;
    for (p.said.items) |s| s.what.free(p.a);
    p.said.clearRetainingCapacity();
    p.heard = p.count;
    p.answered = p.count;
    p.lock.unlock();
    if (tree) |t| t.destroy();
    p.from.trees.clear();
}

fn next(p: *Panel) ?Said {
    p.lock.lock();
    defer p.lock.unlock();
    if (p.said.items.len == 0) return null;
    const said = p.said.orderedRemove(0);
    p.heard = said.n;
    return said;
}

fn rebuild(p: *Panel) void {
    const made = Tree.of(&p.from, 0, p.build, p.look) catch return log.err("Out of memory building a panel, so it wasn't updated", .{});
    for (p.busy.items) |b| if (made.find(b.id)) |n| if (n.what == .action) {
        n.what.action.busy = true;
    };
    p.lock.lock();
    const old = p.tree;
    p.tree = made;
    p.answered = p.heard;
    if (p.top.swap(false, .acq_rel)) p.laid.to_top = true;
    p.lock.unlock();
    if (old) |t| t.destroy();
}

/// Swaps in a part of the tree.
fn replace(p: *Panel, n: *Tree.Node, made: *Tree, span: ?Tree.Span) void {
    p.lock.lock();
    const part = Tree.partOf(n);
    const old = part.*;
    part.* = made;
    if (span) |s| Tree.spanOf(n).* = s;
    p.answered = p.heard;
    p.lock.unlock();
    if (old) |t| t.destroy();
}

/// Passes a report to the same thing in the newest description, if it still exists.
fn told(p: *Panel, said: Said) void {
    const n = (p.tree orelse return).find(said.id) orelse return;
    switch (said.what) {
        .live => {
            if (n.what != .live) return;
            const made = Tree.of(&p.from, n.id, n.what.live.build, .in(n)) catch return;
            return p.replace(n, made, null);
        },
        .rows => |wanted| {
            if (n.what != .list and n.what != .finder and n.what != .table) return;
            var span = wanted;
            const made = Tree.rowsOf(&p.from, n, &span) catch return;
            p.replace(n, made, span);
            p.from.rows.put(p.a, n.id, wanted) catch {};
            return;
        },
        .asked => return if (n.what == .find) p.ask(n.id, n.what.find.choices) catch log.err("Out of memory for the choices", .{}),
        else => {},
    }
    if (!n.enabled) return;
    dragged.store(said.dragged, .release);
    switch (n.what) {
        .button => |x| if (said.what == .clicked) call(x.clicked, .{}),
        .link => |x| if (said.what == .clicked) call(x.clicked, .{}),
        .command => |x| if (said.what == .clicked) call(x.run, .{}),
        inline .press, .doubled => |x| if (said.what == .clicked) call(x, .{}),
        .dialog => |x| if (said.what == .clicked) call(x.closed, .{}),
        .aside => |x| if (said.what == .done) call(x.closed, .{said.what.done}),
        .lines => |x| if (said.what == .clicked) call(x.cleared, .{}),
        .action => |x| if (said.what == .clicked) p.start(n.id, x.run),
        .toggle => |x| if (said.what == .on) call(x.changed, .{said.what.on}),
        .slider => |x| if (said.what == .value) call(x.changed, .{said.what.value}),
        inline .number, .stepper => |x| if (said.what == .number) call(x.changed, .{said.what.number}),
        .numbers => |x| if (said.what == .several) p.several(x, said.what.several.first, said.what.several.typed),
        .color => |x| if (said.what == .color) p.colored(x, said.what.color),
        .search => |x| if (said.what == .text) call(x.changed, .{said.what.text}),
        .table => |x| switch (said.what) {
            .sorted => |by| call(x.sorted, .{by}),
            .keys => |keys| call(x.picked, .{keys}),
            .hovered => |key| return call(x.hovered, .{key}),
            .opened => |key| call(x.opened, .{key}),
            .folded => |f| call(x.folded, .{ f.key, f.open }),
            .dragged => |d| call(x.dragged, .{ d.key, d.to, d.place }),
            else => return,
        },
        .field => |x| switch (said.what) {
            .text => |text| call(x.changed, .{text}),
            .entered => |text| call(x.entered, .{text}),
            .done => |escaped| call(x.done, .{escaped}),
            else => return,
        },
        .finder => |x| switch (said.what) {
            .text => |text| call(x.typed, .{text}),
            .lit => |at| call(x.moved, .{at}),
            .taken => |one| call(x.picked, .{one}),
            else => return,
        },
        .editor => |x| switch (said.what) {
            .typed => |goes_on| call(x.changed, .{goes_on}),
            .stepped => |by| call(x.stepped, .{by}),
            .ran => |ran| if (x.entered.table == null or !x.entered.call(.{ran.text})) {
                x.of.lock.lock();
                defer x.of.lock.unlock();
                x.of.code.refuse(ran.at) catch log.err("Out of memory for another line", .{});
                x.of.moveMarks();
            },
            .completing => return p.complete(x.of, x.completes) catch log.err("Out of memory for completions", .{}),
            else => return,
        },
        inline .chord, .typed => |x| if (said.what == .text) call(x.changed, .{said.what.text}),
        .choice => |x| if (said.what == .picked and said.what.picked < x.options.len) call(x.changed, .{said.what.picked}),
        inline .pick, .find => |x| if (said.what == .choice) call(x.changed, .{said.what.choice}),
        .tabs => |x| switch (said.what) {
            .picked => |i| if (i < x.labels.len) call(x.changed, .{i}),
            .torn => |i| if (i < x.labels.len) call(x.taken, .{i}),
            else => return,
        },
        else => return,
    }
    p.due.store(true, .release);
}

fn ask(p: *Panel, id: Id, choices: Tree.Given("find", 4)) error{OutOfMemory}!void {
    if (choices.table == null) return;
    var f: Found = .{ .id = id, .arena = .init(p.a), .all = &.{} };
    errdefer f.arena.deinit();
    const a = f.arena.allocator();
    const given = choices.call(.{});
    const all = try a.alloc(Tree.Choice, given.len);
    for (all, given) |*to, *one| to.* = .{ .value = one.value, .label = try a.dupeSentinel(u8, one.label.slice(), 0) };
    f.all = all;
    p.lock.lock();
    const old = p.found;
    p.found = f;
    p.lock.unlock();
    if (old) |o| o.arena.deinit();
}

/// Asks for completions of the word in `e`, replacing its last question.
fn complete(p: *Panel, e: *Editor, asks: Tree.GivenIn(Ui.Editing, "completes", 1)) error{OutOfMemory}!void {
    for (p.asked.items, 0..) |x, i| if (x.of == e) {
        x.cancel();
        _ = p.asked.swapRemove(i);
        break;
    };
    if (asks.table == null) return;
    try p.asked.ensureUnusedCapacity(p.a, 1);
    e.lock.lock();
    const changes = e.code.buffer.changes;
    const caret = e.code.buffer.cursor;
    const text = p.a.dupe(u8, e.code.buffer.text.items);
    e.lock.unlock();
    defer if (text) |t| p.a.free(t) else |_| {};
    const promise = asks.call(.{ try text, caret });
    if (promise.table == null) return;
    e.refs.retain();
    p.asked.appendAssumeCapacity(.{ .of = e, .changes = changes, .promise = promise });
    p.bell.refs.retain();
    promise.then(.owned(p.bell, Bell.ring, Bell.release), .none);
}

/// Gives editors the results they asked for, unless they've changed since.
fn answer(p: *Panel) void {
    var i: usize = 0;
    while (i < p.asked.items.len) {
        const x = p.asked.items[i];
        if (!x.promise.settled()) {
            i += 1;
            continue;
        }
        _ = p.asked.orderedRemove(i);
        defer {
            x.promise.drop();
            x.of.release();
        }
        var all: skry.Slice(Ui.Completion) = .empty;
        x.promise.take(&all) catch {
            all = .empty;
        };
        x.of.lock.lock();
        defer x.of.lock.unlock();
        const code = &x.of.code;
        if (code.buffer.changes == x.changes) code.completing.give(code.word(), all.slice()) catch log.err("Out of memory for completions", .{});
    }
}

fn call(f: anytype, args: anytype) void {
    if (f.table != null) f.call(args);
}

fn start(p: *Panel, id: Id, run_: anytype) void {
    for (p.busy.items) |b| if (b.id == id) return;
    if (run_.table == null) return;
    p.busy.ensureUnusedCapacity(p.a, 1) catch return;
    const done: Skry.Done = run_.call(.{});
    if (done.table == null) return;
    p.busy.appendAssumeCapacity(.{ .id = id, .done = done });
    p.bell.refs.retain();
    done.then(.owned(p.bell, Bell.ring, Bell.release), .none);
}

/// Drops finished actions, then rebuilds their panels.
fn finish(p: *Panel) void {
    var i: usize = 0;
    while (i < p.busy.items.len) {
        const b = p.busy.items[i];
        if (!b.done.settled()) {
            i += 1;
            continue;
        }
        _ = p.busy.orderedRemove(i);
        b.done.take() catch |err| log.warn("A panel button's action failed: {t}", .{err});
        b.done.drop();
        p.due.store(true, .release);
    }
}

// The side that draws

/// Paints it in `r` of the current window, in a frame of `w`'s.
pub fn show(p: *Panel, w: *Widgets, r: Rect) void {
    p.lock.lock();
    const before = p.count;
    p.laid.show(p, w, r);
    const more = p.count != before;
    p.lock.unlock();
    if (more) p.bell.ring();
}

/// Paints its corner among `t`, where it's docked. Before it's shown.
pub fn corner(p: *Panel, t: *Tools) void {
    p.lock.lock();
    const before = p.count;
    p.laid.corner(p, t);
    const more = p.count != before;
    p.lock.unlock();
    if (more) p.bell.ring();
}

/// For a docked one: the commands of what's focused in it, then the panel's.
pub fn commands(p: *Panel, m: *Menu) void {
    p.lock.lock();
    const before = p.count;
    p.laid.commands(p, m);
    const more = p.count != before;
    p.lock.unlock();
    if (more) p.bell.ring();
}

/// While docked, runs its commands when their shortcuts are pressed, wherever the focus is. Skips the ones on rows.
pub fn hear(p: *Panel, w: *Widgets) void {
    p.lock.lock();
    const before = p.count;
    p.laid.hear(p, w);
    const more = p.count != before;
    p.lock.unlock();
    if (more) p.bell.ring();
}

/// Its height when `wide` wide. 0 if it's empty.
pub fn height(p: *Panel, w: *const Widgets, wide: f32) f32 {
    p.lock.lock();
    defer p.lock.unlock();
    return p.laid.height(p, w, wide);
}

/// For a title bar, the areas that take the mouse, as last drawn, in order. Drawing thread only.
pub fn taken(p: *const Panel) []const Rect {
    return p.laid.taken.items;
}

fn several(p: *Panel, x: @FieldType(Tree.What, "numbers"), first: f64, typed: bool) void {
    const to = p.a.alloc(f64, x.values.len) catch return log.err("Out of memory for several numbers", .{});
    defer p.a.free(to);
    for (to, x.values) |*one, was| one.* = if (typed) first else was + (first - x.values[0]);
    if (x.changed.table != null) x.changed.call(.{to});
}

fn colored(p: *Panel, x: @FieldType(Tree.What, "color"), one: Color) void {
    const to = p.a.alloc(Color, x.values.len) catch return log.err("Out of memory for a colour", .{});
    defer p.a.free(to);
    @memset(to, one);
    if (x.changed.table != null) x.changed.call(.{to});
}

/// Queues it for `run`. Call with `lock` held. Returns its number, or null if out of memory.
pub fn say(p: *Panel, id: Id, what: Said.What, is_dragged: bool) ?u64 {
    var copy = what.copy(p.a) catch return null;
    // For dragging, choosing or typing, only the last matters
    if (p.said.items.len > 0 and (what == .value or what == .number or what == .several or what == .color or what == .text or what == .typed or what == .completing or what == .keys or what == .hovered)) {
        const last = &p.said.items[p.said.items.len - 1];
        if (last.id == id and last.dragged == is_dragged and std.meta.activeTag(last.what) == std.meta.activeTag(what)) {
            // Merged ones only follow what's before them if the first does
            if (what == .typed and !last.what.typed) copy.typed = false;
            last.what.free(p.a);
            p.said.items.len -= 1;
        }
    }
    p.said.append(p.a, .{ .n = p.count + 1, .id = id, .what = copy, .dragged = is_dragged }) catch {
        copy.free(p.a);
        return null;
    };
    p.count += 1;
    return p.count;
}
