//! Somewhere plugins come from besides the site: a folder or a static site, with a `plugins-<API level>.json` like the site's, the packages, and if signed a `.sig` and `key.txt`.

const std = @import("std");
const files = @import("lib_files");
const install = @import("shared_install");
const Api = @import("shared_units");
const W = @import("wraith").Wraith;
const root = @import("root.zig");

const Allocator = std.mem.Allocator;
const Why = install.Why;
const Error = Why.Error;
const Index = @import("shared_plugins").Index;

const Repository = @This();

/// The site's address, as it's built in.
pub const site = "wraith.io";

pub const key_name = "key.txt";

/// One the player added, as it's saved.
pub const Added = struct {
    /// An `https://` URL or a folder's full path, without a slash at its end.
    address: []const u8,

    /// Its public key when it was added. Null if it isn't signed.
    key: ?[]const u8 = null,
};

added: Added,

/// Empty if it can't be had.
plugins: W.PluginIndex = .{ .plugins = .empty, .disabled = .empty, .pulled = .empty },

/// Why it can't be had, or why the copy saved last is used.
problem: ?[]const u8 = null,

/// `text` as an address, in `a`.
pub fn addressOf(a: Allocator, text: []const u8, why: *Why) Error![]const u8 {
    const at = std.mem.trim(u8, text, " \t\r\n\"");
    if (std.ascii.startsWithIgnoreCase(at, "http://")) return why.fail("{s} isn't safe to get plugins from, as anyone on the way could change them. Use https", .{at});
    if (std.ascii.startsWithIgnoreCase(at, "https://")) {
        const rest = std.mem.trimEnd(u8, at["https://".len..], "/");
        const uri = std.Uri.parse(at) catch return why.fail("{s} isn't an address", .{at});
        if (rest.len == 0 or uri.host == null or uri.query != null or uri.fragment != null) return why.fail("{s} isn't a repository's address", .{at});
        return std.mem.concat(a, u8, &.{ "https://", rest });
    }
    if (!std.fs.path.isAbsolute(at)) return why.fail("enter an address like https://example.com/plugins, or a folder's full path", .{});
    return std.fs.path.resolve(a, &.{at}) catch return error.OutOfMemory;
}

/// Whether `a` and `b` are the same one.
pub fn same(a: []const u8, b: []const u8) bool {
    return if (std.mem.startsWith(u8, a, "https://")) std.mem.eql(u8, a, b) else std.ascii.eqlIgnoreCase(a, b);
}

/// The repository at `address`, with its key if it has one. Fails if there's none there for this Wraith.
pub fn look(a: Allocator, api: *const Api, io: std.Io, address: []const u8, why: *Why) Error!Repository {
    const key = if (try install.fetch.textIfAny(a, io, try fileIn(a, address, key_name), why)) |text| std.mem.trim(u8, text, " \t\r\n") else null;
    const at = try fileIn(a, address, root.plugins_name);
    if (try install.fetch.textIfAny(a, io, at, why) == null) return why.fail("{s} has no {s}, so it has no plugins for this Wraith", .{ address, root.plugins_name });
    const got = try root.signed(a, io, address, root.plugins_name, key, why);
    return .{ .added = .{ .address = address, .key = key }, .plugins = try parse(a, api, got.text, address, why) };
}

/// Each of `all`, or the copies saved in `folder` last of those that can't be had. `a` is a threadsafe arena.
pub fn getAll(a: Allocator, api: *const Api, io: std.Io, all: []const Added, folder: []const u8) error{OutOfMemory}![]Repository {
    const got = try a.alloc(root.Got, all.len);
    var group: std.Io.Group = .init;
    for (got, all) |*g, x| {
        g.* = .{ .why = .{ .a = a } };
        group.async(io, root.Got.get, .{ g, a, io, x.address, root.plugins_name, x.key });
    }
    group.await(io) catch {};
    const out = try a.alloc(Repository, all.len);
    for (out, got, all) |*r, *g, x| {
        r.* = .{ .added = x };
        const saved = try savedIn(a, folder, x.address);
        var why: Why = .{ .a = a };
        if (readAndSave(a, api, io, saved, x, g, &why)) |index| {
            r.plugins = index;
            continue;
        } else |err| if (err == error.OutOfMemory) return error.OutOfMemory;
        r.problem = why.text;
        if (try readSaved(a, api, io, saved, x)) |index| r.plugins = index;
    }
    return out;
}

/// Each of `all` as it's saved in `folder`, without asking for new ones.
pub fn getAllSaved(a: Allocator, api: *const Api, io: std.Io, all: []const Added, folder: []const u8) error{OutOfMemory}![]Repository {
    const out = try a.alloc(Repository, all.len);
    for (out, all) |*r, x| {
        r.* = .{ .added = x };
        if (try readSaved(a, api, io, try savedIn(a, folder, x.address), x)) |index| r.plugins = index;
    }
    return out;
}

fn readSaved(a: Allocator, api: *const Api, io: std.Io, folder: []const u8, x: Added) error{OutOfMemory}!?W.PluginIndex {
    var why: Why = .{ .a = a };
    const file = root.signed(a, io, folder, root.plugins_name, x.key, &why) catch |err| return if (err == error.OutOfMemory) error.OutOfMemory else null;
    return parse(a, api, file.text, x.address, &why) catch |err| if (err == error.OutOfMemory) error.OutOfMemory else null;
}

/// What was got of `x`, saved in `folder` if it can be read.
fn readAndSave(a: Allocator, api: *const Api, io: std.Io, folder: []const u8, x: Added, got: *const root.Got, why: *Why) Error!W.PluginIndex {
    const file = got.file catch |err| {
        why.text = got.why.text;
        return err;
    };
    const index = try parse(a, api, file.text, x.address, why);
    try root.save(a, io, folder, root.plugins_name, file, why);
    return index;
}

