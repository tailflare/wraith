//! `Wraith.Panels`: plugins' panels, in windows, strips and dialogs over the game, built in tasks.

const std = @import("std");
const os = @import("lib_os");
const math = @import("lib_math");
const wraith = @import("wraith");
const PanelWindows = @import("../overlay/PanelWindows.zig");
const Tasks = @import("../Tasks.zig");
const Things = @import("../Things.zig");
const W = wraith.Wraith;
const skry = wraith.skry;
const Ui = @import("wraith_ui").Wraith.Ui;

const log = std.log.scoped(.panels);

pub const Build = @typeInfo(@TypeOf(W.Panels.add)).@"fn".param_types[2].?;
const Closed = @typeInfo(@TypeOf(W.Panels.add)).@"fn".param_types[3].?;

/// Runs its work soon, on any thread.
pub const Due = Tasks.Work;

/// A `Wraith.OverlayPanel`.
pub const Panel = struct {
    thing: Things.Thing,
    a: std.mem.Allocator,
    build: Things.Callback(Build),
    closed: ?Things.Callback(Closed),

    /// For `showing` and `over`.
    lock: os.sync.Mutex = .{},

    showing: ?*Showing = null,

    over: bool = false,
    work: os.atomic.Value(Work) = .init(.none),

    /// Whether a task is running it, and whether to run it again after.
    const Work = enum(u8) { none, running, again };

    /// Null with `build` and `closed` dropped if it can't be.
    fn window(things: *Things, options: W.PanelOptions, build: Build, closed: Closed) ?*Panel {
        return add(things, options, .{ .window = .{
            .places = &things.display.places,
            .chosen = things.settings.store.chosen,
            .plugin = things.id,
            .key = options.key.slice(),
        } }, build, closed);
    }

    /// As `window`, but at an edge of the game.
    fn strip(things: *Things, o: W.StripOptions, build: Build) ?*Panel {
        return add(things, .{ .key = o.key, .title = .empty, .open = o.open }, .{ .strip = .{ .place = o.place, .width = o.width } }, build, .none);
    }

    /// As `window`, but in the middle of the game, over everything.
    fn dialog(things: *Things, o: W.DialogOptions, build: Build, closed: Closed) ?*Panel {
        return add(things, .{ .key = o.key, .title = o.title, .open = o.open }, .{ .dialog = .{ .width = o.width } }, build, closed);
    }

    fn add(things: *Things, options: W.PanelOptions, at: PanelWindows.Place, build: Build, closed: Closed) ?*Panel {
        const p = create(things, options.key.slice(), build, closed) catch {
            build.drop();
            closed.drop();
            return null;
        };
        const one = things.display.overlay.panels.add(options, at, .init(p, describe), .init(p, due)) catch null;
        return p.show(one);
    }

    /// `build` and `closed` are still the caller's on an error.
    fn create(things: *Things, key: []const u8, build: Build, closed: Closed) error{ OutOfMemory, Closing }!*Panel {
        const a = things.display.overlay.a;
        const p = try a.create(Panel);
        errdefer a.destroy(p);
        // References for its holder and itself until it ends
        p.* = .{ .thing = .{ .things = things, .end = end, .destroy = destroy, .refs = .init(2) }, .a = a, .build = .init(things, build), .closed = if (closed.table != null) .init(things, closed) else null };
        errdefer {
            p.build.forget();
            if (p.closed) |*f| f.forget();
        }
        try things.addProviding(&p.thing, .{ .kind = .panel, .name = key });
        return p;
    }

    /// Shows it in `in`, or hides it if that's null or it has already ended.
    fn show(p: *Panel, in: ?*PanelWindows.Window) ?*Panel {
        const made = in orelse {
            p.drop();
            return null;
        };
        const x = p.a.create(Showing) catch {
            made.drop();
            p.drop();
            return null;
        };
        x.* = .{ .of = p, .in = made };
        p.thing.ref();
        p.thing.things.begin();
        const over = over: {
            p.lock.lock();
            defer p.lock.unlock();
            if (!p.over) p.showing = x;
            break :over p.over;
        };
        if (over) {
            x.release();
            p.drop();
            return null;
        }
        // It may have been asked for before it was there to take
        p.due();
        return p;
    }

    /// In `run`, where `build` is entered.
    fn describe(p: *Panel, ui: Ui.View) void {
        p.build.invoke(.{ui});
    }

    /// Runs it in a task of its plugin, or again if it's running.
    fn due(p: *Panel) void {
        var now = p.work.load(.monotonic);
        while (now != .again) now = p.work.cmpxchgWeak(now, if (now == .none) .running else .again, .acq_rel, .monotonic) orelse {
            if (now != .none) return;
            p.thing.ref();
            if (p.thing.things.tasks.serve(p, run)) return;
            // Its plugin's unloading
            p.work.store(.none, .release);
            return p.thing.unref();
        };
    }

    fn run(p: *Panel) void {
        while (true) {
            if (p.take()) |showing| {
                const was_closed = closed: {
                    // Free its contents before telling the plugin that nothing calls it
                    const enters = p.build.enter();
                    defer if (enters) p.build.leave();
                    defer showing.release();
                    if (enters) showing.in.run();
                    break :closed showing.in.wasClosed();
                };
                // Out of the build, as it may drop the panel, which waits for that
                if (was_closed) if (p.closed) |*f| if (f.enter()) {
                    defer f.leave();
                    f.invoke(.{});
                };
            }
            if (p.work.cmpxchgStrong(.running, .none, .acq_rel, .monotonic) == null) break;
            p.work.store(.running, .release);
        }
        p.thing.unref();
    }

    /// What shows it, if anything does, to `release`.
    fn take(p: *Panel) ?*Showing {
        p.lock.lock();
        defer p.lock.unlock();
        const showing = p.showing orelse return null;
        showing.refs.retain();
        return showing;
    }

    pub fn changed(p: *Panel) void {
        const showing = p.take() orelse return;
        defer showing.release();
        showing.in.changed();
    }

    pub fn setTitle(p: *Panel, title: []const u8) void {
        const showing = p.take() orelse return;
        defer showing.release();
        showing.in.setTitle(title);
    }

    pub fn isOpen(p: *Panel) bool {
        const showing = p.take() orelse return false;
        defer showing.release();
        return showing.in.isOpen();
    }

    pub fn setOpen(p: *Panel, open: bool) void {
        const showing = p.take() orelse return;
        defer showing.release();
        showing.in.setOpen(open);
    }

    pub fn rect(p: *Panel) ?math.Rect {
        const showing = p.take() orelse return null;
        defer showing.release();
        return showing.in.rectNow();
    }

    pub fn setSize(p: *Panel, size: math.Size) void {
        const showing = p.take() orelse return;
        defer showing.release();
        showing.in.setShape(null, size);
    }

    pub fn setRect(p: *Panel, to: math.Rect) void {
        const showing = p.take() orelse return;
        defer showing.release();
        showing.in.setShape(.{ .x = @floatFromInt(to.x), .y = @floatFromInt(to.y) }, .{ .width = to.width, .height = to.height });
    }

    pub fn notify(p: *Panel) void {
        const showing = p.take() orelse return;
        defer showing.release();
        showing.in.notify();
    }

    pub fn drop(p: *Panel) void {
        p.thing.drop();
    }

    fn end(t: *Things.Thing) void {
        const p = t.as(Panel);
        const showing = out: {
            p.lock.lock();
            defer p.lock.unlock();
            p.over = true;
            defer p.showing = null;
            break :out p.showing;
        };
        if (showing) |x| x.release();
        p.build.end();
        if (p.closed) |*f| f.end();
        t.unref();
    }

    fn destroy(t: *Things.Thing) void {
        const p = t.as(Panel);
        p.a.destroy(p);
    }
};

