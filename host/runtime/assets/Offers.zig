//! What plugins give the game in place of its assets.

const std = @import("std");
const os = @import("lib_os");
const images = @import("lib_images");
const copied = @import("lib_memory").copied;
const usage = @import("lib_usage");
const wraith = @import("wraith");
const rt = @import("skry_rt_zig");
const Bytes = @import("../files/Bytes.zig");
const paths = @import("../files/paths.zig");
const Images = @import("../graphics/Images.zig");
const Tasks = @import("../Tasks.zig");
const Things = @import("../Things.zig");
const Assets = @import("Assets.zig");
const PluginAssets = @import("PluginAssets.zig");
const W = wraith.Wraith;
const Skry = wraith.Skry;

const Allocator = std.mem.Allocator;
const gpa = usage.heap.named("assets");

const Offers = @This();

const Answer = @typeInfo(@TypeOf(W.Assets.intercept)).@"fn".param_types[2].?;

lock: os.sync.Mutex = .{},

/// The newest last.
all: std.ArrayList(*Offer) = .empty,

/// So there's nothing to lock without any.
count: os.atomic.Value(u32) = .init(0),

pub fn deinit(o: *Offers) void {
    o.all.deinit(gpa);
}

pub const Offer = struct {
    thing: Things.Thing,
    of: *Offers,

    /// Has `what` and `plugin`.
    arena: std.heap.ArenaAllocator,

    /// Its plugin's id, as that can be gone while the game's asking.
    plugin: []const u8 = "",

    what: union(enum) { id: W.AssetId, filter: W.AssetFilter },
    with: union(enum) {
        missing,
        data: Things.Callback(W.ByteReader),
        image: Things.Callback(W.Image),
        asset: u32,
        ask: Things.Callback(Answer),
    },

    /// Over `made`.
    lock: std.Io.Mutex = .init,

    /// What `with` came to, if it's always the same.
    made: ?Skry.Blob = null,

    fn create(o: *Offers, things: *Things, what: @FieldType(Offer, "what")) error{OutOfMemory}!*Offer {
        const x = try gpa.create(Offer);
        errdefer gpa.destroy(x);
        x.* = .{ .thing = .{ .things = things, .end = end, .destroy = destroy }, .of = o, .arena = .init(gpa), .what = undefined, .with = undefined };
        errdefer x.arena.deinit();
        const a = x.arena.allocator();
        x.plugin = try a.dupe(u8, things.id);
        x.what = switch (what) {
            .id => |id| .{ .id = try copied(a, id) },
            .filter => |f| .{ .filter = try copied(a, f) },
        };
        return x;
    }

    /// Lists it, once it has `with`. Frees it if it can't.
    fn put(x: *Offer) error{ OutOfMemory, Closing }!Skry.Owned {
        const o = x.of;
        errdefer {
            switch (x.with) {
                inline .data, .image, .ask => |*c| c.forget(),
                else => {},
            }
            x.arena.deinit();
            gpa.destroy(x);
        }
        o.lock.lock();
        defer o.lock.unlock();
        try o.all.ensureUnusedCapacity(gpa, 1);
        try x.thing.things.add(&x.thing);
        o.all.appendAssumeCapacity(x);
        _ = o.count.fetchAdd(1, .release);
        return .from(x);
    }

    pub fn drop(x: *Offer) void {
        x.thing.drop();
    }

    fn end(t: *Things.Thing) void {
        const x = t.as(Offer);
        x.of.remove(x);
        switch (x.with) {
            inline .data, .image, .ask => |*c| c.end(),
            else => {},
        }
    }

    fn destroy(t: *Things.Thing) void {
        const x = t.as(Offer);
        if (x.made) |blob| Bytes.dropBlob(blob);
        x.arena.deinit();
        gpa.destroy(x);
    }

    /// What it came to before, if that's always the same. Never waits.
    fn ready(x: *Offer, things: *Things) ?Skry.Blob {
        if (!x.lock.tryLock()) return null;
        defer x.lock.unlock(Bytes.ioOf(things));
        return things.tasks.runtime.share(x.made orelse return null);
    }

    fn fits(x: *const Offer, ids: []const W.AssetId) bool {
        switch (x.what) {
            .id => |*id| {
                for (ids) |*one| if (isSame(one, id)) return true;
                return false;
            },
            .filter => |*f| {
                const folder = f.folder.slice();
                const types = f.types.slice();
                if (folder.len == 0 and types.len == 0) return true;
                for (ids) |*id| if (id.kind == .path and paths.fits(id.text.slice(), folder, types)) return true;
                return false;
            },
        }
    }
};

