//! What plugins add to every tool that takes it: panels, and ways to see what documents are about.

const std = @import("std");
const os = @import("lib_os");
const wraith = @import("wraith");
const Docked = @import("Docked.zig");
const Guest = @import("../drawers/Guest.zig");
const Relay = @import("../drawers/Relay.zig");
const Things = @import("../Things.zig");
const ToolDocument = @import("ToolDocument.zig");
const ToolPanel = @import("ToolPanel.zig");
const Ui = @import("wraith_ui").Wraith.Ui;
const W = wraith.Wraith;
const skry = wraith.skry;
const Allocator = std.mem.Allocator;

const Added = @This();

a: Allocator,
lock: os.sync.Mutex = .{},

/// By their order.
all: std.ArrayList(*Kind) = .empty,

/// Goes up as one's added or gone.
changes: os.atomic.Value(u32) = .init(0),

last: u64 = 0,

/// The tools that have documents about something, each with a reference, the last used at the end.
showing: std.ArrayList(*Docked) = .empty,

fn OpenOf(comptime function: []const u8, comptime i: usize) type {
    return @typeInfo(@TypeOf(@field(W.Tools, function))).@"fn".param_types[i].?;
}

pub const OpenPanel = OpenOf("addPanel", 2);
pub const OpenEntity = OpenOf("addViewNamed", 3);
pub const OpenAsset = OpenOf("addAssetView", 3);
pub const OpenNamed = OpenOf("addSubjectView", 3);

pub fn init(a: Allocator) Added {
    return .{ .a = a };
}

/// Once no plugin's left.
pub fn deinit(s: *Added) void {
    s.all.deinit(s.a);
    s.showing.deinit(s.a);
}

/// What it's for, with what opens it.
pub const What = union(enum) {
    panel: struct { options: W.ToolPanelOptions, open: OpenPanel },
    entity: struct { component: []const u8, open: OpenEntity },

    /// Any, with no types.
    asset: struct { types: []const skry.String, open: OpenAsset },

    named: struct { kind: []const u8, open: OpenNamed },

    /// If it can't be added.
    pub fn drop(w: What) void {
        switch (w) {
            inline else => |x| x.open.drop(),
        }
    }
};

/// What a view's opened for.
pub const Shown = union(enum) { entity: W.EntityId, asset: W.ShownAsset, named: []const u8 };

/// What a view's in. None for one beside a list, by `Tool.views`.
pub const Place = union(enum) { none, panel: *ToolPanel, document: *ToolDocument };

/// One that's added, a `Skry.Owned`.
pub const Kind = struct {
    thing: Things.Thing,
    of: *Added,
    id: u64,

    /// Its text, and what's in `what`.
    arena: std.heap.ArenaAllocator,

    what: What,
    title: []const u8,
    order: i32,
    tools: []const []const u8,
    opens: Things.Callback(Opens),

    /// Those open, under the lock.
    open: std.ArrayList(*Open) = .empty,
    is_over: bool = false,

    /// What `opens` drops.
    const Opens = struct {
        what: What,

        pub fn drop(o: Opens) void {
            o.what.drop();
        }

        pub fn call(o: Opens, args: struct { W.ToolPage, ?Shown }) W.ToolView {
            const page, const shown = args;
            return switch (o.what) {
                .panel => |x| x.open.call(.{page}),
                .entity => |x| x.open.call(.{ page, shown.?.entity }),
                .asset => |x| x.open.call(.{ page, shown.?.asset }),
                .named => |x| x.open.call(.{ page, shown.?.named }),
            };
        }
    };

    pub fn drop(k: *Kind) void {
        k.thing.drop();
    }

    fn isIn(k: *const Kind, tool: []const u8) bool {
        for (k.tools) |one| if (std.mem.eql(u8, one, tool)) return true;
        return k.tools.len == 0;
    }

    fn end(t: *Things.Thing) void {
        const k = t.as(Kind);
        const s = k.of;
        {
            s.lock.lock();
            defer s.lock.unlock();
            k.is_over = true;
            _ = s.all.orderedRemove(std.mem.findScalar(*Kind, s.all.items, k).?);
        }
        _ = s.changes.fetchAdd(1, .release);
        k.opens.end();
        while (k.take()) |o| {
            o.view.end();
            o.unref();
        }
        t.unref();
    }

    /// The last that's open, with a reference.
    fn take(k: *Kind) ?*Open {
        k.of.lock.lock();
        defer k.of.lock.unlock();
        const o = k.open.pop() orelse return null;
        o.kind = null;
        _ = o.refs.fetchAdd(1, .monotonic);
        return o;
    }

    fn destroy(t: *Things.Thing) void {
        const k = t.as(Kind);
        const a = k.of.a;
        k.open.deinit(a);
        k.arena.deinit();
        a.destroy(k);
    }
};

