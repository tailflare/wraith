//! One picking: what it shows, and what the player's chosen so far. Whoever builds it makes every call. After each build, `answer` is set once it's done.

const std = @import("std");
const os = @import("lib_os");
const lib_view = @import("lib_view");
const Ui = @import("wraith_ui").Wraith.Ui;
const String = @import("wraith_ui").skry.String;
const Reader = @import("Reader.zig");

const Picker = @This();

const Allocator = std.mem.Allocator;
const Text = lib_view.Text;
const handlers = lib_view.handlers;
const Entry = os.folder.Entry;

pub const Wake = Reader.Wake;
pub const What = enum { open, save, folder };

pub const Kind = struct {
    name: []const u8,

    /// Without a dot. None for any file.
    extensions: []const []const u8 = &.{},
};

/// A folder beside the files, listed before the user's folders.
pub const Place = struct { name: []const u8, icon: []const u8 = "folder", path: []const u8 };

pub const Options = struct {
    what: What = .open,

    /// None for any file.
    kinds: []const Kind = &.{},

    /// Where it opens: a whole path, or only a file's name. Empty for the tag's last folder.
    start: []const u8 = "",

    /// Pickings with the same one open where the last was.
    tag: []const u8 = "",

    /// Where the tag's first one opens. Empty for Documents.
    folder: []const u8 = "",

    places: []const Place = &.{},

    /// The file with the last folders, or null to remember none.
    memory: ?[]const u8 = null,

    /// How tall its files are.
    high: f32 = 340,
};

pub const Answer = struct {
    /// Null if it's cancelled. Lasts as long as the picker.
    path: ?[]const u8,
};

const Sorting = enum(u32) { name, modified, size };

a: Allocator,
arena: std.heap.ArenaAllocator,

/// A build's memory, till the next.
last: std.heap.ArenaAllocator,

/// A row's, till the next.
said: std.heap.ArenaAllocator,

options: Options,
reader: Reader,
answer: ?Answer = null,

/// What's shown, and its folder.
found: ?*Reader.Found = null,

/// What's at the side, and a key for each.
places: std.ArrayList(Place) = .empty,
place_keys: std.ArrayList(u64) = .empty,

/// Which of its `entries` are shown, in order.
rows: std.ArrayList(u64) = .empty,

/// The folder as it's typed, and the file's name.
at: Text = .{},
name: Text = .{},
search: Text = .{},
kind: usize = 0,
sort: Ui.Sort = .{ .column = 0 },

/// The folder that's highlighted, by its place in `entries`.
folder: ?u64 = null,

/// The name of the new folder, while it's asked for.
making: bool = false,
new_name: Text = .{},

/// Waiting for the reader.
busy: bool = true,

/// There's already a file at this path, so it's asked first.
replacing: ?[]const u8 = null,

problem: Text = .{},

/// `options` are copied. `wake` is called on another thread, for another build.
pub fn create(a: Allocator, options: Options, wake: Wake) error{ OutOfMemory, SystemResources }!*Picker {
    const p = try a.create(Picker);
    errdefer a.destroy(p);
    p.* = .{ .a = a, .arena = .init(a), .last = .init(a), .said = .init(a), .options = undefined, .reader = undefined };
    errdefer p.arena.deinit();
    p.options = try copyOf(p.arena.allocator(), options);
    try p.reader.start(a, .{ .start = p.options.start, .is_folder = options.what == .folder, .tag = p.options.tag, .folder = p.options.folder, .memory = p.options.memory }, wake);
    return p;
}

/// Not in one of its builds or handlers.
pub fn destroy(p: *Picker) void {
    const picked = if (p.answer) |x| x.path else null;
    p.reader.stop(if (picked) |path| if (p.options.what == .folder) path else std.fs.path.dirname(path) else null);
    if (p.found) |f| f.deinit();
    p.rows.deinit(p.a);
    p.places.deinit(p.a);
    p.place_keys.deinit(p.a);
    for ([_]*Text{ &p.at, &p.name, &p.search, &p.new_name, &p.problem }) |t| t.deinit();
    p.said.deinit();
    p.last.deinit();
    p.arena.deinit();
    p.a.destroy(p);
}

