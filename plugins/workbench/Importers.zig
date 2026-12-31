//! `Wraith.Workbench.Importers`: the kinds of file other plugins import into the project. Any thread.

const std = @import("std");
const rt = @import("skry_rt_zig");
const copied = @import("lib_memory").copied;
const wraith = @import("wraith");
const Api = @import("wraith_workbench").Wraith.Workbench;
const Edits = @import("Edits.zig");
const disk = @import("plugins_shared").disk;
const W = wraith.Wraith;
const Skry = wraith.Skry;
const String = wraith.skry.String;
const Allocator = std.mem.Allocator;

const Importers = @This();

const io = @import("shared_builtin").io;

const Read = @typeInfo(@TypeOf(Api.Importers.add)).@"fn".param_types[2].?;

a: Allocator,
api: W.Api,
provided: Skry.Owned = .none,

/// Guards `kinds`.
lock: std.Io.Mutex = .init,

/// The newest last.
kinds: std.ArrayList(*Kind) = .empty,

/// One plugin's kind of file.
const Kind = struct {
    of: *Importers,
    title: []const u8,
    extension: []const u8,
    read: Read,

    /// Held while it's reading, which dropping it waits for.
    reading: std.Io.Mutex = .init,

    fn create(x: *Importers, options: Api.ImporterOptions, read: Read) error{OutOfMemory}!*Kind {
        const k = try x.a.create(Kind);
        errdefer x.a.destroy(k);
        const title = try x.a.dupe(u8, options.title.slice());
        errdefer x.a.free(title);
        const extension = try x.a.dupe(u8, options.extension.slice());
        errdefer x.a.free(extension);
        k.* = .{ .of = x, .title = title, .extension = extension, .read = read };
        x.lock.lockUncancelable(io);
        defer x.lock.unlock(io);
        try x.kinds.append(x.a, k);
        return k;
    }

    pub fn drop(k: *Kind) void {
        const x = k.of;
        {
            x.lock.lockUncancelable(io);
            defer x.lock.unlock(io);
            _ = x.kinds.orderedRemove(std.mem.findScalar(*Kind, x.kinds.items, k).?);
        }
        k.reading.lockUncancelable(io);
        k.reading.unlock(io);
        k.read.drop();
        x.a.free(k.title);
        x.a.free(k.extension);
        x.a.destroy(k);
    }
};

/// Provides it. Its address can't change after.
pub fn open(x: *Importers) void {
    x.provided = x.api.plugins().provide(Api.Importers, .from(x));
}

/// Plugins that added any have stopped by now.
pub fn close(x: *Importers) void {
    x.provided.drop();
    x.kinds.deinit(x.a);
}

pub fn add(x: *Importers, options: Api.ImporterOptions, read: Read) Skry.Owned {
    return .from(Kind.create(x, options, read) catch {
        read.drop();
        return .none;
    });
}

/// Like `, or a Cheat Engine table (.ct)` for each, in `a`.
pub fn listed(x: *Importers, a: Allocator) error{OutOfMemory}![]const u8 {
    x.lock.lockUncancelable(io);
    defer x.lock.unlock(io);
    var out: std.ArrayList(u8) = .empty;
    for (x.kinds.items) |k| try out.print(a, ", or a {s} (.{s})", .{ k.title, k.extension });
    return out.items;
}

/// All of them together, then `first` and each alone, in `a`.
pub fn kindsWith(x: *Importers, a: Allocator, first: W.FileKind) error{OutOfMemory}![]const W.FileKind {
    x.lock.lockUncancelable(io);
    defer x.lock.unlock(io);
    const all = try a.alloc(String, x.kinds.items.len + 1);
    all[0] = first.extensions.slice()[0];
    for (all[1..], x.kinds.items) |*to, k| to.* = .from(try a.dupe(u8, k.extension));
    if (all.len == 1) return a.dupe(W.FileKind, &.{first});
    const out = try a.alloc(W.FileKind, all.len + 1);
    out[0] = .{ .name = .from("All kinds"), .extensions = .from(all) };
    out[1] = first;
    for (out[2..], all[1..], x.kinds.items) |*to, *e, k| to.* = .{ .name = .from(try a.dupe(u8, k.title)), .extensions = .from(e[0..1]) };
    return out;
}

