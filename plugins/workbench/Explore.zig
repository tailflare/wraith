//! `Wraith.Workbench.Explore`: what other plugins add to Explore. Any thread.

const std = @import("std");
const wraith = @import("wraith");
const atomic = @import("lib_atomic");
const Api = @import("wraith_workbench").Wraith.Workbench;
const Ui = @import("wraith_ui").Wraith.Ui;
const W = wraith.Wraith;
const Skry = wraith.Skry;
const Allocator = std.mem.Allocator;

const Explore = @This();

const io = @import("shared_builtin").io;

const Build = @typeInfo(@TypeOf(Api.Explore.addAssetControls)).@"fn".param_types[1].?;

a: Allocator,
api: W.Api,
provided: Skry.Owned = .none,

/// Guards the next few, and is held as they're built.
lock: std.Io.Mutex = .init,

controls: std.ArrayList(*Controls) = .empty,

/// Goes up as any of them change.
changes: atomic.Value(u32) = .init(0),

const Controls = struct {
    of: *Explore,
    guest: W.Guest,
    build: Build,

    pub fn changed(c: *Controls) void {
        _ = c.of.changes.fetchAdd(1, .release);
    }

    fn put(c: *Controls, ui: Ui.View) void {
        c.build.call(.{ui});
    }

    pub fn drop(c: *Controls) void {
        const x = c.of;
        {
            x.lock.lockUncancelable(io);
            defer x.lock.unlock(io);
            _ = x.controls.orderedRemove(std.mem.findScalar(*Controls, x.controls.items, c).?);
        }
        c.changed();
        c.guest.drop();
        c.build.drop();
        x.a.destroy(c);
    }
};

/// Provides it. Its address can't change after.
pub fn open(x: *Explore) void {
    x.provided = x.api.plugins().provide(Api.Explore, .from(x));
}

/// Plugins that added any have stopped by now.
pub fn close(x: *Explore) void {
    x.provided.drop();
}

/// After the tool's gone.
pub fn deinit(x: *Explore) void {
    x.controls.deinit(x.a);
}

/// One each, so dropping it frees only its plugin's handlers.
fn newGuest(x: *Explore) error{OutOfMemory}!W.Guest {
    const g = x.api.guest();
    return if (g.table == null) error.OutOfMemory else g;
}

pub fn addAssetControls(x: *Explore, build: Build) Api.AssetControls {
    const c = x.a.create(Controls) catch {
        build.drop();
        return .none;
    };
    c.* = .{ .of = x, .guest = x.newGuest() catch {
        build.drop();
        x.a.destroy(c);
        return .none;
    }, .build = build };
    x.lock.lockUncancelable(io);
    defer x.lock.unlock(io);
    x.controls.append(x.a, c) catch {
        c.guest.drop();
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
    for (x.controls.items) |c| c.guest.build(ui.toolbar(), .init(c, Controls.put));
}