/// A plugin's `Wraith.ToolView`, open in a tool, which has it until `close`.
pub const Open = struct {
    of: *Added,

    /// Null once its plugin's taken it back. Under the lock.
    kind: ?*Kind,

    id: u64,
    title: []const u8,
    page: *Page,
    view: Things.Callback(View),

    /// The tool's, and its kind's as that ends.
    refs: os.atomic.Value(u32) = .init(1),

    /// None if its plugin has nothing for this. Its guest frees the handlers it gave before it's dropped.
    const View = struct {
        guest: *Guest,
        view: W.ToolView,

        pub fn drop(v: View) void {
            v.guest.drop();
            v.view.drop();
        }

        pub fn seen(v: View) void {
            v.view.seen();
        }

        pub fn hasDetails(v: View) bool {
            return v.view.hasDetails();
        }

        pub fn build(v: View, ui: Ui.View, tools: Ui.View) void {
            v.view.build(ui, tools);
        }

        pub fn details(v: View, ui: Ui.View) void {
            v.view.details(ui);
        }

        pub fn detailedAsset(v: View) ?W.AssetPart {
            return v.view.detailedAsset();
        }
    };

    fn unref(o: *Open) void {
        if (o.refs.fetchSub(1, .acq_rel) != 1) return;
        const a = o.of.a;
        o.page.thing.unref();
        a.free(o.title);
        a.destroy(o);
    }

    /// Its page's from here on.
    pub fn setPlace(o: *Open, to: Place) void {
        o.page.lock.lock();
        defer o.page.lock.unlock();
        o.page.place = to;
    }

    pub fn close(o: *Open) void {
        const s = o.of;
        o.setPlace(.none);
        const had = has: {
            s.lock.lock();
            defer s.lock.unlock();
            const k = o.kind orelse break :has false;
            _ = k.open.orderedRemove(std.mem.findScalar(*Open, k.open.items, o).?);
            o.kind = null;
            break :has true;
        };
        if (had) o.view.end();
        o.unref();
    }

    pub fn isOver(o: *const Open) bool {
        return o.view.isOver();
    }

    /// There's something to show.
    pub fn isShown(o: *const Open) bool {
        return !o.isOver() and o.view.func.view.table != null and o.page.shown.load(.acquire);
    }

    pub fn changes(o: *const Open) u32 {
        return o.page.changes.load(.acquire);
    }

    pub fn count(o: *const Open) ?u64 {
        const n = o.page.count.load(.acquire);
        return if (n == Page.none) null else n;
    }

    /// Whether it has another since.
    pub fn takeTitle(o: *Open) bool {
        const p = o.page;
        p.lock.lock();
        defer p.lock.unlock();
        const new = p.title orelse return false;
        o.of.a.free(o.title);
        o.title = new;
        p.title = null;
        return true;
    }

    pub fn seen(o: *Open) void {
        _ = o.ask("seen", .{});
    }

    pub fn hasDetails(o: *Open) bool {
        return o.ask("hasDetails", .{}) orelse false;
    }

    pub fn build(o: *Open, ui: Ui.View, tools: Ui.View) void {
        _ = o.ask("build", .{ ui, tools });
    }

    pub fn details(o: *Open, ui: Ui.View) void {
        _ = o.ask("details", .{ui});
    }

    pub fn detailedAsset(o: *Open) ?W.AssetPart {
        return o.ask("detailedAsset", .{}) orelse null;
    }

    /// Null if it's over. The places in `uis` are its plugin's to use as its own.
    fn ask(o: *Open, comptime method: []const u8, uis: anytype) ?@typeInfo(@TypeOf(@field(View, method))).@"fn".return_type.? {
        const R = @typeInfo(@TypeOf(@field(View, method))).@"fn".return_type.?;
        if (o.view.func.view.table == null or !o.view.enter()) return null;
        defer o.view.leave();
        const things = o.view.things;
        var out: ?R = null;
        const C = struct { o: *Open, uis: @TypeOf(uis), out: *?R };
        things.tasks.runInGame(C{ .o = o, .uis = uis, .out = &out }, struct {
            fn run(c: C) void {
                const x = c.o;
                const of = x.view.things;
                var call: Relay.Call = .init(&of.display.drawers, null, of);
                call.guest = x.view.func.guest;
                defer call.deinit();
                var given = c.uis;
                inline for (&given) |*ui| {
                    ui.* = call.view(ui.*);
                    if (ui.table == null) return;
                }
                c.out.* = x.view.invokeMethod(method, given);
            }
        }.run);
        return out;
    }
};

