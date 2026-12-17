//! Learned asset names, for games whose archives don't have them. Saved per game, appended as they're learned. Any thread.

const std = @import("std");
const os = @import("lib_os");
const Fibers = @import("host_fibers").Fibers;
const StringPool = @import("lib_memory").StringPool;
const W = @import("wraith").Wraith;
const atomic = os.atomic;

const Names = @This();

const log = std.log.scoped(.assets);

/// Saves after this long without changes.
const quiet_ns = 2 * std.time.ns_per_s;

a: std.mem.Allocator,
lock: os.sync.Mutex = .{},

/// By `keyOf` the asset.
all: std.hash_map.Auto(u64, Known) = .empty,

/// Names last as long as this does. Scopes repeat, so they're shared.
texts: std.heap.ArenaAllocator,
scopes: StringPool,

/// Lines that aren't saved.
pending: std.ArrayList(u8) = .empty,

/// Some have been forgotten that the file still has.
is_stale: bool = false,

/// There once they've somewhere to be saved.
saver: ?Saver = null,

pub const Known = struct {
    of: W.AssetId,

    /// A path or a name.
    name: W.AssetId,

    /// It's from an earlier run, and hasn't been learned in this one.
    is_saved: bool,
};

const Saver = struct {
    fibers: *Fibers,
    path: []const u8,

    /// Goes up with `pending`. Used as a futex.
    changes: atomic.Value(u32) = .init(0),
    saving: Fibers.Group = .{},
};

pub fn init(a: std.mem.Allocator) Names {
    return .{ .a = a, .texts = .init(a), .scopes = .init(a) };
}

/// After `close`, if it was opened.
pub fn deinit(n: *Names) void {
    n.all.deinit(n.a);
    n.texts.deinit();
    n.scopes.deinit();
    n.pending.deinit(n.a);
}

/// Reads the file at `path`, if it exists, and saves to it until `close`. Don't move it after this.
pub fn open(n: *Names, fibers: *Fibers, path: []const u8) error{OutOfMemory}!void {
    const copy = try n.a.dupe(u8, path);
    errdefer n.a.free(copy);
    const text = std.Io.Dir.cwd().readFileAlloc(fibers.io(), copy, n.a, .unlimited) catch |err| switch (err) {
        error.OutOfMemory => return error.OutOfMemory,
        error.FileNotFound => "",
        else => none: {
            log.warn("can't read {s}: {t}", .{ copy, err });
            break :none "";
        },
    };
    defer if (text.len > 0) n.a.free(text);
    n.lock.lock();
    defer n.lock.unlock();
    // A failed write can leave a partial last line, so start on a new one
    const whole = if (std.mem.lastIndexOfScalar(u8, text, '\n')) |at| at + 1 else 0;
    if (whole < text.len) try n.pending.insert(n.a, 0, '\n');
    var lines = std.mem.tokenizeScalar(u8, text[0..whole], '\n');
    while (lines.next()) |line| {
        const of, const name = parse(line) orelse continue;
        try n.put(of, name, true);
    }
    n.saver = .{ .fibers = fibers, .path = copy };
    errdefer n.saver = null;
    try n.saver.?.saving.start(fibers, n, keepSaved);
}

/// Call when nothing more will be learned. Saves the rest.
pub fn close(n: *Names) void {
    const s = if (n.saver) |*s| s else return;
    s.saving.cancel(s.fibers);
    n.save();
    n.a.free(s.path);
    n.saver = null;
}

/// The name of asset `of`, valid as long as this.
pub fn find(n: *Names, of: W.AssetId) ?Known {
    n.lock.lock();
    defer n.lock.unlock();
    return n.all.get(keyOf(of));
}

/// Saves its name. A path is never replaced by a plain name.
pub fn learn(n: *Names, of: W.AssetId, name: W.AssetId) error{OutOfMemory}!void {
    n.lock.lock();
    defer n.lock.unlock();
    if (n.all.getPtr(keyOf(of))) |known| {
        const is = known.name;
        if (is.kind == name.kind and std.mem.eql(u8, is.text.slice(), name.text.slice())) {
            known.is_saved = false;
            return;
        }
        if (is.kind == .path and name.kind != .path) return;
    }
    try n.put(of, name, false);
    const was = n.pending.items.len;
    errdefer n.pending.items.len = was;
    if (try write(n.a, &n.pending, of, name)) n.changed();
}

/// Forgets its name until it's learned again.
pub fn forget(n: *Names, of: W.AssetId) void {
    n.lock.lock();
    defer n.lock.unlock();
    if (!n.all.remove(keyOf(of))) return;
    n.is_stale = true;
    n.changed();
}

pub fn forgetAll(n: *Names) void {
    n.lock.lock();
    defer n.lock.unlock();
    n.all.clearRetainingCapacity();
    n.is_stale = true;
    n.changed();
}

