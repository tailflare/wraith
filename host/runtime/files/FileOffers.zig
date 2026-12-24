//! What plugins give the game in place of its files.

const std = @import("std");
const os = @import("lib_os");
const usage = @import("lib_usage");
const wraith = @import("wraith");
const rt = @import("skry_rt_zig");
const PluginAssets = @import("../assets/PluginAssets.zig");
const Tasks = @import("../Tasks.zig");
const Things = @import("../Things.zig");
const Bytes = @import("Bytes.zig");
const Files = @import("Files.zig");
const paths = @import("paths.zig");
const W = wraith.Wraith;
const Skry = wraith.Skry;
const skry = wraith.skry;

const Allocator = std.mem.Allocator;
const gpa = usage.heap.named("game files");
const cwd = std.Io.Dir.cwd;
const FileSystem = os.sys.Win32.Storage.FileSystem;

const FileOffers = @This();

pub const Answer = @typeInfo(@TypeOf(W.GameFiles.intercept)).@"fn".param_types[2].?;

lock: os.sync.Mutex = .{},

/// The newest last.
all: std.ArrayList(*Offer) = .empty,

/// So there's nothing to lock without any.
count: os.atomic.Value(u32) = .init(0),

/// Whether what ended games left in the cache is gone.
swept: os.atomic.Value(bool) = .init(false),

var numbers: os.atomic.Value(u32) = .init(0);
var parts: os.atomic.Value(u32) = .init(0);

pub fn deinit(o: *FileOffers) void {
    o.all.deinit(gpa);
}