pub fn isSame(a: *const W.AssetId, b: *const W.AssetId) bool {
    if (a.kind != b.kind or !std.mem.eql(u8, a.scope.slice(), b.scope.slice())) return false;
    return switch (a.kind) {
        .hash, .number => a.value == b.value,
        .path => paths.isSame(a.text.slice(), b.text.slice()),
        else => std.mem.eql(u8, a.text.slice(), b.text.slice()),
    };
}

fn remove(o: *Offers, x: *Offer) void {
    o.lock.lock();
    defer o.lock.unlock();
    _ = o.all.orderedRemove(std.mem.findScalar(*Offer, o.all.items, x) orelse return);
    _ = o.count.fetchSub(1, .release);
}

/// Takes what's in `with`, even if it fails.
pub fn replace(o: *Offers, things: *Things, id: W.AssetId, with: W.AssetAnswer) Skry.Owned {
    const value = with.get() orelse .nothing;
    if (value == .nothing) return .none;
    const x = Offer.create(o, things, .{ .id = id }) catch {
        dropAnswer(with);
        return .none;
    };
    x.with = switch (value) {
        .nothing => unreachable,
        .missing => .missing,
        .data => |r| .{ .data = .init(things, r) },
        .image => |i| .{ .image = .init(things, i) },
        .asset => |n| .{ .asset = n },
    };
    return x.put() catch {
        dropAnswer(with);
        return .none;
    };
}

/// Takes `answer`, even if it fails.
pub fn intercept(o: *Offers, things: *Things, filter: W.AssetFilter, answer: Answer) Skry.Owned {
    const x = Offer.create(o, things, .{ .filter = filter }) catch {
        answer.drop();
        return .none;
    };
    x.with = .{ .ask = .init(things, answer) };
    return x.put() catch {
        answer.drop();
        return .none;
    };
}

fn dropAnswer(answer: W.AssetAnswer) void {
    switch (answer.get() orelse return) {
        .data => |r| r.drop(),
        .image => |i| i.drop(),
        else => {},
    }
}

/// What the game's given, and by which plugin. The blob's the caller's.
pub const Given = struct {
    data: ?Skry.Blob,

    by: []const u8,
};

/// Asks for one of a source's, on the game's thread, with `things` of the source's plugin. `by` lasts as long as `assets`.
pub fn ask(o: *Offers, assets: *Assets, things: *Things, reader: ?*Assets.Reader, source: []const u8, ids: []const W.AssetId) ?Given {
    if (o.count.load(.acquire) == 0) return null;
    var fitting: std.ArrayList(*Offer) = .empty;
    defer {
        for (fitting.items) |x| x.thing.unref();
        fitting.deinit(gpa);
    }
    {
        o.lock.lock();
        defer o.lock.unlock();
        var i = o.all.items.len;
        while (i > 0) {
            i -= 1;
            const x = o.all.items[i];
            if (!x.fits(ids)) continue;
            fitting.append(gpa, x) catch break;
            x.thing.ref();
        }
    }
    if (fitting.items.len == 0) return null;
    if (fitting.items[0].with == .missing) return .{ .data = null, .by = assets.keep(fitting.items[0].plugin) };
    if (fitting.items[0].ready(things)) |data| return .{ .data = data, .by = assets.keep(fitting.items[0].plugin) };
    if (os.thread.isInLoader()) {
        things.say("{s} can't replace {s}, as the game loads it while a DLL starts", .{ fitting.items[0].plugin, textOf(ids) });
        return null;
    }
    var q: Asking = .{ .assets = assets, .things = things, .reader = reader, .source = source, .ids = ids, .offers = fitting.items };
    return if (things.tasks.serveNow(&q, Asking.run)) q.given else null;
}

/// What one's called, for the log.
fn textOf(ids: []const W.AssetId) []const u8 {
    for (ids) |*id| if (id.text.slice().len > 0) return id.text.slice();
    return "one with no name";
}

