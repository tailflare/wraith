//! The game's assets, their folders and recent use. There can be hundreds of thousands, so entries are small and scans let go of the lock.

const std = @import("std");
const os = @import("lib_os");
const wraith = @import("wraith");
const rt = @import("skry_rt_zig");
const Ring = @import("lib_memory").Ring;
const StringPool = @import("lib_memory").StringPool;
const Names = @import("Names.zig");
const Offers = @import("Offers.zig");
const ByName = @import("ByName.zig");
const Row = ByName.Row;
const Tasks = @import("../Tasks.zig");
const Things = @import("../Things.zig");
const W = wraith.Wraith;
const skry = wraith.skry;
const Skry = wraith.Skry;
const Allocator = std.mem.Allocator;

const Assets = @This();

/// How many times are remembered.
pub const most = 4096;

/// How many are looked through at a time.
pub const stride = 1024;

const none = std.math.maxInt(u32);
const unknown_size = std.math.maxInt(u64);

a: Allocator,
lock: os.sync.RwLock = .{},

/// By its source and its key.
all: std.array_hash_map.Auto(Key, Asset) = .empty,

/// Their numbers by `hashOf` each id. It can be one that's gone.
by_id: std.hash_map.Auto(u64, u32) = .empty,

by_name: ByName = .{},
uses: std.ArrayList(Use) = .empty,
sources: std.ArrayList(Source) = .empty,

/// The newest last.
handlers: std.ArrayList(*Handler) = .empty,

offers: Offers = .{},

/// Type, scope and source names, as they repeat a lot. The first is empty.
words: StringPool,

/// Folders by path. The first is the root, and each comes after its parent.
folders: std.array_hash_map.String(Folder) = .empty,

/// How many with no name are from each of `words`.
unnamed: std.array_hash_map.Auto(u32, u32) = .empty,

/// The number of assets per type and per folder, including subfolders.
types: std.array_hash_map.Auto(u32, u32) = .empty,
typed: std.hash_map.Auto(Spot, u32) = .empty,

/// The rest of their text, which stays as long as this does.
texts: std.heap.ArenaAllocator,

names: Names,

/// Whether something's looked at what there is, changed under `looking`.
is_looked_at: os.atomic.Value(bool) = .init(false),

looking: os.sync.Mutex = .{},

/// Told once something does.
wanting: Things.Watches(Tasks.Work) = .{},

changed: os.atomic.Value(u32) = .init(0),
done: Ring(Done),

const Source = struct {
    plugin: []const u8,
    title: []const u8,
    saves_names: bool,

    /// The types it reads, or empty for all. In `a`.
    reads: []const []const u8 = &.{},

    /// Whose reading it has, while it's here.
    reader: ?*Reader = null,

    /// Null if it can't read a `type_`.
    fn readerOf(s: *const Source, type_: []const u8) ?*Reader {
        if (s.reads.len == 0) return s.reader;
        for (s.reads) |one| if (std.ascii.eqlIgnoreCase(one, type_)) return s.reader;
        return null;
    }

    fn free(s: *Source, a: Allocator) void {
        for (s.reads) |one| a.free(one);
        a.free(s.reads);
    }
};

/// How to read a source's assets.
pub const Reader = struct {
    /// Keeps it there.
    thing: *Things.Thing,

    open: Things.Callback(Open),

    /// What it has open for others, under `lock`.
    opened: std.DoublyLinkedList = .{},

    lock: os.sync.Mutex = .{},

    pub const Open = @typeInfo(@TypeOf(W.Assets.addSource)).@"fn".param_types[3].?;
};

const Key = struct { source: u16, key: u64 };

const Asset = struct {
    ids: []const W.AssetId,
    size: u64 = unknown_size,

    /// In `words`.
    type: u32,

    from: u32,

    /// In `uses`, or `none`.
    use: u32 = none,

    place: Place = .nowhere,

    /// The lowercase type it was counted as, in `words`. Defaults to the path's extension.
    counted: u32 = 0,

    source: u16,
    kind: W.AssetKind,
    listed: bool = false,

    /// Its source removed it.
    removed: bool = false,

    naming: W.AssetNaming,
};

/// Where it's counted.
const Place = union(enum) {
    /// It doesn't exist.
    nowhere,

    folder: u32,

    /// It has no name, and this is where it's from.
    unnamed: u32,
};

const Spot = struct { place: Place, type: u32 };

const Use = struct {
    asks: u32 = 0,
    loads: u32 = 0,
    misses: u32 = 0,
    checks: u32 = 0,
    last: u64 = 0,
    missing: bool = false,
    loaded: bool = false,

    /// The thread its replacement went to as a file, and whose it was, in `words`. For the next `used` there.
    given_to: u32 = 0,
    given_by: u32 = 0,
};

const Folder = struct {
    parent: u32,
    count: u32 = 0,

    /// The last folder added in it, and the one added before this in its parent. Or `none`.
    newest: u32 = none,
    older: u32 = none,
};

const Done = struct {
    number: u64,
    at: u64,
    thread: u32,
    count: u32 = 1,
    asset: u32,
    outcome: W.AssetOutcome,
    only_checked: bool,

    /// Who replaced it, in `words`.
    replaced_by: u32 = 0,

    took: u64 = 0,
};

pub fn init(a: Allocator) error{OutOfMemory}!Assets {
    var x: Assets = .{ .a = a, .words = .init(a), .texts = .init(a), .names = .init(a), .done = try .init(a, most) };
    errdefer x.deinit();
    _ = try x.words.number("");
    try x.folders.put(a, "", .{ .parent = none });
    return x;
}

