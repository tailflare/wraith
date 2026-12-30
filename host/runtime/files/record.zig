//! Records of file use: each file, who opened each handle, and recent activity.

const std = @import("std");
const os = @import("lib_os");
const Ring = @import("lib_memory").Ring;
const StringPool = @import("lib_memory").StringPool;
const usage = @import("lib_usage");
const wraith = @import("wraith");
const W = wraith.Wraith;
const skry = wraith.skry;
const sys = os.sys;
const F = sys.Win32.Foundation;
const N = sys.Win32.System.Native;
const Allocator = std.mem.Allocator;

/// How many things done are remembered.
pub const most = 4096;

/// A file, by its place in `files`.
pub const Index = enum(u32) { _ };

/// Whose each handle is, read and changed with no lock. Handles are small multiples of 4.
pub const Handles = struct {
    pages: [4096]os.atomic.Value(?*Page) = @splat(.init(null)),

    /// One more than an `Index`, or 0.
    const Page = [4096]os.atomic.Value(u32);

    fn entryOf(h: *Handles, handle: usize) ?*os.atomic.Value(u32) {
        const i = handle >> 2;
        if (i / 4096 >= h.pages.len) return null;
        return &(h.pages[i / 4096].load(.acquire) orelse return null)[i % 4096];
    }

    pub fn get(h: *Handles, handle: usize) ?Index {
        return of((h.entryOf(handle) orelse return null).load(.acquire));
    }

    /// Out of the table.
    pub fn take(h: *Handles, handle: usize) ?Index {
        return of((h.entryOf(handle) orelse return null).swap(0, .acq_rel));
    }

    /// One `take` gave.
    pub fn putBack(h: *Handles, handle: usize, file: Index) void {
        h.entryOf(handle).?.store(@backingInt(file) + 1, .release);
    }

    fn of(entry: u32) ?Index {
        return if (entry == 0) null else @fromBackingInt(entry - 1);
    }

    /// Returns the previous owner, if its close was missed. Only one caller at a time.
    fn put(h: *Handles, a: Allocator, handle: usize, file: Index) error{ OutOfMemory, OutOfReach }!?Index {
        const i = handle >> 2;
        if (i / 4096 >= h.pages.len) return error.OutOfReach;
        const page = &h.pages[i / 4096];
        if (page.load(.acquire) == null) {
            const new = try a.create(Page);
            new.* = @splat(.init(0));
            page.store(new, .release);
        }
        return of(h.entryOf(handle).?.swap(@backingInt(file) + 1, .acq_rel));
    }

    fn deinit(h: *Handles, a: Allocator) void {
        for (&h.pages) |*page| if (page.load(.acquire)) |p| a.destroy(p);
    }
};

const File = struct {
    is_folder: bool = false,
    opens: u32 = 0,
    fails: u32 = 0,
    checks: u32 = 0,
    handles: u32 = 0,
    reads: u64 = 0,
    bytes_read: u64 = 0,
    writes: u64 = 0,
    bytes_written: u64 = 0,
    maps: u32 = 0,
    last: u64 = 0,
    missing: bool = false,
    replaced: skry.String = .empty,
    by_game: bool = false,
    by_plugins: []const skry.String = &.{},
};

const Done = struct {
    number: u64,
    at: u64,
    thread: u32,

    /// Null for the game.
    plugin: ?skry.String,

    count: u32 = 1,
    what: What,
};

/// Whether an NTSTATUS means the file, folder, disk or share doesn't exist.
fn isMissing(status: u32) bool {
    return switch (status) {
        0xC000000F, 0xC0000034, 0xC000003A, 0xC000003B, 0xC00000BE, 0xC00000CC => true,
        else => false,
    };
}

const What = struct {
    kind: W.FileUse,
    file: Index,
    bytes: u64 = 0,
    offset: i64 = -1,
    status: u32 = 0,

    /// Who replaced it, for the kinds that can be.
    replaced: skry.String = .empty,
};

/// Case ignored, as Windows does.
const Paths = struct {
    pub fn hash(_: Paths, path: []const u8) u32 {
        var h: std.hash.Wyhash = .init(0);
        for (path) |c| h.update(&.{std.ascii.toLower(c)});
        return @truncate(h.final());
    }

    pub fn eql(_: Paths, a: []const u8, b: []const u8, _: usize) bool {
        return std.ascii.eqlIgnoreCase(a, b);
    }
};

