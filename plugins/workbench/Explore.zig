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
tool: W.Tool,
provided: Skry.Owned = .none,

/// Guards `controls`, and is held as they're built.
lock: std.Io.Mutex = .init,

controls: std.ArrayList(*Controls) = .empty,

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

/// Provides it. Its address can't change after.
pub fn open(x: *Explore, api: W.Api) void {
    x.provided = api.plugins().provide(Api.Explore, .from(x));
}

/// Plugins that added any have stopped by now.
pub fn close(x: *Explore) void {
    x.provided.drop();
    x.controls.deinit(x.a);
}

pub fn addPanel(x: *Explore, options: W.DockPanelOptions, build: Build) W.DockPanel {
    var o = options;
    if (o.beside.len == 0) o.beside = .from("assets");
    // The same type, declared for each library
    const same: *const @typeInfo(@TypeOf(W.Tool.add)).@"fn".param_types[2].? = @ptrCast(&build);
    return x.tool.add(o, same.*);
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