fn copyOf(a: Allocator, o: Options) error{OutOfMemory}!Options {
    var out = o;
    const kinds = try a.alloc(Kind, o.kinds.len);
    var any = o.kinds.len == 0;
    for (kinds, o.kinds) |*to, k| {
        const extensions = try a.alloc([]const u8, k.extensions.len);
        for (extensions, k.extensions) |*e, from| e.* = try a.dupe(u8, std.mem.trimStart(u8, from, "."));
        to.* = .{ .name = try a.dupe(u8, k.name), .extensions = extensions };
        any = any or extensions.len == 0;
    }
    // Any file can be opened, whatever it's called
    out.kinds = if (any or o.what != .open) kinds else try std.mem.concat(a, Kind, &.{ kinds, &.{.{ .name = "Any file" }} });
    const beside = try a.alloc(Place, o.places.len);
    for (beside, o.places) |*to, x| to.* = .{ .name = try a.dupe(u8, x.name), .icon = try a.dupe(u8, x.icon), .path = try a.dupe(u8, x.path) };
    out.places = beside;
    out.start = try a.dupe(u8, o.start);
    out.tag = try a.dupe(u8, o.tag);
    out.folder = try a.dupe(u8, o.folder);
    if (o.memory) |m| out.memory = try a.dupe(u8, m);
    return out;
}

/// What a window with it is called, if nothing else is said.
pub fn titleOf(what: What) []const u8 {
    return switch (what) {
        .open => "OPEN A FILE",
        .save => "SAVE AS",
        .folder => "PICK A FOLDER",
    };
}

// What the player does

pub fn cancel(p: *Picker) void {
    p.answer = .{ .path = null };
}

fn fail(p: *Picker, err: anyerror) void {
    p.tell(if (err == error.OutOfMemory) "Out of memory." else @errorName(err));
}

fn tell(p: *Picker, text: []const u8) void {
    p.problem.set(p.a, text) catch p.problem.clear();
}

/// The folder that's shown.
fn here(p: *const Picker) []const u8 {
    return if (p.found) |f| f.path else "";
}

/// `path` as it's typed: in quotes as Explorer copies it, with either slash, or from the folder that's shown.
fn whole(p: *Picker, a: Allocator, path: []const u8) error{OutOfMemory}![]const u8 {
    const typed = std.mem.trim(u8, path, " \"");
    // A drive alone means that drive's current folder
    if (typed.len == 2 and typed[1] == ':') return std.mem.concat(a, u8, &.{ typed, "\\" });
    return std.fs.path.resolve(a, if (p.here().len > 0) &.{ p.here(), typed } else &.{typed});
}

fn ask(p: *Picker, path: []const u8, why: Reader.Why) void {
    p.problem.clear();
    p.replacing = null;
    p.reader.want(path, why) catch |err| return p.fail(err);
    p.busy = true;
}

fn go(p: *Picker, path: []const u8) void {
    if (std.mem.trim(u8, path, " \"").len == 0) return;
    const to = p.whole(p.last.allocator(), path) catch |err| return p.fail(err);
    p.ask(to, .go);
}

fn up(p: *Picker) void {
    if (std.fs.path.dirname(p.here())) |to| p.ask(to, .go);
}

fn typeAt(p: *Picker, text: []const u8) void {
    p.at.set(p.a, text) catch |err| p.fail(err);
}

fn typeName(p: *Picker, text: []const u8) void {
    p.replacing = null;
    p.name.set(p.a, text) catch |err| p.fail(err);
}

fn find(p: *Picker, text: []const u8) void {
    p.search.set(p.a, text) catch |err| p.fail(err);
}

fn setKind(p: *Picker, to: u32) void {
    p.kind = to;
}

fn setSort(p: *Picker, by: Ui.Sort) void {
    p.sort = by;
}

fn entryOf(p: *const Picker, key: u64) ?*const Entry {
    const f = p.found orelse return null;
    return if (key < f.entries.len) &f.entries[@intCast(key)] else null;
}