pub const Offer = struct {
    thing: Things.Thing,
    of: *FileOffers,
    files: *Files,

    /// Has `what` and `with`'s path.
    arena: std.heap.ArenaAllocator,

    /// Its plugin's id, which lasts as long as the record.
    by: skry.String,

    /// Its folder in the cache is called this.
    number: u32,

    what: union(enum) {
        path: []const u8,
        filter: struct { folder: []const u8, types: []const skry.String },
    },
    with: union(enum) {
        missing,
        path: []const u8,
        data: Things.Callback(W.ByteReader),
        ask: Things.Callback(Answer),

        /// On the game's own thread.
        ask_here: Things.Callback(Answer),

        /// What replaces its assets, by their paths from the filter's folder. Holds a reference.
        assets: struct { source: *PluginAssets.Source, says_used: bool },
    },

    /// The file `data` is in, once `state` isn't `pending`. Null if it couldn't be.
    made: ?[]const u8 = null,

    /// A futex.
    state: os.atomic.Value(u32) = .init(pending),

    /// Whether it has a folder in the cache.
    wrote: os.atomic.Value(bool) = .init(false),

    /// Whether the log says why it can't be used, which could be for every file.
    said: os.atomic.Value(bool) = .init(false),

    const pending = 0;
    const ready = 1;

    pub fn drop(x: *Offer) void {
        x.thing.drop();
    }

    fn free(x: *Offer) void {
        if (x.with == .assets) x.with.assets.source.thing.unref();
        x.arena.deinit();
        gpa.destroy(x);
    }

    fn end(t: *Things.Thing) void {
        const x = t.as(Offer);
        x.of.remove(x);
        switch (x.with) {
            inline .data, .ask, .ask_here => |*c| c.end(),
            else => {},
        }
    }

    fn destroy(t: *Things.Thing) void {
        const x = t.as(Offer);
        // One the game has open stays, till a later game's swept
        if (x.wrote.load(.acquire)) if (x.folder(x.arena.allocator())) |at| cwd().deleteTree(Bytes.ioOf(t.things), at) catch {} else |_| {};
        x.free();
    }

    fn filtered(x: *Offer, in: []const u8, types: []const skry.String) !@FieldType(Offer, "what") {
        const a = x.arena.allocator();
        const copies = try a.dupe(skry.String, types);
        for (copies) |*t| t.* = .from(try a.dupe(u8, t.slice()));
        return .{ .filter = .{ .folder = if (in.len > 0) try x.files.resolved(a, .game, in) else "", .types = copies } };
    }

    fn fits(x: *const Offer, path: []const u8) bool {
        return switch (x.what) {
            .path => |p| paths.isSame(p, path),
            .filter => |f| paths.fits(path, f.folder, f.types),
        };
    }

    fn sayOnce(x: *Offer, comptime fmt: []const u8, args: anytype) void {
        if (!x.said.swap(true, .monotonic)) x.thing.things.say(fmt, args);
    }

    // On the game's thread, with its plugin's things held

    const Made = union(enum) {
        missing,

        /// `gpa`'s.
        path: []const u8,
    };

    /// Null if it's left to another. `by` is set if it's not its own plugin's.
    fn answer(x: *Offer, path: []const u8, how: How, by_plugin: *skry.String) error{OutOfMemory}!?Made {
        const writes = how == .writes;
        const tasks = x.thing.things.tasks;
        switch (x.with) {
            .missing => return .missing,
            .path => |p| return .{ .path = try gpa.dupe(u8, p) },
            .data => {
                if (writes) {
                    x.sayOnce("can't replace {s}, as the game writes it. Give another file's path instead", .{path});
                    return null;
                }
                if (x.state.load(.acquire) == pending and os.thread.isInLoader()) {
                    x.sayOnce("can't replace {s} yet, as the game loads it as a DLL starts", .{path});
                    return null;
                }
                while (x.state.load(.acquire) == pending) tasks.fibers.futexWait(&x.state.raw, pending, false, null) catch unreachable;
                return .{ .path = try gpa.dupe(u8, x.made orelse return null) };
            },
            .ask => {
                if (os.thread.isInLoader()) {
                    x.sayOnce("isn't asked about {s}, as the game's loading a DLL. interceptUnsafe is", .{path});
                    return null;
                }
                var q: Asking = .{ .offer = x, .path = path, .writes = writes };
                return if (tasks.serveNow(&q, Asking.serve)) q.made else null;
            },
            .ask_here => |*by| {
                if (!by.enter()) return null;
                defer by.leave();
                var q: Asking = .{ .offer = x, .path = path, .writes = writes };
                tasks.runInGame(&q, Asking.here);
                q.writeHere();
                return q.made;
            },
            .assets => |s| return if (writes) null else x.answerAsset(s.source, s.says_used, path, how == .checks, by_plugin),
        }
    }

    fn answerAsset(x: *Offer, source: *PluginAssets.Source, says_used: bool, path: []const u8, only_checks: bool, by: *skry.String) error{OutOfMemory}!?Made {
        const in = std.mem.trimEnd(u8, x.what.filter.folder, "/\\");
        const text = try gpa.dupe(u8, path[in.len + 1 ..]);
        defer gpa.free(text);
        std.mem.replaceScalar(u8, text, '\\', '/');
        const id: W.AssetId = .{ .kind = .path, .scope = .empty, .text = .from(text), .value = 0 };
        const known = try source.assets.idsWith(gpa, source.source, &id);
        defer if (known) |ids| gpa.free(ids);
        const given = source.replacement(known orelse &.{id}) orelse {
            source.assets.openedFile(source.source, text, only_checks, .loaded, "", !says_used);
            return null;
        };
        const was = x.asPlugin();
        defer usage.timing.set(was);
        const things = x.thing.things;
        const made: Made = made: {
            const blob = given.data.get() orelse {
                if (!isThere(path)) {
                    things.say("can't hide {s}, as the game has it in an archive too", .{text});
                    return null;
                }
                break :made .missing;
            };
            defer Bytes.dropBlob(blob);
            break :made .{ .path = x.write(std.Io.Threaded.global_single_threaded.io(), gpa, blob, path) catch |err| {
                things.say("can't replace {s}: {s}", .{ text, rt.explanation(things.tasks.runtime, err) });
                return null;
            } };
        };
        by.* = given.plugin;
        source.assets.openedFile(source.source, text, only_checks, if (made == .missing) .missing else .loaded, given.plugin.slice(), !says_used);
        return made;
    }

    fn isThere(path: []const u8) bool {
        const name = std.unicode.wtf8ToWtf16LeAllocZ(gpa, path) catch return true;
        defer gpa.free(name);
        return FileSystem.GetFileAttributesW(name) != FileSystem.INVALID_FILE_ATTRIBUTES;
    }

    /// What it opens is the plugin's, or it'd be asked about that too. Returns what to set back.
    fn asPlugin(x: *const Offer) *usage.timing.Node {
        const timing = usage.timing;
        const was = timing.here();
        timing.set(x.thing.things.tasks.time.in(&timing.background) orelse &timing.background);
        return was;
    }

    // In its plugin's tasks

    /// Writes `data` ahead of time. Holds a reference.
    fn prepare(x: *Offer) void {
        defer x.thing.unref();
        const things = x.thing.things;
        const by = &x.with.data;
        x.made = PluginAssets.within(things, by, []const u8, PluginAssets.errorOf, x, struct {
            fn work(o: *Offer) anyerror![]const u8 {
                const its = o.thing.things;
                try o.of.sweep(Bytes.ioOf(its), o.files);
                const blob = try Bytes.all(its, o.with.data.func);
                defer Bytes.dropBlob(blob);
                return o.write(Bytes.ioOf(its), o.arena.allocator(), blob, o.what.path);
            }
        }.work) catch |err| blk: {
            if (!by.isOver()) things.say("can't replace {s}: {s}", .{ x.what.path, rt.explanation(things.tasks.runtime, err) });
            break :blk null;
        };
        x.state.store(ready, .release);
        things.tasks.fibers.futexWake(&x.state.raw, std.math.maxInt(u32));
        // It's in the file now
        by.end();
    }

    fn folder(x: *const Offer, a: Allocator) ![]const u8 {
        return std.fmt.allocPrint(a, "{s}\\{d}\\{d}", .{ try cacheOf(a, x.files), std.os.windows.GetCurrentProcessId(), x.number });
    }

    /// Puts `blob` in a file named after what's in it, given as `a`'s path. The same again is there already.
    fn write(x: *Offer, io: std.Io, a: Allocator, blob: Skry.Blob, path: []const u8) ![]const u8 {
        var digest: [16]u8 = undefined;
        std.crypto.hash.Blake3.hash(blob.bytes.slice(), &digest, .{});
        var arena: std.heap.ArenaAllocator = .init(gpa);
        defer arena.deinit();
        const its = arena.allocator();
        const in = try x.folder(its);
        const full = try std.fmt.allocPrint(a, "{s}\\{x}{s}", .{ in, &digest, std.fs.path.extension(path) });
        errdefer a.free(full);
        if (cwd().access(io, full, .{})) return full else |_| {}
        x.wrote.store(true, .release);
        try cwd().createDirPath(io, in);
        // Another thread can be writing the same
        const part = try std.fmt.allocPrint(its, "{s}\\{d}.part", .{ in, parts.fetchAdd(1, .monotonic) });
        errdefer cwd().deleteFile(io, part) catch {};
        try cwd().writeFile(io, .{ .sub_path = part, .data = blob.bytes.slice() });
        cwd().rename(part, cwd(), full, io) catch |err| {
            cwd().access(io, full, .{}) catch return err;
            cwd().deleteFile(io, part) catch {};
        };
        return full;
    }
};

