//! Files: the ones the game and Wraith have used or looked for, and the latest activity.

const std = @import("std");
const disk = @import("../disk.zig");
const Shared = @import("../Shared.zig");
const units = @import("../units.zig");
const listing = @import("Rows.zig");
const described = @import("../Described.zig");
const Ui = @import("wraith_ui").Wraith.Ui;
const wraith = @import("wraith");
const W = wraith.Wraith;
const skry = wraith.skry;

const GameFiles = @This();

view: described.Described(GameFiles),
shared: *Shared,
files: listing.Rows(File),
done: listing.Rows(Done),

/// Which is shown, of `shows`.
show: u32 = 0,

/// Include files that weren't found, as Windows tries every folder in PATH for a DLL.
missing: bool = false,

/// Whose are shown: everyone's, the game's, or one of `plugins`'.
side: u32 = 0,

/// Plugin ids that used a file, Wraith's empty one first, and their names, which last until the next frame.
plugins: std.ArrayList([]const u8) = .empty,
names: std.ArrayList([]const u8) = .empty,

const everyone = "Everyone";
const game = "Game";
const shows = [_]skry.String{ .from("Files"), .from("Activity") };

const file_columns = [_]Ui.Column{
    .{ .title = .from("Name"), .part = 26, .digits = 14 },
    .{ .title = .from("Used"), .part = 10, .digits = 7, .@"align" = .right, .down = true },
    .{ .title = .from("Opens"), .part = 8, .digits = 5, .@"align" = .right, .down = true },
    .{ .title = .from("Reads"), .part = 8, .digits = 5, .@"align" = .right, .down = true, .extra = true },
    .{ .title = .from("Read"), .part = 10, .digits = 7, .@"align" = .right, .down = true },
    .{ .title = .from("Written"), .part = 10, .digits = 7, .@"align" = .right, .down = true },
    .{ .title = .from("By"), .part = 14, .digits = 10 },
    .{ .title = .from("State"), .part = 16, .digits = 8 },
    .{ .title = .from("Folder"), .part = 40, .digits = 16 },
    .{ .title = .from("Writes"), .part = 8, .digits = 6, .@"align" = .right, .down = true, .extra = true },
    .{ .title = .from("Checks"), .part = 8, .digits = 6, .@"align" = .right, .down = true, .extra = true },
    .{ .title = .from("Fails"), .part = 8, .digits = 5, .@"align" = .right, .down = true, .extra = true },
};

const File = struct {
    key: u64,
    f: W.GameFile,

    /// Seconds since it was used.
    ago: f64,

    /// Whose, by what each is called.
    by: []const u8,

    /// `replaced by` whoever last did, or empty.
    replaced: []const u8,

    fn path(r: File) []const u8 {
        return r.f.path.slice();
    }

    fn name(r: File) []const u8 {
        return nameOf(r.path());
    }

    fn folder(r: File) []const u8 {
        return folderOf(r.path());
    }

    /// Every time it looked, it wasn't there or couldn't be had.
    fn isMissed(r: File) bool {
        return r.f.opens == 0 and r.f.fails > 0;
    }

    fn state(r: File) []const u8 {
        if (r.replaced.len > 0) return r.replaced;
        if (r.f.handles > 0) return if (r.f.maps > 0) "open, mapped" else "open";
        if (r.f.isMissing) return "not found";
        if (r.isMissed()) return "never opened";
        if (r.f.opens == 0) return "only checked";
        return if (r.f.isFolder) "folder" else if (r.f.maps > 0) "mapped" else "";
    }

    pub fn text(r: File, column: usize, a: std.mem.Allocator) []const u8 {
        return switch (column) {
            0 => r.name(),
            1 => units.since(a, r.ago),
            2 => units.count(a, r.f.opens),
            3 => units.count(a, r.f.reads),
            4 => units.size(a, r.f.bytesRead),
            5 => units.size(a, r.f.bytesWritten),
            6 => r.by,
            7 => r.state(),
            8 => r.folder(),
            9 => units.count(a, r.f.writes),
            10 => units.count(a, r.f.checks),
            else => units.count(a, r.f.fails),
        };
    }

    pub fn tone(r: File, column: usize) Ui.Tone {
        const none = switch (column) {
            2 => r.f.opens == 0,
            3, 4 => r.f.reads == 0,
            5, 9 => r.f.writes == 0,
            10 => r.f.checks == 0,
            11 => r.f.fails == 0,
            else => false,
        };
        if (none) return .quiet;
        return switch (column) {
            0 => if (r.isMissed()) .warning else if (r.f.isFolder) .soft else .plain,
            1, 8 => .quiet,
            5, 9 => .second,
            6 => if (r.f.byPlugins.len > 0) .second else .soft,
            7 => if (r.replaced.len > 0) .second else if (r.f.handles > 0) .main else if (r.isMissed()) .warning else .quiet,
            11 => .warning,
            else => .soft,
        };
    }

    pub fn order(a: File, b: File, column: usize) std.math.Order {
        return switch (column) {
            0 => listing.words(a.name(), b.name()),
            // The last used first
            1 => std.math.order(b.ago, a.ago),
            2 => std.math.order(a.f.opens, b.f.opens),
            3 => std.math.order(a.f.reads, b.f.reads),
            4 => std.math.order(a.f.bytesRead, b.f.bytesRead),
            5 => std.math.order(a.f.bytesWritten, b.f.bytesWritten),
            6 => listing.words(a.by, b.by),
            7 => listing.words(a.state(), b.state()),
            8 => listing.words(a.folder(), b.folder()),
            9 => std.math.order(a.f.writes, b.f.writes),
            10 => std.math.order(a.f.checks, b.f.checks),
            else => std.math.order(a.f.fails, b.f.fails),
        };
    }
};