fn highlight(p: *Picker, keys: []const u64) void {
    p.folder = null;
    if (keys.len == 0) return;
    const key = keys[keys.len - 1];
    const e = p.entryOf(key) orelse return;
    if (e.is_folder) p.folder = key else p.typeName(e.name);
}

fn open(p: *Picker, key: u64) void {
    const e = p.entryOf(key) orelse return;
    if (e.is_folder) return p.go(e.name);
    p.typeName(e.name);
    p.done();
}

fn setMaking(p: *Picker, on: bool) void {
    p.making = on;
    p.new_name.clear();
}

fn stopMaking(p: *Picker) void {
    p.setMaking(false);
}

fn typeNew(p: *Picker, text: []const u8) void {
    p.new_name.set(p.a, text) catch |err| p.fail(err);
}

fn enteredNew(p: *Picker, _: []const u8) void {
    p.make();
}

fn make(p: *Picker) void {
    const new = std.mem.trim(u8, p.new_name.get(), " ");
    if (new.len == 0) return;
    const path = p.whole(p.last.allocator(), new) catch |err| return p.fail(err);
    p.ask(path, .make);
}

fn enteredName(p: *Picker, _: []const u8) void {
    p.done();
}

/// Checks what's chosen, which answers once it's there.
fn done(p: *Picker) void {
    const a = p.last.allocator();
    if (p.options.what == .folder) {
        const e = p.entryOf(p.folder orelse return p.ask(p.here(), .pick)) orelse return;
        return p.ask(p.whole(a, e.name) catch |err| return p.fail(err), .pick);
    }
    const name = std.mem.trim(u8, p.name.get(), " \"");
    if (name.len == 0) return;
    const path = p.whole(a, name) catch |err| return p.fail(err);
    p.ask(if (p.options.what == .save) p.withExtension(a, path) catch |err| return p.fail(err) else path, .pick);
}

/// The kind's first, unless it has one of them.
fn withExtension(p: *const Picker, a: Allocator, path: []const u8) error{OutOfMemory}![]const u8 {
    if (p.kind >= p.options.kinds.len) return path;
    const k = p.options.kinds[p.kind];
    return if (isOf(&k, path)) path else std.mem.concat(a, u8, &.{ path, ".", k.extensions[0] });
}

fn isOf(k: *const Kind, name: []const u8) bool {
    for (k.extensions) |e| if (name.len > e.len + 1 and name[name.len - e.len - 1] == '.' and std.ascii.endsWithIgnoreCase(name, e)) return true;
    return k.extensions.len == 0;
}

fn replace(p: *Picker) void {
    p.give(p.replacing orelse return);
}

fn dontReplace(p: *Picker) void {
    p.replacing = null;
}

fn give(p: *Picker, path: []const u8) void {
    p.answer = .{ .path = p.arena.allocator().dupe(u8, path) catch |err| return p.fail(err) };
}

// What the reader finds

fn follow(p: *Picker) error{OutOfMemory}!void {
    const f = p.reader.take() orelse return;
    p.busy = false;
    var shows = false;
    defer if (!shows) f.deinit();
    switch (f.is) {
        .folder => {
            if (f.why == .pick and p.options.what == .folder) return p.give(f.path);
            try p.at.set(p.a, f.path);
            if (f.name.len > 0) try p.name.set(p.a, f.name);
            if (p.found) |old| old.deinit();
            p.found = f;
            shows = true;
            p.folder = null;
            p.search.clear();
            p.stopMaking();
        },
        .file => switch (p.options.what) {
            .open => p.give(f.path),
            .save => p.replacing = try p.arena.allocator().dupe(u8, f.path),
            .folder => p.tell("That's a file. Pick a folder."),
        },
        .missing => {
            // From the path's field too, as that's where a whole one's pasted
            if (p.options.what == .save and f.has_parent and std.fs.path.basename(f.path).len > 0) return p.give(if (f.why == .pick) f.path else try p.withExtension(p.last.allocator(), f.path));
            p.tell(try std.fmt.allocPrint(p.last.allocator(), "There's nothing at {s}", .{f.path}));
        },
        .unreadable => p.tell(try std.fmt.allocPrint(p.last.allocator(), "{s}: {s}", .{ f.path, f.problem })),
    }
}

