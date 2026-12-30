//! Making a repository: `wraith repo key`, and `wraith publish --repo` into a folder to share or put on any static site.

const std = @import("std");
const os = @import("lib_os");
const catalog = @import("shared_catalog");
const installing = @import("shared_install");
const lib_files = @import("lib_files");
const plugins = @import("shared_plugins");
const Sdk = @import("sdk.zig");

const keys = installing.keys;
const index_name = catalog.plugins_name;
const key_name = catalog.Repository.key_name;
const Value = std.json.Value;

/// Writes a new secret key to `path`. False if it can't, having said why.
pub fn makeKey(io: std.Io, out: *std.Io.Writer, wrong: *std.Io.Writer, path: []const u8) !bool {
    if (std.Io.Dir.cwd().access(io, path, .{})) |_| {
        try wrong.print("{s} is there already\n", .{path});
        return false;
    } else |_| {}
    const pair = keys.generate(io);
    lib_files.writeOne(io, path, &pair.secret) catch |err| {
        try wrong.print("can't write {s}: {t}\n", .{ path, err });
        return false;
    };
    try out.print("{s}\nNever share it or lose it. Who adds your repository only trusts what it signs.\n", .{path});
    return true;
}

/// A repository's folder, as plugins are put in it.
pub const Folder = struct {
    s: Sdk,
    path: []const u8,

    secret: ?[]const u8,

    /// Its index, with what this Wraith doesn't know left as it is.
    index: Value,

    /// Null if it can't be published to, having said why.
    pub fn open(s: Sdk, path: []const u8, key_path: ?[]const u8) !?Folder {
        const secret: ?[]const u8 = if (key_path) |p| std.mem.trim(u8, std.Io.Dir.cwd().readFileAlloc(s.io, p, s.a, .unlimited) catch |err| return none(s, "can't read {s}: {t}", .{ p, err }), " \t\r\n") else null;
        const signs: ?keys.Hex = if (secret) |x| keys.publicOf(x) catch return none(s, "{s} isn't a key. Make one with wraith repo key <file>", .{key_path.?}) else null;
        if (try readIn(s, path, key_name)) |had| {
            if (signs == null) return none(s, "{s} is signed. Give its key with --key <file>", .{path});
            if (!std.ascii.eqlIgnoreCase(std.mem.trim(u8, had, " \t\r\n"), &signs.?)) return none(s, "{s} is signed with another key, and who added it only trusts that one", .{path});
        }
        const index: Value = if (try readIn(s, path, index_name)) |text| std.json.parseFromSliceLeaky(Value, s.a, text, .{}) catch return none(s, "{s} in {s} can't be read", .{ index_name, path }) else blank: {
            var o: std.json.ObjectMap = .empty;
            for ([_][]const u8{ "plugins", "disabled", "pulled" }) |name| try o.put(s.a, name, .{ .array = .empty });
            break :blank .{ .object = o };
        };
        if (index != .object or index.object.get("plugins") == null or index.object.get("plugins").? != .array) return none(s, "{s} in {s} has no plugins", .{ index_name, path });
        return .{ .s = s, .path = path, .secret = secret, .index = index };
    }

    /// Whether it has `id` at `version`, as a release never changes.
    pub fn has(f: *const Folder, id: []const u8, version: []const u8) bool {
        const p = f.find(id) orelse return false;
        const releases = p.object.get("releases") orelse return false;
        if (releases == .array) for (releases.array.items) |r| if (std.mem.eql(u8, versionOf(r), version)) return true;
        return false;
    }

    fn find(f: *const Folder, id: []const u8) ?*Value {
        for (f.index.object.getPtr("plugins").?.array.items) |*p| if (p.* == .object) {
            const x = p.object.get("id") orelse continue;
            if (x == .string and std.mem.eql(u8, x.string, id)) return p;
        };
        return null;
    }

    /// Lists `p`, whose package is in the folder. False if it can't, having said why.
    pub fn add(f: *Folder, p: Sdk.Packed) !bool {
        const a = f.s.a;
        const manifest = try manifestOf(a, p.wrp) orelse {
            try f.s.wrong.print("{s}'s package has no " ++ plugins.Manifest.file_name ++ "\n", .{p.id});
            return false;
        };
        var release: std.json.ObjectMap = .empty;
        try release.put(a, "manifest", manifest);
        try release.put(a, "file", .{ .string = try std.fmt.allocPrint(a, "{s}-{s}.wrp", .{ p.id, p.version }) });
        try release.put(a, "size", .{ .integer = @intCast(p.wrp.len) });
        try release.put(a, "sha256", .{ .string = try a.dupe(u8, &plugins.Manifest.hashOf(p.wrp)) });
        try release.put(a, "date", .{ .string = try dateOf(a, @divFloor(os.time.unix(), 1000)) });

        const one = f.find(p.id) orelse new: {
            var o: std.json.ObjectMap = .empty;
            try o.put(a, "id", .{ .string = p.id });
            try o.put(a, "essential", .{ .bool = false });
            try o.put(a, "releases", .{ .array = .empty });
            const all = &f.index.object.getPtr("plugins").?.array;
            try all.append(a, .{ .object = o });
            break :new &all.items[all.items.len - 1];
        };
        const got = try one.object.getOrPut(a, "releases");
        if (!got.found_existing or got.value_ptr.* != .array) got.value_ptr.* = .{ .array = .empty };
        const releases = &got.value_ptr.array;
        // The newest first
        const at = for (releases.items, 0..) |r, i| {
            if (plugins.older(versionOf(r), p.version)) break i;
        } else releases.items.len;
        try releases.insert(a, at, .{ .object = release });
        return f.save();
    }

    fn save(f: *const Folder) !bool {
        const text = try std.json.Stringify.valueAlloc(f.s.a, f.index, .{ .whitespace = .indent_2 });
        if (!try f.write(index_name, text)) return false;
        const secret = f.secret orelse return true;
        return try f.write(index_name ++ ".sig", &(keys.sign(text, secret) catch unreachable)) and try f.write(key_name, &(keys.publicOf(secret) catch unreachable));
    }

    fn write(f: *const Folder, name: []const u8, data: []const u8) !bool {
        const path = try std.fs.path.join(f.s.a, &.{ f.path, name });
        lib_files.writeOne(f.s.io, path, data) catch |err| {
            try f.s.wrong.print("can't write {s}: {t}\n", .{ path, err });
            return false;
        };
        return true;
    }
};

