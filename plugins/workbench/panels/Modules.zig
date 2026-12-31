//! Modules: the exe and every loaded DLL, with file info and who it belongs to. Highlights graphics DLLs that aren't Windows' own.

const std = @import("std");
const disk = @import("plugins_shared").disk;
const rt = @import("skry_rt_zig");
const Shared = @import("../Shared.zig");
const units = @import("plugins_shared").units;
const listing = @import("plugins_shared").Rows;
const described = @import("../Described.zig");
const Ui = @import("wraith_ui").Wraith.Ui;
const W = @import("wraith").Wraith;

const Modules = @This();

const io = @import("shared_builtin").io;

view: described.Described(Modules),
shared: *Shared,
rows: listing.Rows(Row),

/// What reads their files.
group: W.TaskGroup,

/// For what follows.
lock: std.Io.Mutex = .init,

/// Holds `files`.
arena: std.heap.ArenaAllocator,

/// By path, null until it's read. Each is read once.
files: std.hash_map.String(?File) = .empty,

unread: std.ArrayList([]const u8) = .empty,
reading: bool = false,

const File = struct {
    /// Like `DXVK`, or empty.
    wrapper: []const u8 = "",

    /// It's a graphics DLL that isn't Windows' own.
    replaced: bool = false,

    what: []const u8 = "",
    version: []const u8 = "",
    company: []const u8 = "",
};

const Whose = enum { game, wraith, plugin, windows, other };

const columns = [_]Ui.Column{
    .{ .title = .from("Name"), .part = 26, .digits = 12 },
    .{ .title = .from("What"), .part = 30, .digits = 10 },
    .{ .title = .from("Whose"), .part = 14, .digits = 8 },
    .{ .title = .from("Version"), .part = 16, .digits = 8 },
    .{ .title = .from("Address"), .part = 18, .digits = 12, .@"align" = .right },
    .{ .title = .from("Size"), .part = 12, .digits = 7, .@"align" = .right, .down = true },
    .{ .title = .from("Company"), .part = 20, .digits = 8, .extra = true },
    .{ .title = .from("Path"), .part = 50, .digits = 16, .extra = true },
};

const Row = struct {
    key: u64,
    name: []const u8,
    path: []const u8,
    base: usize,
    size: usize,
    kind: Whose,
    whose: []const u8,
    file: File,

    pub fn text(r: Row, column: usize, a: std.mem.Allocator) []const u8 {
        return switch (column) {
            0 => r.name,
            1 => if (r.file.wrapper.len == 0) r.file.what else if (r.file.what.len == 0 or std.ascii.eqlIgnoreCase(r.file.what, r.file.wrapper)) r.file.wrapper else units.say(a, "{s}: {s}", .{ r.file.wrapper, r.file.what }),
            2 => r.whose,
            3 => r.file.version,
            4 => units.say(a, "{X}", .{r.base}),
            5 => units.size(a, r.size),
            6 => r.file.company,
            else => r.path,
        };
    }

    pub fn tone(r: Row, column: usize) Ui.Tone {
        if (r.file.replaced and column <= 1) return .warning;
        return switch (column) {
            0 => if (r.kind == .windows) .soft else .plain,
            2 => switch (r.kind) {
                .wraith, .plugin => .second,
                .game => .main,
                .windows, .other => .quiet,
            },
            3, 4 => .quiet,
            else => .soft,
        };
    }

    pub fn order(a: Row, b: Row, column: usize) std.math.Order {
        return switch (column) {
            0 => listing.words(a.name, b.name),
            1 => listing.words(a.file.what, b.file.what),
            2 => listing.words(a.whose, b.whose),
            3 => listing.words(a.file.version, b.file.version),
            4 => std.math.order(a.base, b.base),
            5 => std.math.order(a.size, b.size),
            6 => listing.words(a.file.company, b.file.company),
            else => listing.words(a.path, b.path),
        };
    }
};

pub fn open(p: *Modules, shared: *Shared) void {
    p.* = .{
        .view = undefined,
        .shared = shared,
        .rows = .init(shared.a, shared.api.clipboard(), &columns, .{ .column = 0 }),
        .group = shared.api.tasks().group(),
        .arena = .init(shared.a),
    };
    p.view.open(shared, p, .{ .key = .from("modules"), .title = .from("Modules"), .icon = .from("package") });
}

pub fn close(p: *Modules) void {
    // Waits for running reads
    p.group.drop();
    p.view.close();
    p.rows.deinit();
    p.files.deinit(p.shared.a);
    p.unread.deinit(p.shared.a);
    p.arena.deinit();
}

pub fn build(p: *Modules, _: std.mem.Allocator, ui: Ui.View) !void {
    ui.live(described.often, .init(p, list));
    p.rows.search(ui.corner());
    p.rows.copying(ui, p.shared.keys.panel.now.copy);
    inline for (.{ "Copy name", "Copy address", "Copy path" }, .{ copyName, copyAddress, copyPath }) |label, does| ui.with(.{ .enabled = p.rows.picked() != null }).command(label, &.{}, .init(p, does));
    ui.line();
    ui.with(.{ .enabled = p.rows.picked() != null }).command("Show in Explorer", &.{}, .init(p, showFile));
    ui.line();
    Shared.places(ui, p.rows.picked() != null, p, spot);
}

fn list(p: *Modules, ui: Ui.View) void {
    p.rows.restart();
    p.take() catch {};
    p.view.count(p.rows.all.items.len);
    p.rows.table(ui, "", .none) catch {};
}

fn copyName(p: *Modules) void {
    if (p.rows.picked()) |one| p.shared.copy(one.name);
}