/// A question for a plugin, which the game's thread waits for.
const Asking = struct {
    offer: *Offer,
    path: []const u8,
    writes: bool,
    made: ?Offer.Made = null,

    /// What's left to write to a file.
    blob: ?Skry.Blob = null,

    fn serve(q: *Asking) void {
        const x = q.offer;
        const things = x.thing.things;
        const by = &x.with.ask;
        q.made = PluginAssets.within(things, by, ?Offer.Made, PluginAssets.errorOf, q, struct {
            fn work(w: *Asking) anyerror!?Offer.Made {
                const io = Bytes.ioOf(w.offer.thing.things);
                try w.offer.of.sweep(io, w.offer.files);
                return w.from(io, w.offer.with.ask.func.call(.{w.request()}));
            }
        }.work) catch |err| blk: {
            if (!by.isOver()) q.say(err);
            break :blk null;
        };
    }

    /// On the game's thread, which can't wait for another even to write a file.
    fn here(q: *Asking) void {
        const was = q.offer.asPlugin();
        defer usage.timing.set(was);
        q.made = q.from(null, q.offer.with.ask_here.invoke(.{q.request()})) catch |err| return q.say(err);
    }

    /// After `here`, out of its task, whose stack is too small for std's file calls.
    fn writeHere(q: *Asking) void {
        const blob = q.blob orelse return;
        defer Bytes.dropBlob(blob);
        const was = q.offer.asPlugin();
        defer usage.timing.set(was);
        q.made = .{ .path = q.offer.write(std.Io.Threaded.global_single_threaded.io(), gpa, blob, q.path) catch |err| return q.say(err) };
    }

    fn request(q: *const Asking) W.FileRequest {
        return .{ .path = .from(q.path), .writes = q.writes };
    }

    fn say(q: *const Asking, err: anyerror) void {
        const things = q.offer.thing.things;
        things.say("can't replace {s}: {s}", .{ q.path, rt.explanation(things.tasks.runtime, err) });
    }

    /// Without `io`, what's to be written is left in `blob`.
    fn from(q: *Asking, io: ?std.Io, given: W.FileAnswer) !?Offer.Made {
        defer dropAnswer(given);
        const x = q.offer;
        return switch (given.get() orelse return null) {
            .nothing => null,
            .missing => .missing,
            .path => |p| .{ .path = try x.files.resolved(gpa, .game, p.slice()) },
            .data => |r| {
                const things = x.thing.things;
                if (q.writes) return rt.explain(things.tasks.runtime, error.Unsupported, "the game writes it, so it needs another file's path", .{});
                const blob = try Bytes.all(things, r);
                const to = io orelse {
                    q.blob = blob;
                    return null;
                };
                defer Bytes.dropBlob(blob);
                return .{ .path = try x.write(to, gpa, blob, q.path) };
            },
        };
    }
};

