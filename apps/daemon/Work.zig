//! What's being done to plugins, for `pluginWork`, whoever asked for it. Installs and updates say what they download, and
//! playing a game says it's checking its plugins first.

const std = @import("std");
const os = @import("lib_os");
const rt = @import("skry_rt_zig");
const wraith = @import("wraith");
const catalog = @import("shared_catalog");
const Changes = @import("Changes.zig");

const W = wraith.Wraith;

const Work = @This();

gpa: std.mem.Allocator,
changes: *Changes,

/// Guards what's below.
lock: os.sync.Mutex = .{},
doing: W.PluginDoing = .nothing,

/// Ours.
id: []u8 = &.{},
title: []u8 = &.{},
done: u64 = 0,
total: u64 = 0,

pub fn deinit(w: *Work) void {
    w.gpa.free(w.id);
    w.gpa.free(w.title);
}

/// Now doing `doing` to `id`, called `title`, or to several if `id`'s empty.
pub fn begin(w: *Work, doing: W.PluginDoing, id: []const u8, title: []const u8) void {
    const id_copy = w.gpa.dupe(u8, id) catch return;
    const title_copy = w.gpa.dupe(u8, title) catch return w.gpa.free(id_copy);
    {
        w.lock.lock();
        defer w.lock.unlock();
        w.gpa.free(w.id);
        w.gpa.free(w.title);
        w.id = id_copy;
        w.title = title_copy;
        w.doing = doing;
        w.done = 0;
        w.total = 0;
    }
    w.changes.mark(.plugin_work);
}

/// Done with what `begin` said.
pub fn end(w: *Work) void {
    w.begin(.nothing, "", "");
}

/// Tells each plugin download to `w`.
pub fn report(w: *Work) catalog.installs.Report {
    return .{ .ctx = w, .getting = getting, .progress = progress };
}

fn getting(ctx: ?*anyopaque, id: []const u8, title: []const u8, new: bool) void {
    const w: *Work = @ptrCast(@alignCast(ctx.?));
    const doing: W.PluginDoing = if (new) .installing else .updating;
    w.begin(doing, id, title);
}

fn progress(ctx: ?*anyopaque, done: u64, total: u64) void {
    const w: *Work = @ptrCast(@alignCast(ctx.?));
    {
        w.lock.lock();
        defer w.lock.unlock();
        // Told a few hundred times at most, rather than for each piece
        if (w.total == total and done != total and done -| w.done < total / 250) return;
        w.done = done;
        w.total = total;
    }
    w.changes.mark(.plugin_work);
}

/// Settles `resolver` with how it is now.
pub fn answer(w: *Work, resolver: rt.Resolver) void {
    w.lock.lock();
    defer w.lock.unlock();
    const a = rt.holding(&resolver);
    rt.resolve(resolver, W.PluginWork{
        .doing = w.doing,
        .id = .from(a.dupe(u8, w.id) catch return resolver.fail(.internal)),
        .title = .from(a.dupe(u8, w.title) catch return resolver.fail(.internal)),
        .done = w.done,
        .total = w.total,
    });
}