const done_columns = [_]Ui.Column{
    .{ .title = .from("When"), .part = 10, .digits = 7, .@"align" = .right, .sorts = false },
    .{ .title = .from("By"), .part = 14, .digits = 10, .sorts = false },
    .{ .title = .from("Did"), .part = 14, .digits = 10, .sorts = false },
    .{ .title = .from("Name"), .part = 26, .digits = 14, .sorts = false },
    .{ .title = .from("Size"), .part = 10, .digits = 7, .@"align" = .right, .sorts = false },
    .{ .title = .from("From"), .part = 12, .digits = 8, .@"align" = .right, .sorts = false, .extra = true },
    .{ .title = .from("Result"), .part = 16, .digits = 10, .sorts = false },
    .{ .title = .from("Thread"), .part = 10, .digits = 6, .@"align" = .right, .sorts = false, .extra = true },
    .{ .title = .from("Folder"), .part = 40, .digits = 16, .sorts = false },
};

const Done = struct {
    key: u64,
    d: W.FileActivity,
    ago: f64,

    /// Whose, by what each is called.
    by: []const u8,

    /// `replaced by` whoever did, or empty.
    replaced: []const u8,

    fn moves(r: Done) bool {
        return r.d.kind == .read or r.d.kind == .write;
    }

    pub fn text(r: Done, column: usize, a: std.mem.Allocator) []const u8 {
        return switch (column) {
            0 => units.since(a, r.ago),
            1 => r.by,
            2 => if (r.d.count > 1) units.say(a, "{s} x{d}", .{ r.did(), r.d.count }) else r.did(),
            3 => nameOf(r.d.path.slice()),
            4 => if (r.moves()) units.size(a, r.d.bytes) else "",
            5 => if (r.moves() and r.d.offset >= 0) units.say(a, "{X}", .{@as(u64, @intCast(r.d.offset))}) else "",
            6 => if (r.replaced.len > 0) r.replaced else switch (r.d.kind) {
                .fail => reason(a, r.d.status),
                .check => if (r.d.status == 0) "there" else reason(a, r.d.status),
                else => "",
            },
            7 => units.say(a, "{d}", .{r.d.thread}),
            else => folderOf(r.d.path.slice()),
        };
    }

    fn did(r: Done) []const u8 {
        return switch (r.d.kind) {
            .open => "opened",
            .fail => "failed",
            .check => "checked",
            .read => "read",
            .write => "wrote",
            .map => "mapped",
            .close => "closed",
            else => "",
        };
    }

    pub fn tone(r: Done, column: usize) Ui.Tone {
        return switch (column) {
            1 => if (r.d.byGame) .soft else .second,
            2 => switch (r.d.kind) {
                .fail => .warning,
                .write => .second,
                .read => .main,
                else => .soft,
            },
            3 => .plain,
            6 => if (r.replaced.len > 0) .second else if (r.d.status == 0) .quiet else .warning,
            0, 7, 8 => .quiet,
            else => .soft,
        };
    }

    /// The newest first, as they're added.
    pub fn order(_: Done, _: Done, _: usize) std.math.Order {
        return .eq;
    }
};