/// Called on the game's threads, whose stacks can be small, so use little of it.
pub const Record = struct {
    a: Allocator,
    handles: Handles = .{},

    /// What names that start from a disk are called, like `\Device\HarddiskVolume3`, and its letter.
    disks: std.ArrayList(Disk) = .empty,

    /// For the rest.
    lock: os.sync.Mutex = .{},

    files: std.array_hash_map.Custom([]const u8, File, Paths, true) = .empty,

    /// Every plugin that used a file, and an empty one for Wraith.
    plugins: StringPool,

    /// File paths, owners and drive names.
    paths: std.heap.ArenaAllocator,
    done: Ring(Done),

    /// The path being worked out, Windows' name for it, and what Windows says of one.
    path: std.ArrayList(u8) = .empty,
    name: std.ArrayList(u8) = .empty,
    said: std.ArrayList(usize) = .empty,

    const Disk = struct { name: []const u8, letter: u8 };

    pub fn init(a: Allocator) error{OutOfMemory}!Record {
        var r: Record = .{ .a = a, .plugins = .init(a), .paths = .init(a), .done = try .init(a, most) };
        errdefer r.deinit();
        const Files = sys.Win32.Storage.FileSystem;
        const there = Files.GetLogicalDrives();
        for (0..26) |i| {
            if ((there >> @intCast(i)) & 1 == 0) continue;
            const letter = 'A' + @as(u8, @intCast(i));
            var target: [1024]u16 = undefined;
            const n = Files.QueryDosDeviceW(&[_:0]u16{ letter, ':' }, @ptrCast(&target), target.len);
            if (n == 0) continue;
            const name = try std.unicode.wtf16LeToWtf8Alloc(r.paths.allocator(), std.mem.sliceTo(target[0..n], 0));
            try r.disks.append(a, .{ .name = name, .letter = letter });
        }
        return r;
    }

    pub fn deinit(r: *Record) void {
        r.handles.deinit(r.a);
        r.disks.deinit(r.a);
        r.files.deinit(r.a);
        r.plugins.deinit();
        r.paths.deinit();
        r.path.deinit(r.a);
        r.name.deinit(r.a);
        r.said.deinit(r.a);
        r.done.deinit(r.a);
    }

    // File operations. Skipped if out of memory

    /// Locks for recording. Gives up if the debugger has stopped the thread holding it, so that use isn't recorded.
    fn begin(r: *Record) bool {
        if (usage.timing.whose() != null) return r.enter();
        r.lock.lock();
        return true;
    }

    /// The whole path the game gives, in `r.a`. Null if it isn't a file's.
    pub fn whole(r: *Record, named: *const N.OBJECT_ATTRIBUTES) ?[]const u8 {
        if (!r.begin()) return null;
        defer r.lock.unlock();
        if (!(r.pathIn(named) catch return null)) return null;
        return r.a.dupe(u8, r.path.items) catch null;
    }

    /// `id`, for as long as this lasts.
    pub fn keep(r: *Record, id: []const u8) error{OutOfMemory}!skry.String {
        r.lock.lock();
        defer r.lock.unlock();
        return r.pluginOf(id);
    }

    /// `handle` is null if it couldn't be. `replaced` is from `keep`.
    pub fn opened(r: *Record, named: *const N.OBJECT_ATTRIBUTES, options: u32, status: u32, handle: ?usize, replaced: skry.String) void {
        if (!r.begin()) return;
        defer r.lock.unlock();
        const i = (r.fileOf(named, options, handle) catch return) orelse return;
        const f = r.at(i);
        // FILE_DIRECTORY_FILE
        if (options & 1 != 0) f.is_folder = true;
        if (replaced.slice().len > 0) f.replaced = replaced;
        if (handle) |h| {
            f.opens += 1;
            f.missing = false;
            r.hold(i, h);
            r.note(.{ .kind = .open, .file = i, .replaced = replaced });
        } else {
            f.fails += 1;
            f.missing = isMissing(status);
            r.note(.{ .kind = .fail, .file = i, .status = status, .replaced = replaced });
        }
    }

    pub fn checked(r: *Record, named: *const N.OBJECT_ATTRIBUTES, status: u32, replaced: skry.String) void {
        if (!r.begin()) return;
        defer r.lock.unlock();
        const i = (r.fileOf(named, 0, null) catch return) orelse return;
        const f = r.at(i);
        f.checks += 1;
        if (replaced.slice().len > 0) f.replaced = replaced;
        f.missing = isMissing(status);
        r.note(.{ .kind = .check, .file = i, .status = status, .replaced = replaced });
    }

    pub fn moved(r: *Record, i: Index, kind: W.FileUse, bytes: u64, offset: i64) void {
        if (!r.begin()) return;
        defer r.lock.unlock();
        const f = r.at(i);
        if (kind == .read) {
            f.reads += 1;
            f.bytes_read += bytes;
        } else {
            f.writes += 1;
            f.bytes_written += bytes;
        }
        r.note(.{ .kind = kind, .file = i, .bytes = bytes, .offset = offset });
    }

    pub fn mapped(r: *Record, i: Index) void {
        if (!r.begin()) return;
        defer r.lock.unlock();
        r.at(i).maps += 1;
        r.note(.{ .kind = .map, .file = i });
    }

    pub fn duplicated(r: *Record, i: Index, handle: usize) void {
        if (!r.begin()) return;
        defer r.lock.unlock();
        r.hold(i, handle);
    }

    /// One already removed from `handles`.
    pub fn closed(r: *Record, i: Index) void {
        if (!r.begin()) return;
        defer r.lock.unlock();
        r.at(i).handles -|= 1;
        r.note(.{ .kind = .close, .file = i });
    }

    fn at(r: *Record, i: Index) *File {
        return &r.files.values()[@backingInt(i)];
    }

    fn hold(r: *Record, i: Index, handle: usize) void {
        const was = r.handles.put(r.a, handle, i) catch return;
        if (was) |x| r.at(x).handles -|= 1;
        r.at(i).handles += 1;
    }

    fn note(r: *Record, what: What) void {
        const now = os.time.nanos();
        const thread = os.thread.currentId();
        const plugin: ?skry.String = if (usage.timing.whose()) |id| r.pluginOf(id) catch return else null;
        const f = r.at(what.file);
        f.last = now;
        if (plugin) |x| r.usedBy(f, x) catch return else f.by_game = true;
        if (r.done.newest(0)) |last| {
            if (last.what.kind == what.kind and last.what.file == what.file and last.thread == thread and isSame(last.plugin, plugin) and last.what.status == what.status and isSame(last.what.replaced, what.replaced)) {
                last.count += 1;
                last.what.bytes += what.bytes;
                return;
            }
        }
        r.done.add(.{ .number = r.done.count, .at = now, .thread = thread, .plugin = plugin, .what = what });
    }

    /// The one there is for `id`.
    fn pluginOf(r: *Record, id: []const u8) error{OutOfMemory}!skry.String {
        return .from(try r.plugins.intern(id));
    }

    fn usedBy(r: *Record, f: *File, plugin: skry.String) error{OutOfMemory}!void {
        for (f.by_plugins) |x| if (isSame(x, plugin)) return;
        // The one before stays, as `list` gives it out
        f.by_plugins = try std.mem.concat(r.paths.allocator(), skry.String, &.{ f.by_plugins, &.{plugin} });
    }

    fn isSame(a: ?skry.String, b: ?skry.String) bool {
        const x = a orelse return b == null;
        return std.mem.eql(u8, x.slice(), (b orelse return false).slice());
    }

    // What they're called. Each path's in `path`

    /// Null if it isn't a file or folder, like a pipe.
    fn fileOf(r: *Record, named: *const N.OBJECT_ATTRIBUTES, options: u32, handle: ?usize) error{OutOfMemory}!?Index {
        // FILE_OPEN_BY_FILE_ID, where the name is a number
        const found_path = if (options & 0x2000 != 0) try r.pathOf(handle orelse return null) else try r.pathIn(named);
        if (!found_path) return null;
        const path = r.path.items;
        try r.files.ensureUnusedCapacity(r.a, 1);
        if (r.files.getIndex(path)) |i| return @fromBackingInt(@intCast(i));
        r.files.putAssumeCapacityNoClobber(try r.paths.allocator().dupe(u8, path), .{});
        return @fromBackingInt(@intCast(r.files.count() - 1));
    }

    fn pathIn(r: *Record, named: *const N.OBJECT_ATTRIBUTES) error{OutOfMemory}!bool {
        const name = textOf(named.ObjectName orelse return false);
        const root: usize = @bitCast(@backingInt(named.RootDirectory));
        if (root == 0) return r.fromWindows(name);
        // Its path is known, or it was opened before the hooks, as the current folder can be
        if (r.handles.get(root)) |i| {
            r.path.clearRetainingCapacity();
            try r.path.appendSlice(r.a, r.files.keys()[@backingInt(i)]);
        } else if (!try r.pathOf(root)) return false;
        if (name.len > 0 and r.path.items[r.path.items.len - 1] != '\\') try r.path.append(r.a, '\\');
        try appendText(&r.path, r.a, name);
        r.trim();
        return true;
    }

    /// The path of an open handle, from Windows.
    fn pathOf(r: *Record, handle: usize) error{OutOfMemory}!bool {
        try r.said.ensureTotalCapacity(r.a, 128);
        while (true) {
            const room = r.said.allocatedSlice();
            const len = room.len * @sizeOf(usize);
            var need: u32 = 0;
            const status = N.NtQueryObject(@fromBackingInt(@bitCast(handle)), .ObjectNameInformation, room.ptr, @intCast(len), &need);
            if (@backingInt(status) >= 0) break;
            if (need <= len) return false;
            try r.said.ensureTotalCapacity(r.a, need / @sizeOf(usize) + 1);
        }
        return r.fromWindows(textOf(@ptrCast(r.said.allocatedSlice().ptr)));
    }

    /// Converts an NT path like `\??\C:\a` or `\Device\HarddiskVolume3\a` to `C:\a`. False if it isn't a file.
    fn fromWindows(r: *Record, name: []align(1) const u16) error{OutOfMemory}!bool {
        r.name.clearRetainingCapacity();
        try appendText(&r.name, r.a, name);
        const n = r.name.items;
        for ([_][]const u8{ "\\??\\UNC\\", "\\DosDevices\\UNC\\", "\\Device\\Mup\\" }) |before| {
            if (std.ascii.startsWithIgnoreCase(n, before)) return r.say("\\\\", n[before.len..]);
        }
        for ([_][]const u8{ "\\??\\", "\\DosDevices\\" }) |before| if (std.ascii.startsWithIgnoreCase(n, before)) {
            const rest = n[before.len..];
            const is_file = (rest.len >= 3 and rest[1] == ':' and rest[2] == '\\') or std.ascii.startsWithIgnoreCase(rest, "Volume{");
            return is_file and try r.say("", rest);
        };
        for (r.disks.items) |d| {
            if (std.ascii.startsWithIgnoreCase(n, d.name) and n.len > d.name.len and n[d.name.len] == '\\') return r.say(&.{ d.letter, ':' }, n[d.name.len..]);
        }
        // A disk with no letter
        for ([_][]const u8{ "\\Device\\Harddisk", "\\SystemRoot\\" }) |before| if (std.ascii.startsWithIgnoreCase(n, before)) return r.say("", n);
        return false;
    }

    fn say(r: *Record, before: []const u8, rest: []const u8) error{OutOfMemory}!bool {
        r.path.clearRetainingCapacity();
        try r.path.appendSlice(r.a, before);
        try r.path.appendSlice(r.a, rest);
        r.trim();
        return true;
    }

    /// Removes a trailing `\`, except for a drive's root.
    fn trim(r: *Record) void {
        const p = r.path.items;
        if (p.len > 3 and p[p.len - 1] == '\\') r.path.items.len -= 1;
    }

    // Any thread

    /// Its paths are valid until the hooks are removed.
    pub fn list(r: *Record, a: Allocator) error{OutOfMemory}![]W.GameFile {
        if (!r.enter()) return &.{};
        defer r.lock.unlock();
        const out = try a.alloc(W.GameFile, r.files.count());
        for (out, r.files.keys(), r.files.values()) |*to, path, f| to.* = .{
            .path = .from(path),
            .isFolder = f.is_folder,
            .byGame = f.by_game,
            .byPlugins = .from(f.by_plugins),
            .opens = f.opens,
            .fails = f.fails,
            .checks = f.checks,
            .handles = f.handles,
            .reads = f.reads,
            .bytesRead = f.bytes_read,
            .writes = f.writes,
            .bytesWritten = f.bytes_written,
            .maps = f.maps,
            .lastUsed = seconds(f.last),
            .isMissing = f.missing,
            .replacedBy = f.replaced,
        };
        return out;
    }

    /// The same.
    pub fn activity(r: *Record, a: Allocator) error{OutOfMemory}![]W.FileActivity {
        if (!r.enter()) return &.{};
        defer r.lock.unlock();
        const first = r.done.first();
        const out = try a.alloc(W.FileActivity, r.done.len());
        for (out, 0..) |*to, i| {
            const d = r.done.at(first + i).?;
            to.* = .{
                .number = d.number,
                .time = seconds(d.at),
                .kind = d.what.kind,
                .path = .from(r.files.keys()[@backingInt(d.what.file)]),
                .thread = d.thread,
                .byGame = d.plugin == null,
                .plugin = d.plugin orelse .from(""),
                .count = d.count,
                .bytes = d.what.bytes,
                .offset = d.what.offset,
                .status = d.what.status,
                .isMissing = isMissing(d.what.status),
                .replacedBy = d.what.replaced,
            };
        }
        return out;
    }

    /// False if it can't be had soon, as a thread the debugger's stopped can be holding it.
    fn enter(r: *Record) bool {
        for (0..100) |_| {
            if (r.lock.tryLock()) return true;
            os.thread.sleepMs(1);
        }
        return false;
    }
};