/// Has it saved soon. Under the lock.
fn changed(n: *Names) void {
    const s = if (n.saver) |*s| s else return;
    _ = s.changes.fetchAdd(1, .release);
    s.fibers.futexWake(&s.changes.raw, 1);
}

/// Under the lock.
fn put(n: *Names, of: W.AssetId, name: W.AssetId, is_saved: bool) error{OutOfMemory}!void {
    const known: Known = .{ .of = try n.copyOf(of), .name = try n.copyOf(name), .is_saved = is_saved };
    try n.all.put(n.a, keyOf(of), known);
}

fn copyOf(n: *Names, id: W.AssetId) error{OutOfMemory}!W.AssetId {
    return .{ .kind = id.kind, .scope = .from(try n.scopes.intern(id.scope.slice())), .text = .from(try n.texts.allocator().dupe(u8, id.text.slice())), .value = id.value };
}

fn keyOf(id: W.AssetId) u64 {
    var h: std.hash.Wyhash = .init(0);
    hashId(&h, id);
    return h.final();
}

/// Hashes each text's length first, so different ones can't collide.
pub fn hashId(h: *std.hash.Wyhash, id: W.AssetId) void {
    for ([_][]const u8{ id.scope.slice(), id.text.slice() }) |text| {
        h.update(std.mem.asBytes(&text.len));
        h.update(text);
    }
    h.update(std.mem.asBytes(&id.value));
    h.update(std.mem.asBytes(&id.kind));
}

/// Writes the ids, then the name, separated by tabs. False if it can't be written that way.
fn write(a: std.mem.Allocator, out: *std.ArrayList(u8), of: W.AssetId, name: W.AssetId) error{OutOfMemory}!bool {
    for ([_]W.AssetId{ of, name }) |id| for ([_][]const u8{ id.scope.slice(), id.text.slice() }) |text| if (std.mem.indexOfAny(u8, text, "\t\r\n") != null) return false;
    for ([_]W.AssetId{ of, name }, "\t\n") |id, end| switch (id.kind) {
        .hash, .number => try out.print(a, "{t}\t{s}\t{X}{c}", .{ id.kind, id.scope.slice(), id.value, end }),
        else => try out.print(a, "{t}\t{s}\t{s}{c}", .{ id.kind, id.scope.slice(), id.text.slice(), end }),
    };
    return true;
}

fn parse(line: []const u8) ?struct { W.AssetId, W.AssetId } {
    var fields = std.mem.splitScalar(u8, line, '\t');
    var ids: [2]W.AssetId = undefined;
    for (&ids) |*id| {
        const kind = std.meta.stringToEnum(W.AssetIdKind, fields.next() orelse return null) orelse return null;
        const scope = fields.next() orelse return null;
        const is = fields.next() orelse return null;
        id.* = .{ .kind = kind, .scope = .from(scope), .text = .empty, .value = 0 };
        switch (kind) {
            .hash, .number => id.value = std.fmt.parseInt(u64, is, 16) catch return null,
            else => id.text = .from(is),
        }
    }
    if (ids[1].kind != .path and ids[1].kind != .name) return null;
    return .{ ids[0], ids[1] };
}

/// Its own task.
fn keepSaved(n: *Names) void {
    const s = &n.saver.?;
    var seen: u32 = 0;
    var saved: u32 = 0;
    while (true) {
        s.fibers.futexWait(&s.changes.raw, seen, true, if (seen == saved) null else quiet_ns) catch return;
        const now = s.changes.load(.acquire);
        // It can also wake for no reason, which saves early
        if (now == seen and now != saved) {
            n.save();
            saved = now;
        }
        seen = now;
    }
}

fn save(n: *Names) void {
    const s = &n.saver.?;
    var lines: std.ArrayList(u8) = .empty;
    defer lines.deinit(n.a);
    if (n.takeAll(&lines)) |is_all| {
        if (is_all) return replace(s.fibers.io(), n.a, s.path, lines.items) catch |err| {
            n.lock.lock();
            defer n.lock.unlock();
            n.is_stale = true;
            if (err != error.Canceled) log.warn("can't save {s}: {t}", .{ s.path, err });
        };
    } else |_| return log.warn("can't save {s}: out of memory", .{s.path});
    if (lines.items.len == 0) return;
    append(s.fibers.io(), s.path, lines.items) catch |err| {
        // With the next, or as it closes
        n.lock.lock();
        defer n.lock.unlock();
        lines.appendSlice(n.a, n.pending.items) catch {};
        std.mem.swap(std.ArrayList(u8), &lines, &n.pending);
        if (err != error.Canceled) log.warn("can't save {s}: {t}", .{ s.path, err });
    };
}