fn none(s: Sdk, comptime format: []const u8, args: anytype) !?Folder {
    try s.wrong.print(format ++ "\n", args);
    return null;
}

fn versionOf(release: Value) []const u8 {
    var at = release;
    for ([_][]const u8{ "manifest", "plugin", "version" }) |name| at = if (at == .object) at.object.get(name) orelse return "" else return "";
    return if (at == .string) at.string else "";
}

fn manifestOf(a: std.mem.Allocator, wrp: []const u8) !?Value {
    for (lib_files.zip.read(a, wrp) catch |err| return if (err == error.OutOfMemory) error.OutOfMemory else null) |x| {
        if (std.mem.eql(u8, x.path, plugins.Manifest.file_name)) return std.json.parseFromSliceLeaky(Value, a, x.data, .{}) catch |err| if (err == error.OutOfMemory) error.OutOfMemory else null;
    }
    return null;
}

/// `name` in `folder`, if it's there.
fn readIn(s: Sdk, folder: []const u8, name: []const u8) !?[]const u8 {
    return std.Io.Dir.cwd().readFileAlloc(s.io, try std.fs.path.join(s.a, &.{ folder, name }), s.a, .unlimited) catch |err| if (err == error.FileNotFound) null else err;
}

/// Like `2026-12-18T05:53:40Z`.
fn dateOf(a: std.mem.Allocator, seconds: i64) ![]const u8 {
    const at: std.time.epoch.EpochSeconds = .{ .secs = @intCast(seconds) };
    const year = at.getEpochDay().calculateYearDay();
    const month = year.calculateMonthDay();
    const day = at.getDaySeconds();
    return std.fmt.allocPrint(a, "{d:0>4}-{d:0>2}-{d:0>2}T{d:0>2}:{d:0>2}:{d:0>2}Z", .{ year.year, month.month.numeric(), month.day_index + 1, day.getHoursIntoDay(), day.getMinutesIntoHour(), day.getSecondsIntoMinute() });
}

const tests = struct {
    const testing = std.testing;

    test "what's published is found where it's put, signed, and only with its key after" {
        var arena: std.heap.ArenaAllocator = .init(testing.allocator);
        defer arena.deinit();
        const a = arena.allocator();
        const io = testing.io;
        var tmp = testing.tmpDir(.{});
        defer tmp.cleanup();
        const top = try tmp.dir.realPathFileAlloc(io, ".", a);
        const api = try @import("shared_units").init(a);
        var out: std.Io.Writer.Allocating = .init(a);
        var wrong: std.Io.Writer.Allocating = .init(a);
        const s: Sdk = .{ .a = a, .io = io, .out = &out.writer, .wrong = &wrong.writer, .api = &api };
        const repository = try std.fs.path.join(a, &.{ top, "plugins" });
        const key = try std.fs.path.join(a, &.{ top, "secret.key" });
        try testing.expect(try makeKey(io, &out.writer, &wrong.writer, key));
        try testing.expect(!try makeKey(io, &out.writer, &wrong.writer, key));

        for ([_][]const u8{ "1.2.0", "1.10.0", "1.3.0" }) |version| {
            var f = (try Folder.open(s, repository, key)).?;
            try testing.expect(!f.has("tools", version));
            var why: []const u8 = "";
            const text = try std.fmt.allocPrint(a, "namespace Tools;\nconst plugin: Wraith.Plugin = {{ title: \"Tools\", version: \"{s}\" }};", .{version});
            const wrp = plugins.Package.pack(a, &api, &.{.{ .path = plugins.file_name, .data = text }}, &.{}, &why) catch |err| {
                std.debug.print("{s}\n", .{why});
                return err;
            };
            try testing.expect(try f.add(.{ .id = "tools", .version = version, .wrp = wrp }));
            try testing.expect(f.has("tools", version));
        }
        try testing.expectEqual(null, try Folder.open(s, repository, null));
        const other = try std.fs.path.join(a, &.{ top, "other.key" });
        try testing.expect(try makeKey(io, &out.writer, &wrong.writer, other));
        try testing.expectEqual(null, try Folder.open(s, repository, other));

        var why: installing.Why = .{ .a = a };
        const found = try catalog.Repository.look(a, &api, io, repository, &why);
        try testing.expect(found.added.key != null);
        const releases = found.plugins.plugins.slice()[0].releases.slice();
        for ([_][]const u8{ "1.10.0", "1.3.0", "1.2.0" }, releases) |version, *r| try testing.expectEqualStrings(version, r.manifest.plugin.version.slice());
        try testing.expectEqualStrings("tools-1.10.0.wrp", releases[0].file.slice());
    }

    test "dates are like the site's" {
        const text = try dateOf(testing.allocator, 1797573220);
        defer testing.allocator.free(text);
        try testing.expectEqualStrings("2026-12-18T05:53:40Z", text);
    }
};

test {
    _ = tests;
}