pub fn open(p: *GameFiles, shared: *Shared) void {
    p.* = .{
        .view = undefined,
        .shared = shared,
        .files = .init(shared.a, shared.api.clipboard(), &file_columns, .{ .column = 1, .down = true }),
        .done = .init(shared.a, shared.api.clipboard(), &done_columns, null),
    };
    p.view.open(shared, p, .{ .key = .from("game_files"), .title = .from("Files"), .icon = .from("folder-open") });
}

pub fn close(p: *GameFiles) void {
    p.view.close();
    p.files.deinit();
    p.done.deinit();
    for (p.plugins.items) |id| p.shared.a.free(id);
    p.plugins.deinit(p.shared.a);
    p.names.deinit(p.shared.a);
}

pub fn build(p: *GameFiles, a: std.mem.Allocator, ui: Ui.View) !void {
    ui.live(described.often, .init(p, list));
    const corner = ui.corner();
    corner.with(.{ .tip = .from("Include files that don't exist") }).toggle("Not found", p.missing, .init(p, setMissing));
    const sides = try a.alloc(skry.String, p.plugins.items.len + 2);
    sides[0] = .from(everyone);
    sides[1] = .from(game);
    for (sides[2..], p.plugins.items) |*to, id| to.* = .from(try a.dupe(u8, p.shared.titles.of(id)));
    corner.with(.{ .key = .from("whose"), .width = 130 }).choice("", @as([]const skry.String, sides), p.side, .init(p, setSide));
    corner.with(.{ .key = .from("show"), .width = 90 }).choice("", @as([]const skry.String, &shows), p.show, .init(p, setShow));
    if (p.show == 0) p.files.search(corner) else p.done.search(corner);

    if (p.show == 0) p.files.copying(ui, p.shared.keys.panel.now.copy) else p.done.copying(ui, p.shared.keys.panel.now.copy);
    const any = p.picked() != null;
    ui.with(.{ .enabled = any }).command("Copy path", &.{}, .init(p, copyPath));
    ui.line();
    ui.with(.{ .enabled = any }).command("Show in Explorer", &.{}, .init(p, showFile));
}

fn list(p: *GameFiles, ui: Ui.View) void {
    const none = if (p.shared.api.gameFiles().isHooked()) "No files yet." else "Can't see all of the game's files. Check the log.";
    if (p.show == 0) {
        p.files.restart();
        p.takeFiles() catch {};
        p.view.count(p.files.all.items.len);
        p.files.table(ui.with(.{ .key = .from("files") }).column(), none, .none) catch {};
    } else {
        p.done.restart();
        p.takeDone() catch {};
        p.view.count(null);
        p.done.table(ui.with(.{ .key = .from("activity") }).column(), none, .none) catch {};
    }
}

/// Its path.
fn picked(p: *const GameFiles) ?[]const u8 {
    if (p.show == 0) return if (p.files.picked()) |one| one.path() else null;
    return if (p.done.picked()) |one| one.d.path.slice() else null;
}

fn setMissing(p: *GameFiles, on: bool) void {
    p.missing = on;
}

fn setSide(p: *GameFiles, to: u32) void {
    p.side = to;
}

fn setShow(p: *GameFiles, to: u32) void {
    p.show = to;
}

fn copyPath(p: *GameFiles) void {
    if (p.picked()) |path| p.shared.copy(path);
}

fn showFile(p: *GameFiles) void {
    const path = p.picked() orelse return;
    disk.show(p.shared.api.files(), path) catch |err| std.log.err("can't show {s}: {s}", .{ path, p.shared.why(err) });
}

