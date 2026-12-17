//! Known games installed by their own installer, found by its uninstall entry.

const std = @import("std");
const os = @import("lib_os");
const stores = @import("root.zig");
const files = @import("files.zig");
const known = @import("known.zig");

pub const Install = struct {
    known: *const known.Game,
    dir: []const u8,
    name: ?[]const u8 = null,
};

pub fn discover(arena: std.mem.Allocator, io: std.Io, places: stores.Places, into: *std.ArrayList(stores.Found)) stores.Error!void {
    for (try installed(arena, places)) |i| {
        if (!files.exists(io, i.dir)) continue;
        try into.append(arena, .{ .store = .local, .key = i.known.id, .known = i.known, .name = i.name, .dir = i.dir });
    }
}

pub fn identify(arena: std.mem.Allocator, _: std.Io, exe: []const u8, places: stores.Places) stores.Error!?stores.Found {
    for (try installed(arena, places)) |i| {
        if (os.path.within(i.dir, exe)) return .{ .store = .local, .key = i.known.id, .known = i.known, .name = i.name, .dir = i.dir };
    }
    return null;
}

fn installed(arena: std.mem.Allocator, places: stores.Places) stores.Error![]const Install {
    if (places.installs) |given| return given;
    if (!places.registry) return &.{};
    var out: std.ArrayList(Install) = .empty;
    for (&known.games) |*g| {
        const installer = g.installer orelse continue;
        if (try fromRegistry(arena, g, installer)) |i| try out.append(arena, i);
    }
    return out.items;
}

fn fromRegistry(arena: std.mem.Allocator, g: *const known.Game, installer: known.Installer) stores.Error!?Install {
    const key = try std.fmt.allocPrint(arena, "SOFTWARE\\Microsoft\\Windows\\CurrentVersion\\Uninstall\\{s}", .{installer.uninstall});
    const icon = try value(arena, key, "DisplayIcon") orelse return null;
    // Sometimes quoted, sometimes ending `,<icon index>`
    var dir: []const u8 = std.mem.trim(u8, icon, "\" ");
    if (std.mem.lastIndexOfScalar(u8, dir, ',')) |comma| {
        if (std.fmt.parseInt(i32, std.mem.trim(u8, dir[comma + 1 ..], " "), 10)) |_| {
            dir = std.mem.trim(u8, dir[0..comma], "\" ");
        } else |_| {}
    }
    for (0..installer.icon_depth) |_| dir = std.fs.path.dirname(dir) orelse return null;
    if (!std.fs.path.isAbsolute(dir)) return null;
    return .{ .known = g, .dir = dir, .name = try value(arena, key, "DisplayName") };
}

fn value(arena: std.mem.Allocator, key: []const u8, name: []const u8) stores.Error!?[]const u8 {
    return os.registry.stringAlloc(arena, .machine, .x86, key, name) catch |err| if (err == error.OutOfMemory) error.OutOfMemory else null;
}
