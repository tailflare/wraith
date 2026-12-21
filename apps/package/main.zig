//! `wraith-package <dist> <out>`: a release from what `zig build dist` makes, as repo.wraith.io has it. Signs with `WRAITH_RELEASE_KEY`, which must match the key the build trusts.
//! Each built-in plugin gets its `plugin.json` first, beside it and in the docs, for the site.

const std = @import("std");
const build_info = @import("build_info");
const installing = @import("shared_install");
const lib_files = @import("lib_files");
const plugins = @import("shared_plugins");
const Api = @import("shared_units");

pub fn main(init: std.process.Init) !u8 {
    const a = init.arena.allocator();
    const args = try init.minimal.args.toSlice(a);
    if (args.len != 3) {
        std.debug.print("usage: wraith-package <dist> <out>\n", .{});
        return 2;
    }
    describe(a, init.io, args[1]) catch |err| {
        std.debug.print("the built-in plugins in {s} can't be described: {t}\n", .{ args[1], err });
        return 1;
    };
    const secret = init.environ_map.get("WRAITH_RELEASE_KEY") orelse {
        std.debug.print("WRAITH_RELEASE_KEY isn't set\n", .{});
        return 1;
    };
    const public = installing.keys.publicOf(secret) catch {
        std.debug.print("WRAITH_RELEASE_KEY isn't a key\n", .{});
        return 1;
    };
    if (!std.mem.eql(u8, &public, build_info.releases_key)) {
        std.debug.print("WRAITH_RELEASE_KEY isn't the key Wraith trusts, {s}. Its public half is {s}\n", .{ build_info.releases_key, &public });
        return 1;
    }
    var why: installing.Why = .{ .a = a };
    installing.pack(a, init.io, args[1], args[2], build_info.version, secret, &why) catch |err| {
        std.debug.print("{s}\n", .{if (err == error.OutOfMemory) "out of memory" else why.text});
        return 1;
    };
    std.debug.print("Wraith {s} is in {s}\n", .{ build_info.version, args[2] });
    return 0;
}

/// Writes each built-in's `plugin.json` into its folder in `framework/bin/plugins`, and a copy to `docs/plugins/<id>.json`, with Wraith's as `wraith.json`.
fn describe(a: std.mem.Allocator, io: std.Io, dist: []const u8) !void {
    const api = try Api.init(a);
    const manifest = try plugins.Manifest.write(a, &api, &plugins.wraith(build_info.version), &.{});
    try lib_files.writeOne(a, io, try std.fs.path.join(a, &.{ dist, "docs", "plugins", "wraith.json" }), manifest);

    const from = try std.fs.path.join(a, &.{ dist, "framework", "bin", "plugins" });
    var dir = try std.Io.Dir.cwd().openDir(io, from, .{ .iterate = true });
    defer dir.close(io);
    var it = dir.iterate();
    while (try it.next(io)) |e| {
        if (e.kind != .directory) continue;
        const folder = try std.fs.path.join(a, &.{ from, e.name });
        var why: []const u8 = "";
        const text = plugins.Package.describe(a, &api, try lib_files.read(a, io, folder), build_info.version, &why) catch |err| {
            if (err == error.OutOfMemory) return error.OutOfMemory;
            std.debug.print("{s}: {s}\n", .{ folder, why });
            return error.Failed;
        };
        const id = (try plugins.Manifest.read(a, &api, text)).?.id.slice();
        try lib_files.writeOne(a, io, try std.fs.path.join(a, &.{ folder, plugins.Manifest.file_name }), text);
        try lib_files.writeOne(a, io, try std.fs.path.join(a, &.{ dist, "docs", "plugins", try std.fmt.allocPrint(a, "{s}.json", .{id}) }), text);
    }
}