/// Which entries are shown, in order.
fn arrange(p: *Picker) error{OutOfMemory}!void {
    p.rows.clearRetainingCapacity();
    const f = p.found orelse return;
    const search = std.mem.trim(u8, p.search.get(), " ");
    for (f.entries, 0..) |*e, i| {
        if (!e.is_folder) {
            if (p.options.what == .folder) continue;
            if (p.kind < p.options.kinds.len and !isOf(&p.options.kinds[p.kind], e.name)) continue;
        }
        if (search.len > 0 and std.ascii.findIgnoreCase(e.name, search) == null) continue;
        try p.rows.append(p.a, i);
    }
    std.mem.sort(u64, p.rows.items, p, before);
}

/// Folders first, whichever way they're sorted.
fn before(p: *Picker, x: u64, y: u64) bool {
    const a = p.entryOf(x).?;
    const b = p.entryOf(y).?;
    if (a.is_folder != b.is_folder) return a.is_folder;
    const by: Sorting = std.enums.fromInt(Sorting, p.sort.column) orelse .name;
    const order = switch (by) {
        .name => std.ascii.orderIgnoreCase(a.name, b.name),
        .modified => std.math.order(a.modified, b.modified),
        .size => std.math.order(a.size, b.size),
    };
    if (order == .eq) return std.ascii.orderIgnoreCase(a.name, b.name) == .lt;
    return order == if (p.sort.down) std.math.Order.gt else std.math.Order.lt;
}

// What it shows

/// All of it, in a dialog or a panel. Look at `answer` after.
pub fn build(p: *Picker, ui: Ui.View) void {
    _ = p.last.reset(.retain_capacity);
    p.describe(p.last.allocator(), ui) catch ui.with(.{ .tone = .danger }).text("Out of memory.");
}

fn describe(p: *Picker, a: Allocator, ui: Ui.View) !void {
    try p.follow();
    try p.arrange();
    const top = ui.with(.{ .key = .from("top"), .spacing = 6 }).row();
    top.with(.{ .icon = .from("arrow-up"), .tip = .from("Up a folder"), .enabled = std.fs.path.dirname(p.here()) != null }).button("", .init(p, up));
    top.with(.{ .key = .from("at"), .grow = 1 }).field("Folder", p.at.get(), .init(p, typeAt), .init(p, go), .none);
    top.with(.{ .key = .from("search"), .width = 170 }).search("Search", p.search.get(), .init(p, find));
    top.with(.{ .icon = .from("folder-plus"), .tip = .from("New folder"), .enabled = p.found != null }).button("", try handlers.press(a, setMaking, .{ p, !p.making }));
    if (p.making) {
        const row = ui.with(.{ .key = .from("new"), .spacing = 6 }).row();
        row.with(.{ .key = .from("name"), .grow = 1, .on = true }).field("Name of the new folder", p.new_name.get(), .init(p, typeNew), .init(p, enteredNew), .none);
        row.with(.{ .tone = .main, .enabled = p.new_name.get().len > 0 and !p.busy }).button("Create", .init(p, make));
        row.button("Cancel", .init(p, stopMaking));
    }

    const middle = ui.with(.{ .key = .from("middle"), .spacing = 12 }).row();
    try p.listPlaces(a, middle.with(.{ .key = .from("places"), .width = 170, .top = true }).column().scroll(p.options.high));
    // Another folder's starts at its top
    const files = middle.with(.{ .key = .from(p.here()), .grow = 1, .top = true }).column().scroll(p.options.high);
    const columns = [_]Ui.Column{ .{ .title = .from("Name"), .part = 0.58 }, .{ .title = .from("Changed"), .part = 0.26, .down = true }, .{ .title = .from("Size"), .part = 0.16, .@"align" = .right, .down = true } };
    const t = files.with(.{ .size = .small }).tableOf(columns[0..if (p.options.what == .folder) 2 else 3], @as([]const u64, p.rows.items), .init(p, row_));
    t.sorted(p.sort, .init(p, setSort));
    t.picked(.init(p, highlight));
    t.opened(.init(p, open));
    t.empty(if (p.found == null) "Looking..." else if (p.search.get().len > 0) "No matches." else "Nothing here.");

    if (p.options.what != .folder) {
        const row = ui.with(.{ .key = .from("file"), .spacing = 6 }).row();
        row.with(.{ .key = .from("name"), .grow = 1, .on = true }).field("File name", p.name.get(), .init(p, typeName), .init(p, enteredName), .none);
        if (p.options.kinds.len > 0) row.with(.{ .key = .from("kind"), .width = 200 }).choice("", try p.kindNames(a), @intCast(p.kind), .init(p, setKind));
    }
    if (p.problem.get().len > 0) ui.with(.{ .key = .from("problem"), .tone = .danger }).text(p.problem.get());
    const ends = ui.with(.{ .key = .from("ends"), .spacing = 6 }).row();
    if (p.replacing) |path| {
        ends.with(.{ .grow = 1, .tone = .danger }).text(try std.fmt.allocPrint(a, "Replace {s}?", .{std.fs.path.basename(path)}));
        ends.with(.{ .key = .from("replace"), .tone = .danger }).button("Replace", .init(p, replace));
        ends.with(.{ .key = .from("back") }).button("Back", .init(p, dontReplace));
        return;
    }
    const picks = if (p.options.what == .folder) try p.folderPicked(a) else "";
    ends.with(.{ .key = .from("picks"), .grow = 1, .tone = .quiet, .cut = true }).text(if (p.busy and p.found != null) "Looking..." else picks);
    const ready = !p.busy and (if (p.options.what == .folder) p.found != null else std.mem.trim(u8, p.name.get(), " \"").len > 0);
    ends.with(.{ .key = .from("done"), .tone = .main, .enabled = ready }).button(switch (p.options.what) {
        .open => "Open",
        .save => "Save",
        .folder => "Pick",
    }, .init(p, done));
    ends.with(.{ .key = .from("cancel") }).button("Cancel", .init(p, cancel));
}

