//! A plugin's `Wraith.Assets`, with the sources it adds.

const std = @import("std");
const os = @import("lib_os");
const copied = @import("lib_memory").copied;
const wraith = @import("wraith");
const rt = @import("skry_rt_zig");
const usage = @import("lib_usage");
const Answers = @import("../game/Answers.zig");
const Bytes = @import("../files/Bytes.zig");
const PluginGameFiles = @import("../files/PluginGameFiles.zig");
const Gate = @import("../Gate.zig");
const jobs = @import("../jobs.zig");
const Images = @import("../graphics/Images.zig");
const Animation = @import("../scene/Animation.zig");
const Sound = @import("../audio/Sound.zig");
const Tasks = @import("../Tasks.zig");
const Things = @import("../Things.zig");
const Assets = @import("Assets.zig");
const W = wraith.Wraith;
const Skry = wraith.Skry;
const skry = wraith.skry;

const Allocator = std.mem.Allocator;
const gpa = usage.heap.named("assets");

const PluginAssets = @This();

things: *Things,

/// Null in a test with none.
assets: ?*Assets,

/// Its plugin's, for what's opened as files. Null in tests.
game_files: ?*PluginGameFiles = null,

pub fn addSource(p: *PluginAssets, title: []const u8, options: W.AssetSourceOptions, opens: Open) W.AssetSource {
    return .from(Source.create(p, title, options, opens) catch {
        opens.drop();
        return .none;
    });
}

const Open = Assets.Reader.Open;
const Error = W.AssetError.Error;

// Reading

const Opened = skry.Result(W.AssetError, W.ByteReader);

pub fn open(p: *PluginAssets, number: u32) Error!W.ByteReader {
    return jobs.wait(p.things.tasks, Error, p.openAsync(number));
}

pub fn openAsync(p: *PluginAssets, number: u32) Skry.Promise(Opened) {
    return jobs.start(p.things.tasks, Opened, null, .{ p, number }, struct {
        fn work(x: *PluginAssets, n: u32, _: Allocator) Opened {
            return .from(x.openNow(n));
        }
    }.work);
}

fn openNow(p: *PluginAssets, number: u32) Error!W.ByteReader {
    const held = try Held.open(p.assets orelse return error.NotFound, p.things, number);
    return Bytes.Reader(OfAsset).create(p.things, .{ .assets = p.assets.?, .number = number, .held = held }) catch |err| p.failed(err);
}

const Whole = skry.Result(W.AssetError, Skry.Blob);

pub fn read(p: *PluginAssets, number: u32) Error!Skry.Blob {
    return jobs.wait(p.things.tasks, Error, p.readAsync(number));
}

pub fn readAsync(p: *PluginAssets, number: u32) Skry.Promise(Whole) {
    return jobs.start(p.things.tasks, Whole, null, .{ p, number }, struct {
        fn work(x: *PluginAssets, n: u32, _: Allocator) Whole {
            return .from(x.readNow(n));
        }
    }.work);
}

pub fn readNow(p: *PluginAssets, number: u32) Error!Skry.Blob {
    const reader = try p.openNow(number);
    defer reader.drop();
    return Bytes.all(p.things, reader) catch |err| p.failed(err);
}

/// `err` as an asset's, with why.
fn failed(p: *PluginAssets, err: anyerror) Error {
    const runtime = p.things.tasks.runtime;
    return rt.explain(runtime, errorOf(err), "{s}", .{rt.explanation(runtime, err)});
}

/// One of a source's readers, for another plugin. Closed by whichever's done with it first.
pub const Held = struct {
    /// With a reference to its `thing`.
    by: *Assets.Reader,

    from: W.ByteReader,
    size: ?u64,

    /// In `by.opened`, until it's closed.
    node: std.DoublyLinkedList.Node = .{},

    /// Its source closed it, or its user dropped it after that began. The last frees it. Under `by.lock`.
    is_closed: bool = false,
    is_dropped: bool = false,

    /// `things` are its user's.
    fn open(x: *Assets, things: *Things, number: u32) Error!*Held {
        const runtime = things.tasks.runtime;
        var arena: std.heap.ArenaAllocator = .init(gpa);
        defer arena.deinit();
        const from = x.readable(arena.allocator(), number) catch |err| return switch (err) {
            error.OutOfMemory => rt.explain(runtime, error.Failed, "out of memory", .{}),
            error.NotFound => rt.explain(runtime, error.NotFound, gone, .{}),
            error.Unsupported => rt.explain(runtime, error.Unsupported, "its plugin can't read it, or is off", .{}),
        };
        return with(things, from);
    }

    /// Takes the reference to its reader's `thing`, even if it fails.
    pub fn with(things: *Things, from: Assets.Readable) Error!*Held {
        errdefer from.reader.thing.unref();
        return within(things, &from.reader.open, *Held, errorOf, from, struct {
            fn work(f: Assets.Readable) anyerror!*Held {
                const reader = try f.reader.open.func.call(.{f.ids});
                const h = gpa.create(Held) catch |err| {
                    reader.drop();
                    return err;
                };
                h.* = .{ .by = f.reader, .from = reader, .size = reader.size() };
                f.reader.lock.lock();
                defer f.reader.lock.unlock();
                f.reader.opened.append(&h.node);
                return h;
            }
        }.work);
    }

    fn read(h: *Held, things: *Things, offset: u64, count: u64) Bytes.Error!Skry.Blob {
        const Reading = struct { held: *Held, runtime: rt.Runtime, offset: u64, count: u64 };
        return within(things, &h.by.open, Skry.Blob, bytesErrorOf, Reading{ .held = h, .runtime = things.tasks.runtime, .offset = offset, .count = count }, struct {
            fn work(r: Reading) anyerror!Skry.Blob {
                const blob = try r.held.from.read(r.offset, r.count);
                defer Bytes.dropBlob(blob);
                // Its plugin's own kind is copied, as it may unload first
                var ours = r.runtime.share(blob);
                if (ours.owner.table == null) return error.OutOfMemory;
                const some = ours.bytes.slice();
                ours.bytes = .from(some[0..@intCast(@min(some.len, r.count))]);
                return ours;
            }
        }.work);
    }

    fn drop(h: *Held, things: *Things) void {
        const by = h.by;
        defer by.thing.unref();
        within(things, &by.open, void, errorOf, h, struct {
            fn work(x: *Held) anyerror!void {
                x.by.lock.lock();
                x.by.opened.remove(&x.node);
                x.by.lock.unlock();
                x.from.drop();
                gpa.destroy(x);
            }
        }.work) catch {
            by.lock.lock();
            const is_closed = h.is_closed;
            h.is_dropped = true;
            by.lock.unlock();
            if (is_closed) gpa.destroy(h);
        };
    }

    /// For a source that ends, once nothing's in its calls.
    fn closeAll(by: *Assets.Reader) void {
        while (true) {
            by.lock.lock();
            const h: *Held = @alignCast(@fieldParentPtr("node", by.opened.popFirst() orelse return by.lock.unlock()));
            const from = h.from;
            const is_dropped = h.is_dropped;
            h.is_closed = true;
            by.lock.unlock();
            if (is_dropped) gpa.destroy(h);
            from.drop();
        }
    }
};

const gone = "its source doesn't have it any more";

/// An asset's data, opened by its first read if it isn't yet.
pub const OfAsset = struct {
    assets: *Assets,
    number: u32,
    held: ?*Held = null,

    /// To open instead of `number`, with a reference to its reader's `thing`.
    from: ?Assets.Readable = null,

    pub fn size(o: *const OfAsset) ?u64 {
        return (o.held orelse return null).size;
    }

    pub fn close(o: *OfAsset, things: *Things) void {
        if (o.held) |h| h.drop(things);
        o.held = null;
        if (o.from) |f| f.reader.thing.unref();
        o.from = null;
    }

    pub fn prepare(o: *OfAsset, things: *Things) Bytes.Error!void {
        if (o.held != null) return;
        const from = o.from;
        o.from = null;
        o.held = (if (from) |f| Held.with(things, f) else Held.open(o.assets, things, o.number)) catch |err| {
            const runtime = things.tasks.runtime;
            const why = rt.explanation(runtime, err);
            return rt.explain(runtime, bytesErrorOf(err), "{s}", .{if (why.len > 0) why else gone});
        };
    }

    pub fn readBlob(o: *OfAsset, things: *Things, offset: u64, count: u64) Bytes.Error!Skry.Blob {
        return o.held.?.read(things, offset, count);
    }
};

