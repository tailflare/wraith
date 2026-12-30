//! A path the player's asked for, in a dialog of the docked tool they're using, else one over the game.

const std = @import("std");
const os = @import("lib_os");
const kit = @import("lib_ui");
const usage = @import("lib_usage");
const Picker = @import("lib_picker").Picker;
const wraith = @import("wraith");
const rt = @import("skry_rt_zig");
const core = @import("shared_core");
const Files = @import("Files.zig");
const Panels = @import("../ui/Panels.zig");
const Things = @import("../Things.zig");
const Ui = @import("wraith_ui").Wraith.Ui;
const W = wraith.Wraith;
const Skry = wraith.Skry;
const skry = wraith.skry;

const Picking = @This();

const gpa = usage.heap.named("files");

/// The dialog's, with its edges.
const wide = 860;

thing: Things.Thing,
title: []const u8,
picker: *Picker,

/// Guards the three below.
lock: os.sync.Mutex = .{},

/// Null once it's called.
done: ?Done,

panel: W.Panel = .none,
over: bool = false,

/// The reader has something new.
stale: os.atomic.Value(bool) = .init(true),

/// Its tool's thread's, while it's in one.
view: ?*kit.Panel = null,

pub const How = union(enum) {
    picked: ?[]const u8,

    /// Whoever asked is unloading.
    gone,
};

/// Called once, on whichever thread shows it.
pub const Done = struct {
    ctx: *anyopaque,
    func: *const fn (ctx: *anyopaque, how: How) void,
};

/// Asks for `things`' plugin. On an error `done` isn't called.
pub fn start(things: *Things, options: W.PathOptions, done: Done) !void {
    return (try create(things, options, done)).open();
}

/// Shows it. `p` is gone after, on an error too.
pub fn open(p: *Picking) !void {
    const things = p.thing.things;
    p.thing.ref();
    defer p.thing.unref();
    things.add(&p.thing) catch |err| {
        p.thing.unref();
        return err;
    };
    if (p.showInTool()) return;
    const panels: W.Panels = .from(@as(*Panels.Api, @ptrCast(things)));
    const panel = panels.dialog(.{ .key = .from("pick"), .title = .from(p.title), .width = wide }, .owned(p.held(), describe, unref), .owned(p.held(), cancel, unref));
    if (panel.table == null) {
        if (p.take() == null) return;
        p.thing.drop();
        things.finish();
        return error.OutOfMemory;
    }
    const over = over: {
        p.lock.lock();
        defer p.lock.unlock();
        if (!p.over) p.panel = panel;
        break :over p.over;
    };
    if (over) return panel.drop();
    // It may have been woken before the panel was here
    panel.changed();
}

pub fn create(things: *Things, options: W.PathOptions, done: Done) !*Picking {
    var arena: std.heap.ArenaAllocator = .init(gpa);
    defer arena.deinit();
    const a = arena.allocator();
    const kinds = try a.alloc(Picker.Kind, options.kinds.len);
    for (kinds, options.kinds.slice()) |*to, *k| {
        const extensions = try a.alloc([]const u8, k.extensions.len);
        for (extensions, k.extensions.slice()) |*e, x| e.* = x.slice();
        to.* = .{ .name = k.name.slice(), .extensions = extensions };
    }
    const what: Picker.What = switch (options.what) {
        .save => .save,
        .folder => .folder,
        else => .open,
    };
    var places: std.ArrayList(Picker.Place) = .empty;
    var memory: ?[]const u8 = null;
    if (things.about) |b| {
        const now = b.get();
        if (std.fs.path.dirname(now.exe.slice())) |folder| try places.append(a, .{ .name = "The game", .icon = "gamepad-2", .path = folder });
        // Not until it's joined
        if (now.local.len > 0) {
            const roots: core.Roots = .{ .roaming = now.roaming.slice(), .local = now.local.slice() };
            memory = try roots.pickedFolders(a);
            if (now.install.get()) |in| try places.append(a, .{ .name = "The project", .icon = "file-code", .path = try roots.project(a, in.id.slice()) });
        }
    }
    const p = try gpa.create(Picking);
    errdefer gpa.destroy(p);
    const title = try gpa.dupe(u8, if (options.title.len > 0) options.title.slice() else Picker.titleOf(what));
    errdefer gpa.free(title);
    p.* = .{ .thing = .{ .things = things, .end = end, .destroy = destroy }, .title = title, .picker = undefined, .done = done };
    p.picker = try .create(gpa, .{ .what = what, .kinds = kinds, .start = options.start.slice(), .tag = options.tag.slice(), .folder = options.folder.slice(), .places = places.items, .memory = memory }, .{ .ctx = p, .func = wake });
    return p;
}