pub fn deinit(x: *Assets) void {
    x.all.deinit(x.a);
    x.by_id.deinit(x.a);
    x.by_name.deinit(x.a);
    x.uses.deinit(x.a);
    for (x.sources.items) |*s| s.free(x.a);
    x.sources.deinit(x.a);
    x.handlers.deinit(x.a);
    x.offers.deinit();
    x.words.deinit();
    x.folders.deinit(x.a);
    x.unnamed.deinit(x.a);
    x.types.deinit(x.a);
    x.typed.deinit(x.a);
    x.texts.deinit();
    x.names.deinit();
    x.done.deinit(x.a);
    x.wanting.deinit(x.a);
}

/// `text`, for as long as this lasts. Empty if there's no memory.
pub fn keep(x: *Assets, text: []const u8) []const u8 {
    x.lock.lock();
    defer x.lock.unlock();
    return x.words.at(x.words.number(text) catch return "");
}

/// A source's name.
pub fn titleOf(x: *Assets, source: u16) []const u8 {
    x.lock.lock();
    defer x.lock.unlock();
    return x.sources.items[source].title;
}

/// The place in `sources` of a plugin's with this title.
pub fn sourceOf(x: *Assets, plugin: []const u8, title: []const u8, options: W.AssetSourceOptions) error{ OutOfMemory, TooMany }!u16 {
    x.lock.lock();
    defer x.lock.unlock();
    var made: Source = .{ .plugin = plugin, .title = title, .saves_names = options.savesNames, .reads = try copyTexts(x.a, options.reads.slice()) };
    errdefer made.free(x.a);
    for (x.sources.items, 0..) |*s, i| if (std.mem.eql(u8, s.plugin, plugin) and std.mem.eql(u8, s.title, title)) {
        s.free(x.a);
        s.saves_names = made.saves_names;
        s.reads = made.reads;
        return @intCast(i);
    };
    const i = std.math.cast(u16, x.sources.items.len) orelse return error.TooMany;
    const texts = x.texts.allocator();
    made.plugin = try texts.dupe(u8, plugin);
    made.title = try texts.dupe(u8, title);
    try x.sources.append(x.a, made);
    return i;
}

fn copyTexts(a: Allocator, texts: []const skry.String) error{OutOfMemory}![]const []const u8 {
    const out = try a.alloc([]const u8, texts.len);
    errdefer a.free(out);
    for (texts, out, 0..) |text, *to, i| to.* = a.dupe(u8, text.slice()) catch |err| {
        for (out[0..i]) |one| a.free(one);
        return err;
    };
    return out;
}

/// Sets the reader for `source`, unless it has ended, as `leave` may already have run.
pub fn setReader(x: *Assets, source: u16, reader: *Reader, is_over: *const os.atomic.Value(bool)) void {
    x.lock.lock();
    defer x.lock.unlock();
    if (!is_over.load(.acquire)) x.sources.items[source].reader = reader;
}

/// Nothing new is read with it, unless another's is there already.
pub fn leave(x: *Assets, source: u16, reader: *Reader) void {
    x.lock.lock();
    defer x.lock.unlock();
    const s = &x.sources.items[source];
    if (s.reader == reader) s.reader = null;
}

/// Something looks at what there is.
pub fn look(x: *Assets) void {
    if (x.is_looked_at.load(.acquire)) return;
    x.looking.lock();
    defer x.looking.unlock();
    if (x.is_looked_at.swap(true, .acq_rel)) return;
    x.wanting.tell({}, Things.anyWatch);
}

/// Calls `run` in a task of its plugin's at the first `look`. Owns it once made.
pub fn whenLooked(x: *Assets, things: *Things, run: Tasks.Work) error{ OutOfMemory, Closing }!Skry.Owned {
    x.looking.lock();
    defer x.looking.unlock();
    const made = try x.wanting.add(x.a, things, run);
    if (x.is_looked_at.load(.acquire)) x.wanting.tell(run, struct {
        fn is(one: Tasks.Work, other: *const Tasks.Work) bool {
            return std.meta.eql(one, other.*);
        }
    }.is);
    return made;
}

/// Shows assets of some types.
pub const Handler = struct {
    thing: *Things.Thing,

    types: []const W.AssetType,

    /// Null for what it doesn't do, as with the rest.
    picture: ?Things.Callback(@FieldType(W.AssetHandler, "picture")),
    sound: ?Things.Callback(@FieldType(W.AssetHandler, "sound")),
    animation: ?Things.Callback(@FieldType(W.AssetHandler, "animation")),
    items: ?Things.Callback(@FieldType(W.AssetHandler, "items")),
    read: ?Things.Callback(@FieldType(W.AssetHandler, "read")),

    fn typeNamed(h: *const Handler, t: []const u8) ?*const W.AssetType {
        for (h.types) |*one| if (std.ascii.eqlIgnoreCase(one.name.slice(), t)) return one;
        return null;
    }
};

/// Adds a handler, asked before earlier ones, unless it has ended, as `unhandle` may already have run.
pub fn addHandler(x: *Assets, handler: *Handler, is_over: *const os.atomic.Value(bool)) error{OutOfMemory}!void {
    x.lock.lock();
    defer x.lock.unlock();
    if (is_over.load(.acquire)) return;
    try x.handlers.append(x.a, handler);
    x.moved();
}

pub fn unhandle(x: *Assets, handler: *Handler) void {
    x.lock.lock();
    defer x.lock.unlock();
    const i = std.mem.findScalar(*Handler, x.handlers.items, handler) orelse return;
    _ = x.handlers.orderedRemove(i);
    x.moved();
}

/// The newest for its type, with a reference to its `thing`, or null.
pub fn handlerOf(x: *Assets, number: u32) ?*Handler {
    x.lock.lockShared();
    defer x.lock.unlockShared();
    if (number >= x.all.count()) return null;
    const k = &x.all.values()[number];
    if (k.removed) return null;
    const h = x.handles(k) orelse return null;
    h.thing.ref();
    return h;
}