/// Runs `work(ctx)` as `c`'s plugin, where it may block, unless `c` is over. `things` are the asker's, who's told why it fails.
pub fn within(things: *Things, c: anytype, comptime R: type, comptime as: anytype, ctx: anytype, comptime work: fn (@TypeOf(ctx)) anyerror!R) @typeInfo(@TypeOf(as)).@"fn".return_type.?!R {
    const runtime = things.tasks.runtime;
    if (!c.enter()) return rt.explain(runtime, as(error.Unsupported), "its plugin is off", .{});
    defer c.leave();
    const Asking = struct {
        c: @TypeOf(c),
        ctx: @TypeOf(ctx),
        given: anyerror!R = undefined,
        why: []const u8 = "",

        const Asking = @This();

        fn away(x: *Asking) void {
            defer Tasks.letGo();
            x.call();
        }

        fn call(x: *Asking) void {
            x.c.things.tasks.runInGame(x, run);
        }

        fn run(x: *Asking) void {
            const theirs = x.c.things.tasks;
            var in: Gate.Inside = undefined;
            in.begin(theirs.fibers, &x.c.gate);
            defer in.end(theirs.fibers);
            x.given = work(x.ctx);
            if (x.given) |_| {} else |err| x.why = gpa.dupe(u8, rt.explanation(theirs.runtime, err)) catch "";
        }
    };
    var asking: Asking = .{ .c = c, .ctx = ctx };
    const fibers = things.tasks.fibers;
    if (fibers.inTask()) fibers.runBlocking(&asking, Asking.away) else asking.call();
    defer gpa.free(asking.why);
    return asking.given catch |err| rt.explain(runtime, as(err), "{s}", .{if (err == error.OutOfMemory) "out of memory" else asking.why});
}

pub fn errorOf(err: anyerror) Error {
    return switch (err) {
        error.NotFound => error.NotFound,
        error.Unsupported => error.Unsupported,
        else => error.Failed,
    };
}

fn bytesErrorOf(err: anyerror) Bytes.Error {
    return switch (err) {
        error.Corrupt => error.Corrupt,
        error.Unsupported => error.Unsupported,
        else => error.Failed,
    };
}

// What's in them

const Pictured = skry.Result(W.AssetError, W.Image);

pub fn picture(p: *PluginAssets, number: u32, item: u64, layer: u32) Error!W.Image {
    return jobs.wait(p.things.tasks, Error, p.pictureAsync(number, item, layer));
}

pub fn pictureAsync(p: *PluginAssets, number: u32, item: u64, layer: u32) Skry.Promise(Pictured) {
    return jobs.start(p.things.tasks, Pictured, null, .{ p, number, item, layer }, struct {
        fn work(x: *PluginAssets, n: u32, i: u64, l: u32, _: Allocator) Pictured {
            return .from(x.pictureNow(n, i, l));
        }
    }.work);
}

fn pictureNow(p: *PluginAssets, number: u32, item: u64, layer: u32) Error!W.Image {
    const runtime = p.things.tasks.runtime;
    const handled = try p.handlerOf(number);
    defer handled.by.thing.unref();
    const c = if (handled.by.picture) |*c| c else return rt.explain(runtime, error.Unsupported, "its plugin doesn't show it", .{});
    const Asking = struct { of: Handled, c: @TypeOf(c), item: u64, layer: u32 };
    const image = try within(p.things, c, W.Image, errorOf, Asking{ .of = handled, .c = c, .item = item, .layer = layer }, struct {
        fn work(x: Asking) anyerror!W.Image {
            const data = try x.of.data(x.c.things);
            defer data.drop();
            return x.c.func.call(.{ x.of.asset, data, x.item, x.layer });
        }
    }.work);
    return Images.handOver(image, p.things) catch |err| switch (err) {
        error.OutOfMemory => rt.explain(runtime, error.Failed, "out of memory", .{}),
        error.Closing => rt.explain(runtime, error.Failed, "the plugin's unloading", .{}),
        error.NotOurs => rt.explain(runtime, error.Failed, "the plugin returned an image that isn't from `Images`", .{}),
    };
}

const Sounded = skry.Result(W.AssetError, W.Sound);

pub fn sound(p: *PluginAssets, number: u32, item: u64) Error!W.Sound {
    return jobs.wait(p.things.tasks, Error, p.soundAsync(number, item));
}

pub fn soundAsync(p: *PluginAssets, number: u32, item: u64) Skry.Promise(Sounded) {
    return jobs.start(p.things.tasks, Sounded, null, .{ p, number, item }, struct {
        fn work(x: *PluginAssets, n: u32, i: u64, _: Allocator) Sounded {
            return .from(x.soundNow(n, i));
        }
    }.work);
}

fn soundNow(p: *PluginAssets, number: u32, item: u64) Error!W.Sound {
    const runtime = p.things.tasks.runtime;
    const handled = try p.handlerOf(number);
    defer handled.by.thing.unref();
    const c = if (handled.by.sound) |*c| c else return rt.explain(runtime, error.Unsupported, "its plugin doesn't play it", .{});
    const Asking = struct { of: Handled, c: @TypeOf(c), item: u64, to: *Things };
    return within(p.things, c, W.Sound, errorOf, Asking{ .of = handled, .c = c, .item = item, .to = p.things }, struct {
        fn work(x: Asking) anyerror!W.Sound {
            const data = try x.of.data(x.c.things);
            defer data.drop();
            const given = try x.c.func.call(.{ x.of.asset, data, x.item });
            return Sound.handOver(given, x.c.things, x.to);
        }
    }.work);
}

const Animated = skry.Result(W.AssetError, W.Animation);

pub fn animation(p: *PluginAssets, number: u32, item: u64) Error!W.Animation {
    return jobs.wait(p.things.tasks, Error, p.animationAsync(number, item));
}

pub fn animationAsync(p: *PluginAssets, number: u32, item: u64) Skry.Promise(Animated) {
    return jobs.start(p.things.tasks, Animated, null, .{ p, number, item }, struct {
        fn work(x: *PluginAssets, n: u32, i: u64, _: Allocator) Animated {
            return .from(x.animationNow(n, i));
        }
    }.work);
}

fn animationNow(p: *PluginAssets, number: u32, item: u64) Error!W.Animation {
    const runtime = p.things.tasks.runtime;
    const handled = try p.handlerOf(number);
    defer handled.by.thing.unref();
    const c = if (handled.by.animation) |*c| c else return rt.explain(runtime, error.Unsupported, "its plugin has no animation from it", .{});
    const Asking = struct { of: Handled, c: @TypeOf(c), item: u64, to: *Things };
    return within(p.things, c, W.Animation, errorOf, Asking{ .of = handled, .c = c, .item = item, .to = p.things }, struct {
        fn work(x: Asking) anyerror!W.Animation {
            const data = try x.of.data(x.c.things);
            defer data.drop();
            const given = try x.c.func.call(.{ x.of.asset, data, x.item });
            return Animation.handOver(given, x.to) catch |err| if (err == error.NotOurs) rt.explain(x.c.things.tasks.runtime, error.Failed, "the plugin returned an animation that isn't from `Animations`", .{}) else err;
        }
    }.work);
}

const Listed = skry.Result(W.AssetError, skry.ConstSlice(W.AssetItem));

pub fn items(p: *PluginAssets, number: u32) Error![]const W.AssetItem {
    return jobs.wait(p.things.tasks, Error, p.itemsAsync(number));
}

pub fn itemsAsync(p: *PluginAssets, number: u32) Skry.Promise(Listed) {
    return jobs.start(p.things.tasks, Listed, null, .{ p, number }, struct {
        fn work(x: *PluginAssets, n: u32, held: Allocator) Listed {
            return .from(x.itemsNow(held, n));
        }
    }.work);
}

fn itemsNow(p: *PluginAssets, a: Allocator, number: u32) Error!skry.ConstSlice(W.AssetItem) {
    const handled = try p.handlerOf(number);
    defer handled.by.thing.unref();
    const c = if (handled.by.items) |*c| c else return .empty;
    var adding: Adding = .{ .a = a };
    const Asking = struct { of: Handled, c: @TypeOf(c), into: *Adding };
    try within(p.things, c, void, errorOf, Asking{ .of = handled, .c = c, .into = &adding }, struct {
        fn work(x: Asking) anyerror!void {
            const data = try x.of.data(x.c.things);
            defer data.drop();
            return x.c.func.call(.{ x.of.asset, data, W.AssetItems.from(x.into) });
        }
    }.work);
    if (adding.is_short) return rt.explain(p.things.tasks.runtime, error.Failed, "out of memory", .{});
    return .from(adding.all.items);
}

pub fn readItem(p: *PluginAssets, number: u32, item: u64) Error!Skry.Blob {
    return jobs.wait(p.things.tasks, Error, p.readItemAsync(number, item));
}

pub fn readItemAsync(p: *PluginAssets, number: u32, item: u64) Skry.Promise(Whole) {
    return jobs.start(p.things.tasks, Whole, null, .{ p, number, item }, struct {
        fn work(x: *PluginAssets, n: u32, i: u64, _: Allocator) Whole {
            return .from(x.readItemNow(n, i));
        }
    }.work);
}