/// The highlighted folder, or the one that's shown.
fn folderPicked(p: *Picker, a: Allocator) ![]const u8 {
    const e = p.entryOf(p.folder orelse return p.here()) orelse return p.here();
    return p.whole(a, e.name);
}

fn kindNames(p: *const Picker, a: Allocator) ![]const String {
    const out = try a.alloc(String, p.options.kinds.len);
    for (out, p.options.kinds) |*to, k| {
        if (k.extensions.len == 0) {
            to.* = .from(k.name);
            continue;
        }
        const listed = try std.mem.join(a, ", .", k.extensions);
        to.* = .from(if (k.name.len == 0) try std.fmt.allocPrint(a, ".{s}", .{listed}) else try std.fmt.allocPrint(a, "{s} (.{s})", .{ k.name, listed }));
    }
    return out;
}

fn listPlaces(p: *Picker, a: Allocator, ui: Ui.View) !void {
    p.places.clearRetainingCapacity();
    p.place_keys.clearRetainingCapacity();
    try p.places.appendSlice(p.a, p.options.places);
    if (p.reader.knownNow()) |known| {
        if (known.desktop) |x| try p.places.append(p.a, .{ .name = "Desktop", .icon = "monitor", .path = x });
        if (known.documents) |x| try p.places.append(p.a, .{ .name = "Documents", .icon = "file-text", .path = x });
        if (known.downloads) |x| try p.places.append(p.a, .{ .name = "Downloads", .icon = "download", .path = x });
        for (known.drives) |x| try p.places.append(p.a, .{ .name = x, .icon = "hard-drive", .path = x });
        for (known.recent) |x| {
            const name = std.fs.path.basename(x);
            try p.places.append(p.a, .{ .name = if (name.len > 0) name else x, .icon = "clock", .path = x });
        }
    }
    const lit = try a.alloc(u64, p.places.items.len);
    var n: usize = 0;
    for (p.places.items, 0..) |x, i| {
        try p.place_keys.append(p.a, i);
        if (!os.path.same(x.path, p.here())) continue;
        lit[n] = i;
        n += 1;
    }
    const t = ui.with(.{ .size = .small }).tableOf(&[_]Ui.Column{.{ .sorts = false }}, @as([]const u64, p.place_keys.items), .init(p, placeRow));
    t.picks(lit[0..n]);
    t.picked(.init(p, goPlace));
}