/// Under `lock`.
fn handles(x: *const Assets, k: *const Asset) ?*Handler {
    const all = x.handlers.items;
    if (all.len == 0) return null;
    if (k.counted == 0) return null;
    const t = x.words.at(k.counted);
    var i = all.len;
    while (i > 0) {
        i -= 1;
        if (all[i].typeNamed(t) != null) return all[i];
    }
    return null;
}

pub const Readable = struct {
    /// With a reference to its `thing`.
    reader: *Reader,

    ids: []const W.AssetId,
};

/// The asset `number` is and what reads it. Its ids are in `a`.
pub fn readable(x: *Assets, a: Allocator, number: u32) error{ OutOfMemory, NotFound, Unsupported }!Readable {
    x.lock.lockShared();
    defer x.lock.unlockShared();
    if (number >= x.all.count()) return error.NotFound;
    const k = &x.all.values()[number];
    if (k.removed) return error.NotFound;
    const reader = x.sources.items[k.source].readerOf(x.saidType(k)) orelse return error.Unsupported;
    const ids = try a.dupe(W.AssetId, k.ids);
    reader.thing.ref();
    return .{ .reader = reader, .ids = ids };
}

pub fn list(x: *Assets, source: u16, entries: []const W.AssetEntry) error{OutOfMemory}!void {
    x.lock.lock();
    defer x.lock.unlock();
    defer x.moved();
    for (entries) |*e| {
        const ids = e.ids.slice();
        if (ids.len == 0) continue;
        const i = try x.placeOf(.{ .source = source, .key = e.key }, e.kind, ids, .listed, e.type.slice(), e.from.slice(), true);
        const k = &x.all.values()[i];
        k.listed = true;
        k.size = e.size.get() orelse unknown_size;
        if (e.isLoaded) {
            (try x.useOf(k)).loaded = true;
        }
        try x.settle(k);
    }
}

/// Hides them until they're listed or used again. Their use counts stay.
pub fn remove(x: *Assets, source: u16, keys: []const u64) void {
    x.lock.lock();
    defer x.lock.unlock();
    defer x.moved();
    for (keys) |key| {
        const k = x.all.getPtr(.{ .source = source, .key = key }) orelse continue;
        k.removed = true;
        x.settle(k) catch {};
    }
}

/// The game's freed them. They stay listed.
pub fn unloaded(x: *Assets, source: u16, keys: []const u64) void {
    x.lock.lock();
    defer x.lock.unlock();
    defer x.moved();
    for (keys) |key| {
        const k = x.all.getPtr(.{ .source = source, .key = key }) orelse continue;
        if (k.use != none) x.uses.items[k.use].loaded = false;
    }
}

/// Records a use. Runs on the game's threads, so keep the stack small. Returns the asset and time numbers if `asked`.
pub fn used(x: *Assets, source: u16, use: W.AssetUse) u64 {
    const ids = use.ids.slice();
    if (ids.len == 0) return 0;
    x.lock.lock();
    defer x.lock.unlock();
    defer x.moved();
    const i = x.placeOf(.{ .source = source, .key = use.key }, use.kind, ids, .used, use.type.slice(), use.from.slice(), false) catch return 0;
    return x.usedAt(i, use.outcome, use.onlyChecked, x.words.number(use.replacedBy.slice()) catch 0) catch 0;
}

/// A source's asset at `path` is opened as a file, or only checked, as `by`'s if one replaces it. With `calls_used`, `used` is to have `by` too.
pub fn openedFile(x: *Assets, source: u16, path: []const u8, only_checked: bool, outcome: W.AssetOutcome, by: []const u8, calls_used: bool) void {
    if (calls_used and by.len == 0) return;
    const i = x.withId(&.{ .kind = .path, .scope = .empty, .text = .from(path), .value = 0 }) orelse return;
    x.lock.lock();
    defer x.lock.unlock();
    const k = &x.all.values()[i];
    if (k.source != source) return;
    const word = x.words.number(by) catch return;
    if (!calls_used) {
        defer x.moved();
        _ = x.usedAt(i, outcome, only_checked, word) catch return;
        return;
    }
    const u = x.useOf(k) catch return;
    u.given_to = os.thread.currentId();
    u.given_by = word;
}

/// Under `lock`.
fn useOf(x: *Assets, k: *Asset) error{OutOfMemory}!*Use {
    if (k.use == none) {
        try x.uses.append(x.a, .{});
        k.use = @intCast(x.uses.items.len - 1);
    }
    return &x.uses.items[k.use];
}

/// `used`, under `lock`. `replaced_by` is in `words`.
fn usedAt(x: *Assets, i: u32, outcome: W.AssetOutcome, only_checked: bool, replaced_by: u32) error{OutOfMemory}!u64 {
    const k = &x.all.values()[i];
    const u = try x.useOf(k);
    const now = os.time.nanos();
    u.missing = outcome == .missing;
    if (only_checked) {
        u.checks += 1;
        if (u.asks == 0) u.last = now;
    } else {
        u.asks += 1;
        u.last = now;
        went(u, outcome);
    }
    x.settle(k) catch {};
    const thread = os.thread.currentId();
    var by = replaced_by;
    if (u.given_to == thread) {
        if (by == 0) by = u.given_by;
        u.given_to = 0;
    }
    const is_asked = outcome == .asked and !only_checked;
    if (!is_asked) if (x.done.newest(0)) |last| {
        if (last.asset == i and last.outcome == outcome and last.only_checked == only_checked and last.thread == thread and last.replaced_by == by) {
            last.count += 1;
            return 0;
        }
    };
    const number = x.done.count;
    x.done.add(.{ .number = number, .at = now, .thread = thread, .asset = i, .outcome = outcome, .only_checked = only_checked, .replaced_by = by });
    return if (is_asked) ((@as(u64, i) + 1) << 32) | @as(u32, @truncate(number)) else 0;
}