/// Itself, with a reference.
pub fn held(p: *Picking) *Picking {
    p.thing.ref();
    return p;
}

fn unref(p: *Picking) void {
    p.thing.unref();
}

fn of(ctx: *anyopaque) *Picking {
    return @ptrCast(@alignCast(ctx));
}

fn destroy(t: *Things.Thing) void {
    const p = t.as(Picking);
    p.picker.destroy();
    gpa.free(p.title);
    gpa.destroy(p);
}

/// On the reader's thread.
fn wake(ctx: *anyopaque) void {
    const p = of(ctx);
    p.stale.store(true, .release);
    p.lock.lock();
    defer p.lock.unlock();
    if (p.panel.table != null) p.panel.changed();
}

/// What to call, for the first to ask, who then calls `finish`.
fn take(p: *Picking) ?Done {
    p.lock.lock();
    defer p.lock.unlock();
    const done = p.done orelse return null;
    p.done = null;
    // Its plugin's unloading waits for the call
    p.thing.things.begin();
    return done;
}

fn settle(p: *Picking, path: ?[]const u8) void {
    const done = p.take() orelse return;
    const things = p.thing.things;
    done.func(done.ctx, .{ .picked = path });
    p.thing.drop();
    things.finish();
}

pub fn cancel(p: *Picking) void {
    p.settle(null);
}

fn end(t: *Things.Thing) void {
    const p = t.as(Picking);
    const done, const panel = was: {
        p.lock.lock();
        defer p.lock.unlock();
        p.over = true;
        defer p.done = null;
        defer p.panel = .none;
        break :was .{ p.done, p.panel };
    };
    if (done) |x| x.func(x.ctx, .gone);
    panel.drop();
}

fn isOver(p: *Picking) bool {
    p.lock.lock();
    defer p.lock.unlock();
    return p.over;
}

/// All of it, and its answer once it has one.
fn describe(p: *Picking, ui: Ui.View) void {
    p.picker.build(ui.with(.{ .spacing = 14 }).column());
    if (p.picker.answer) |x| p.settle(x.path);
}

// In a tool, on its thread

/// False if none is in use.
fn showInTool(p: *Picking) bool {
    const tool = p.thing.things.display.windows.front.take() orelse return false;
    defer tool.thing.unref();
    if (tool.ask(.{ .pick = p.held() })) return true;
    p.unref();
    return false;
}

fn describeDialog(p: *Picking, ui: Ui.View) void {
    p.describe(ui.with(.{ .width = wide }).dialog(p.title, .init(p, cancel)));
}

fn woken(_: *anyopaque) void {}

/// Over all of the tool. False once it's over, for `leave`.
pub fn draw(p: *Picking, w: *kit.Widgets, all: kit.paint.Rect) bool {
    if (p.isOver()) return false;
    if (p.view == null) p.view = kit.Panel.create(.{ .a = gpa, .build = .init(p, describeDialog), .wake = .{ .ctx = p, .func = woken } }) catch return false;
    const v = p.view.?;
    // It's looked at each frame anyway
    if (p.stale.swap(false, .acq_rel)) v.changed();
    v.run();
    if (p.isOver()) return false;
    v.show(w, all);
    return true;
}

/// Its tool's done with it.
pub fn leave(p: *Picking) void {
    if (p.view) |v| v.destroy();
    p.view = null;
    p.cancel();
    p.unref();
}

/// A promise of one, for `Files.pickPath`.
pub const Asked = struct {
    resolver: rt.Resolver,

    const Result = skry.Result(W.FilesError, skry.String);
    pub const Promise = Skry.Promise(Result);

    pub fn start(f: *Files, options: W.PathOptions) Promise {
        const pair = rt.make(f.tasks.runtime, Promise) catch return .none;
        pair.resolver.carry_on(f.tasks.queue());
        const x = gpa.create(Asked) catch {
            pair.resolver.fail(.internal);
            return pair.promise;
        };
        x.* = .{ .resolver = pair.resolver };
        const things = f.things orelse {
            x.finish(.gone);
            return pair.promise;
        };
        x.ask(things, options) catch |err| {
            if (err == error.Closing) x.finish(.gone) else {
                rt.resolve(x.resolver, Result.from(rt.explain(f.tasks.runtime, error.Failed, "can't ask for a path: {t}", .{err})));
                gpa.destroy(x);
            }
        };
        return pair.promise;
    }

    fn ask(x: *Asked, things: *Things, options: W.PathOptions) !void {
        const p = try create(things, options, .{ .ctx = x, .func = heard });
        // Before it can be answered, which ends the resolver
        x.resolver.on_cancel(.owned(p.held(), cancel, unref));
        return p.open();
    }

    fn finish(x: *Asked, why: Skry.Failure) void {
        x.resolver.fail(why);
        gpa.destroy(x);
    }

    fn heard(ctx: *anyopaque, how: How) void {
        const x: *Asked = @ptrCast(@alignCast(ctx));
        const path = switch (how) {
            .gone => return x.finish(.gone),
            .picked => |path| path,
        };
        const copy: ?[]const u8 = if (path) |text| rt.holding(&x.resolver).dupe(u8, text) catch return x.finish(.internal) else null;
        rt.resolve(x.resolver, Result.from(skry.String.from(copy)));
        gpa.destroy(x);
    }
};