/// A `Wraith.ToolPage`.
const Page = struct {
    thing: Things.Thing,
    a: Allocator,
    changes: os.atomic.Value(u32) = .init(1),
    shown: os.atomic.Value(bool) = .init(true),
    count: os.atomic.Value(u64) = .init(none),

    lock: os.sync.Mutex = .{},

    /// Its next, till its tool takes it.
    title: ?[]const u8 = null,

    place: Place = .none,

    const none = std.math.maxInt(u64);

    pub fn changed(p: *Page) void {
        _ = p.changes.fetchAdd(1, .release);
    }

    pub fn setTitle(p: *Page, title: []const u8) void {
        const new = p.a.dupe(u8, title) catch return;
        p.lock.lock();
        defer p.lock.unlock();
        if (p.title) |old| p.a.free(old);
        p.title = new;
    }

    pub fn setShown(p: *Page, shown: bool) void {
        p.shown.store(shown, .release);
    }

    pub fn setCount(p: *Page, count: ?u64) void {
        p.count.store(count orelse none, .release);
    }

    pub fn focus(p: *Page) void {
        p.lock.lock();
        defer p.lock.unlock();
        switch (p.place) {
            .none => {},
            inline else => |x| x.focus(),
        }
    }

    pub fn isUsed(p: *Page) bool {
        p.lock.lock();
        defer p.lock.unlock();
        return switch (p.place) {
            .none => false,
            inline else => |x| x.isUsed(),
        };
    }

    pub fn close(p: *Page) void {
        p.lock.lock();
        defer p.lock.unlock();
        if (p.place == .document) p.place.document.close();
    }

    pub fn rename(p: *Page, name: []const u8, title: []const u8) void {
        // It's only moved and closed on this thread
        const place = here: {
            p.lock.lock();
            defer p.lock.unlock();
            break :here p.place;
        };
        if (place == .document) place.document.of.rename(place.document, name, title);
    }

    pub fn drop(p: *Page) void {
        p.thing.drop();
    }

    fn end(_: *Things.Thing) void {}

    fn destroy(t: *Things.Thing) void {
        const p = t.as(Page);
        if (p.title) |x| p.a.free(x);
        p.a.destroy(p);
    }
};

/// `what` is still the caller's on an error. Its text is copied.
pub fn add(s: *Added, things: *Things, what: What, options: W.ToolViewOptions) error{ OutOfMemory, Closing }!*Kind {
    const a = s.a;
    const k = try a.create(Kind);
    errdefer a.destroy(k);
    // Its holder's reference, and the list's
    k.* = .{ .thing = .{ .things = things, .end = Kind.end, .destroy = Kind.destroy, .refs = .init(2) }, .of = s, .id = undefined, .arena = .init(a), .what = what, .title = undefined, .order = options.order, .tools = undefined, .opens = .init(things, .{ .what = what }) };
    errdefer k.opens.forget();
    errdefer k.arena.deinit();
    const own = k.arena.allocator();
    k.title = try own.dupe(u8, options.title.slice());
    const tools = try own.alloc([]const u8, options.tools.len);
    for (tools, options.tools.slice()) |*to, one| to.* = try own.dupe(u8, one.slice());
    k.tools = tools;
    switch (k.what) {
        .panel => |*x| inline for (.{ "key", "title", "icon", "beside" }) |name| {
            const text = &@field(x.options, name);
            text.* = .from(try own.dupe(u8, text.slice()));
        },
        .entity => |*x| x.component = try own.dupe(u8, x.component),
        .asset => |*x| {
            const types = try own.alloc(skry.String, x.types.len);
            for (types, x.types) |*to, one| to.* = .from(try own.dupe(u8, one.slice()));
            x.types = types;
        },
        .named => |*x| x.kind = try own.dupe(u8, x.kind),
    }
    {
        s.lock.lock();
        defer s.lock.unlock();
        try s.all.ensureUnusedCapacity(a, 1);
        if (k.what == .panel) try things.addProviding(&k.thing, .{ .kind = .panel, .name = k.what.panel.options.key.slice() }) else try things.add(&k.thing);
        s.last += 1;
        k.id = s.last;
        var i = s.all.items.len;
        while (i > 0 and s.all.items[i - 1].order > k.order) i -= 1;
        s.all.insertAssumeCapacity(i, k);
    }
    _ = s.changes.fetchAdd(1, .release);
    return k;
}

/// The panels for `tool`, in `a`, each with a reference to its `thing`.
pub fn panels(s: *Added, a: Allocator, tool: []const u8) error{OutOfMemory}![]const *Kind {
    s.lock.lock();
    defer s.lock.unlock();
    var out: std.ArrayList(*Kind) = try .initCapacity(a, s.all.items.len);
    for (s.all.items) |k| if (k.what == .panel and k.isIn(tool)) {
        k.thing.ref();
        out.appendAssumeCapacity(k);
    };
    return out.items;
}