/// `number` came from `used` for `source`. Only counts once, while its time is remembered.
pub fn finished(x: *Assets, source: u16, number: u64, outcome: W.AssetOutcome) void {
    if (number >> 32 == 0 or outcome == .asked) return;
    x.lock.lock();
    defer x.lock.unlock();
    defer x.moved();
    const i = (number >> 32) - 1;
    if (i >= x.all.count()) return;
    const k = &x.all.values()[@intCast(i)];
    if (k.source != source or k.use == none) return;
    // How many requests ago it was. The upper half is lost past that
    const back = @as(u32, @truncate(x.done.count)) -% @as(u32, @truncate(number));
    if (back >= 1) if (x.done.newest(back - 1)) |d| {
        if (d.asset != i or d.outcome != .asked) return;
        d.outcome = outcome;
        d.took = os.time.nanos() -| d.at;
    };
    const u = &x.uses.items[k.use];
    u.missing = outcome == .missing;
    went(u, outcome);
    x.settle(k) catch {};
}

fn went(u: *Use, outcome: W.AssetOutcome) void {
    switch (outcome) {
        .loaded => {
            u.loads += 1;
            u.loaded = true;
        },
        .missing => {
            u.misses += 1;
            u.loaded = false;
        },
        else => {},
    }
}

fn moved(x: *Assets) void {
    _ = x.changed.fetchAdd(1, .release);
}

// Under the lock

/// The asset with this key, added if new and back if removed. A listing replaces, a use only adds.
fn placeOf(x: *Assets, key: Key, kind: W.AssetKind, ids: []const W.AssetId, how: W.AssetNaming, type_: []const u8, from: []const u8, replaces: bool) error{OutOfMemory}!u32 {
    const saves = x.sources.items[key.source].saves_names and !isName(ids[0]);
    const type_at = try x.words.number(type_);
    const from_at = try x.words.number(from);
    if (x.all.getIndex(key)) |i| {
        const k = &x.all.values()[i];
        k.removed = false;
        if (replaces) {
            const named = try x.withName(ids, how, saves);
            x.rename(k, @intCast(i), named.ids);
            k.naming = named.naming;
            k.kind = kind;
            k.type = type_at;
            k.from = from_at;
            try x.indexIds(@intCast(i));
            return @intCast(i);
        }
        if (k.naming != .listed and nameOf(ids) != null) k.naming = how;
        // A new id, like the path of one known by its hash
        if (ids.len > k.ids.len) {
            x.rename(k, @intCast(i), try x.copyOf(ids));
            try x.indexIds(@intCast(i));
            if (saves) if (nameOf(ids)) |name| try x.names.learn(ids[0], name);
        }
        // A use's type is what it was loaded as, like `Object`, not what it is
        if (k.type == 0) k.type = type_at;
        if (k.from == 0) k.from = from_at;
        return @intCast(i);
    }
    const named = try x.withName(ids, how, saves);
    try x.all.ensureUnusedCapacity(x.a, 1);
    x.all.putAssumeCapacityNoClobber(key, .{ .ids = named.ids, .type = type_at, .from = from_at, .source = key.source, .kind = kind, .naming = named.naming });
    const number: u32 = @intCast(x.all.count() - 1);
    x.by_name.note(x.a, number);
    try x.indexIds(number);
    return number;
}

fn rename(x: *Assets, k: *Asset, number: u32, ids: []const W.AssetId) void {
    const text = nameTextOf(k);
    const value = k.ids[0].value;
    k.ids = ids;
    // A plugin listing its own again rarely changes any
    if (value != ids[0].value or !std.mem.eql(u8, text, nameTextOf(k))) x.by_name.note(x.a, number);
}

fn indexIds(x: *Assets, number: u32) error{OutOfMemory}!void {
    for (x.all.values()[number].ids) |*id| {
        const at = try x.by_id.getOrPut(x.a, hashOf(id));
        if (!at.found_existing or !x.has(at.value_ptr.*, id)) at.value_ptr.* = number;
    }
}

/// Whether it exists, with this id.
fn has(x: *const Assets, number: u32, id: *const W.AssetId) bool {
    const k = &x.all.values()[number];
    if (!x.isThere(k)) return false;
    for (k.ids) |*one| if (Offers.isSame(one, id)) return true;
    return false;
}

/// The same for ids that `Offers.isSame` says are.
fn hashOf(id: *const W.AssetId) u64 {
    var h: std.hash.Wyhash = .init(0);
    h.update(std.mem.asBytes(&id.kind));
    h.update(id.scope.slice());
    switch (id.kind) {
        .hash, .number => h.update(std.mem.asBytes(&id.value)),
        .path => {
            var rest = id.text.slice();
            var part: [64]u8 = undefined;
            while (rest.len > 0) {
                const n = @min(rest.len, part.len);
                for (part[0..n], rest[0..n]) |*to, c| to.* = if (c == '\\') '/' else std.ascii.toLower(c);
                h.update(part[0..n]);
                rest = rest[n..];
            }
        },
        else => h.update(id.text.slice()),
    }
    return h.final();
}

/// Copies `ids`, adding a learned name if they have none.
fn withName(x: *Assets, ids: []const W.AssetId, how: W.AssetNaming, saves: bool) error{OutOfMemory}!struct { ids: []const W.AssetId, naming: W.AssetNaming } {
    var both: [2]W.AssetId = .{ ids[0], undefined };
    var all = ids;
    var naming: W.AssetNaming = if (nameOf(ids) != null) how else .unnamed;
    if (saves) {
        if (nameOf(ids)) |name| {
            try x.names.learn(ids[0], name);
        } else if (ids.len == 1) if (x.names.find(ids[0])) |known| {
            both[1] = known.name;
            naming = if (known.is_saved) .saved else .used;
            all = &both;
        };
    }
    return .{ .ids = try x.copyOf(all), .naming = naming };
}