fn readItemNow(p: *PluginAssets, number: u32, item: u64) Error!Skry.Blob {
    const runtime = p.things.tasks.runtime;
    const handled = try p.handlerOf(number);
    defer handled.by.thing.unref();
    const c = if (handled.by.read) |*c| c else return rt.explain(runtime, error.Unsupported, "its plugin can't read what's in it", .{});
    const Asking = struct { of: Handled, c: @TypeOf(c), item: u64, runtime: rt.Runtime };
    return within(p.things, c, Skry.Blob, errorOf, Asking{ .of = handled, .c = c, .item = item, .runtime = runtime }, struct {
        fn work(x: Asking) anyerror!Skry.Blob {
            const data = try x.of.data(x.c.things);
            defer data.drop();
            const blob = try x.c.func.call(.{ x.of.asset, data, x.item });
            defer Bytes.dropBlob(blob);
            // Its plugin's own kind is copied, as it may unload first
            const ours = x.runtime.share(blob);
            return if (ours.owner.table == null) error.OutOfMemory else ours;
        }
    }.work);
}

/// A `Wraith.AssetItems` that copies into `a`.
const Adding = struct {
    a: Allocator,
    all: std.ArrayList(W.AssetItem) = .empty,
    is_short: bool = false,

    pub fn add(x: *Adding, given: []const W.AssetItem) void {
        const copy = copied(x.a, given) catch return x.short();
        x.all.appendSlice(x.a, copy) catch return x.short();
    }

    fn short(x: *Adding) void {
        x.is_short = true;
    }
};

/// An asset, and what handles it, with a reference to its `thing`.
const Handled = struct {
    by: *Assets.Handler,
    assets: *Assets,
    asset: W.Asset,

    /// For its handler, whose `things` they are.
    fn data(h: Handled, things: *Things) Bytes.Error!W.ByteReader {
        return Bytes.Reader(OfAsset).create(things, .{ .assets = h.assets, .number = h.asset.number });
    }
};

fn handlerOf(p: *PluginAssets, number: u32) Error!Handled {
    const runtime = p.things.tasks.runtime;
    const x = p.assets orelse return error.NotFound;
    const asset = x.getOne(number) orelse return rt.explain(runtime, error.NotFound, gone, .{});
    const by = x.handlerOf(number) orelse return rt.explain(runtime, error.Unsupported, "no plugin handles this type", .{});
    return .{ .by = by, .assets = x, .asset = asset };
}

pub fn handle(p: *PluginAssets, handled: []const W.AssetType, with: W.AssetHandler) Skry.Owned {
    return .from(Handler.create(p.assets, p.things, handled, with) catch {
        inline for (Handler.calls) |name| @field(with, name).drop();
        return .none;
    });
}

pub fn replace(p: *PluginAssets, id: W.AssetId, with: W.AssetAnswer) Skry.Owned {
    return (p.assets orelse return .none).offers.replace(p.things, id, with);
}

pub fn intercept(p: *PluginAssets, filter: W.AssetFilter, answer: @typeInfo(@TypeOf(W.Assets.intercept)).@"fn".param_types[2].?) Skry.Owned {
    return (p.assets orelse return .none).offers.intercept(p.things, filter, answer);
}

const Found = skry.ConstSlice(u32);

pub fn find(p: *PluginAssets, query: W.AssetQuery) Skry.Promise(Found) {
    return jobs.checked(p.things.tasks, Found, null, .{ p, query }, struct {
        fn work(x: *PluginAssets, q: W.AssetQuery, asker: *const rt.Resolver, held: Allocator) Found {
            const assets = x.assets orelse return .empty;
            assets.look();
            return .from(assets.find(held, q, asker) catch return .empty);
        }
    }.work);
}

pub fn withId(p: *PluginAssets, id: W.AssetId) ?u32 {
    return if (p.assets) |x| x.withId(&id) else null;
}

pub fn get(p: *PluginAssets, numbers: []const u32) []const W.Asset {
    const x = p.assets orelse return &.{};
    const a = Answers.fresh() catch return &.{};
    return x.get(a, numbers) catch return &.{};
}

pub fn folders(p: *PluginAssets, path: []const u8, is_unnamed: bool, without: []const skry.String) []const W.AssetFolder {
    const x = p.assets orelse return &.{};
    x.look();
    const a = Answers.fresh() catch return &.{};
    return x.foldersIn(a, path, is_unnamed, without) catch return &.{};
}

pub fn types(p: *PluginAssets) skry.ConstSlice(W.AssetTypeInfo) {
    const x = p.assets orelse return .empty;
    x.look();
    const a = Answers.fresh() catch return .empty;
    return .from(x.allTypes(a) catch return .empty);
}

pub fn forgetNames(p: *PluginAssets, numbers: []const u32) void {
    if (p.assets) |x| x.forget(numbers);
}

pub fn forgetAllNames(p: *PluginAssets) void {
    if (p.assets) |x| x.forget(null);
}

pub fn changes(p: *PluginAssets) u32 {
    return if (p.assets) |x| x.changed.load(.acquire) else 0;
}

pub fn activity(p: *PluginAssets) skry.ConstSlice(W.AssetActivity) {
    const x = p.assets orelse return .empty;
    const a = Answers.fresh() catch return .empty;
    return .from(x.activity(a) catch return .empty);
}

/// What `handle` gives.
const Handler = struct {
    thing: Things.Thing,
    assets: *Assets,
    is_over: os.atomic.Value(bool) = .init(false),

    /// `handler`'s types.
    arena: std.heap.ArenaAllocator,

    handler: Assets.Handler,

    const calls = [_][]const u8{ "picture", "sound", "animation", "items", "read" };

    /// Owns what `with` has once made.
    fn create(assets: ?*Assets, things: *Things, handled: []const W.AssetType, with: W.AssetHandler) error{ OutOfMemory, Closing, NoAssets }!*Handler {
        const x = assets orelse return error.NoAssets;
        const h = try x.a.create(Handler);
        errdefer x.a.destroy(h);
        h.* = .{ .thing = .{ .things = things, .end = end, .destroy = destroy }, .assets = x, .arena = .init(x.a), .handler = undefined };
        errdefer h.arena.deinit();
        const a = h.arena.allocator();
        h.handler.thing = &h.thing;
        h.handler.types = (try copied(a, skry.ConstSlice(W.AssetType).from(handled))).slice();
        inline for (calls) |name| @field(h.handler, name) = if (@field(with, name).table != null) .init(things, @field(with, name)) else null;
        errdefer inline for (calls) |name| if (@field(h.handler, name)) |*c| c.forget();
        // Before it's tracked by the plugin, as a refusal removes it
        try x.addHandler(&h.handler, &h.is_over);
        errdefer x.unhandle(&h.handler);
        try things.add(&h.thing);
        return h;
    }

    pub fn drop(h: *Handler) void {
        h.thing.drop();
    }

    fn end(t: *Things.Thing) void {
        const h = t.as(Handler);
        h.is_over.store(true, .release);
        h.assets.unhandle(&h.handler);
        inline for (calls) |name| if (@field(h.handler, name)) |*c| c.end();
    }

    fn destroy(t: *Things.Thing) void {
        const h = t.as(Handler);
        h.arena.deinit();
        h.assets.a.destroy(h);
    }
};

/// A `Wraith.AssetSource`.
pub const Source = struct {
    thing: Things.Thing,
    assets: *Assets,

    /// Its place among them.
    source: u16,

    is_over: os.atomic.Value(bool) = .init(false),
    reader: ?Assets.Reader = null,
    game_files: ?*PluginGameFiles,

    /// Over the next.
    lock: os.sync.Mutex = .{},

    /// What `asFiles` hooked. Null if it isn't, or it's over.
    files: Skry.Owned = .none,

    /// What `wanted` started. The same.
    lists: Skry.Owned = .none,

    /// Owns `opens` once made.
    fn create(p: *PluginAssets, title: []const u8, options: W.AssetSourceOptions, opens: Open) error{ OutOfMemory, TooMany, Closing, NoAssets }!*Source {
        const x = p.assets orelse return error.NoAssets;
        const things = p.things;
        const s = try x.a.create(Source);
        errdefer x.a.destroy(s);
        s.* = .{ .thing = .{ .things = things, .end = end, .destroy = destroy }, .assets = x, .source = try x.sourceOf(things.id, title, options), .game_files = p.game_files };
        if (opens.table != null) s.reader = .{ .thing = &s.thing, .open = .init(things, opens) };
        errdefer if (s.reader) |*r| r.open.forget();
        try things.add(&s.thing);
        if (s.reader) |*r| x.setReader(s.source, r, &s.is_over);
        return s;
    }

    /// What there isn't the memory for is left out.
    pub fn list(s: *Source, entries: []const W.AssetEntry) void {
        if (!s.is_over.load(.acquire)) s.assets.list(s.source, entries) catch {};
    }

    pub fn used(s: *Source, use: W.AssetUse) u64 {
        return if (s.is_over.load(.acquire)) 0 else s.assets.used(s.source, use);
    }

    pub fn finished(s: *Source, use: u64, outcome: W.AssetOutcome) void {
        if (!s.is_over.load(.acquire)) s.assets.finished(s.source, use, outcome);
    }

    pub fn replacement(s: *Source, ids: []const W.AssetId) ?W.AssetReplacement {
        const x = s.assets;
        if (x.offers.count.load(.acquire) == 0 or s.is_over.load(.acquire)) return null;
        const given = x.offers.ask(x, s.thing.things, if (s.reader) |*r| r else null, x.titleOf(s.source), ids) orelse return null;
        return .{ .plugin = .from(given.by), .data = .from(given.data) };
    }

    pub fn asFiles(s: *Source, files: W.AssetFiles) void {
        const g = s.game_files orelse return;
        const made = g.replaceAssets(s, files);
        if (made.table == null) return;
        const was = was: {
            s.lock.lock();
            defer s.lock.unlock();
            if (s.is_over.load(.acquire)) break :was made;
            defer s.files = made;
            break :was s.files;
        };
        was.drop();
    }

    pub fn remove(s: *Source, keys: []const u64) void {
        if (!s.is_over.load(.acquire)) s.assets.remove(s.source, keys);
    }

    pub fn unloaded(s: *Source, keys: []const u64) void {
        if (!s.is_over.load(.acquire)) s.assets.unloaded(s.source, keys);
    }

    pub fn wanted(s: *Source, run: Tasks.Work) void {
        const made = s.assets.whenLooked(s.thing.things, run) catch return run.drop();
        const was = was: {
            s.lock.lock();
            defer s.lock.unlock();
            if (s.is_over.load(.acquire)) break :was made;
            defer s.lists = made;
            break :was s.lists;
        };
        was.drop();
    }

    pub fn drop(s: *Source) void {
        s.thing.drop();
    }

    fn end(t: *Things.Thing) void {
        const s = t.as(Source);
        const files, const lists = both: {
            s.lock.lock();
            defer s.lock.unlock();
            s.is_over.store(true, .release);
            defer {
                s.files = .none;
                s.lists = .none;
            }
            break :both .{ s.files, s.lists };
        };
        files.drop();
        lists.drop();
        const r = if (s.reader) |*r| r else return;
        s.assets.leave(s.source, r);
        r.open.end();
        Held.closeAll(r);
    }

    fn destroy(t: *Things.Thing) void {
        const s = t.as(Source);
        s.assets.a.destroy(s);
    }
};