fn placeRow(p: *Picker, ui: Ui.View, i: u64) void {
    if (i >= p.places.items.len) return;
    const x = p.places.items[@intCast(i)];
    ui.with(.{ .icon = .from(x.icon), .tip = .from(x.path), .cut = true }).text(x.name);
}

fn goPlace(p: *Picker, keys: []const u64) void {
    if (keys.len > 0 and keys[0] < p.places.items.len) p.go(p.places.items[@intCast(keys[0])].path);
}

fn row_(p: *Picker, ui: Ui.View, i: u64) void {
    if (i >= p.rows.items.len) return;
    const e = p.entryOf(p.rows.items[@intCast(i)]) orelse return;
    _ = p.said.reset(.retain_capacity);
    const a = p.said.allocator();
    ui.with(.{ .icon = .from(if (e.is_folder) "folder" else "file"), .cut = true }).text(e.name);
    ui.with(.{ .tone = .quiet }).text(dateOf(a, e.modified) catch "");
    if (p.options.what == .folder) return;
    ui.with(.{ .tone = .quiet }).text(if (e.is_folder) "" else lib_view.numbers.size(a, e.size) catch "");
}

/// Like `2026-12-22 16:05`, where the player is.
fn dateOf(a: Allocator, at: i64) error{OutOfMemory}![]const u8 {
    const seconds: std.time.epoch.EpochSeconds = .{ .secs = @intCast(@max(@divFloor(os.time.localOf(@max(at, 0)), 1000), 0)) };
    const year = seconds.getEpochDay().calculateYearDay();
    const month = year.calculateMonthDay();
    const day = seconds.getDaySeconds();
    return std.fmt.allocPrint(a, "{d}-{d:0>2}-{d:0>2} {d:0>2}:{d:0>2}", .{ year.year, month.month.numeric(), month.day_index + 1, day.getHoursIntoDay(), day.getMinutesIntoHour() });
}