/// All of them if null. Leaves the rest if out of memory.
pub fn forget(x: *Assets, numbers: ?[]const u32) void {
    x.lock.lock();
    defer x.lock.unlock();
    defer x.moved();
    const all = x.all.values();
    if (numbers) |some| {
        for (some) |n| if (n < all.len) x.unname(&all[n], n) catch return;
        return;
    }
    for (all, 0..) |*k, i| x.unname(k, @intCast(i)) catch return;
    x.names.forgetAll();
}

/// Under the lock.
fn unname(x: *Assets, k: *Asset, number: u32) error{OutOfMemory}!void {
    if (k.naming != .used and k.naming != .saved) return;
    if (!x.sources.items[k.source].saves_names or isName(k.ids[0])) return;
    var ids: std.ArrayList(W.AssetId) = try .initCapacity(x.texts.allocator(), k.ids.len);
    for (k.ids) |id| if (!isName(id)) ids.appendAssumeCapacity(id);
    x.names.forget(k.ids[0]);
    x.rename(k, number, ids.items);
    k.naming = .unnamed;
    try x.settle(k);
}

fn copyOf(x: *Assets, ids: []const W.AssetId) error{OutOfMemory}![]const W.AssetId {
    const texts = x.texts.allocator();
    const out = try texts.alloc(W.AssetId, ids.len);
    for (ids, out) |from, *to| to.* = .{ .kind = from.kind, .scope = .from(try x.words.intern(from.scope.slice())), .text = .from(try texts.dupe(u8, from.text.slice())), .value = from.value };
    return out;
}

/// Counts it where it is now.
fn settle(x: *Assets, k: *Asset) error{OutOfMemory}!void {
    const to: Place = if (!x.isThere(k)) .nowhere else if (nameOf(k.ids)) |name| .{ .folder = if (name.kind == .path) try x.folderOf(dirOf(name.text.slice())) else 0 } else .{ .unnamed = k.from };
    const type_ = try x.typeOf(k);
    if (std.meta.eql(to, k.place) and type_ == k.counted) return;
    try x.types.ensureUnusedCapacity(x.a, 1);
    var depth: u32 = 1;
    if (to == .folder) {
        var at = to.folder;
        while (at != none) : (at = x.folders.values()[at].parent) depth += 1;
    }
    try x.typed.ensureUnusedCapacity(x.a, depth);
    if (to == .unnamed) {
        const at = try x.unnamed.getOrPut(x.a, to.unnamed);
        if (!at.found_existing) at.value_ptr.* = 0;
    }
    x.tally(k.place, k.counted, -1);
    x.tally(to, type_, 1);
    k.place = to;
    k.counted = type_;
}

/// The type `Asset.counted` uses.
fn typeOf(x: *Assets, k: *const Asset) error{OutOfMemory}!u32 {
    const said = x.saidType(k);
    var short: [32]u8 = undefined;
    const into = if (said.len <= short.len) short[0..said.len] else try x.a.alloc(u8, said.len);
    defer if (said.len > short.len) x.a.free(into);
    for (into, said) |*to, c| to.* = std.ascii.toLower(c);
    return x.words.number(into);
}

/// Its type, or its file's extension, as they were given.
fn saidType(x: *const Assets, k: *const Asset) []const u8 {
    return if (k.type != 0) x.words.at(k.type) else if (nameOf(k.ids)) |name| extensionOf(name) else "";
}

/// Adds to its place's totals. Space must already be reserved.
fn tally(x: *Assets, place: Place, type_: u32, by: i32) void {
    switch (place) {
        .nowhere => return,
        .unnamed => |from| {
            add(x.unnamed.getPtr(from).?, by);
            add(x.typedIn(place, type_), by);
        },
        .folder => |in| {
            const folders = x.folders.values();
            var at = in;
            while (at != none) : (at = folders[at].parent) {
                add(&folders[at].count, by);
                add(x.typedIn(.{ .folder = at }, type_), by);
            }
        },
    }
    const all = x.types.getOrPutAssumeCapacity(type_);
    if (!all.found_existing) all.value_ptr.* = 0;
    add(all.value_ptr, by);
}

fn typedIn(x: *Assets, place: Place, type_: u32) *u32 {
    const n = x.typed.getOrPutAssumeCapacity(.{ .place = place, .type = type_ });
    if (!n.found_existing) n.value_ptr.* = 0;
    return n.value_ptr;
}

fn add(n: *u32, by: i32) void {
    n.* = @intCast(@as(i64, n.*) + by);
}

/// How many a folder has without those types, out of `count`.
fn countIn(x: *const Assets, place: Place, count: u32, without: []const u32) u32 {
    var left = count;
    for (without) |t| left -= x.typed.get(.{ .place = place, .type = t }) orelse 0;
    return left;
}

fn countOf(x: *const Assets, folder: u32, without: []const u32) u32 {
    return x.countIn(.{ .folder = folder }, x.folders.values()[folder].count, without);
}

/// The index in `words` of each type, without duplicates or unknown ones. In `a`.
fn typesNamed(x: *const Assets, a: Allocator, names: []const skry.String) error{OutOfMemory}![]u32 {
    var out: std.ArrayList(u32) = try .initCapacity(a, names.len);
    errdefer out.deinit(a);
    for (names) |name| {
        const lower = try std.ascii.allocLowerString(a, name.slice());
        defer a.free(lower);
        const t = x.words.find(lower) orelse continue;
        if (std.mem.findScalar(u32, out.items, t) == null) out.appendAssumeCapacity(t);
    }
    return out.toOwnedSlice(a);
}

/// Not one that was only looked for, and wasn't.
fn isThere(x: *const Assets, k: *const Asset) bool {
    if (k.removed) return false;
    if (k.listed or k.use == none) return k.listed;
    const u = &x.uses.items[k.use];
    return !u.missing or u.loads > 0;
}