/// What tells which kinds there are for something.
pub const About = struct {
    subject: W.Subject.Value,

    /// An asset's.
    type: []const u8 = "",

    ctx: *anyopaque,

    /// Whether an entity has a component.
    has: *const fn (ctx: *anyopaque, entity: W.EntityId, component: []const u8) bool,
};

/// Those for `tool` about it, as `panels`.
pub fn views(s: *Added, a: Allocator, tool: []const u8, about: *const About) error{OutOfMemory}![]const *Kind {
    s.lock.lock();
    defer s.lock.unlock();
    var out: std.ArrayList(*Kind) = try .initCapacity(a, s.all.items.len);
    for (s.all.items) |k| {
        if (!k.isIn(tool)) continue;
        const is_for = switch (k.what) {
            .panel => false,
            .entity => |x| about.subject == .entity and about.has(about.ctx, about.subject.entity, x.component),
            .asset => |x| about.subject == .asset and (x.types.len == 0 or for (x.types) |one| {
                if (std.ascii.eqlIgnoreCase(one.slice(), about.type)) break true;
            } else false),
            .named => |x| about.subject == .named and std.mem.eql(u8, x.kind, about.subject.named.kind.slice()),
        };
        if (!is_for) continue;
        k.thing.ref();
        out.appendAssumeCapacity(k);
    }
    return out.items;
}

/// Opens one of `k`, which the caller has a reference to, to `close`. `shown` is null for a panel. Null if its plugin's unloading.
pub fn open(s: *Added, k: *Kind, shown: ?Shown, place: Place) error{OutOfMemory}!?*Open {
    const a = s.a;
    if (!k.opens.enter()) return null;
    defer k.opens.leave();
    const things = k.thing.things;
    const o = try a.create(Open);
    errdefer a.destroy(o);
    const title = try a.dupe(u8, k.title);
    errdefer a.free(title);
    const guest = Guest.make(things) catch |err| switch (err) {
        error.OutOfMemory => |e| return e,
        error.Closing => {
            a.free(title);
            a.destroy(o);
            return null;
        },
    };
    errdefer guest.drop();
    const page = try a.create(Page);
    // Its plugin's reference, and the tool's
    page.* = .{ .thing = .{ .things = things, .end = Page.end, .destroy = Page.destroy, .refs = .init(2) }, .a = a, .place = place };
    things.add(&page.thing) catch {
        a.destroy(page);
        guest.drop();
        a.free(title);
        a.destroy(o);
        return null;
    };
    var view: W.ToolView = .none;
    const C = struct { k: *Kind, page: *Page, shown: ?Shown, view: *W.ToolView };
    things.tasks.runInGame(C{ .k = k, .page = page, .shown = shown, .view = &view }, struct {
        fn run(c: C) void {
            c.view.* = c.k.opens.invoke(.{ W.ToolPage.from(c.page), c.shown });
        }
    }.run);
    o.* = .{ .of = s, .kind = k, .id = k.id, .title = title, .page = page, .view = .init(things, .{ .guest = guest, .view = view }) };
    const is_listed = listed: {
        s.lock.lock();
        defer s.lock.unlock();
        if (k.is_over) break :listed false;
        k.open.append(a, o) catch break :listed false;
        break :listed true;
    };
    if (!is_listed) {
        o.kind = null;
        o.view.end();
    }
    return o;
}

/// `x` has documents about things.
pub fn shows(s: *Added, x: *Docked) error{OutOfMemory}!void {
    s.lock.lock();
    defer s.lock.unlock();
    // Before the others, as it isn't used yet
    try s.showing.insert(s.a, 0, x);
    x.thing.ref();
}

/// `x` is in use.
pub fn used(s: *Added, x: *Docked) void {
    s.lock.lock();
    defer s.lock.unlock();
    const i = std.mem.findScalar(*Docked, s.showing.items, x) orelse return;
    _ = s.showing.orderedRemove(i);
    s.showing.appendAssumeCapacity(x);
}

/// `x` is over.
pub fn left(s: *Added, x: *Docked) void {
    {
        s.lock.lock();
        defer s.lock.unlock();
        const i = std.mem.findScalar(*Docked, s.showing.items, x) orelse return;
        _ = s.showing.orderedRemove(i);
    }
    x.thing.unref();
}

/// The one of `showing` that was last used, with a reference.
pub fn lastUsed(s: *Added) ?*Docked {
    s.lock.lock();
    defer s.lock.unlock();
    if (s.showing.items.len == 0) return null;
    const x = s.showing.getLast();
    x.thing.ref();
    return x;
}