/// The game's thread waits for this, in a task of the source's plugin.
const Asking = struct {
    assets: *Assets,
    things: *Things,
    reader: ?*Assets.Reader,
    source: []const u8,
    ids: []const W.AssetId,
    offers: []const *Offer,
    given: ?Given = null,

    const Made = union(enum) { nothing, missing, data: Skry.Blob };

    fn run(q: *Asking) void {
        q.things.tasks.fibers.runBlocking(q, away);
    }

    fn away(q: *Asking) void {
        defer Tasks.letGo();
        for (q.offers) |x| {
            const made = q.from(x) catch |err| {
                q.things.say("{s} can't replace {s}: {s}", .{ x.plugin, textOf(q.ids), rt.explanation(q.things.tasks.runtime, err) });
                continue;
            };
            const data: ?Skry.Blob = switch (made) {
                .nothing => continue,
                .missing => null,
                .data => |blob| blob,
            };
            q.given = .{ .by = q.assets.keep(x.plugin), .data = data };
            return;
        }
    }

    fn from(q: *Asking, x: *Offer) W.AssetError.Error!Made {
        const C = struct { q: *Asking, x: *Offer };
        const c: C = .{ .q = q, .x = x };
        const io = Bytes.ioOf(q.things);
        switch (x.with) {
            .missing => return .missing,
            .asset => |n| return .{ .data = try q.read(n) },
            .ask => |*by| return PluginAssets.within(q.things, by, Made, PluginAssets.errorOf, c, struct {
                fn work(w: C) anyerror!Made {
                    const its = w.x.thing.things;
                    const was = w.q.openOriginal(its);
                    defer if (was) |r| r.drop();
                    const answer = w.x.with.ask.func.call(.{W.AssetRequest{ .plugin = .from(w.q.things.id), .source = .from(w.q.source), .ids = .from(w.q.ids), .original = was orelse .none }});
                    defer dropAnswer(answer);
                    return switch (answer.get() orelse return .nothing) {
                        .nothing => .nothing,
                        .missing => .missing,
                        .data => |r| .{ .data = try Bytes.all(its, r) },
                        .image => |i| .{ .data = try w.q.fileOf(its, i) },
                        .asset => |n| .{ .data = try w.q.read(n) },
                    };
                }
            }.work),
            .data, .image => {},
        }
        x.lock.lockUncancelable(io);
        defer x.lock.unlock(io);
        if (x.made == null) x.made = switch (x.with) {
            .data => |*by| try PluginAssets.within(q.things, by, Skry.Blob, PluginAssets.errorOf, c, struct {
                fn work(w: C) anyerror!Skry.Blob {
                    return Bytes.all(w.x.thing.things, w.x.with.data.func);
                }
            }.work),
            .image => |*by| try PluginAssets.within(q.things, by, Skry.Blob, PluginAssets.errorOf, c, struct {
                fn work(w: C) anyerror!Skry.Blob {
                    return w.q.fileOf(w.x.thing.things, w.x.with.image.func);
                }
            }.work),
            else => unreachable,
        };
        return .{ .data = q.things.tasks.runtime.share(x.made.?) };
    }

    /// Another asset's.
    fn read(q: *Asking, number: u32) W.AssetError.Error!Skry.Blob {
        var p: PluginAssets = .{ .things = q.things, .assets = q.assets };
        return p.readNow(number);
    }

    /// `image` as the kind of file that's asked for. `things` are its plugin's.
    fn fileOf(q: *Asking, things: *Things, image: W.Image) anyerror!Skry.Blob {
        const ending = for (q.ids) |*id| {
            if (id.kind == .path) break paths.endingOf(id.text.slice());
        } else "";
        const kind: images.Kind = inline for (.{ .dds, .png, .bmp, .tga }) |k| {
            if (std.ascii.eqlIgnoreCase(ending, @tagName(k))) break k;
        } else return rt.explain(things.tasks.runtime, error.Unsupported, "a picture can't be made into a \"{s}\" file", .{ending});
        var arena: std.heap.ArenaAllocator = .init(gpa);
        defer arena.deinit();
        const a = arena.allocator();
        const io = Bytes.ioOf(things);
        var made = try Images.known(image.info(), image.pixels());
        if (kind == .dds) if (q.original(a)) |was| {
            if (was.cube != made.cube) return rt.explain(things.tasks.runtime, error.Unsupported, "{s}", .{if (was.cube) "the game's is a cube, so this has to be" else "the game's isn't a cube, so this can't be"});
            if (was.width != made.width or was.height != made.height) made = try images.resized(a, io, made, was.width, was.height);
            if (was.levels > 1 and made.levels == 1) made = try images.withLevels(a, io, made);
            if (was.format != made.format) made = try images.convert(a, io, made, was.format);
        };
        return Bytes.blobOf(things, try images.encode(a, io, made, kind));
    }

    /// The game's own picture, if there's one that's readable.
    fn original(q: *Asking, a: Allocator) ?images.Image {
        const reader = q.openOriginal(q.things) orelse return null;
        defer reader.drop();
        const blob = Bytes.all(q.things, reader) catch return null;
        defer Bytes.dropBlob(blob);
        return images.decode(a, blob.bytes.slice()) catch null;
    }

    /// A reader of `things`' for the game's own file.
    fn openOriginal(q: *Asking, things: *Things) ?W.ByteReader {
        const reader = q.reader orelse return null;
        reader.thing.ref();
        return Bytes.Reader(PluginAssets.OfAsset).create(things, .{ .assets = q.assets, .number = 0, .from = .{ .reader = reader, .ids = q.ids } }) catch null;
    }
};