/// The index of the folder at `path`. Adds it and its parents if new.
fn folderOf(x: *Assets, path: []const u8) error{OutOfMemory}!u32 {
    if (x.folders.getIndex(path)) |i| return @intCast(i);
    const parent = try x.folderOf(dirOf(path));
    try x.folders.put(x.a, try x.texts.allocator().dupe(u8, path), .{ .parent = parent, .older = x.folders.values()[parent].newest });
    const i: u32 = @intCast(x.folders.count() - 1);
    x.folders.values()[parent].newest = i;
    return i;
}

fn dirOf(path: []const u8) []const u8 {
    return path[0 .. std.mem.lastIndexOfAny(u8, path, "/\\") orelse 0];
}

fn baseOf(path: []const u8) []const u8 {
    return path[if (std.mem.lastIndexOfAny(u8, path, "/\\")) |at| at + 1 else 0..];
}

fn isName(id: W.AssetId) bool {
    return id.kind == .path or id.kind == .name;
}

/// Its path, or its name if it has none.
fn nameOf(ids: []const W.AssetId) ?W.AssetId {
    for ([_]W.AssetIdKind{ .path, .name }) |kind| for (ids) |id| if (id.kind == kind) return id;
    return null;
}

// Any thread

pub fn withId(x: *Assets, id: *const W.AssetId) ?u32 {
    x.lock.lockShared();
    defer x.lock.unlockShared();
    const known = x.by_id.get(hashOf(id)) orelse return null;
    if (x.has(known, id)) return known;
    // That one's gone, but another can have the same id
    for (0..x.all.count()) |i| if (x.has(@intCast(i), id)) return @intCast(i);
    return null;
}

/// Every id of a source's asset that has `id`, in `a`. Null if it has none.
pub fn idsWith(x: *Assets, a: Allocator, source: u16, id: *const W.AssetId) error{OutOfMemory}!?[]W.AssetId {
    if (x.offers.count.load(.acquire) == 0) return null;
    const i = x.withId(id) orelse return null;
    x.lock.lockShared();
    defer x.lock.unlockShared();
    const k = &x.all.values()[i];
    return if (k.source == source) try a.dupe(W.AssetId, k.ids) else null;
}

/// In `a`. Nothing once `asker` is cancelled.
pub fn find(x: *Assets, a: Allocator, q: W.AssetQuery, asker: ?*const rt.Resolver) error{OutOfMemory}![]u32 {
    var rows: std.ArrayList(Row) = .empty;
    defer rows.deinit(x.a);
    const in: In = (try x.lookIn(q, asker)) orelse return &.{};
    defer x.a.free(in.folders);
    const without = without: {
        if (!x.enterFor(asker)) return &.{};
        defer x.lock.unlockShared();
        break :without try x.typesNamed(x.a, q.without.slice());
    };
    defer x.a.free(without);
    const wanted = q.text.slice();
    const digits = if (std.ascii.startsWithIgnoreCase(wanted, "0x")) wanted[2..] else wanted;
    const hash: ?u64 = std.fmt.parseInt(u64, digits, 16) catch null;
    if (q.sort == .name) return x.findByName(a, q, in, without, hash, asker);
    var at: usize = 0;
    while (true) {
        if (asker) |by| if (by.cancelled()) return &.{};
        try rows.ensureUnusedCapacity(x.a, stride);
        if (!x.enterFor(asker)) return &.{};
        defer x.lock.unlockShared();
        const all = x.all.values();
        const end = @min(at + stride, all.len);
        for (all[at..end], at..) |*k, i| {
            if (x.lets(k, q, in, without, hash)) rows.appendAssumeCapacity(x.rowOf(@intCast(i), k, q.sort));
        }
        at = end;
        if (at == all.len) break;
    }
    std.sort.pdq(Row, rows.items, q.isDown, ByName.before);
    const out = try a.alloc(u32, rows.items.len);
    for (rows.items, out) |r, *to| to.* = r.number;
    return out;
}

/// They're sorted already.
fn findByName(x: *Assets, a: Allocator, q: W.AssetQuery, in: In, without: []const u32, hash: ?u64, asker: ?*const rt.Resolver) error{OutOfMemory}![]u32 {
    const b = &x.by_name;
    // The first can take a while
    while (!b.lock.tryLock()) {
        if (asker) |by| if (by.cancelled()) return &.{};
        os.thread.sleepMs(1);
    }
    defer b.lock.unlock();
    if (!try b.update(x, asker)) return &.{};
    const sorted = b.sorted.items;
    var found: std.ArrayList(u32) = .empty;
    defer found.deinit(x.a);
    var named: usize = 0;
    var at: usize = 0;
    while (at < sorted.len) {
        if (asker) |by| if (by.cancelled()) return &.{};
        try found.ensureUnusedCapacity(x.a, stride);
        if (!x.enterFor(asker)) return &.{};
        defer x.lock.unlockShared();
        const all = x.all.values();
        const end = @min(at + stride, sorted.len);
        for (sorted[at..end]) |n| {
            const k = &all[n];
            if (!x.lets(k, q, in, without, hash)) continue;
            found.appendAssumeCapacity(n);
            if (nameTextOf(k).len > 0) named = found.items.len;
        }
        at = end;
    }
    // Those without a name stay last
    if (q.isDown) for ([_][]u32{ found.items[0..named], found.items[named..] }) |part| std.mem.reverse(u32, part);
    return a.dupe(u32, found.items);
}

/// Whether the search is for it.
fn lets(x: *const Assets, k: *const Asset, q: W.AssetQuery, in: In, without: []const u32, hash: ?u64) bool {
    if (k.removed) return false;
    const u: Use = if (k.use == none) .{} else x.uses.items[k.use];
    switch (q.show) {
        .used => if (u.asks == 0 or k.place == .nowhere) return false,
        .missing => if (!u.missing or k.place != .nowhere) return false,
        .loaded => if (!u.loaded or k.place == .nowhere) return false,
        else => if (k.place == .nowhere) return false,
    }
    if (!in.has(q, k.place) or std.mem.findScalar(u32, without, k.counted) != null) return false;
    const wanted = q.text.slice();
    return wanted.len == 0 or x.matches(k, wanted, hash);
}