const tests = struct {
    const testing = std.testing;
    const Harness = @import("../Harness.zig");

    /// What whoever asked hears.
    const Heard = struct {
        times: os.atomic.Value(u32) = .init(0),
        gone: bool = false,
        has_path: bool = false,

        fn done(h: *Heard) Done {
            return .{ .ctx = h, .func = hear };
        }

        fn hear(ctx: *anyopaque, how: How) void {
            const h: *Heard = @ptrCast(@alignCast(ctx));
            switch (how) {
                .gone => h.gone = true,
                .picked => |path| h.has_path = path != null,
            }
            _ = h.times.fetchAdd(1, .release);
        }

        fn wait(h: *Heard) !void {
            for (0..5000) |_| {
                if (h.times.load(.acquire) > 0) return;
                os.thread.sleepMs(1);
            }
            return error.NeverHeard;
        }
    };

    test "over the game it's in a dialog without the bar, cancelled as that's closed and gone with its plugin" {
        var h: Harness = undefined;
        try h.init(true);
        defer h.deinit();
        var windows: kit.Windows = .init(testing.allocator);
        defer windows.deinit();
        const panels = &h.display.overlay.panels;
        defer panels.forget();
        const things = &h.plugins[0].things;

        var closed: Heard = .{};
        try start(things, .{ .title = .from("Example") }, closed.done());
        panels.follow(&windows);
        try testing.expect(panels.anyOpen(.dialog));
        try testing.expectEqual(.none, h.display.overlay.bar.shown.load(.monotonic));
        try testing.expectEqualStrings("Example", panels.all.items[0].title.?);
        panels.all.items[0].close();
        try closed.wait();
        try testing.expect(!closed.gone and !closed.has_path);

        var picked: Heard = .{};
        const p = try create(things, .{ .what = .folder }, picked.done());
        _ = p.held();
        defer p.unref();
        try p.open();
        p.settle("C:\\example");
        p.settle(null);
        try testing.expectEqual(1, picked.times.load(.acquire));
        try testing.expect(picked.has_path);

        var left: Heard = .{};
        try start(things, .{}, left.done());
        h.plugins[0].unload();
        try testing.expect(left.gone);
        var late: Heard = .{};
        try testing.expectError(error.Closing, start(things, .{}, late.done()));
        try testing.expectEqual(0, late.times.load(.acquire));
    }

    test "a promise of a path is null as it's cancelled, and ends with its plugin" {
        var h: Harness = undefined;
        try h.init(true);
        defer h.deinit();
        var windows: kit.Windows = .init(testing.allocator);
        defer windows.deinit();
        const panels = &h.display.overlay.panels;
        defer panels.forget();
        const one = &h.plugins[0];
        var files: Files = .{ .tasks = &one.tasks, .things = &one.things, .id = "example.first", .folder = null, .about = null };
        const f: W.Files = .from(&files);

        const given = f.pickPathAsync(.{});
        // Its waiter gives up, so there's nothing left to answer
        _ = given.cancel();
        const first = f.pickPathAsync(.{});
        defer first.drop();
        panels.follow(&windows);
        panels.all.items[panels.all.items.len - 1].close();
        for (0..5000) |_| {
            if (first.settled()) break;
            os.thread.sleepMs(1);
        } else return error.NeverSettled;
        var out: Asked.Result = undefined;
        try first.take(&out);
        try testing.expectEqual(null, (try out.get()).optional());
        const last = f.pickPathAsync(.{});
        defer last.drop();
        one.unload();
        try testing.expect(last.settled());
        try testing.expectError(error.gone, last.take(&out));
    }
};

test {
    _ = tests;
}
