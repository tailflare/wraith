//! A plugin's `Wraith.Assets`, with the sources it adds.

const std = @import("std");
const os = @import("lib_os");
const copied = @import("lib_memory").copied;
const wraith = @import("wraith");
const rt = @import("skry_rt_zig");
const Answers = @import("../game/Answers.zig");
const jobs = @import("../jobs.zig");
const Images = @import("../graphics/Images.zig");
const Things = @import("../Things.zig");
const Assets = @import("Assets.zig");
const W = wraith.Wraith;
const Skry = wraith.Skry;
const skry = wraith.skry;

const PluginAssets = @This();

things: *Things,

/// Null in a test with none.
assets: ?*Assets,

pub fn addSource(p: *PluginAssets, title: skry.String, options: W.AssetSourceOptions, reads: Read) W.AssetSource {
    return .from(Source.create(p.assets, p.things, title.slice(), options, reads) catch {
        if (reads.table != null) reads.drop();
        return .none;
    });
}

const Read = Assets.Reader.Read;
const Error = W.AssetError.Error;
const Bytes = skry.Result(W.AssetError, Skry.Blob);

pub fn read(p: *PluginAssets, number: u32, offset: u64, size: u64) Skry.Promise(Bytes) {
    return jobs.start(p.things.tasks, Bytes, null, .{ p, number, offset, size }, struct {
        fn work(x: *PluginAssets, n: u32, from: u64, most: u64, held: std.mem.Allocator) Bytes {
            return .from(x.readNow(held, n, from, most));
        }
    }.work);
}

/// How much to read first if the size is unknown. Doubles each time.
const first_read = 1 << 20;

fn readNow(p: *PluginAssets, a: std.mem.Allocator, number: u32, offset: u64, most: u64) Error!Skry.Blob {
    const runtime = p.things.tasks.runtime;
    const from = (p.assets orelse return error.NotFound).readable(a, number) catch |err| return switch (err) {
        error.OutOfMemory => rt.explain(runtime, error.Failed, "out of memory", .{}),
        error.NotFound => error.NotFound,
        error.Unsupported => rt.explain(runtime, error.Unsupported, "its plugin can't read it, or is off", .{}),
    };
    defer from.reader.thing.unref();
    const wanted = if (from.size) |all| @min(most, all -| offset) else most;
    var size = if (from.size == null) @min(wanted, first_read) else wanted;
    while (true) : (size = @min(wanted, size *| 2)) {
        var blob = runtime.blob(std.math.cast(usize, size) orelse std.math.maxInt(usize));
        if (blob.owner.table == null) return rt.explain(runtime, error.Failed, "out of memory for {d} bytes", .{size});
        errdefer blob.owner.drop();
        const there = try p.readInto(a, from, offset, @constCast(blob.bytes.slice()));
        if (there == size and size < wanted) {
            blob.owner.drop();
            continue;
        }
        blob.bytes = .from(blob.bytes.slice()[0..there]);
        return blob;
    }
}

/// With its source's own reading, as that plugin's code.
fn readInto(p: *PluginAssets, a: std.mem.Allocator, from: Assets.Readable, offset: u64, into: []u8) Error!usize {
    const c = &from.reader.read;
    const runtime = p.things.tasks.runtime;
    if (!c.enter()) return rt.explain(runtime, error.Unsupported, "its plugin is off", .{});
    defer c.leave();
    const Reading = struct { reader: *Assets.Reader, a: std.mem.Allocator, ids: []const W.AssetId, offset: u64, into: []u8, there: u64 = 0, err: ?anyerror = null, why: []const u8 = "" };
    var r: Reading = .{ .reader = from.reader, .a = a, .ids = from.ids, .offset = offset, .into = into };
    c.things.tasks.runInGame(&r, struct {
        fn run(x: *Reading) void {
            x.there = x.reader.read.invoke(.{ skry.ConstSlice(W.AssetId).from(x.ids), x.offset, skry.Slice(u8).from(x.into) }).get() catch |err| {
                x.err = err;
                x.why = x.a.dupe(u8, rt.explanation(x.reader.read.things.tasks.runtime, err)) catch "";
                return;
            };
        }
    }.run);
    return explained(runtime, r.err orelse return @intCast(@min(r.there, into.len)), r.why);
}