/// Their paths stay as long as Wraith does.
fn takeFiles(p: *GameFiles) !void {
    const now = p.shared.api.time().real();
    const a = p.files.arena.allocator();
    try p.nameAll();
    for (p.shared.api.gameFiles().list()) |f| {
        var by: std.ArrayList(u8) = .empty;
        var shown = p.side == 0 or (p.side == 1 and f.byGame);
        if (f.byGame) try by.appendSlice(a, game);
        for (f.byPlugins.slice()) |id| {
            const i = try p.pluginOf(id.slice());
            if (p.side == i + 2) shown = true;
            if (by.items.len > 0) try by.appendSlice(a, ", ");
            try by.appendSlice(a, p.names.items[i]);
        }
        if (!shown or (f.isMissing and f.opens == 0 and !p.missing)) continue;
        try p.files.add(.{ .key = listing.keyOf(.{f.path.slice()}), .f = f, .ago = now - f.lastUsed, .by = by.items, .replaced = try p.replacedBy(a, f.replacedBy.slice()) });
    }
}

/// Finds each one's name. Call it before getting the list, as it may wait for a promise.
fn nameAll(p: *GameFiles) !void {
    if (p.plugins.items.len == 0) _ = try p.pluginOf("");
    for (p.plugins.items, p.names.items) |id, *to| to.* = p.shared.titles.of(id);
}

/// Its index in `plugins`. A new one shows its id until the next update.
fn pluginOf(p: *GameFiles, id: []const u8) !usize {
    for (p.plugins.items, 0..) |x, i| if (std.mem.eql(u8, x, id)) return i;
    const a = p.shared.a;
    try p.plugins.ensureUnusedCapacity(a, 1);
    try p.names.ensureUnusedCapacity(a, 1);
    const new = try a.dupe(u8, id);
    p.plugins.appendAssumeCapacity(new);
    p.names.appendAssumeCapacity(new);
    return p.plugins.items.len - 1;
}

fn replacedBy(p: *GameFiles, a: std.mem.Allocator, id: []const u8) ![]const u8 {
    return if (id.len == 0) "" else std.mem.concat(a, u8, &.{ "replaced by ", p.names.items[try p.pluginOf(id)] });
}

fn takeDone(p: *GameFiles) !void {
    const now = p.shared.api.time().real();
    try p.nameAll();
    const all = p.shared.api.gameFiles().activity();
    for (0..all.len) |back| {
        const d = all[all.len - 1 - back];
        const i: usize = if (d.byGame) 0 else 1 + try p.pluginOf(d.plugin.slice());
        if ((d.isMissing and !p.missing) or (p.side != 0 and p.side != i + 1)) continue;
        try p.done.add(.{ .key = d.number, .d = d, .ago = now - d.time, .by = if (i == 0) game else try p.done.text(p.names.items[i - 1]), .replaced = try p.replacedBy(p.done.arena.allocator(), d.replacedBy.slice()) });
    }
}

pub fn nameOf(path: []const u8) []const u8 {
    const name = std.fs.path.basenameWindows(path);
    return if (name.len == 0) path else name;
}

pub fn folderOf(path: []const u8) []const u8 {
    return std.fs.path.dirnameWindows(path) orelse "";
}

/// Explains an NTSTATUS, for common ones from opening files.
fn reason(a: std.mem.Allocator, status: u32) []const u8 {
    return switch (status) {
        0xC0000034 => "not found",
        0xC000003A => "folder not found",
        0xC0000022 => "access denied",
        0xC0000043 => "in use",
        0xC0000035 => "already there",
        0xC00000BA => "is a folder",
        0xC0000103 => "not a folder",
        0xC0000033 => "bad name",
        0xC0000056 => "being deleted",
        else => units.say(a, "{X:0>8}", .{status}),
    };
}

const tests = struct {
    test "a path's name and folder" {
        try std.testing.expectEqualStrings("a.pak", nameOf("C:\\Example\\a.pak"));
        try std.testing.expectEqualStrings("C:\\", nameOf("C:\\"));
        try std.testing.expectEqualStrings("C:\\Example", folderOf("C:\\Example\\a.pak"));
    }
};

test {
    _ = tests;
}