/// Where every game's are, each in a folder by its process.
fn cacheOf(a: Allocator, of: *const Files) ![]const u8 {
    const local = if (of.about) |about| about.get().local.slice() else "";
    // Not until it's joined
    if (local.len == 0) return rt.explain(of.tasks.runtime, error.Failed, "Wraith has no cache folder here", .{});
    return std.fs.path.join(a, &.{ local, "cache", "replaced" });
}

/// Deletes what games that have ended left in the cache, once.
fn sweep(o: *FileOffers, io: std.Io, of: *const Files) !void {
    if (o.swept.swap(true, .acq_rel)) return;
    var arena: std.heap.ArenaAllocator = .init(gpa);
    defer arena.deinit();
    const a = arena.allocator();
    var dir = cwd().openDir(io, try cacheOf(a, of), .{ .iterate = true }) catch return;
    defer dir.close(io);
    for (os.folder.entriesAlloc(a, dir) catch return) |e| {
        const pid = std.fmt.parseInt(u32, e.name, 10) catch continue;
        if (pid != std.os.windows.GetCurrentProcessId() and os.process.isGone(pid)) dir.deleteTree(io, e.name) catch {};
    }
}

pub fn dropAnswer(answer: W.FileAnswer) void {
    switch (answer.get() orelse return) {
        .data => |r| r.drop(),
        else => {},
    }
}

fn remove(o: *FileOffers, x: *Offer) void {
    o.lock.lock();
    defer o.lock.unlock();
    _ = o.all.orderedRemove(std.mem.findScalar(*Offer, o.all.items, x) orelse return);
    _ = o.count.fetchSub(1, .release);
}

/// Takes what's in `with`, even if it fails.
pub fn replace(o: *FileOffers, of: *Files, by: skry.String, path: []const u8, with: W.FileAnswer) !Skry.Owned {
    errdefer dropAnswer(with);
    const value = with.get() orelse .nothing;
    if (value == .nothing) return .none;
    const things = of.things.?;
    const x = try o.create(of, by);
    {
        errdefer x.free();
        const a = x.arena.allocator();
        x.what = .{ .path = try of.resolved(a, .game, path) };
        x.with = switch (value) {
            .nothing => unreachable,
            .missing => .missing,
            .path => |p| .{ .path = try of.resolved(a, .game, p.slice()) },
            .data => |r| .{ .data = .init(things, r) },
        };
    }
    try o.put(x);
    if (x.with == .data) {
        x.thing.ref();
        if (!things.tasks.serve(x, Offer.prepare)) {
            x.state.store(Offer.ready, .release);
            x.thing.unref();
        }
    }
    return .from(x);
}