const Pictured = skry.Result(W.AssetError, W.Image);

pub fn open(p: *PluginAssets, number: u32, item: u64, layer: u32) Skry.Promise(Pictured) {
    return jobs.start(p.things.tasks, Pictured, null, .{ p, number, item, layer }, struct {
        fn work(x: *PluginAssets, n: u32, i: u64, l: u32, held: std.mem.Allocator) Pictured {
            return .from(x.openNow(held, n, i, l));
        }
    }.work);
}

fn openNow(p: *PluginAssets, a: std.mem.Allocator, number: u32, item: u64, layer: u32) Error!W.Image {
    const runtime = p.things.tasks.runtime;
    const handled = try p.handlerOf(a, number);
    defer handled.by.thing.unref();
    const image = try p.ask(a, &handled.by.open, .{ handled.asset, item, layer });
    return Images.handOver(image, p.things) catch |err| switch (err) {
        error.OutOfMemory => rt.explain(runtime, error.Failed, "out of memory", .{}),
        error.Closing => rt.explain(runtime, error.Failed, "the plugin's unloading", .{}),
        error.NotOurs => rt.explain(runtime, error.Failed, "the plugin returned an image that isn't from `Images`", .{}),
    };
}

const Listed = skry.Result(W.AssetError, skry.ConstSlice(W.AssetItem));

pub fn items(p: *PluginAssets, number: u32) Skry.Promise(Listed) {
    return jobs.start(p.things.tasks, Listed, null, .{ p, number }, struct {
        fn work(x: *PluginAssets, n: u32, held: std.mem.Allocator) Listed {
            return .from(x.itemsNow(held, n));
        }
    }.work);
}

fn itemsNow(p: *PluginAssets, a: std.mem.Allocator, number: u32) Error!skry.ConstSlice(W.AssetItem) {
    const handled = try p.handlerOf(a, number);
    defer handled.by.thing.unref();
    var adding: Adding = .{ .a = a };
    try p.ask(a, if (handled.by.items) |*c| c else return .empty, .{ handled.asset, W.AssetItems.from(&adding) });
    if (adding.is_short) return rt.explain(p.things.tasks.runtime, error.Failed, "out of memory", .{});
    return .from(adding.all.items);
}

/// A `Wraith.AssetItems` that copies into `a`.
const Adding = struct {
    a: std.mem.Allocator,
    all: std.ArrayList(W.AssetItem) = .empty,
    is_short: bool = false,

    pub fn add(x: *Adding, given: skry.ConstSlice(W.AssetItem)) void {
        const copy = copied(x.a, given) catch return x.short();
        x.all.appendSlice(x.a, copy.slice()) catch return x.short();
    }

    fn short(x: *Adding) void {
        x.is_short = true;
    }
};

/// What handles an asset, with a reference to its `thing`, and the asset, in `a`.
fn handlerOf(p: *PluginAssets, a: std.mem.Allocator, number: u32) Error!struct { by: *Assets.Handler, asset: W.Asset } {
    const runtime = p.things.tasks.runtime;
    const x = p.assets orelse return error.NotFound;
    const all = x.get(a, &.{number}) catch return rt.explain(runtime, error.Failed, "out of memory", .{});
    if (all.len == 0) return error.NotFound;
    const by = x.handlerOf(number) orelse return rt.explain(runtime, error.Unsupported, "no plugin handles this type", .{});
    return .{ .by = by, .asset = all[0] };
}