/// What the file at `path` has for the project, in `a`, an arena. Needs a thread that can block.
pub fn importFile(x: *Importers, a: Allocator, path: []const u8) !Edits.Import {
    const runtime = x.api.runtime();
    if (!std.fs.path.isAbsolute(path)) return rt.explain(runtime, error.NotFound, "it needs a full path", .{});
    const extension = std.mem.trimStart(u8, std.fs.path.extension(path), ".");
    const k = x.find(extension) orelse return rt.explain(runtime, error.Unreadable, "nothing here imports .{s} files", .{extension});
    defer k.reading.unlock(io);
    const data = try disk.read(a, x.api.files(), path);
    var taking: Taking = .{ .a = a };
    try k.read.call(.{ std.fs.path.basename(path), data, Api.Importing.from(&taking) });
    if (taking.is_short) return error.OutOfMemory;
    return .{
        .title = try a.dupe(u8, std.fs.path.stem(path)),
        .files = taking.files.items,
        .wrs = taking.wrs.items,
        .depends = taking.depends.items,
        .needs = taking.depends.items,
        .rows = taking.rows.items,
        .said = taking.said.items,
    };
}

/// The newest for `extension`, with its `reading` held.
fn find(x: *Importers, extension: []const u8) ?*Kind {
    x.lock.lockUncancelable(io);
    defer x.lock.unlock(io);
    var i = x.kinds.items.len;
    while (i > 0) {
        i -= 1;
        const k = x.kinds.items[i];
        if (!std.ascii.eqlIgnoreCase(k.extension, extension)) continue;
        k.reading.lockUncancelable(io);
        return k;
    }
    return null;
}

/// `Wraith.Workbench.Importing`, copying into `a`.
const Taking = struct {
    a: Allocator,
    files: std.ArrayList(disk.File) = .empty,
    wrs: std.ArrayList([]const u8) = .empty,
    depends: std.ArrayList(W.Dependency) = .empty,
    rows: std.ArrayList(W.ListRow) = .empty,
    said: std.ArrayList(u8) = .empty,
    is_short: bool = false,

    pub fn addFile(t: *Taking, path: []const u8, data: []const u8, runs: bool) void {
        t.file(path, data, runs) catch t.short();
    }

    fn file(t: *Taking, path: []const u8, data: []const u8, runs: bool) !void {
        const copy = try t.a.dupe(u8, path);
        try t.files.append(t.a, .{ .path = copy, .data = try t.a.dupe(u8, data) });
        if (runs) try t.wrs.append(t.a, copy);
    }

    pub fn addAddresses(t: *Taking, rows: []const W.ListRow) void {
        t.rows.appendSlice(t.a, copied(t.a, rows) catch return t.short()) catch t.short();
    }

    pub fn addDependency(t: *Taking, dependency: W.Dependency) void {
        t.depends.append(t.a, copied(t.a, dependency) catch return t.short()) catch t.short();
    }

    pub fn say(t: *Taking, text: []const u8) void {
        t.said.print(t.a, "{s}{s}", .{ if (t.said.items.len > 0) "\n" else "", text }) catch t.short();
    }

    fn short(t: *Taking) void {
        t.is_short = true;
    }
};

const tests = struct {
    const testing = std.testing;

    test "what an importer gives is copied" {
        var arena: std.heap.ArenaAllocator = .init(testing.allocator);
        defer arena.deinit();
        var t: Taking = .{ .a = arena.allocator() };
        const into: Api.Importing = .from(&t);
        var text = "a.wrs".*;
        into.addFile(&text, "one", true);
        into.addFile("notes.md", "two", false);
        into.addDependency(.{ .id = .from(&text) });
        into.addAddresses(&.{.{ .entry = .{ .label = .from(&text) }, .parent = 0, .depth = 0, .fullName = .empty }});
        into.say("one");
        into.say("two");
        @memset(&text, 'x');
        try testing.expectEqual(2, t.files.items.len);
        try testing.expectEqual(1, t.wrs.items.len);
        try testing.expectEqualStrings("a.wrs", t.wrs.items[0]);
        try testing.expectEqualStrings("a.wrs", t.depends.items[0].id.slice());
        try testing.expectEqualStrings("a.wrs", t.rows.items[0].entry.label.slice());
        try testing.expectEqualStrings("one\ntwo", t.said.items);
    }
};

test {
    _ = tests;
}