/// The place to list.
const In = struct {
    /// Whether each folder's in the one asked for, if one is.
    folders: []bool = &.{},

    /// In `words`.
    from: ?u32 = null,

    fn has(in: *const In, q: W.AssetQuery, place: Place) bool {
        const any = q.folder.slice().len == 0;
        return switch (place) {
            .nowhere => any and !q.isUnnamed,
            // If it's made after this, the next look finds it
            .folder => |f| !q.isUnnamed and (any or (f < in.folders.len and in.folders[f])),
            .unnamed => |from| if (q.isUnnamed) any or in.from.? == from else any,
        };
    }
};

fn lookIn(x: *Assets, q: W.AssetQuery, asker: ?*const rt.Resolver) error{OutOfMemory}!?In {
    const path = q.folder.slice();
    if (path.len == 0) return .{};
    if (!x.enterFor(asker)) return null;
    defer x.lock.unlockShared();
    if (q.isUnnamed) return .{ .from = x.words.find(path) orelse return null };
    const top = x.folders.getIndex(path) orelse return null;
    const within = try x.a.alloc(bool, x.folders.count());
    for (x.folders.values(), within, 0..) |f, *is, i| is.* = i == top or (f.parent != none and within[f.parent]);
    return .{ .folders = within };
}

fn matches(x: *const Assets, k: *const Asset, wanted: []const u8, hash: ?u64) bool {
    for (k.ids) |id| {
        if (contains(id.text.slice(), wanted)) return true;
        if (id.kind == .hash and hash != null and id.value == hash.?) return true;
    }
    return contains(x.words.at(k.type), wanted) or contains(x.words.at(k.from), wanted);
}

/// Case ignored. Looks for the first letter before the rest, as the standard library's takes seconds over a million.
fn contains(text: []const u8, wanted: []const u8) bool {
    if (wanted.len == 0) return true;
    if (text.len < wanted.len) return false;
    const lower = std.ascii.toLower(wanted[0]);
    const upper = std.ascii.toUpper(wanted[0]);
    for (text[0 .. text.len - wanted.len + 1], 0..) |c, i| {
        if ((c == lower or c == upper) and std.ascii.eqlIgnoreCase(text[i..][0..wanted.len], wanted)) return true;
    }
    return false;
}

fn rowOf(x: *const Assets, number: u32, k: *const Asset, sort: W.AssetSort) Row {
    const u: Use = if (k.use == none) .{} else x.uses.items[k.use];
    return switch (sort) {
        .lastUsed => .{ .number = number, .value = u.last },
        .asks => .{ .number = number, .value = u.asks },
        .size => .{ .number = number, .value = if (k.size == unknown_size) 0 else k.size },
        .from => .of(number, x.words.at(k.from), 0),
        .type => .of(number, if (k.type != 0) x.words.at(k.type) else if (nameOf(k.ids)) |n| extensionOf(n) else "", 0),
        else => nameRowOf(number, k),
    };
}

pub fn nameRowOf(number: u32, k: *const Asset) Row {
    return .of(number, nameTextOf(k), k.ids[0].value);
}

fn nameTextOf(k: *const Asset) []const u8 {
    return if (nameOf(k.ids)) |n| baseOf(n.text.slice()) else k.ids[0].text.slice();
}

fn extensionOf(name: W.AssetId) []const u8 {
    if (name.kind != .path) return "";
    const base = baseOf(name.text.slice());
    return base[if (std.mem.lastIndexOfScalar(u8, base, '.')) |at| at + 1 else base.len..];
}

/// In `a`. Their text stays as long as this does.
pub fn get(x: *Assets, a: Allocator, numbers: []const u32) error{OutOfMemory}![]W.Asset {
    if (!x.enter()) return &.{};
    defer x.lock.unlockShared();
    var out: std.ArrayList(W.Asset) = try .initCapacity(a, numbers.len);
    for (numbers) |n| if (x.told(n)) |one| out.appendAssumeCapacity(one);
    return out.items;
}

/// As `get`, waiting its turn. Null if it's gone.
pub fn getOne(x: *Assets, number: u32) ?W.Asset {
    x.lock.lockShared();
    defer x.lock.unlockShared();
    return x.told(number);
}

/// Under `lock`.
fn told(x: *const Assets, number: u32) ?W.Asset {
    if (number >= x.all.count()) return null;
    const k = &x.all.values()[number];
    if (k.removed) return null;
    const u: Use = if (k.use == none) .{} else x.uses.items[k.use];
    const s = &x.sources.items[k.source];
    const by = x.handles(k);
    return .{
        .number = number,
        .plugin = .from(s.plugin),
        .source = .from(s.title),
        .kind = k.kind,
        .ids = .from(k.ids),
        .naming = k.naming,
        .type = .from(x.words.at(k.type)),
        .from = .from(x.words.at(k.from)),
        .size = .from(if (k.size == unknown_size) null else k.size),
        .asks = u.asks,
        .loads = u.loads,
        .misses = u.misses,
        .checks = u.checks,
        .lastUsed = seconds(u.last),
        .isMissing = u.missing,
        .isLoaded = u.loaded,
        .isReadable = s.readerOf(x.saidType(k)) != null,
        .isHandled = by != null,
        .hasPicture = if (by) |h| h.picture != null else false,
        .hasSound = if (by) |h| h.sound != null else false,
        .hasAnimation = if (by) |h| h.animation != null else false,
        .key = x.all.keys()[number].key,
    };
}