/// Calls a handler's, as that plugin's code.
fn ask(p: *PluginAssets, a: std.mem.Allocator, c: anytype, args: anytype) Error!Given(@TypeOf(c.*)) {
    const runtime = p.things.tasks.runtime;
    if (!c.enter()) return rt.explain(runtime, error.Unsupported, "the plugin for it is off", .{});
    defer c.leave();
    const Asking = struct { c: @TypeOf(c), a: std.mem.Allocator, args: @TypeOf(args), given: Given(@TypeOf(c.*)) = undefined, err: ?anyerror = null, why: []const u8 = "" };
    var asking: Asking = .{ .c = c, .a = a, .args = args };
    c.things.tasks.runInGame(&asking, struct {
        fn run(x: *Asking) void {
            const answer = x.c.invoke(x.args);
            x.given = (if (@TypeOf(x.given) == void) answer.check() else answer.get()) catch |err| {
                x.err = err;
                x.why = x.a.dupe(u8, rt.explanation(x.c.things.tasks.runtime, err)) catch "";
                return;
            };
        }
    }.run);
    return explained(runtime, asking.err orelse return asking.given, asking.why);
}

/// What one of a handler's gives.
fn Given(comptime Callback: type) type {
    return if (Callback == Things.Callback(Assets.Handler.Open)) W.Image else void;
}

fn explained(runtime: rt.Runtime, err: anyerror, why: []const u8) Error {
    const as: Error = switch (err) {
        error.NotFound => error.NotFound,
        error.Unsupported => error.Unsupported,
        else => error.Failed,
    };
    return if (why.len > 0) rt.explain(runtime, as, "{s}", .{why}) else as;
}

pub fn handle(p: *PluginAssets, handled: skry.ConstSlice(W.AssetType), opens: Assets.Handler.Open, lists: Assets.Handler.Items) Skry.Owned {
    return .from(Handler.create(p.assets, p.things, handled.slice(), opens, lists) catch {
        opens.drop();
        if (lists.table != null) lists.drop();
        return .none;
    });
}

const Found = skry.ConstSlice(u32);

pub fn find(p: *PluginAssets, query: W.AssetQuery) Skry.Promise(Found) {
    return jobs.start(p.things.tasks, Found, null, .{ p, query }, struct {
        fn work(x: *PluginAssets, q: W.AssetQuery, held: std.mem.Allocator) Found {
            const assets = x.assets orelse return .empty;
            return .from(assets.find(held, q) catch return .empty);
        }
    }.work);
}

pub fn get(p: *PluginAssets, numbers: skry.ConstSlice(u32)) skry.ConstSlice(W.Asset) {
    const x = p.assets orelse return .empty;
    const a = Answers.fresh() catch return .empty;
    return .from(x.get(a, numbers.slice()) catch return .empty);
}

pub fn folders(p: *PluginAssets, path: skry.String, is_unnamed: bool, without: skry.ConstSlice(skry.String)) skry.ConstSlice(W.AssetFolder) {
    const x = p.assets orelse return .empty;
    const a = Answers.fresh() catch return .empty;
    return .from(x.foldersIn(a, path.slice(), is_unnamed, without.slice()) catch return .empty);
}

pub fn types(p: *PluginAssets) skry.ConstSlice(W.AssetTypeInfo) {
    const x = p.assets orelse return .empty;
    const a = Answers.fresh() catch return .empty;
    return .from(x.allTypes(a) catch return .empty);
}

pub fn forgetNames(p: *PluginAssets, numbers: skry.ConstSlice(u32)) void {
    if (p.assets) |x| x.forget(numbers.slice());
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

    /// Owns `opens` and `lists` once made.
    fn create(assets: ?*Assets, things: *Things, handled: []const W.AssetType, opens: Assets.Handler.Open, lists: Assets.Handler.Items) error{ OutOfMemory, Closing, NoAssets }!*Handler {
        const x = assets orelse return error.NoAssets;
        const h = try x.a.create(Handler);
        errdefer x.a.destroy(h);
        h.* = .{ .thing = .{ .things = things, .end = end, .destroy = destroy }, .assets = x, .arena = .init(x.a), .handler = undefined };
        errdefer h.arena.deinit();
        const a = h.arena.allocator();
        h.handler = .{ .thing = &h.thing, .types = (try copied(a, skry.ConstSlice(W.AssetType).from(handled))).slice(), .open = .init(things, opens), .items = if (lists.table != null) .init(things, lists) else null };
        errdefer {
            h.handler.open.forget();
            if (h.handler.items) |*c| c.forget();
        }
        // Before it's tracked by the plugin, as a refusal removes it
        try x.addHandler(&h.handler, &h.is_over);
        errdefer x.unhandle(&h.handler);
        try things.add(&h.thing);
        return h;
    }

    pub fn drop(h: *Handler) void {
        h.thing.drop();
    }

    fn of(t: *Things.Thing) *Handler {
        return @alignCast(@fieldParentPtr("thing", t));
    }

    fn end(t: *Things.Thing) void {
        const h = of(t);
        h.is_over.store(true, .release);
        h.assets.unhandle(&h.handler);
        h.handler.open.end();
        if (h.handler.items) |*c| c.end();
    }

    fn destroy(t: *Things.Thing) void {
        const h = of(t);
        h.arena.deinit();
        h.assets.a.destroy(h);
    }
};