const tests = struct {
    const testing = std.testing;
    const Harness = @import("../Harness.zig");

    const Test = struct {
        h: Harness,
        assets: Assets,
        plugins: [2]PluginAssets,
        arena: std.heap.ArenaAllocator,

        fn init(t: *Test) !void {
            try t.h.init(false);
            errdefer t.h.deinit();
            t.assets = try .init(testing.allocator);
            t.arena = .init(testing.allocator);
            for (&t.plugins, &t.h.plugins) |*p, *of| p.* = .{ .things = &of.things, .assets = &t.assets };
        }

        fn deinit(t: *Test) void {
            t.arena.deinit();
            Answers.letGo();
            t.h.deinit();
            t.assets.deinit();
        }

        /// Each result by its last id: its text or hash.
        fn expectFound(t: *Test, expected: []const u8, q: W.AssetQuery) !void {
            const a = t.arena.allocator();
            var said: std.ArrayList(u8) = .empty;
            for (try t.assets.get(a, try t.assets.find(a, q, null))) |x| {
                const ids = x.ids.slice();
                const last = ids[ids.len - 1];
                if (last.kind == .hash) try said.print(a, "{X}, ", .{last.value}) else try said.print(a, "{s}, ", .{last.text.slice()});
            }
            try testing.expectEqualStrings(expected, said.items);
        }

        fn expectFolders(t: *Test, expected: []const u8, path: []const u8, is_unnamed: bool) !void {
            const a = t.arena.allocator();
            var said: std.ArrayList(u8) = .empty;
            for (try t.assets.foldersIn(a, path, is_unnamed, &.{})) |f| try said.print(a, "{s} {d}{s}, ", .{ f.path.slice(), f.count, if (f.hasFolders) " more" else "" });
            try testing.expectEqualStrings(expected, said.items);
        }
    };

    fn hashOf(value: u64) W.AssetId {
        return .{ .kind = .hash, .scope = .empty, .text = .empty, .value = value };
    }

    fn pathOf(text: []const u8) W.AssetId {
        return .{ .kind = .path, .scope = .empty, .text = .from(text), .value = 0 };
    }

    fn useOf(ids: []const W.AssetId, outcome: W.AssetOutcome) W.AssetUse {
        return .{ .kind = .file, .ids = .from(ids), .type = .empty, .from = .empty, .outcome = outcome, .key = keyOf(ids) };
    }

    fn entryOf(ids: []const W.AssetId, from: []const u8, size: u64) W.AssetEntry {
        return .{ .kind = .file, .ids = .from(ids), .type = .empty, .from = .from(from), .size = .from(size), .key = keyOf(ids) };
    }

    /// From the first id, as these tests' sources key them.
    fn keyOf(ids: []const W.AssetId) u64 {
        return if (ids[0].kind == .hash) ids[0].value else std.hash.Wyhash.hash(0, ids[0].text.slice());
    }

    const everything: W.AssetQuery = .{ .folder = .empty, .text = .empty, .without = .empty };

    test "a search nobody waits for any more ends early" {
        var t: Test = undefined;
        try t.init();
        defer t.deinit();
        const files = t.plugins[0].addSource("Files", .{}, .none);
        files.list(&.{entryOf(&.{pathOf("a.tex")}, "", 1)});
        const a = t.arena.allocator();
        const pair = try rt.make(t.plugins[0].things.tasks.runtime, Skry.Promise(Found));
        defer rt.resolve(pair.resolver, @as(Found, .empty));
        try testing.expectEqual(1, (try t.assets.find(a, everything, &pair.resolver)).len);
        _ = pair.promise.cancel();
        try testing.expectEqual(0, (try t.assets.find(a, everything, &pair.resolver)).len);
    }

    test "an asset's found by any of its ids, while it exists" {
        var t: Test = undefined;
        try t.init();
        defer t.deinit();
        const p = &t.plugins[0];
        const files = p.addSource("Files", .{}, .none);
        const others = p.addSource("Others", .{}, .none);
        const ids = [_]W.AssetId{ pathOf("a/B.tex"), hashOf(7) };
        const entry = entryOf(&ids, "", 1);
        files.list(&.{entry});
        try testing.expectEqual(0, p.withId(pathOf("A\\b.TEX")));
        try testing.expectEqual(0, p.withId(hashOf(7)));
        try testing.expectEqual(null, p.withId(pathOf("a/c.tex")));
        try testing.expectEqual(null, p.withId(hashOf(8)));

        // Another source has it too, so it's still there without the first's
        others.list(&.{entry});
        files.remove(&.{entry.key});
        try testing.expectEqual(1, p.withId(pathOf("a/b.tex")));
        others.remove(&.{entry.key});
        try testing.expectEqual(null, p.withId(pathOf("a/b.tex")));
        files.list(&.{entry});
        try testing.expectEqual(0, p.withId(pathOf("a/b.tex")));

        // One the game only looked for
        _ = files.used(useOf(&.{pathOf("a/c.tex")}, .missing));
        try testing.expectEqual(null, p.withId(pathOf("a/c.tex")));
        _ = files.used(useOf(&.{pathOf("a/c.tex")}, .loaded));
        try testing.expectEqual(2, p.withId(pathOf("a/c.tex")));
    }

    test "what a source says is remembered, as one asset by its key, and after its plugin's gone" {
        var t: Test = undefined;
        try t.init();
        defer t.deinit();
        const first = &t.plugins[0];
        const second = &t.plugins[1];
        const files = first.addSource("Files", .{}, .none);
        const others = second.addSource("Files", .{}, .none);

        const ids = [_]W.AssetId{ pathOf("a/b.tex"), hashOf(7) };
        var use = useOf(ids[0..1], .missing);
        use.onlyChecked = true;
        for (0..3) |_| try testing.expectEqual(0, files.used(use));
        use = useOf(&ids, .asked);
        use.from = .from("data.11");
        const one = files.used(use);
        const two = files.used(use);
        try testing.expect(one != 0 and two != 0 and one != two);
        files.finished(one, .loaded);
        // Only once, and only its own source's
        files.finished(one, .loaded);
        others.finished(two, .loaded);
        use.outcome = .loaded;
        _ = others.used(use);

        const all = first.get(&[_]u32{ 0, 1, 2 });
        try testing.expectEqual(2, all.len);
        try testing.expectEqualStrings("example.first", all[0].plugin.slice());
        try testing.expectEqual(2, all[0].ids.len);
        try testing.expectEqualStrings("data.11", all[0].from.slice());
        try testing.expectEqual([4]u32{ 3, 2, 1, 0 }, [4]u32{ all[0].checks, all[0].asks, all[0].loads, all[0].misses });
        try testing.expect(!all[0].isMissing);
        const did = second.activity().slice();
        try testing.expectEqual(4, did.len);
        try testing.expectEqual(3, did[0].count);
        try testing.expect(did[0].onlyChecked and did[0].outcome == .missing);
        try testing.expectEqual(W.AssetOutcome.loaded, did[1].outcome);
        try testing.expectEqual(W.AssetOutcome.asked, did[2].outcome);

        files.drop();
        t.h.plugins[1].unload();
        try testing.expectEqual(null, second.addSource("Late", .{}, .none).table);
        const again = first.addSource("Files", .{}, .none);
        defer again.drop();
        _ = again.used(use);
        try testing.expectEqual(3, first.get(&[_]u32{0})[0].asks);
    }

    test "one that finishes once its time's forgotten still counts" {
        var t: Test = undefined;
        try t.init();
        defer t.deinit();
        const x = &t.assets;
        const source = try x.sourceOf("example.first", "Files", .{});
        const use = useOf(&.{hashOf(1)}, .asked);
        const old = x.used(source, use);
        for (0..Assets.most) |_| _ = x.used(source, use);
        x.finished(source, old, .loaded);
        const a = t.arena.allocator();
        try testing.expectEqual(1, (try x.get(a, &.{0}))[0].loads);
        const did = try x.activity(a);
        try testing.expectEqual(Assets.most, did.len);
        try testing.expectEqual(1, did[0].number);
        for (did) |d| try testing.expectEqual(W.AssetOutcome.asked, d.outcome);
    }

    test "they stay in order as more come and names change" {
        var t: Test = undefined;
        try t.init();
        defer t.deinit();
        const files = t.plugins[0].addSource("Files", .{ .savesNames = true }, .none);
        defer files.drop();
        const a = t.arena.allocator();
        var random: std.Random.DefaultPrng = .init(1);
        const r = random.random();
        var down = everything;
        down.isDown = true;
        for (0..30) |_| {
            for (0..r.uintAtMost(usize, 40)) |_| {
                const hash = hashOf(r.uintLessThan(u64, 300));
                const name = pathOf(try std.fmt.allocPrint(a, "in/{c}{d}.tex", .{ r.intRangeAtMost(u8, 'a', 'e'), r.uintLessThan(u32, 200) }));
                const ids = [_]W.AssetId{ hash, name };
                if (r.boolean()) files.list(&.{entryOf(ids[0..r.intRangeAtMost(usize, 1, 2)], "", 1)}) else _ = files.used(useOf(&ids, .loaded));
            }
            if (r.uintLessThan(u32, 4) == 0) t.assets.forget(&.{r.uintLessThan(u32, 50)});
            const found = try t.assets.find(a, everything, null);
            const back = try t.assets.find(a, down, null);
            t.assets.by_name.all_changed = true;
            try testing.expectEqualSlices(u32, try t.assets.find(a, everything, null), found);
            try testing.expectEqual(found.len, back.len);
            // Those without a name are last either way
            const named = for (found, 0..) |n, i| {
                if ((try t.assets.get(a, &.{n}))[0].ids.len == 1) break i;
            } else found.len;
            for (back[0..named], 0..) |n, i| try testing.expectEqual(found[named - 1 - i], n);
        }
    }

    test "what there is is found by folder, by text and by use, and goes in its folder once it's named" {
        var t: Test = undefined;
        try t.init();
        defer t.deinit();
        const p = &t.plugins[0];
        const files = p.addSource("Files", .{ .savesNames = true }, .none);
        defer files.drop();
        const mesh = [_]W.AssetId{ hashOf(0xA), pathOf("model/pl/A.mesh") };
        const texture = [_]W.AssetId{ hashOf(0xB), pathOf("model/b.tex") };
        files.list(&[_]W.AssetEntry{ entryOf(&mesh, "loose", 30), entryOf(&texture, "loose", 20) });
        files.list(&[_]W.AssetEntry{ entryOf(&.{hashOf(0xC)}, "data.1", 10), entryOf(&.{hashOf(0xD)}, "data.1", 40) });
        try t.expectFolders("model 2 more, ", "", false);
        try t.expectFolders("model/pl 1, ", "model", false);
        try t.expectFolders("data.1 2, ", "", true);
        try t.expectFound("model/pl/A.mesh, model/b.tex, C, D, ", everything);

        var q = everything;
        q.folder = .from("model/pl");
        try t.expectFound("model/pl/A.mesh, ", q);
        q = everything;
        q.sort = .size;
        q.isDown = true;
        try t.expectFound("D, model/pl/A.mesh, model/b.tex, C, ", q);
        q = everything;
        q.text = .from("0xc");
        try t.expectFound("C, ", q);
        q.text = .from(".TEX");
        try t.expectFound("model/b.tex, ", q);
        q = everything;
        q.isUnnamed = true;
        q.folder = .from("data.1");
        try t.expectFound("C, D, ", q);

        // Named when it's used, and a missing one isn't in any folder
        const was = p.changes();
        const named = [_]W.AssetId{ hashOf(0xC), pathOf("model/pl/c.mesh") };
        _ = files.used(useOf(&named, .loaded));
        _ = files.used(useOf(&.{pathOf("gone/e.tex")}, .missing));
        try testing.expect(p.changes() != was);
        try t.expectFolders("model 3 more, ", "", false);
        try t.expectFolders("model/pl 2, ", "model", false);
        try t.expectFolders("data.1 1, ", "", true);
        q = everything;
        q.show = .used;
        try t.expectFound("model/pl/c.mesh, ", q);
        q.show = .missing;
        try t.expectFound("gone/e.tex, ", q);
        // Loaded till the game frees it, and still listed after
        q.show = .loaded;
        try t.expectFound("model/pl/c.mesh, ", q);
        files.unloaded(&[_]u64{named[0].value});
        try t.expectFound("", q);
        q.show = .used;
        try t.expectFound("model/pl/c.mesh, ", q);
        const now = (try t.assets.get(t.arena.allocator(), &.{2}))[0];
        try testing.expectEqual(10, now.size.get().?);
        try testing.expectEqualStrings("data.1", now.from.slice());

        // Forgotten, except listed names, until used again
        try testing.expectEqual(W.AssetNaming.used, now.naming);
        p.forgetNames(&[_]u32{ 0, 2 });
        const after = try t.assets.get(t.arena.allocator(), &.{ 0, 2 });
        try testing.expectEqual([2]W.AssetNaming{ .listed, .unnamed }, [2]W.AssetNaming{ after[0].naming, after[1].naming });
        try t.expectFolders("data.1 2, ", "", true);
        try testing.expectEqual(null, t.assets.names.find(hashOf(0xC)));
        _ = files.used(useOf(&named, .loaded));
        p.forgetAllNames();
        try t.expectFolders("model/pl 1, ", "model", false);
        _ = files.used(useOf(&named, .loaded));
        try t.expectFolders("model/pl 2, ", "model", false);

        // Names also apply to another source with the same scope
        const others = t.plugins[1].addSource("Files", .{ .savesNames = true }, .none);
        defer others.drop();
        others.list(&[_]W.AssetEntry{entryOf(&.{hashOf(0xC)}, "", 1)});
        q = everything;
        q.text = .from("c.mesh");
        try t.expectFound("model/pl/c.mesh, model/pl/c.mesh, ", q);
    }

    test "a listing replaces what its key had, and a removed one is gone till it's listed or used again" {
        var t: Test = undefined;
        try t.init();
        defer t.deinit();
        const p = &t.plugins[0];
        const files = p.addSource("Files", .{}, .none);
        defer files.drop();
        var one = entryOf(&.{pathOf("a/one.tex")}, "", 1);
        one.key = 5;
        one.type = .from("Texture2D");
        var other = entryOf(&.{pathOf("a/other.tex")}, "", 2);
        other.key = 6;
        files.list(&[_]W.AssetEntry{ one, other });
        one.ids = .from(&[_]W.AssetId{ hashOf(1), pathOf("b/one.tex") });
        files.list(&[_]W.AssetEntry{one});
        try t.expectFound("b/one.tex, a/other.tex, ", everything);
        try testing.expectEqual(5, p.get(&[_]u32{0})[0].key);

        // A use's type doesn't replace a listed one
        var as_object = useOf(&.{pathOf("b/one.tex")}, .loaded);
        as_object.key = 5;
        as_object.type = .from("Object");
        _ = files.used(as_object);
        try testing.expectEqualStrings("Texture2D", p.get(&[_]u32{0})[0].type.slice());

        files.remove(&[_]u64{ 6, 9 });
        try t.expectFound("b/one.tex, ", everything);
        try t.expectFolders("b 1, ", "", false);
        try testing.expectEqual(0, p.get(&[_]u32{1}).len);
        var use = useOf(&.{pathOf("a/other.tex")}, .loaded);
        use.key = 6;
        _ = files.used(use);
        try t.expectFound("b/one.tex, a/other.tex, ", everything);
    }

    test "a source hears once that its assets are wanted, whenever that is" {
        var t: Test = undefined;
        try t.init();
        defer t.deinit();
        const Heard = struct {
            count: os.atomic.Value(u32) = .init(0),

            fn hear(h: *@This()) void {
                _ = h.count.fetchAdd(1, .release);
            }

            fn expect(h: *@This(), count: u32) !void {
                for (0..2000) |_| {
                    if (h.count.load(.acquire) >= count) break;
                    os.thread.sleepMs(1);
                }
                try testing.expectEqual(count, h.count.load(.acquire));
            }
        };
        var early: Heard = .{};
        var late: Heard = .{};
        const p = &t.plugins[0];
        const files = p.addSource("Files", .{}, .none);
        defer files.drop();
        files.wanted(.init(&early, Heard.hear));
        _ = files.used(useOf(&.{pathOf("a/b.tex")}, .loaded));
        _ = p.withId(pathOf("a/b.tex"));
        try testing.expectEqual(0, early.count.load(.acquire));
        _ = t.plugins[1].folders("", false, &.{});
        try early.expect(1);
        _ = p.types();

        const others = t.plugins[1].addSource("Others", .{}, .none);
        defer others.drop();
        others.wanted(.init(&late, Heard.hear));
        try late.expect(1);
        try early.expect(1);
    }

    test "a listing can say one's loaded, and only unloaded clears it" {
        var t: Test = undefined;
        try t.init();
        defer t.deinit();
        const files = t.plugins[0].addSource("Files", .{}, .none);
        defer files.drop();
        var one = entryOf(&.{pathOf("a/one.tex")}, "", 1);
        one.isLoaded = true;
        files.list(&[_]W.AssetEntry{one});
        var q = everything;
        q.show = .loaded;
        try t.expectFound("a/one.tex, ", q);
        one.isLoaded = false;
        files.list(&[_]W.AssetEntry{one});
        try t.expectFound("a/one.tex, ", q);
        files.unloaded(&[_]u64{one.key});
        try t.expectFound("", q);
    }

    const Letters = struct {
        /// What it says it has.
        const all = "abcdefghijklmnopqrstuvwxyz";

        /// How many are open.
        open: u32 = 0,

        fn opens(l: *Letters, ids: []const W.AssetId) W.AssetError.Error!W.ByteReader {
            if (ids[0].value == 2) return error.Failed;
            l.open += 1;
            return .from(l);
        }

        // `Wraith.ByteReader`

        pub fn drop(l: *Letters) void {
            l.open -= 1;
        }

        pub fn size(_: *Letters) ?u64 {
            return null;
        }

        pub fn read(_: *Letters, offset: u64, count: u64) W.BytesError.Error!Skry.Blob {
            const from = all[@intCast(@min(offset, all.len))..];
            return .{ .bytes = .from(from[0..@intCast(@min(from.len, count))]), .owner = .none };
        }

        pub fn readAsync(_: *Letters, _: u64, _: u64) Skry.Promise(skry.Result(W.BytesError, Skry.Blob)) {
            return .none;
        }
    };

    test "only the types a source reads are opened" {
        var t: Test = undefined;
        try t.init();
        defer t.deinit();
        var letters: Letters = .{};
        const files = t.plugins[0].addSource("Files", .{ .reads = .from(&[_]skry.String{ .from("Letters"), .from("txt") }) }, .init(&letters, Letters.opens));
        defer files.drop();
        const path: W.AssetId = .{ .kind = .path, .scope = .empty, .text = .from("a/b.TXT"), .value = 0 };
        var entries = [_]W.AssetEntry{ entryOf(&.{hashOf(1)}, "", 26), entryOf(&.{hashOf(5)}, "", 5), entryOf(&.{path}, "", 5) };
        entries[0].type = .from("letters");
        entries[1].type = .from("Numbers");
        files.list(&entries);
        const known = try t.assets.get(t.arena.allocator(), &.{ 0, 1, 2 });
        try testing.expect(known[0].isReadable and !known[1].isReadable and known[2].isReadable);
        const asker = &t.plugins[1];
        const one = try asker.open(0);
        one.drop();
        try testing.expectError(error.Unsupported, asker.open(1));
    }

    fn expectRead(expected: Bytes.Error![]const u8, from: W.ByteReader, offset: u64, size: u64) !void {
        const got = from.read(offset, size);
        const bytes = expected catch |err| return testing.expectError(err, got);
        const blob = try got;
        defer blob.owner.drop();
        try testing.expectEqualStrings(bytes, blob.bytes.slice());
    }

    test "one's opened by its source, and read till that's gone" {
        var t: Test = undefined;
        try t.init();
        defer t.deinit();
        var letters: Letters = .{};
        const files = t.plugins[0].addSource("Files", .{}, .init(&letters, Letters.opens));
        const others = t.plugins[0].addSource("Others", .{}, .none);
        defer others.drop();
        files.list(&[_]W.AssetEntry{ entryOf(&.{hashOf(1)}, "", 26), entryOf(&.{hashOf(2)}, "", 5) });
        others.list(&[_]W.AssetEntry{entryOf(&.{hashOf(1)}, "", 26)});
        const known = (try t.assets.get(t.arena.allocator(), &.{ 0, 2 }));
        try testing.expect(known[0].isReadable and !known[1].isReadable);

        const asker = &t.plugins[1];
        const io = t.h.fibers.io();
        const one = try rt.await(io, asker.openAsync(0));
        defer one.drop();
        const other = try asker.open(0);
        try testing.expectEqual(2, letters.open);
        try expectRead("cde", one, 2, 3);
        try expectRead("z", one, 25, 10);
        try expectRead("", one, 30, 10);
        try expectRead(Letters.all, other, 0, std.math.maxInt(u64));
        other.drop();
        try testing.expectEqual(1, letters.open);
        const whole = try asker.read(0);
        defer whole.owner.drop();
        try testing.expectEqualStrings(Letters.all, whole.bytes.slice());
        try testing.expectError(error.Failed, asker.read(1));
        try testing.expectError(error.Unsupported, asker.open(2));
        try testing.expectError(error.NotFound, asker.open(9));
        files.drop();
        try testing.expectEqual(0, letters.open);
        try expectRead(error.Unsupported, one, 0, 5);
        try testing.expectError(error.Unsupported, asker.open(0));
    }

    test "what handles one's given its data, opened only if it's read" {
        var t: Test = undefined;
        try t.init();
        defer t.deinit();
        var letters: Letters = .{};
        const files = t.plugins[0].addSource("Files", .{}, .init(&letters, Letters.opens));
        defer files.drop();
        const without = t.plugins[0].addSource("Others", .{}, .none);
        defer without.drop();
        const all = [_]W.AssetEntry{ entryOf(&.{pathOf("a.letter")}, "", 1), entryOf(&.{pathOf("b.letter")}, "", 1) };
        files.list(all[0..1]);
        without.list(all[1..]);
        const Letter = struct {
            images: W.Images,
            letters: *Letters,

            /// Of the letter at `item`, or of nothing if it's 100.
            fn picture(x: *const @This(), _: W.Asset, data: W.ByteReader, item: u64, _: u32) W.AssetError.Error!W.Image {
                if (x.letters.open != 0) return error.Failed;
                var pixel: [4]u8 = @splat(1);
                if (item != 100) {
                    const blob = data.read(item, 1) catch |err| return errorOf(err);
                    defer blob.owner.drop();
                    if (x.letters.open != 1) return error.Failed;
                    pixel = @splat(blob.bytes.slice()[0]);
                }
                return x.images.make(.{ .size = .{ .width = 1, .height = 1 }, .format = .r8g8b8a8_unorm }, &pixel) catch error.Failed;
            }
        };
        const letter: Letter = .{ .images = .from(@as(*Images.Api, @ptrCast(t.plugins[1].things))), .letters = &letters };
        const one = t.plugins[1].handle(&[_]W.AssetType{.{ .name = .from("letter") }}, .{ .picture = .init(&letter, Letter.picture) });
        defer one.drop();
        try expectOpened(&t, 'c', 0, 2, 0);
        try expectOpened(&t, 1, 0, 100, 0);
        try expectOpened(&t, 1, 1, 100, 0);
        try expectOpened(&t, error.Unsupported, 1, 2, 0);
        try testing.expectEqual(0, letters.open);
    }

    const Painter = struct {
        images: W.Images,
        with: u8,

        fn picture(x: *const Painter, asset: W.Asset, _: W.ByteReader, item: u64, layer: u32) skry.Result(W.AssetError, W.Image) {
            if (asset.ids.slice()[0].value == 2) return .from(error.Failed);
            const pixel: [4]u8 = @splat(x.with + @as(u8, @intCast(item * 2 + layer)));
            return .from(x.images.make(.{ .size = .{ .width = 1, .height = 1 }, .format = .r8g8b8a8_unorm }, &pixel) catch return .from(error.Failed));
        }
    };

    /// In a set, as two paintings with two layers each.
    fn listPaintings(asset: W.Asset, _: W.ByteReader, into: W.AssetItems) W.AssetError {
        if (asset.ids.slice()[0].value == 2) return .Failed;
        const layers = [_]skry.String{ .from("Colour"), .from("Normals") };
        for (0..2) |i| {
            var name: [8]u8 = undefined;
            into.add(&[_]W.AssetItem{.{ .id = i, .name = .from(std.fmt.bufPrint(&name, "one {d}", .{i}) catch unreachable), .size = .from(@as(@import("lib_math").Size, .{ .width = 1, .height = 1 })), .layers = .from(&layers) }});
        }
        return @fromBackingInt(0);
    }

    /// Its letter, of those in its asset.
    fn readPainting(_: W.Asset, _: W.ByteReader, item: u64) W.AssetError.Error!Skry.Blob {
        if (item > 1) return error.NotFound;
        return .{ .bytes = .from("ab"[@intCast(item)..][0..1]), .owner = .none };
    }

    fn expectOpened(t: *Test, expected: Error!u8, number: u32, item: u64, layer: u32) !void {
        const got = rt.await(t.h.fibers.io(), t.plugins[1].pictureAsync(number, item, layer));
        const with = expected catch |err| return testing.expectError(err, got);
        const image = try got;
        defer image.drop();
        try testing.expectEqual(with, image.pixels()[0]);
    }

    test "why one can't be opened gets to who asked" {
        var t: Test = undefined;
        try t.init();
        defer t.deinit();
        const files = t.plugins[0].addSource("Files", .{}, .none);
        defer files.drop();
        var typed = entryOf(&.{hashOf(1)}, "", 1);
        typed.type = .from("painting");
        files.list(&[_]W.AssetEntry{typed});
        const Refusing = struct {
            tasks: *Tasks,

            fn picture(x: *const @This(), _: W.Asset, _: W.ByteReader, _: u64, _: u32) W.AssetError.Error!W.Image {
                for (0..5) |_| _ = x.tasks.sleep(5 * std.time.ns_per_ms);
                return rt.explain(x.tasks.runtime, error.NotFound, "it's gone", .{});
            }
        };
        const refusing: Refusing = .{ .tasks = t.plugins[0].things.tasks };
        const one = t.plugins[0].handle(&[_]W.AssetType{.{ .name = .from("painting") }}, .{ .picture = .init(&refusing, Refusing.picture) });
        defer one.drop();
        const runtime = t.plugins[1].things.tasks.runtime;
        {
            // As a long search does
            const lock = &t.plugins[1].assets.?.lock;
            lock.lockShared();
            defer lock.unlockShared();
            try testing.expectError(error.NotFound, rt.await(t.h.fibers.io(), t.plugins[1].pictureAsync(0, 0, 0)));
            try testing.expectEqualStrings("it's gone", rt.explanation(runtime, error.NotFound));
        }
        try testing.expectError(error.NotFound, rt.await(t.h.fibers.io(), t.plugins[1].pictureAsync(9, 0, 0)));
        try testing.expectEqualStrings(gone, rt.explanation(runtime, error.NotFound));
    }

    test "one's opened by the newest that handles its type, and is the asker's from then" {
        var t: Test = undefined;
        try t.init();
        defer t.deinit();
        const p = &t.plugins[0];
        const files = p.addSource("Files", .{}, .none);
        defer files.drop();
        var typed = entryOf(&.{hashOf(1)}, "", 1);
        typed.type = .from("Painting");
        var torn = entryOf(&.{hashOf(2)}, "", 1);
        torn.type = .from("Painting");
        files.list(&[_]W.AssetEntry{ typed, torn, entryOf(&.{pathOf("a/b.WTB")}, "", 1), entryOf(&.{pathOf("a/c.bin")}, "", 1) });
        const all: W.Images = .from(@as(*Images.Api, @ptrCast(p.things)));
        const first: Painter = .{ .images = all, .with = 10 };
        const second: Painter = .{ .images = all, .with = 20 };
        const one = p.handle(&[_]W.AssetType{ .{ .name = .from("wtb"), .isShown = false }, .{ .name = .from("painting"), .label = .from("Paintings") } }, .{ .picture = .init(&first, Painter.picture) });
        defer one.drop();
        const other = p.handle(&[_]W.AssetType{.{ .name = .from("WTB"), .label = .from("Textures") }}, .{ .picture = .init(&second, Painter.picture) });
        const a = t.arena.allocator();
        for (try t.assets.get(a, &.{ 0, 1, 2, 3 }), [_]bool{ true, true, true, false }) |x, is| try testing.expectEqual(is, x.isHandled);

        // As the newest says, and without some
        const there = try t.assets.allTypes(a);
        try testing.expectEqual(3, there.len);
        for (there, [_][]const u8{ "bin", "Paintings", "Textures" }, [_]u32{ 1, 2, 1 }) |x, label, count| {
            try testing.expectEqualStrings(label, x.label.slice());
            try testing.expectEqual(count, x.count);
            try testing.expect(x.isShown);
        }
        const but = [_]skry.String{ .from("wtb"), .from("painting") };
        var q = everything;
        q.without = .from(&but);
        try t.expectFound("a/c.bin, ", q);
        const in = try t.assets.foldersIn(a, "", false, &but);
        try testing.expectEqual(1, in.len);
        try testing.expectEqual(1, in[0].count);
        try testing.expectEqual(0, (try t.assets.foldersIn(a, "", false, &.{ .from("wtb"), .from("bin") })).len);

        try expectOpened(&t, 10, 0, 0, 0);
        try expectOpened(&t, error.Failed, 1, 0, 0);
        try expectOpened(&t, 20, 2, 0, 0);
        try expectOpened(&t, error.Unsupported, 3, 0, 0);
        try expectOpened(&t, error.NotFound, 9, 0, 0);
        other.drop();
        try expectOpened(&t, 10, 2, 0, 0);
    }

    test "what's in one with many is listed, copied, and each is opened by its id and layer" {
        var t: Test = undefined;
        try t.init();
        defer t.deinit();
        const p = &t.plugins[0];
        const files = p.addSource("Files", .{}, .none);
        defer files.drop();
        var all = [_]W.AssetEntry{ entryOf(&.{hashOf(1)}, "", 1), entryOf(&.{hashOf(2)}, "", 1), entryOf(&.{hashOf(3)}, "", 1) };
        all[0].type = .from("Set");
        all[1].type = .from("Set");
        all[2].type = .from("Painting");
        files.list(&all);
        const painter: Painter = .{ .images = .from(@as(*Images.Api, @ptrCast(p.things))), .with = 10 };
        const sets = p.handle(&[_]W.AssetType{.{ .name = .from("set") }}, .{ .picture = .init(&painter, Painter.picture), .items = .from(listPaintings), .read = .from(readPainting) });
        defer sets.drop();
        const alone = p.handle(&[_]W.AssetType{.{ .name = .from("painting") }}, .{ .picture = .init(&painter, Painter.picture) });
        defer alone.drop();

        const fiber_io = t.h.fibers.io();
        const there = (try rt.await(fiber_io, t.plugins[1].itemsAsync(0)));
        try testing.expectEqual(2, there.len);
        for (there, [_][]const u8{ "one 0", "one 1" }, 0..) |x, name, i| {
            try testing.expectEqual(i, x.id);
            try testing.expectEqualStrings(name, x.name.slice());
            try testing.expectEqualStrings("Normals", x.layers.slice()[1].slice());
        }
        try testing.expectError(error.Failed, rt.await(fiber_io, t.plugins[1].itemsAsync(1)));
        try testing.expectEqual(0, (try rt.await(fiber_io, t.plugins[1].itemsAsync(2))).len);
        try testing.expectError(error.NotFound, rt.await(fiber_io, t.plugins[1].itemsAsync(9)));
        try expectOpened(&t, 13, 0, 1, 1);
        const blob = try rt.await(fiber_io, t.plugins[1].readItemAsync(0, 1));
        defer blob.owner.drop();
        try testing.expectEqualStrings("b", blob.bytes.slice());
        try testing.expectError(error.NotFound, rt.await(fiber_io, t.plugins[1].readItemAsync(0, 2)));
        try testing.expectError(error.Unsupported, rt.await(fiber_io, t.plugins[1].readItemAsync(2, 0)));
    }

    test "a sound is the asker's own, and a plugin's own kind is lent till that plugin's gone" {
        var t: Test = undefined;
        try t.init();
        defer t.deinit();
        const p = &t.plugins[0];
        const files = p.addSource("Files", .{}, .none);
        files.list(&[_]W.AssetEntry{entryOf(&.{pathOf("a.noise")}, "", 1)});
        const audio = @import("lib_audio");
        const file = comptime audio.Wav.made(1, 16, 8000, &.{ 0, 0x40, 0, 0xC0 });
        const Noise = struct {
            audio: W.Audio,
            own: @import("../audio/Voice.zig").tests.Counting,

            fn sound(x: *@This(), _: W.Asset, _: W.ByteReader, item: u64) W.AssetError.Error!W.Sound {
                if (item == 1) return .from(&x.own);
                return x.audio.open(.{ .bytes = .from(file) }, .wav, .{}) catch error.Failed;
            }
        };
        var noise: Noise = .{ .audio = .from(@as(*@import("../audio/Audio.zig").Api, @ptrCast(p.things))), .own = .{ .length = 9, .runtime = p.things.tasks.runtime } };
        const handler = p.handle(&[_]W.AssetType{.{ .name = .from("noise") }}, .{ .sound = .init(&noise, Noise.sound) });
        const io = t.h.fibers.io();
        const there = (try t.assets.get(t.arena.allocator(), &.{0}))[0];
        try testing.expect(there.isHandled and there.hasSound and !there.hasPicture);
        try testing.expectError(error.Unsupported, rt.await(io, t.plugins[1].pictureAsync(0, 0, 0)));
        const opened = try rt.await(io, t.plugins[1].soundAsync(0, 0));
        defer opened.drop();
        const lent = try rt.await(io, t.plugins[1].soundAsync(0, 1));
        defer lent.drop();
        const dropped = try rt.await(io, t.plugins[1].soundAsync(0, 1));
        dropped.drop();
        try testing.expectEqual(1, noise.own.drops.load(.acquire));
        try testing.expectEqualStrings("PCM, 16 bit", opened.info().codec.slice());
        try testing.expectEqualStrings("counts", lent.info().codec.slice());
        {
            const some = try lent.read(3, 2);
            defer some.owner.drop();
            try testing.expectEqualSlices(f32, &.{ 3, 4 }, @alignCast(std.mem.bytesAsSlice(f32, some.bytes.slice())));
        }
        handler.drop();
        files.drop();
        t.h.plugins[0].unload();
        try testing.expectEqual(2, noise.own.drops.load(.acquire));
        try testing.expectError(error.Unsupported, lent.read(0, 1));
        const some = try opened.read(0, 9);
        defer some.owner.drop();
        try testing.expectEqual(8, some.bytes.len);
    }

    test "an animation is the asker's own" {
        var t: Test = undefined;
        try t.init();
        defer t.deinit();
        const p = &t.plugins[0];
        const files = p.addSource("Files", .{}, .none);
        files.list(&[_]W.AssetEntry{entryOf(&.{pathOf("a.dance")}, "", 1)});
        const Dance = struct {
            animations: W.Animations,

            fn animation(x: *@This(), _: W.Asset, _: W.ByteReader, item: u64) W.AssetError.Error!W.Animation {
                if (item == 1) return error.NotFound;
                return Animation.tests.sample(x.animations) catch error.Failed;
            }
        };
        var dance: Dance = .{ .animations = .from(@as(*Animation.Api, @ptrCast(p.things))) };
        const handler = p.handle(&[_]W.AssetType{.{ .name = .from("dance") }}, .{ .animation = .init(&dance, Dance.animation) });
        const io = t.h.fibers.io();
        const there = (try t.assets.get(t.arena.allocator(), &.{0}))[0];
        try testing.expect(there.hasAnimation and !there.hasSound);
        try testing.expectError(error.NotFound, rt.await(io, t.plugins[1].animationAsync(0, 1)));
        const opened = try rt.await(io, t.plugins[1].animationAsync(0, 0));
        defer opened.drop();
        handler.drop();
        files.drop();
        t.h.plugins[0].unload();
        try testing.expectEqual(2, opened.info().frames);
        try testing.expectEqual(2, opened.pose(0.5).len);
    }

    test "what plugins give in place of one, the newest first, till they stop" {
        var t: Test = undefined;
        try t.init();
        defer t.deinit();
        const game = &t.plugins[0];
        const mod = &t.plugins[1];
        var letters: Letters = .{};
        const files = game.addSource("Files", .{}, .init(&letters, Letters.opens));
        defer files.drop();
        files.list(&[_]W.AssetEntry{entryOf(&.{hashOf(1)}, "", 26)});
        const bytes: W.Bytes = .from(@as(*Bytes.Api, @ptrCast(mod.things)));
        const one = [_]W.AssetId{pathOf("Image\\one.txt")};
        const text = struct {
            fn expect(source: W.AssetSource, ids: []const W.AssetId, expected: ?[]const u8) !void {
                const r = source.replacement(ids) orelse return testing.expectEqual(null, expected);
                try testing.expectEqualStrings("example.second", r.plugin.slice());
                const blob = r.data.get() orelse return testing.expectEqualStrings(expected.?, "missing");
                defer blob.owner.drop();
                try testing.expectEqualStrings(expected.?, blob.bytes.slice());
            }
        }.expect;
        try text(files, &one, null);
        const first = mod.replace(pathOf("image/ONE.txt"), .of(.{ .data = try bytes.reader(.{ .bytes = .from("first"), .owner = .none }) }));
        for (0..2) |_| try text(files, &one, "first");
        try text(files, &.{pathOf("image/two.txt")}, null);

        const Answering = struct {
            bytes: W.Bytes,

            fn answer(x: *const @This(), request: W.AssetRequest) W.AssetAnswer {
                const path = request.ids.slice()[0].text.slice();
                if (std.mem.endsWith(u8, path, "gone.txt")) return .of(.missing);
                if (std.mem.endsWith(u8, path, "letters.txt")) return .of(.{ .asset = 0 });
                if (std.mem.endsWith(u8, path, "own.txt")) return .of(.nothing);
                return .of(.{ .data = x.bytes.reader(.{ .bytes = .from(request.source.slice()), .owner = .none }) catch return .of(.nothing) });
            }
        };
        const answering: Answering = .{ .bytes = bytes };
        const only = [_]skry.String{.from("txt")};
        const all = mod.intercept(.{ .folder = .from("image/"), .types = .from(&only) }, .init(&answering, Answering.answer));
        try text(files, &one, "Files");
        try text(files, &.{pathOf("image/more/gone.txt")}, "missing");
        try text(files, &.{pathOf("image/letters.txt")}, Letters.all);
        try text(files, &.{pathOf("image/own.txt")}, null);
        try text(files, &.{pathOf("images/two.txt")}, null);
        try text(files, &.{pathOf("image/two.dds")}, null);
        all.drop();
        try text(files, &one, "first");
        first.drop();
        try text(files, &one, null);
        try testing.expectEqual(0, letters.open);

        var use = useOf(&one, .loaded);
        use.replacedBy = .from("example.second");
        _ = files.used(use);
        try testing.expectEqualStrings("example.second", game.activity().slice()[0].replacedBy.slice());
    }

    test "a picture's made into the kind of file it replaces" {
        const images = @import("lib_images");
        var t: Test = undefined;
        try t.init();
        defer t.deinit();
        const a = t.arena.allocator();
        const Original = struct {
            bytes: W.Bytes,
            file: []const u8,

            fn open(x: *const @This(), _: []const W.AssetId) W.AssetError.Error!W.ByteReader {
                return x.bytes.reader(.{ .bytes = .from(x.file), .owner = .none }) catch error.Failed;
            }
        };
        const pixels: [16 * 16 * 4]u8 = @splat(255);
        const was = try images.withLevels(a, null, .{ .width = 16, .height = 16, .format = .r8g8b8a8_unorm, .levels = 1, .pixels = &pixels });
        const original: Original = .{ .bytes = .from(@as(*Bytes.Api, @ptrCast(t.plugins[0].things))), .file = try images.encode(a, null, try images.convert(a, null, was, .bc3_unorm), .dds) };
        const files = t.plugins[0].addSource("Files", .{}, .init(&original, Original.open));
        defer files.drop();
        const its: W.Images = .from(@as(*Images.Api, @ptrCast(t.plugins[1].things)));
        const picture_ = try its.make(.{ .size = .{ .width = 16, .height = 16 }, .format = .r8g8b8a8_unorm }, &pixels);
        const offer = t.plugins[1].replace(pathOf("a.dds"), .of(.{ .image = picture_ }));
        defer offer.drop();
        const blob = files.replacement(&.{pathOf("a.dds")}).?.data.get().?;
        defer blob.owner.drop();
        const got = try images.decode(a, blob.bytes.slice());
        try testing.expectEqual(.bc3_unorm, got.format);
        try testing.expectEqual(was.levels, got.levels);

        // One of another size, made from the original
        const Smaller = struct {
            images: W.Images,
            bytes: W.Bytes,

            fn answer(x: *const @This(), request: W.AssetRequest) W.AssetAnswer {
                return .of(.{ .image = x.made(request) catch return .of(.nothing) });
            }

            fn made(x: *const @This(), request: W.AssetRequest) !W.Image {
                const all = try x.bytes.readAll(request.original);
                defer all.owner.drop();
                const image = try x.images.decode(all.bytes.slice(), .r8g8b8a8_unorm);
                defer image.drop();
                const part = try image.cropped(.{ .x = 2, .y = 2, .width = 3, .height = 4 });
                defer part.drop();
                return part.resized(.{ .width = 5, .height = 9 });
            }
        };
        const smaller: Smaller = .{ .images = its, .bytes = .from(@as(*Bytes.Api, @ptrCast(t.plugins[1].things))) };
        const second = t.plugins[1].intercept(.{}, .init(&smaller, Smaller.answer));
        defer second.drop();
        const other = files.replacement(&.{pathOf("a.dds")}).?.data.get().?;
        defer other.owner.drop();
        const resized = try images.decode(a, other.bytes.slice());
        try testing.expectEqual(.bc3_unorm, resized.format);
        try testing.expectEqual(16, resized.width);
        try testing.expectEqual(16, resized.height);
        try testing.expectEqual(was.levels, resized.levels);
        try testing.expectEqualSlices(u8, got.pixels, resized.pixels);
    }
};

test {
    _ = tests;
}