/// A panel's window. The last to be done with it lets that go, which its plugin's unloading waits for.
const Showing = struct {
    of: *Panel,
    in: *PanelWindows.Window,
    refs: os.atomic.RefCount(u32) = .init(1),

    fn release(x: *Showing) void {
        if (!x.refs.release()) return;
        const p = x.of;
        const things = p.thing.things;
        // Its handlers are freed with it
        things.tasks.runInGame(x.in, PanelWindows.Window.drop);
        p.a.destroy(x);
        p.thing.unref();
        things.finish();
    }
};

/// A plugin's `Things`, as its `Wraith.Panels`.
pub const Api = opaque {
    pub fn add(x: *Api, options: W.PanelOptions, build: Build, closed: Closed) W.OverlayPanel {
        const things: *Things = @ptrCast(@alignCast(x));
        return .from(Panel.window(things, options, build, closed) orelse return .none);
    }

    pub fn strip(x: *Api, options: W.StripOptions, build: Build) W.Panel {
        const things: *Things = @ptrCast(@alignCast(x));
        return .from(Panel.strip(things, options, build) orelse return .none);
    }

    pub fn dialog(x: *Api, options: W.DialogOptions, build: Build, closed: Closed) W.Panel {
        const things: *Things = @ptrCast(@alignCast(x));
        return .from(Panel.dialog(things, options, build, closed) orelse return .none);
    }
};
