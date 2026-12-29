//! `Wraith.Workbench.Explore`: what other plugins add to Explore. Any thread.

const std = @import("std");
const wraith = @import("wraith");
const atomic = @import("lib_atomic");
const Api = @import("wraith_workbench").Wraith.Workbench;
const Page = @import("Described.zig").Page;
const Shared = @import("Shared.zig");
const Ui = @import("wraith_ui").Wraith.Ui;
const W = wraith.Wraith;
const Skry = wraith.Skry;
const Allocator = std.mem.Allocator;

const Explore = @This();

const io = @import("shared_builtin").io;

const Build = @typeInfo(@TypeOf(Api.Explore.addAssetControls)).@"fn".param_types[1].?;

a: Allocator,
tool: W.Tool,
provided: Skry.Owned = .none,

/// Guards `controls` and `inspected`, and is held as they're built.
lock: std.Io.Mutex = .init,

controls: std.ArrayList(*Controls) = .empty,

/// Panels the Inspector can show, and those dropped since the last frame.
inspected: std.ArrayList(*Inspected) = .empty,

/// Goes up as any of them change.
changes: atomic.Value(u32) = .init(0),

const Controls = struct {
    of: *Explore,
    build: Build,

    pub fn changed(c: *Controls) void {
        _ = c.of.changes.fetchAdd(1, .release);
    }

    pub fn drop(c: *Controls) void {
        const x = c.of;
        {
            x.lock.lockUncancelable(io);
            defer x.lock.unlock(io);
            _ = x.controls.orderedRemove(std.mem.findScalar(*Controls, x.controls.items, c).?);
        }
        c.changed();
        c.build.drop();
        x.a.destroy(c);
    }
};

/// A panel, and what the Inspector shows for it.
const Inspected = struct {
    of: *Explore,
    build: Build,

    /// `.none` once it's dropped.
    inspect: Build,

    /// `build` is, so nothing else has this.
    is_dropped: bool = false,

    /// The workbench's thread has this, its title included.
    page: Page,

    /// How often it's been built.
    builds: u64 = 0,

    /// Its next title.
    title: ?[]const u8 = null,

    fn make(p: *Inspected, ui: Ui.View) void {
        p.builds += 1;
        p.build.call(.{ui});
    }

    fn show(ctx: *anyopaque, _: Allocator, ui: Ui.View) !void {
        const p: *Inspected = @ptrCast(@alignCast(ctx));
        const x = p.of;
        x.lock.lockUncancelable(io);
        defer x.lock.unlock(io);
        if (p.inspect.table != null) p.inspect.call(.{ui});
    }

    fn moves(ctx: *anyopaque) u64 {
        const p: *Inspected = @ptrCast(@alignCast(ctx));
        return p.builds;
    }

    fn free(p: *Inspected) void {
        const a = p.of.a;
        a.free(p.page.key);
        a.free(p.page.title);
        a.free(p.page.icon);
        if (p.title) |t| a.free(t);
        a.destroy(p);
    }

    // `DockPanel`

    pub fn changed(p: *Inspected) void {
        p.page.panel.changed();
    }

    pub fn setTitle(p: *Inspected, title: []const u8) void {
        const x = p.of;
        p.page.panel.setTitle(title);
        const new = x.a.dupe(u8, title) catch return;
        x.lock.lockUncancelable(io);
        defer x.lock.unlock(io);
        if (p.title) |old| x.a.free(old);
        p.title = new;
    }

    pub fn isOpen(p: *Inspected) bool {
        return p.page.panel.isOpen();
    }

    pub fn setOpen(p: *Inspected, open_: bool) void {
        p.page.panel.setOpen(open_);
    }

    pub fn focus(p: *Inspected) void {
        p.page.panel.focus();
    }

    pub fn isUsed(p: *Inspected) bool {
        return p.page.panel.isUsed();
    }

    pub fn isSeen(p: *Inspected) bool {
        return p.page.panel.isSeen();
    }

    pub fn setCount(p: *Inspected, count: ?u64) void {
        p.page.panel.setCount(count);
    }

    pub fn closing(p: *Inspected, run: @typeInfo(@TypeOf(W.DockPanel.closing)).@"fn".param_types[1].?) void {
        p.page.panel.closing(run);
    }

    /// The workbench's thread frees it, as its Inspector may have it.
    pub fn drop(p: *Inspected) void {
        const x = p.of;
        p.page.panel.drop();
        x.lock.lockUncancelable(io);
        defer x.lock.unlock(io);
        p.inspect.drop();
        p.inspect = .none;
    }
};