/// Takes `answer`, even if it fails. `here` is on the game's own thread.
pub fn intercept(o: *FileOffers, of: *Files, by: skry.String, filter: W.FileFilter, answer: Answer, here: bool) !Skry.Owned {
    errdefer answer.drop();
    const x = try o.create(of, by);
    {
        errdefer x.free();
        x.what = try x.filtered(filter.folder.slice(), filter.types.slice());
        x.with = if (here) .{ .ask_here = .init(of.things.?, answer) } else .{ .ask = .init(of.things.?, answer) };
    }
    try o.put(x);
    return .from(x);
}

pub fn replaceAssets(o: *FileOffers, of: *Files, by: skry.String, source: *PluginAssets.Source, files: W.AssetFiles) !Skry.Owned {
    const x = try o.create(of, by);
    {
        errdefer x.free();
        x.what = try x.filtered(files.folder.slice(), files.types.slice());
        source.thing.ref();
        x.with = .{ .assets = .{ .source = source, .says_used = files.saysUsed } };
    }
    try o.put(x);
    return .from(x);
}

fn create(o: *FileOffers, of: *Files, by: skry.String) error{OutOfMemory}!*Offer {
    const x = try gpa.create(Offer);
    x.* = .{
        .thing = .{ .things = of.things.?, .end = Offer.end, .destroy = Offer.destroy },
        .of = o,
        .files = of,
        .arena = .init(gpa),
        .by = by,
        .number = numbers.fetchAdd(1, .monotonic),
        .what = undefined,
        .with = .missing,
    };
    return x;
}

/// Lists it. Frees it if it can't.
fn put(o: *FileOffers, x: *Offer) error{ OutOfMemory, Closing }!void {
    errdefer {
        switch (x.with) {
            inline .data, .ask, .ask_here => |*c| c.forget(),
            else => {},
        }
        x.free();
    }
    o.lock.lock();
    defer o.lock.unlock();
    try o.all.ensureUnusedCapacity(gpa, 1);
    try x.thing.things.add(&x.thing);
    o.all.appendAssumeCapacity(x);
    _ = o.count.fetchAdd(1, .release);
}

/// What the game's given.
pub const Given = struct {
    /// Held, so its file stays till it's open.
    offer: *Offer,

    /// The plugin's id.
    by: skry.String,

    /// `gpa`'s.
    path: ?[]const u8,

    pub fn done(g: Given) void {
        if (g.path) |p| gpa.free(p);
        release(g.offer);
    }
};

/// What the game does with a file.
pub const How = enum { checks, reads, writes };

/// Asks for a file, on the game's thread. Null for its own.
pub fn ask(o: *FileOffers, path: []const u8, how: How) ?Given {
    var fitting: std.ArrayList(*Offer) = .empty;
    defer {
        for (fitting.items) |x| release(x);
        fitting.deinit(gpa);
    }
    {
        o.lock.lock();
        defer o.lock.unlock();
        var i = o.all.items.len;
        while (i > 0) {
            i -= 1;
            const x = o.all.items[i];
            if (!x.fits(path)) continue;
            fitting.append(gpa, x) catch break;
            hold(x);
        }
    }
    for (fitting.items) |x| {
        var by = x.by;
        const made = (x.answer(path, how, &by) catch return null) orelse continue;
        hold(x);
        return .{ .offer = x, .by = by, .path = if (made == .path) made.path else null };
    }
    return null;
}

/// Its plugin's things last till `release`.
fn hold(x: *Offer) void {
    x.thing.things.begin();
    x.thing.ref();
}

fn release(x: *Offer) void {
    const things = x.thing.things;
    x.thing.unref();
    things.finish();
}