/// Takes what needs saving, and says whether that's everything, for a file with forgotten names in it.
fn takeAll(n: *Names, lines: *std.ArrayList(u8)) error{OutOfMemory}!bool {
    n.lock.lock();
    defer n.lock.unlock();
    if (!n.is_stale) {
        std.mem.swap(std.ArrayList(u8), lines, &n.pending);
        return false;
    }
    var it = n.all.valueIterator();
    while (it.next()) |known| _ = try write(n.a, lines, known.of, known.name);
    n.pending.clearRetainingCapacity();
    n.is_stale = false;
    return true;
}

/// Whole or not at all.
fn replace(io: std.Io, a: std.mem.Allocator, path: []const u8, lines: []const u8) !void {
    const cwd = std.Io.Dir.cwd();
    const new = try std.mem.concat(a, u8, &.{ path, ".new" });
    defer a.free(new);
    if (std.fs.path.dirname(path)) |dir| try cwd.createDirPath(io, dir);
    try cwd.writeFile(io, .{ .sub_path = new, .data = lines });
    try cwd.rename(new, cwd, path, io);
}

fn append(io: std.Io, path: []const u8, lines: []const u8) !void {
    const cwd = std.Io.Dir.cwd();
    if (std.fs.path.dirname(path)) |dir| try cwd.createDirPath(io, dir);
    // Read too, which asking how big it is needs
    const file = try cwd.createFile(io, path, .{ .truncate = false, .read = true });
    defer file.close(io);
    try file.writePositionalAll(io, lines, (try file.stat(io)).size);
}

const testing = std.testing;

fn hashOf(value: u64) W.AssetId {
    return .{ .kind = .hash, .scope = .from("chara"), .text = .empty, .value = value };
}

fn called(kind: W.AssetIdKind, text: []const u8) W.AssetId {
    return .{ .kind = kind, .scope = .empty, .text = .from(text), .value = 0 };
}

test "a name that's learned is there in the next run, and a path takes the place of one" {
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    const folder = try tmp.dir.realPathFileAlloc(testing.io, ".", testing.allocator);
    defer testing.allocator.free(folder);
    const path = try std.fs.path.join(testing.allocator, &.{ folder, "games", "example.names" });
    defer testing.allocator.free(path);
    var fibers: Fibers = undefined;
    try fibers.init(testing.allocator, .{ .workers = 2, .stack = 1 << 20 });
    defer fibers.deinit();
    {
        var n: Names = .init(testing.allocator);
        defer n.deinit();
        // One from before there was a file
        try n.learn(hashOf(0xAB), called(.name, "a"));
        try n.open(&fibers, path);
        defer n.close();
        try n.learn(hashOf(0xAB), called(.path, "model/a.tex"));
        try n.learn(hashOf(0xAB), called(.name, "a"));
        try n.learn(hashOf(0xAB), called(.path, "model/a.tex"));
        try n.learn(hashOf(1), called(.path, "not\ta line"));
        const known = n.find(hashOf(0xAB)).?;
        try testing.expectEqualStrings("model/a.tex", known.name.text.slice());
        try testing.expect(!known.is_saved);
    }
    const text = try std.Io.Dir.cwd().readFileAlloc(testing.io, path, testing.allocator, .unlimited);
    defer testing.allocator.free(text);
    try testing.expectEqualStrings("hash\tchara\tAB\tname\t\ta\nhash\tchara\tAB\tpath\t\tmodel/a.tex\n", text);

    // Cut short by the game ending, and then added to
    try append(testing.io, path, "nothing\nhash\tchara\tCD\tpath\t\tmodel/b");
    {
        var n: Names = .init(testing.allocator);
        defer n.deinit();
        try n.open(&fibers, path);
        defer n.close();
        const known = n.find(hashOf(0xAB)).?;
        try testing.expectEqualStrings("model/a.tex", known.name.text.slice());
        try testing.expect(known.is_saved);
        try testing.expectEqual(null, n.find(hashOf(0xCD)));
        try n.learn(hashOf(0xEF), called(.path, "model/c.tex"));
    }
    // Forgets one, then all except ones learned after
    for (0..3) |i| {
        var n: Names = .init(testing.allocator);
        defer n.deinit();
        try n.open(&fibers, path);
        defer n.close();
        try testing.expectEqual(i == 0, n.find(hashOf(0xAB)) != null);
        try testing.expectEqual(i < 2, n.find(hashOf(0xEF)) != null);
        switch (i) {
            0 => n.forget(hashOf(0xAB)),
            1 => {
                n.forgetAll();
                try n.learn(hashOf(2), called(.name, "d"));
            },
            else => try testing.expectEqualStrings("d", n.find(hashOf(2)).?.name.text.slice()),
        }
    }
}