fn copyAddress(p: *Modules) void {
    var buf: [16]u8 = undefined;
    if (p.rows.picked()) |one| p.shared.copy(std.fmt.bufPrint(&buf, "{X}", .{one.base}) catch unreachable);
}

fn copyPath(p: *Modules) void {
    if (p.rows.picked()) |one| p.shared.copy(one.path);
}

fn showFile(p: *Modules) void {
    const one = p.rows.picked() orelse return;
    disk.show(p.shared.api.files(), one.path) catch |err| std.log.err("can't show {s}: {s}", .{ one.path, p.shared.why(err) });
}

fn spot(p: *Modules) ?Shared.Spot {
    return .{ .address = (p.rows.picked() orelse return null).base, .size = 64 };
}

fn take(p: *Modules) !void {
    const api = p.shared.api;
    const a = p.rows.arena.allocator();
    const plugins = (try rt.await(io, api.plugins().list()));
    const folders = try a.alloc(Folder, plugins.len);
    for (folders, plugins) |*to, one| to.* = .{ .path = try a.dupe(u8, one.folder.slice()), .title = try a.dupe(u8, one.title.slice()) };
    // Its text stays as long as Wraith does
    const about = api.about();

    const all = try a.dupe(W.Module, api.memory().modules());
    for (all) |*one| {
        one.name = .from(try a.dupe(u8, one.name.slice()));
        one.path = .from(try a.dupe(u8, one.path.slice()));
    }
    if (all.len == 0) return;
    const game = std.fs.path.dirnameWindows(all[0].path.slice()) orelse "";
    const system = for (all) |one| {
        if (std.ascii.eqlIgnoreCase(one.name.slice(), "kernel32.dll")) break std.fs.path.dirnameWindows(one.path.slice()) orelse "";
    } else "";

    p.lock.lockUncancelable(io);
    defer p.lock.unlock(io);
    for (all) |one| {
        const path = one.path.slice();
        const kind: Whose, const whose: []const u8 = if (one.base == about.base) .{ .wraith, "Wraith" } else for (folders) |f| {
            if (isIn(path, f.path)) break .{ .plugin, f.title };
        } else if (isIn(path, about.local.slice()) or isIn(path, about.roaming.slice())) .{ .wraith, "Wraith" } else if (isIn(path, system)) .{ .windows, "Windows" } else if (isIn(path, game)) .{ .game, "Game" } else .{ .other, "Other" };
        try p.rows.add(.{
            .key = listing.keyOf(.{ one.base, path }),
            .name = one.name.slice(),
            .path = path,
            .base = one.base,
            .size = one.size,
            .kind = kind,
            .whose = whose,
            .file = try p.fileOf(path) orelse .{},
        });
    }
    if (p.reading or p.unread.items.len == 0 or p.group.table == null) return;
    p.reading = p.group.start(.init(p, read));
}

const Folder = struct { path: []const u8, title: []const u8 };

fn isIn(path: []const u8, folder: []const u8) bool {
    if (folder.len == 0 or path.len <= folder.len) return false;
    for (path[0..folder.len], folder) |x, y| if (plain(x) != plain(y)) return false;
    return plain(path[folder.len]) == '\\' or plain(folder[folder.len - 1]) == '\\';
}

/// As paths are compared.
fn plain(x: u8) u8 {
    return if (x == '/') '\\' else std.ascii.toLower(x);
}

/// Null until it's read. Call with `lock` held.
fn fileOf(p: *Modules, path: []const u8) !?File {
    if (p.files.get(path)) |known| return known;
    try p.files.ensureUnusedCapacity(p.shared.a, 1);
    try p.unread.ensureUnusedCapacity(p.shared.a, 1);
    const copy = try p.arena.allocator().dupe(u8, path);
    p.files.putAssumeCapacity(copy, null);
    p.unread.appendAssumeCapacity(copy);
    return null;
}

/// A task that runs until each has been read.
fn read(p: *Modules) void {
    while (true) {
        const path = path: {
            p.lock.lockUncancelable(io);
            defer p.lock.unlock(io);
            break :path p.unread.pop() orelse {
                p.reading = false;
                break;
            };
        };
        // Its result lasts until this task's next call
        const info = disk.version(p.shared.api.files(), path) catch null;
        p.lock.lockUncancelable(io);
        defer p.lock.unlock(io);
        const to = p.files.getPtr(path) orelse continue;
        to.* = if (info) |*x| p.said(x) catch .{} else .{};
    }
    p.mark();
}

/// In `arena`. Under `lock`.
fn said(p: *Modules, info: *const W.FileVersion) !File {
    const a = p.arena.allocator();
    return .{
        .what = try a.dupe(u8, if (info.description.len > 0) info.description.slice() else info.product.slice()),
        .version = try a.dupe(u8, info.version.slice()),
        .company = try a.dupe(u8, info.company.slice()),
    };
}

/// Which graphics DLLs aren't as Windows has them.
fn mark(p: *Modules) void {
    const all = p.shared.api.graphics().replacedDlls();
    p.lock.lockUncancelable(io);
    defer p.lock.unlock(io);
    for (all) |one| {
        const known = p.files.getPtr(one.path.slice()) orelse continue;
        if (known.*) |*file| {
            file.replaced = true;
            file.wrapper = p.arena.allocator().dupe(u8, one.wrapper.slice()) catch "";
        }
    }
}

const tests = struct {
    test isIn {
        try std.testing.expect(isIn("C:\\Example\\bin\\a.dll", "c:\\example"));
        try std.testing.expect(isIn("C:\\Example\\a.dll", "C:/Example/"));
        try std.testing.expect(!isIn("C:\\Examples\\a.dll", "C:\\Example"));
        try std.testing.expect(!isIn("C:\\a.dll", ""));
    }
};

test {
    _ = tests;
}