const tests = struct {
    const testing = std.testing;

    /// A picker in a folder of a test's, without a UI.
    const Trial = struct {
        tmp: std.testing.TmpDir,
        dir: [:0]u8,
        woken: os.sync.Signal = .{},
        p: *Picker = undefined,

        fn init(t: *Trial, options: Options) !void {
            t.* = .{ .tmp = testing.tmpDir(.{}), .dir = undefined };
            t.dir = try t.tmp.dir.realPathFileAlloc(testing.io, ".", testing.allocator);
            try t.tmp.dir.createDirPath(testing.io, "Beta");
            for ([_][]const u8{ "one.png", "two.PNG", "alpha.txt" }, 1..) |name, n| try t.tmp.dir.writeFile(testing.io, .{ .sub_path = name, .data = "four"[0..n] });
            try t.open(options);
        }

        fn open(t: *Trial, options: Options) !void {
            var o = options;
            const from = try std.fs.path.join(testing.allocator, &.{ t.dir, options.start });
            defer testing.allocator.free(from);
            o.start = from;
            const memory = try std.fs.path.join(testing.allocator, &.{ t.dir, "Beta", "folders.json" });
            defer testing.allocator.free(memory);
            o.memory = memory;
            t.p = try .create(testing.allocator, o, .{ .ctx = t, .func = wake });
            try t.next();
        }

        fn deinit(t: *Trial) void {
            t.p.destroy();
            testing.allocator.free(t.dir);
            t.tmp.cleanup();
        }

        fn wake(ctx: *anyopaque) void {
            const t: *Trial = @ptrCast(@alignCast(ctx));
            t.woken.set();
        }

        /// What a build does, once the reader's answered.
        fn next(t: *Trial) !void {
            try testing.expect(t.woken.wait(10_000));
            try t.p.follow();
            try t.p.arrange();
        }

        fn shows(t: *Trial, names: []const []const u8) !void {
            try testing.expectEqual(names.len, t.p.rows.items.len);
            for (names, t.p.rows.items) |name, key| try testing.expectEqualStrings(name, t.p.entryOf(key).?.name);
        }

        fn answers(t: *Trial, name: []const u8) !void {
            const path = (t.p.answer orelse return error.NotAnswered).path orelse return error.Cancelled;
            try testing.expect(os.path.within(t.dir, path));
            try testing.expectEqualStrings(name, path[t.dir.len + 1 ..]);
        }
    };

    test "files are shown by kind, search and order, and one's picked by its name" {
        var t: Trial = undefined;
        try t.init(.{ .kinds = &.{.{ .name = "Pictures", .extensions = &.{".png"} }} });
        defer t.deinit();
        try t.shows(&.{ "Beta", "one.png", "two.PNG" });
        t.p.setSort(.{ .column = 2, .down = true });
        t.p.setKind(1);
        try t.p.arrange();
        try t.shows(&.{ "Beta", "alpha.txt", "two.PNG", "one.png" });
        t.p.find("O");
        try t.p.arrange();
        try t.shows(&.{ "two.PNG", "one.png" });
        t.p.typeName("missing.png");
        t.p.done();
        try t.next();
        try testing.expectEqual(null, t.p.answer);
        try testing.expect(t.p.problem.get().len > 0);
        t.p.typeName(" \"one.png\"");
        t.p.done();
        try t.next();
        try t.answers("one.png");
    }

    test "saving adds the extension, and asks before it replaces" {
        var t: Trial = undefined;
        try t.init(.{ .what = .save, .kinds = &.{.{ .name = "Pictures", .extensions = &.{ "png", "bmp" } }}, .start = "gone\\new" });
        defer t.deinit();
        // The nearest folder there is, with the name
        try testing.expectEqualStrings(t.dir, t.p.here());
        try testing.expectEqualStrings("new", t.p.name.get());
        t.p.typeName("ONE");
        t.p.done();
        try t.next();
        try testing.expectEqual(null, t.p.answer);
        try testing.expect(t.p.replacing != null);
        t.p.dontReplace();
        t.p.typeName("v1.2");
        t.p.done();
        try t.next();
        try t.answers("v1.2.png");
    }

    test "a folder's made, gone into and picked, and its tag opens there next" {
        var t: Trial = undefined;
        try t.init(.{ .what = .folder, .tag = "example" });
        defer t.deinit();
        try t.shows(&.{"Beta"});
        t.p.setMaking(true);
        t.p.typeNew("Gamma");
        t.p.make();
        try t.next();
        try testing.expect(!t.p.making);
        try testing.expectEqualStrings("Gamma", std.fs.path.basename(t.p.here()));
        t.p.up();
        try t.next();
        try t.shows(&.{ "Beta", "Gamma" });
        t.p.folder = t.p.rows.items[1];
        t.p.done();
        try t.next();
        try t.answers("Gamma");
        const memory = try testing.allocator.dupe(u8, t.p.options.memory.?);
        defer testing.allocator.free(memory);
        t.p.destroy();
        const beta = std.fs.path.dirname(memory).?;
        t.p = try .create(testing.allocator, .{ .tag = "another", .folder = beta, .memory = memory }, .{ .ctx = &t, .func = Trial.wake });
        try t.next();
        try testing.expectEqualStrings("Beta", std.fs.path.basename(t.p.here()));
        t.p.destroy();
        t.p = try .create(testing.allocator, .{ .tag = "example", .start = "name.txt", .folder = beta, .memory = memory }, .{ .ctx = &t, .func = Trial.wake });
        try t.next();
        try testing.expectEqualStrings("Gamma", std.fs.path.basename(t.p.here()));
        try testing.expectEqualStrings("name.txt", t.p.name.get());
        t.p.cancel();
        try testing.expectEqual(null, t.p.answer.?.path);
    }
};

test {
    _ = tests;
}