/// A `Wraith.AssetSource`.
const Source = struct {
    thing: Things.Thing,
    assets: *Assets,

    /// Its place among them.
    source: u16,

    is_over: os.atomic.Value(bool) = .init(false),
    reader: ?Assets.Reader = null,

    /// Owns `reads` once made.
    fn create(assets: ?*Assets, things: *Things, title: []const u8, options: W.AssetSourceOptions, reads: Read) error{ OutOfMemory, TooMany, Closing, NoAssets }!*Source {
        const x = assets orelse return error.NoAssets;
        const s = try x.a.create(Source);
        errdefer x.a.destroy(s);
        s.* = .{ .thing = .{ .things = things, .end = end, .destroy = destroy }, .assets = x, .source = try x.sourceOf(things.id, title, options.savesNames) };
        if (reads.table != null) s.reader = .{ .thing = &s.thing, .read = .init(things, reads) };
        errdefer if (s.reader) |*r| r.read.forget();
        try things.add(&s.thing);
        if (s.reader) |*r| x.setReader(s.source, r, &s.is_over);
        return s;
    }

    /// What there isn't the memory for is left out.
    pub fn list(s: *Source, entries: skry.ConstSlice(W.AssetEntry)) void {
        if (!s.is_over.load(.acquire)) s.assets.list(s.source, entries.slice()) catch {};
    }

    pub fn used(s: *Source, use: W.AssetUse) u64 {
        return if (s.is_over.load(.acquire)) 0 else s.assets.used(s.source, use);
    }

    pub fn finished(s: *Source, use: u64, outcome: W.AssetOutcome) void {
        if (!s.is_over.load(.acquire)) s.assets.finished(s.source, use, outcome);
    }

    pub fn remove(s: *Source, keys: skry.ConstSlice(u64)) void {
        if (!s.is_over.load(.acquire)) s.assets.remove(s.source, keys.slice());
    }

    pub fn unloaded(s: *Source, keys: skry.ConstSlice(u64)) void {
        if (!s.is_over.load(.acquire)) s.assets.unloaded(s.source, keys.slice());
    }

    pub fn drop(s: *Source) void {
        s.thing.drop();
    }

    fn of(t: *Things.Thing) *Source {
        return @alignCast(@fieldParentPtr("thing", t));
    }

    fn end(t: *Things.Thing) void {
        const s = of(t);
        s.is_over.store(true, .release);
        const r = if (s.reader) |*r| r else return;
        s.assets.leave(s.source, r);
        r.read.end();
    }

    fn destroy(t: *Things.Thing) void {
        const s = of(t);
        s.assets.a.destroy(s);
    }
};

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
        for (try t.assets.get(a, try t.assets.find(a, q))) |x| {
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

test "what a source says is remembered, as one asset by its key, and after its plugin's gone" {
    var t: Test = undefined;
    try t.init();
    defer t.deinit();
    const first = &t.plugins[0];
    const second = &t.plugins[1];
    const files = first.addSource(.from("Files"), .{}, .none);
    const others = second.addSource(.from("Files"), .{}, .none);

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

    const all = first.get(.from(&[_]u32{ 0, 1, 2 })).slice();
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
    try testing.expectEqual(null, second.addSource(.from("Late"), .{}, .none).table);
    const again = first.addSource(.from("Files"), .{}, .none);
    defer again.drop();
    _ = again.used(use);
    try testing.expectEqual(3, first.get(.from(&[_]u32{0})).slice()[0].asks);
}

test "one that finishes once its time's forgotten still counts" {
    var t: Test = undefined;
    try t.init();
    defer t.deinit();
    const x = &t.assets;
    const source = try x.sourceOf("example.first", "Files", false);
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

test "what there is is found by folder, by text and by use, and goes in its folder once it's named" {
    var t: Test = undefined;
    try t.init();
    defer t.deinit();
    const p = &t.plugins[0];
    const files = p.addSource(.from("Files"), .{ .savesNames = true }, .none);
    defer files.drop();
    const mesh = [_]W.AssetId{ hashOf(0xA), pathOf("model/pl/A.mesh") };
    const texture = [_]W.AssetId{ hashOf(0xB), pathOf("model/b.tex") };
    files.list(.from(&[_]W.AssetEntry{ entryOf(&mesh, "loose", 30), entryOf(&texture, "loose", 20) }));
    files.list(.from(&[_]W.AssetEntry{ entryOf(&.{hashOf(0xC)}, "data.1", 10), entryOf(&.{hashOf(0xD)}, "data.1", 40) }));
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
    files.unloaded(.from(&[_]u64{named[0].value}));
    try t.expectFound("", q);
    q.show = .used;
    try t.expectFound("model/pl/c.mesh, ", q);
    const now = (try t.assets.get(t.arena.allocator(), &.{2}))[0];
    try testing.expectEqual(10, now.size.get().?);
    try testing.expectEqualStrings("data.1", now.from.slice());

    // Forgotten, except listed names, until used again
    try testing.expectEqual(W.AssetNaming.used, now.naming);
    p.forgetNames(.from(&[_]u32{ 0, 2 }));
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
    const others = t.plugins[1].addSource(.from("Files"), .{ .savesNames = true }, .none);
    defer others.drop();
    others.list(.from(&[_]W.AssetEntry{entryOf(&.{hashOf(0xC)}, "", 1)}));
    q = everything;
    q.text = .from("c.mesh");
    try t.expectFound("model/pl/c.mesh, model/pl/c.mesh, ", q);
}

test "a listing replaces what its key had, and a removed one is gone till it's listed or used again" {
    var t: Test = undefined;
    try t.init();
    defer t.deinit();
    const p = &t.plugins[0];
    const files = p.addSource(.from("Files"), .{}, .none);
    defer files.drop();
    var one = entryOf(&.{pathOf("a/one.tex")}, "", 1);
    one.key = 5;
    one.type = .from("Texture2D");
    var other = entryOf(&.{pathOf("a/other.tex")}, "", 2);
    other.key = 6;
    files.list(.from(&[_]W.AssetEntry{ one, other }));
    one.ids = .from(&[_]W.AssetId{ hashOf(1), pathOf("b/one.tex") });
    files.list(.from(&[_]W.AssetEntry{one}));
    try t.expectFound("b/one.tex, a/other.tex, ", everything);
    try testing.expectEqual(5, p.get(.from(&[_]u32{0})).slice()[0].key);

    // A use's type doesn't replace a listed one
    var as_object = useOf(&.{pathOf("b/one.tex")}, .loaded);
    as_object.key = 5;
    as_object.type = .from("Object");
    _ = files.used(as_object);
    try testing.expectEqualStrings("Texture2D", p.get(.from(&[_]u32{0})).slice()[0].type.slice());

    files.remove(.from(&[_]u64{ 6, 9 }));
    try t.expectFound("b/one.tex, ", everything);
    try t.expectFolders("b 1, ", "", false);
    try testing.expectEqual(0, p.get(.from(&[_]u32{1})).len);
    var use = useOf(&.{pathOf("a/other.tex")}, .loaded);
    use.key = 6;
    _ = files.used(use);
    try t.expectFound("b/one.tex, a/other.tex, ", everything);
}

test "a listing can say one's loaded, and only unloaded clears it" {
    var t: Test = undefined;
    try t.init();
    defer t.deinit();
    const files = t.plugins[0].addSource(.from("Files"), .{}, .none);
    defer files.drop();
    var one = entryOf(&.{pathOf("a/one.tex")}, "", 1);
    one.isLoaded = true;
    files.list(.from(&[_]W.AssetEntry{one}));
    var q = everything;
    q.show = .loaded;
    try t.expectFound("a/one.tex, ", q);
    one.isLoaded = false;
    files.list(.from(&[_]W.AssetEntry{one}));
    try t.expectFound("a/one.tex, ", q);
    files.unloaded(.from(&[_]u64{one.key}));
    try t.expectFound("", q);
}

const Letters = struct {
    /// What it says it has.
    const all = "abcdefghijklmnopqrstuvwxyz";

    fn read(_: *const Letters, ids: skry.ConstSlice(W.AssetId), offset: u64, into: skry.Slice(u8)) skry.Result(W.AssetError, u64) {
        if (ids.slice()[0].value == 2) return .from(error.Failed);
        const from = all[@min(offset, all.len)..];
        const n = @min(from.len, into.len);
        @memcpy(into.slice()[0..n], from[0..n]);
        return .from(@as(u64, n));
    }
};

fn expectRead(t: *Test, expected: Error![]const u8, number: u32, offset: u64, size: u64) !void {
    const got = (try rt.await(t.h.fibers.io(), t.plugins[1].read(number, offset, size))).get();
    const bytes = expected catch |err| return testing.expectError(err, got);
    const blob = try got;
    defer blob.owner.drop();
    try testing.expectEqualStrings(bytes, blob.bytes.slice());
}

test "one's read by its source, in part or whole, while that's here" {
    var t: Test = undefined;
    try t.init();
    defer t.deinit();
    const letters: Letters = .{};
    const files = t.plugins[0].addSource(.from("Files"), .{}, .init(&letters, Letters.read));
    const others = t.plugins[0].addSource(.from("Others"), .{}, .none);
    defer others.drop();
    files.list(.from(&[_]W.AssetEntry{ entryOf(&.{hashOf(1)}, "", 26), entryOf(&.{hashOf(2)}, "", 5) }));
    // Its size isn't known
    _ = files.used(useOf(&.{hashOf(3)}, .loaded));
    others.list(.from(&[_]W.AssetEntry{entryOf(&.{hashOf(1)}, "", 26)}));
    const known = (try t.assets.get(t.arena.allocator(), &.{ 0, 3 }));
    try testing.expect(known[0].isReadable and !known[1].isReadable);

    const whole = std.math.maxInt(u64);
    try expectRead(&t, Letters.all, 0, 0, whole);
    try expectRead(&t, "cde", 0, 2, 3);
    try expectRead(&t, "z", 0, 25, 10);
    try expectRead(&t, "", 0, 30, 10);
    try expectRead(&t, Letters.all, 2, 0, whole);
    try expectRead(&t, error.Failed, 1, 0, 5);
    try expectRead(&t, error.Unsupported, 3, 0, 5);
    try expectRead(&t, error.NotFound, 9, 0, 5);
    files.drop();
    try expectRead(&t, error.Unsupported, 0, 0, 5);
}

const Painter = struct {
    images: W.Images,
    with: u8,

    fn open(x: *const Painter, asset: W.Asset, item: u64, layer: u32) skry.Result(W.AssetError, W.Image) {
        if (asset.ids.slice()[0].value == 2) return .from(error.Failed);
        const pixel: [4]u8 = @splat(x.with + @as(u8, @intCast(item * 2 + layer)));
        return .from(x.images.make(.{ .size = .{ .width = 1, .height = 1 }, .format = .r8g8b8a8_unorm }, .from(&pixel)).get() catch return .from(error.Failed));
    }
};

/// In a set, as two paintings with two layers each.
fn listPaintings(asset: W.Asset, into: W.AssetItems) W.AssetError {
    if (asset.ids.slice()[0].value == 2) return .Failed;
    const layers = [_]skry.String{ .from("Colour"), .from("Normals") };
    for (0..2) |i| {
        var name: [8]u8 = undefined;
        into.add(.from(&[_]W.AssetItem{.{ .id = i, .name = .from(std.fmt.bufPrint(&name, "one {d}", .{i}) catch unreachable), .size = .from(@as(@import("lib_math").Size, .{ .width = 1, .height = 1 })), .layers = .from(&layers) }}));
    }
    return @fromBackingInt(0);
}

fn expectOpened(t: *Test, expected: Error!u8, number: u32, item: u64, layer: u32) !void {
    const got = (try rt.await(t.h.fibers.io(), t.plugins[1].open(number, item, layer))).get();
    const with = expected catch |err| return testing.expectError(err, got);
    const image = try got;
    defer image.drop();
    try testing.expectEqual(with, image.pixels().slice()[0]);
}

test "one's opened by the newest that handles its type, and is the asker's from then" {
    var t: Test = undefined;
    try t.init();
    defer t.deinit();
    const p = &t.plugins[0];
    const files = p.addSource(.from("Files"), .{}, .none);
    defer files.drop();
    var typed = entryOf(&.{hashOf(1)}, "", 1);
    typed.type = .from("Painting");
    var torn = entryOf(&.{hashOf(2)}, "", 1);
    torn.type = .from("Painting");
    files.list(.from(&[_]W.AssetEntry{ typed, torn, entryOf(&.{pathOf("a/b.WTB")}, "", 1), entryOf(&.{pathOf("a/c.bin")}, "", 1) }));
    const all: W.Images = .from(@as(*Images.Api, @ptrCast(p.things)));
    const first: Painter = .{ .images = all, .with = 10 };
    const second: Painter = .{ .images = all, .with = 20 };
    const one = p.handle(.from(&[_]W.AssetType{ .{ .name = .from("wtb"), .isShown = false }, .{ .name = .from("painting"), .label = .from("Paintings") } }), .init(&first, Painter.open), .none);
    defer one.drop();
    const other = p.handle(.from(&[_]W.AssetType{.{ .name = .from("WTB"), .label = .from("Textures") }}), .init(&second, Painter.open), .none);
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
    const files = p.addSource(.from("Files"), .{}, .none);
    defer files.drop();
    var all = [_]W.AssetEntry{ entryOf(&.{hashOf(1)}, "", 1), entryOf(&.{hashOf(2)}, "", 1), entryOf(&.{hashOf(3)}, "", 1) };
    all[0].type = .from("Set");
    all[1].type = .from("Set");
    all[2].type = .from("Painting");
    files.list(.from(&all));
    const painter: Painter = .{ .images = .from(@as(*Images.Api, @ptrCast(p.things))), .with = 10 };
    const sets = p.handle(.from(&[_]W.AssetType{.{ .name = .from("set") }}), .init(&painter, Painter.open), .from(listPaintings));
    defer sets.drop();
    const alone = p.handle(.from(&[_]W.AssetType{.{ .name = .from("painting") }}), .init(&painter, Painter.open), .none);
    defer alone.drop();

    const fiber_io = t.h.fibers.io();
    const there = (try (try rt.await(fiber_io, t.plugins[1].items(0))).get()).slice();
    try testing.expectEqual(2, there.len);
    for (there, [_][]const u8{ "one 0", "one 1" }, 0..) |x, name, i| {
        try testing.expectEqual(i, x.id);
        try testing.expectEqualStrings(name, x.name.slice());
        try testing.expectEqualStrings("Normals", x.layers.slice()[1].slice());
    }
    try testing.expectError(error.Failed, (try rt.await(fiber_io, t.plugins[1].items(1))).get());
    try testing.expectEqual(0, (try (try rt.await(fiber_io, t.plugins[1].items(2))).get()).len);
    try testing.expectError(error.NotFound, (try rt.await(fiber_io, t.plugins[1].items(9))).get());
    try expectOpened(&t, 13, 0, 1, 1);
}