/// Provides it. Its address can't change after.
pub fn open(x: *Explore, api: W.Api) void {
    x.provided = api.plugins().provide(Api.Explore, .from(x));
}

/// Plugins that added any have stopped by now.
pub fn close(x: *Explore) void {
    x.provided.drop();
    x.controls.deinit(x.a);
}

/// After the tool's gone.
pub fn deinit(x: *Explore) void {
    for (x.inspected.items) |p| p.free();
    x.inspected.deinit(x.a);
}

pub fn addPanel(x: *Explore, options: W.DockPanelOptions, build: Build, inspect: Build) W.DockPanel {
    var o = options;
    if (o.beside.len == 0) o.beside = .from("assets");
    if (inspect.table == null) {
        // The same type, declared for each library
        const same: *const @typeInfo(@TypeOf(W.Tool.add)).@"fn".param_types[2].? = @ptrCast(&build);
        return x.tool.add(o, same.*);
    }
    const p = x.newInspected(o, build, inspect) catch {
        build.drop();
        inspect.drop();
        return .none;
    };
    const panel = x.tool.add(o, .owned(p, Inspected.make, dropBuild));
    if (panel.table == null) {
        inspect.drop();
        p.free();
        return .none;
    }
    x.lock.lockUncancelable(io);
    defer x.lock.unlock(io);
    p.page.panel = panel;
    x.inspected.appendAssumeCapacity(p);
    return .from(p);
}

fn dropBuild(p: *Inspected) void {
    const x = p.of;
    p.build.drop();
    x.lock.lockUncancelable(io);
    defer x.lock.unlock(io);
    p.is_dropped = true;
}

fn newInspected(x: *Explore, o: W.DockPanelOptions, build: Build, inspect: Build) !*Inspected {
    {
        x.lock.lockUncancelable(io);
        defer x.lock.unlock(io);
        try x.inspected.ensureUnusedCapacity(x.a, 1);
    }
    const p = try x.a.create(Inspected);
    errdefer x.a.destroy(p);
    const key = try x.a.dupe(u8, o.key.slice());
    errdefer x.a.free(key);
    const title = try x.a.dupe(u8, o.title.slice());
    errdefer x.a.free(title);
    const icon = try x.a.dupe(u8, o.icon.slice());
    p.* = .{ .of = x, .build = build, .inspect = inspect, .page = .{ .key = key, .title = title, .icon = icon, .document = o.document } };
    return p;
}

/// Gives the Inspector the one in use, each frame, and frees those dropped.
pub fn follow(x: *Explore, shared: *Shared) void {
    x.lock.lockUncancelable(io);
    defer x.lock.unlock(io);
    var i: usize = 0;
    while (i < x.inspected.items.len) {
        const p = x.inspected.items[i];
        if (p.inspect.table == null) {
            shared.gone(p);
            shared.left(&p.page, p);
            if (!p.is_dropped) {
                i += 1;
                continue;
            }
            _ = x.inspected.orderedRemove(i);
            p.free();
            continue;
        }
        i += 1;
        if (p.title) |new| {
            x.a.free(p.page.title);
            p.page.title = new;
            p.title = null;
            p.builds += 1;
        }
        if (p.page.isSeen() and p.page.panel.isUsed()) shared.inspect(.{ .ctx = p, .page = &p.page, .build = Inspected.show, .moves = Inspected.moves });
    }
}

pub fn addAssetControls(x: *Explore, build: Build) Api.AssetControls {
    const c = x.a.create(Controls) catch {
        build.drop();
        return .none;
    };
    c.* = .{ .of = x, .build = build };
    x.lock.lockUncancelable(io);
    defer x.lock.unlock(io);
    x.controls.append(x.a, c) catch {
        build.drop();
        x.a.destroy(c);
        return .none;
    };
    c.changed();
    return .from(c);
}

/// A row in `ui` for each.
pub fn put(x: *Explore, ui: Ui.View) void {
    x.lock.lockUncancelable(io);
    defer x.lock.unlock(io);
    for (x.controls.items) |c| c.build.call(.{ui.toolbar()});
}
