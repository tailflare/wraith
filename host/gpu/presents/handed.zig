//! A path's hooked methods by name, so the next runtime doesn't need to make a device to find them.

const std = @import("std");
const os = @import("lib_os");
const hook = @import("host_hook");
const Writer = @import("lib_handover").Writer;
const Reader = @import("lib_handover").Reader;
const root = @import("../root.zig");
const presents = @import("root.zig");

const log = std.log.scoped(.presents);

const Hooked = struct { method: [32]u8, address: usize };

/// The name in a string literal.
fn named(comptime name: []const u8) [32]u8 {
    return (name ++ @as([32 - name.len]u8, @splat(0)))[0..32].*;
}

/// Leaves where `methods` are hooked, as `name`.
pub fn leave(out: *Writer, name: []const u8, comptime methods: anytype) error{OutOfMemory}!void {
    var all: std.ArrayList(Hooked) = .empty;
    defer all.deinit(out.gpa);
    inline for (@typeInfo(@TypeOf(methods)).@"struct".field_names) |n| {
        for (@field(methods, n).hooked()) |address| try all.append(out.gpa, .{ .method = comptime named(n), .address = address });
    }
    try out.put(Hooked, name, all.items);
}

/// Hooks `methods` for `path` where `name` says. Where a DLL's gone since, nothing.
pub fn take(from: Reader, name: []const u8, comptime methods: anytype, path: anytype) void {
    for (from.get(Hooked, name) orelse return) |h| {
        if (os.module.containingBase(h.address) == null) continue;
        inline for (@typeInfo(@TypeOf(methods)).@"struct".field_names) |n| if (std.mem.eql(u8, &h.method, &comptime named(n))) {
            _ = @field(methods, n).add(path, h.address, root.hooking) catch |err| log.warn("can't hook " ++ n ++ " at 0x{x} again: {t}", .{ h.address, err });
        };
    }
}

/// Takes all `methods` out, waiting for their calls. False if one never left.
pub fn remove(comptime methods: anytype) bool {
    var clear = true;
    inline for (@typeInfo(@TypeOf(methods)).@"struct".field_names) |n| {
        if (!@field(methods, n).remove()) clear = false;
    }
    return clear;
}

/// For tests: destroys `path` and makes it again from its saved state, like a new runtime would.
pub fn reloaded(path: anytype, listener: presents.Listener) !@TypeOf(path) {
    const gpa = std.testing.allocator;
    const block = blk: {
        var w: Writer = .init(gpa);
        defer w.deinit();
        try path.handOver(&w);
        const block = try gpa.alignedAlloc(u8, .fromByteUnits(@import("lib_handover").alignment), w.size());
        w.write(block);
        break :blk block;
    };
    defer gpa.free(block);
    if (!path.destroy() or !hook.deinit()) @panic("a call never left a hook");
    return .createFrom(gpa, listener, Reader.at(@intFromPtr(block.ptr)).?);
}
