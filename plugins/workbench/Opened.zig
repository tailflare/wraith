//! What a view of ours has of the document it's in.

const std = @import("std");
const Shared = @import("Shared.zig");
const W = @import("wraith").Wraith;

const Opened = @This();

shared: *Shared,
page: W.ToolPage,

/// Its `W.NamedSubject.name`.
name: []const u8,

/// Memory that lasts until it's built again.
arena: std.heap.ArenaAllocator,

pub fn changed(x: *const Opened) void {
    x.page.changed();
}

pub fn focus(x: *const Opened) void {
    x.page.focus();
}

pub fn close(x: *const Opened) void {
    x.page.close();
}

pub fn isUsed(x: *const Opened) bool {
    return x.page.isUsed();
}

pub fn rename(x: *Opened, name: []const u8, title: []const u8) error{OutOfMemory}!void {
    const copy = try x.shared.a.dupe(u8, name);
    x.shared.a.free(x.name);
    x.name = copy;
    x.page.rename(copy, title);
}