/// In `a`, by name.
pub fn foldersIn(x: *Assets, a: Allocator, path: []const u8, is_unnamed: bool, but: []const skry.String) error{OutOfMemory}![]W.AssetFolder {
    if (!x.enter()) return &.{};
    defer x.lock.unlockShared();
    const without = try x.typesNamed(a, but);
    var out: std.ArrayList(W.AssetFolder) = .empty;
    if (is_unnamed) {
        if (path.len > 0) return &.{};
        for (x.unnamed.keys(), x.unnamed.values()) |from, whole| {
            const count = x.countIn(.{ .unnamed = from }, whole, without);
            if (count > 0) try out.append(a, .{ .path = .from(x.words.at(from)), .name = .from(x.words.at(from)), .count = count, .hasFolders = false });
        }
    } else {
        const in = x.folders.getIndex(path) orelse return &.{};
        const all = x.folders.values();
        // Only through its own, as there can be hundreds of thousands
        var i = all[in].newest;
        while (i != none) : (i = all[i].older) {
            const count = x.countOf(i, without);
            if (count == 0) continue;
            var inner = all[i].newest;
            while (inner != none and x.countOf(inner, without) == 0) inner = all[inner].older;
            const of = x.folders.keys()[i];
            try out.append(a, .{ .path = .from(of), .name = .from(baseOf(of)), .count = count, .hasFolders = inner != none });
        }
    }
    std.mem.sort(W.AssetFolder, out.items, {}, struct {
        fn less(_: void, p: W.AssetFolder, q: W.AssetFolder) bool {
            return ByName.natural(p.name.slice(), q.name.slice()) == .lt;
        }
    }.less);
    return out.items;
}

/// In `a`, by name, with none last.
pub fn allTypes(x: *Assets, a: Allocator) error{OutOfMemory}![]W.AssetTypeInfo {
    if (!x.enter()) return &.{};
    defer x.lock.unlockShared();
    var out: std.array_hash_map.String(W.AssetTypeInfo) = .empty;
    for (x.types.keys(), x.types.values()) |t, count| if (count > 0) {
        const name = x.words.at(t);
        try out.put(a, name, .{ .name = .from(name), .label = .from(name), .icon = .empty, .isShown = true, .isHandled = false, .count = count });
    };
    // The newest last, so its say stands
    for (x.handlers.items) |h| for (h.types) |*one| {
        // Copied, as the handler can go
        const name = try std.ascii.allocLowerString(a, one.name.slice());
        const label = if (one.label.len > 0) try a.dupe(u8, one.label.slice()) else name;
        const at = try out.getOrPut(a, name);
        const count = if (at.found_existing) at.value_ptr.count else 0;
        at.value_ptr.* = .{ .name = .from(name), .label = .from(label), .icon = .from(try a.dupe(u8, one.icon.slice())), .isShown = one.isShown, .isHandled = true, .count = count };
    };
    const all = out.values();
    std.mem.sort(W.AssetTypeInfo, all, {}, struct {
        fn less(_: void, p: W.AssetTypeInfo, q: W.AssetTypeInfo) bool {
            if ((p.name.len == 0) != (q.name.len == 0)) return q.name.len == 0;
            return ByName.natural(p.name.slice(), q.name.slice()) == .lt;
        }
    }.less);
    return all;
}

/// In `a`. Their text stays as long as this does.
pub fn activity(x: *Assets, a: Allocator) error{OutOfMemory}![]W.AssetActivity {
    if (!x.enter()) return &.{};
    defer x.lock.unlockShared();
    const first = x.done.first();
    const out = try a.alloc(W.AssetActivity, x.done.len());
    for (out, 0..) |*to, i| {
        const d = x.done.at(first + i).?;
        const k = x.all.values()[d.asset];
        const s = &x.sources.items[k.source];
        to.* = .{
            .number = d.number,
            .time = seconds(d.at),
            .asset = d.asset,
            .plugin = .from(s.plugin),
            .source = .from(s.title),
            .kind = k.kind,
            .ids = .from(k.ids),
            .type = .from(x.words.at(k.type)),
            .from = .from(x.words.at(k.from)),
            .outcome = d.outcome,
            .onlyChecked = d.only_checked,
            .thread = d.thread,
            .replacedBy = .from(x.words.at(d.replaced_by)),
            .count = d.count,
            .took = seconds(d.took),
        };
    }
    return out;
}

/// False if it can't be had soon, as a thread the debugger's stopped can be holding it.
pub fn enter(x: *Assets) bool {
    for (0..100) |_| {
        if (x.lock.tryLockShared()) return true;
        os.thread.sleepMs(1);
    }
    return false;
}

/// As `enter`, for as long as `asker` waits. One that's listing many can have it most of the time.
pub fn enterFor(x: *Assets, asker: ?*const rt.Resolver) bool {
    while (!x.lock.tryLockShared()) if (!waits(asker)) return false;
    return true;
}

/// As `enterFor`, but to change them.
pub fn enterAloneFor(x: *Assets, asker: ?*const rt.Resolver) bool {
    while (!x.lock.tryLock()) if (!waits(asker)) return false;
    return true;
}

fn waits(asker: ?*const rt.Resolver) bool {
    if (asker) |by| if (by.cancelled()) return false;
    os.thread.sleepMs(1);
    return true;
}

fn seconds(ns: u64) f64 {
    return @as(f64, @floatFromInt(ns)) / std.time.ns_per_s;
}

const tests = struct {
    test contains {
        for ([_][]const u8{ "event_Joy.pap", "joy", "joJOY" }) |x| try std.testing.expect(contains(x, "jOy"));
        for ([_][]const u8{ "", "jo", "jo_y" }) |x| try std.testing.expect(!contains(x, "joy"));
        try std.testing.expect(contains("", ""));
    }
};

test {
    _ = ByName;
    _ = tests;
}