fn parse(a: Allocator, api: *const Api, text: []const u8, address: []const u8, why: *Why) Error!W.PluginIndex {
    return try Index.read(a, api, text) orelse why.fail("{s} has a {s} Wraith can't read", .{ address, root.plugins_name });
}

/// Where the copy of the one at `address` is saved in `folder`.
fn savedIn(a: Allocator, folder: []const u8, address: []const u8) error{OutOfMemory}![]const u8 {
    const lower = try std.ascii.allocLowerString(a, address);
    var sum: [32]u8 = undefined;
    std.crypto.hash.sha2.Sha256.hash(lower, &sum, .{});
    return std.fs.path.join(a, &.{ folder, "repositories", &std.fmt.bytesToHex(sum, .lower) });
}

/// Where `file`, a release's, is in the one at `address`. It's beside the index or on the web, never elsewhere on this PC.
pub fn fileIn(a: Allocator, address: []const u8, file: []const u8) error{OutOfMemory}![]const u8 {
    return std.mem.join(a, "/", &.{ address, file });
}

pub fn isSafe(file: []const u8) bool {
    if (std.mem.startsWith(u8, file, "https://")) return true;
    if (file.len == 0 or std.mem.findAny(u8, file, ":?#%") != null or file[0] == '/' or file[0] == '\\') return false;
    var parts = std.mem.splitAny(u8, file, "/\\");
    while (parts.next()) |p| if (std.mem.eql(u8, p, "..")) return false;
    return true;
}

const tests = struct {
    const testing = std.testing;

    test "addresses are tidied, and files stay in their repository" {
        var arena: std.heap.ArenaAllocator = .init(testing.allocator);
        defer arena.deinit();
        const a = arena.allocator();
        var why: Why = .{ .a = a };
        try testing.expectEqualStrings("https://example.com/plugins", try addressOf(a, " HTTPS://example.com/plugins// ", &why));
        try testing.expectEqualStrings("C:\\plugins", try addressOf(a, "\"C:\\plugins\\\"", &why));
        for ([_][]const u8{ "http://example.com", "https://", "https://example.com/?a=1", "plugins", "" }) |bad| try testing.expectError(error.Failed, addressOf(a, bad, &why));
        for ([_][]const u8{ "a-1.0.wrp", "old/a.wrp", "https://example.com/a.wrp" }) |good| try testing.expect(isSafe(good));
        for ([_][]const u8{ "", "../a.wrp", "old\\..\\..\\a.wrp", "C:\\a.wrp", "\\\\example\\a.wrp", "/a.wrp", "http://example.com/a.wrp" }) |bad| try testing.expect(!isSafe(bad));
    }

    fn publish(io: std.Io, dir: std.Io.Dir, pair: ?*const install.keys.Pair, text: []const u8) !void {
        try dir.writeFile(io, .{ .sub_path = root.plugins_name, .data = text });
        const p = pair orelse return;
        try dir.writeFile(io, .{ .sub_path = key_name, .data = &p.public });
        try dir.writeFile(io, .{ .sub_path = root.plugins_name ++ ".sig", .data = &try install.keys.sign(text, &p.secret) });
    }

    test "its key is pinned, and one that can't be had is as it was saved, without stopping others" {
        var arena: std.heap.ArenaAllocator = .init(testing.allocator);
        defer arena.deinit();
        const a = arena.allocator();
        const io = testing.io;
        var tmp = testing.tmpDir(.{});
        defer tmp.cleanup();
        const top = try tmp.dir.realPathFileAlloc(io, ".", a);
        const api = try Api.init(a);
        var why: Why = .{ .a = a };
        for ([_][]const u8{ "signed", "plain", "empty" }) |name| try tmp.dir.createDirPath(io, name);
        var in_signed = try tmp.dir.openDir(io, "signed", .{});
        defer in_signed.close(io);
        var in_plain = try tmp.dir.openDir(io, "plain", .{});
        defer in_plain.close(io);
        const one = "{\"plugins\":[{\"id\":\"tools\",\"essential\":true,\"releases\":[]}],\"disabled\":[],\"pulled\":[]}";
        const pair = install.keys.generate(io);
        try publish(io, in_signed, &pair, one);
        try publish(io, in_plain, null, one);

        const x = try look(a, &api, io, try std.fs.path.join(a, &.{ top, "signed" }), &why);
        try testing.expectEqualStrings(&pair.public, x.added.key.?);
        const y = try look(a, &api, io, try std.fs.path.join(a, &.{ top, "plain" }), &why);
        try testing.expectEqual(null, y.added.key);
        try testing.expectError(error.Failed, look(a, &api, io, try std.fs.path.join(a, &.{ top, "empty" }), &why));

        const saved = try std.fs.path.join(a, &.{ top, "saved" });
        const gone: Added = .{ .address = try std.fs.path.join(a, &.{ top, "gone" }) };
        const all = try getAll(a, &api, io, &.{ x.added, gone, y.added }, saved);
        try testing.expect(all[0].problem == null and all[2].problem == null and all[1].problem != null);
        try testing.expectEqual(1, all[2].plugins.plugins.len);
        try testing.expectEqual(0, all[1].plugins.plugins.len);

        // Signed by another key since, so it's not read
        const other = install.keys.generate(io);
        try publish(io, in_signed, &other, "{\"plugins\":[],\"disabled\":[],\"pulled\":[]}");
        const forged = try getAll(a, &api, io, &.{x.added}, saved);
        try testing.expect(std.mem.find(u8, forged[0].problem.?, "isn't signed") != null);
        try testing.expectEqual(1, forged[0].plugins.plugins.len);
    }
};

test {
    _ = tests;
}