fn seconds(ns: u64) f64 {
    return @as(f64, @floatFromInt(ns)) / std.time.ns_per_s;
}

fn textOf(s: *align(1) const F.UNICODE_STRING) []align(1) const u16 {
    return @as([*]align(1) const u16, @ptrCast(s.Buffer orelse return &.{}))[0 .. s.Length / 2];
}

fn appendText(out: *std.ArrayList(u8), a: Allocator, text: []align(1) const u16) error{OutOfMemory}!void {
    // Three bytes is the most one takes
    try out.ensureUnusedCapacity(a, text.len * 3);
    var i: usize = 0;
    while (i < text.len) : (i += 1) {
        var code: u21 = text[i];
        if (i + 1 < text.len and std.unicode.utf16IsHighSurrogate(text[i]) and std.unicode.utf16IsLowSurrogate(text[i + 1])) {
            code = std.unicode.utf16DecodeSurrogatePair(&.{ text[i], text[i + 1] }) catch unreachable;
            i += 1;
        }
        var bytes: [4]u8 = undefined;
        out.appendSliceAssumeCapacity(bytes[0 .. std.unicode.wtf8Encode(code, &bytes) catch unreachable]);
    }
}

const tests = struct {
    const testing = std.testing;

    test "files are called what the player would call them" {
        var r: Record = try .init(testing.allocator);
        defer r.deinit();
        const system = for (r.disks.items) |d| {
            if (d.letter == 'C') break d.name;
        } else return error.SkipZigTest;
        var buffer: [300]u8 = undefined;
        for ([_]struct { []const u8, ?[]const u8 }{
            .{ "\\??\\C:\\Example\\\u{e9}\\a.pak", "C:\\Example\\\u{e9}\\a.pak" },
            .{ "\\??\\C:\\", "C:\\" },
            .{ "\\??\\C:\\Example\\", "C:\\Example" },
            .{ "\\??\\UNC\\example\\shared\\a", "\\\\example\\shared\\a" },
            .{ try std.fmt.bufPrint(&buffer, "{s}\\Windows", .{system}), "C:\\Windows" },
            .{ "\\??\\C:", null },
            .{ "\\??\\pipe\\example", null },
            .{ "\\Device\\Afd\\Endpoint", null },
        }) |x| {
            const name = try std.unicode.wtf8ToWtf16LeAlloc(testing.allocator, x[0]);
            defer testing.allocator.free(name);
            try testing.expectEqual(x[1] != null, try r.fromWindows(name));
            if (x[1]) |want| try testing.expectEqualStrings(want, r.path.items);
        }
    }
};

test {
    _ = tests;
}
