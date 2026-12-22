//! The player's address list, saved as `addresses.wraith` in the project. Each change is parsed and written back one at a time. Any thread.

const std = @import("std");
const os = @import("lib_os");
const mem = @import("host_mem");
const copied = @import("lib_memory").copied;
const W = @import("wraith").Wraith;
const Names = @import("../game/Names.zig");
const Log = @import("shared_log");
const Project = @import("Project.zig");
const Tree = @import("Tree.zig");
const entry = @import("entry.zig");

const atomic = os.atomic;

const AddressList = @This();

pub const path = "addresses.wraith";

pub const Error = Tree.Error || entry.Error || error{
    /// The project's list can't be read, so it isn't changed.
    Broken,
    Unwritable,
};

a: std.mem.Allocator,
project: *Project,
names: *Names,
log: *Log,

/// Whose the names are, the player's.
owner: Names.Owner = .{ .id = "", .player = true },

/// For `now`.
lock: os.sync.Mutex = .{},
now: Parsed,

/// One at a time parses the project's, so the last to is the newest.
syncing: os.sync.Mutex = .{},

/// One change at a time.
editing: os.sync.Mutex = .{},

/// Goes up with `now`.
changes: atomic.Value(u32) = .init(1),

const Parsed = struct {
    arena: std.heap.ArenaAllocator,
    rows: []const W.ListRow = &.{},

    /// Where each is in `rows`, by id.
    places: std.hash_map.Auto(u64, usize) = .empty,

    /// The location of each with a name.
    named: std.hash_map.String([]const u8) = .empty,

    /// Frees `arena` on an error.
    fn of(a: std.mem.Allocator, project: *Project) !Parsed {
        var p: Parsed = .{ .arena = .init(a) };
        errdefer p.arena.deinit();
        const x = p.arena.allocator();
        const tree = try load(x, project);
        p.rows = tree.rows.items;
        for (p.rows, 0..) |r, i| {
            try p.places.put(x, r.entry.id, i);
            // Keeps the first with the same id, as the file may have been edited
            if (Tree.nameOf(r)) |name| if (!p.named.contains(name)) try p.named.put(x, name, r.entry.location.slice());
        }
        return p;
    }
};

/// Don't move it until `deinit`.
pub fn init(l: *AddressList, a: std.mem.Allocator, project: *Project, names: *Names, log: *Log) void {
    l.* = .{ .a = a, .project = project, .names = names, .log = log, .now = .{ .arena = .init(a) } };
    project.listeners[0] = .{ .ctx = l, .changed = changed };
}

pub fn deinit(l: *AddressList) void {
    l.project.listeners[0] = null;
    l.names.removeOwner(&l.owner);
    l.now.arena.deinit();
}

fn changed(ctx: *anyopaque, file: ?[]const u8) void {
    if (file) |f| if (!std.mem.eql(u8, f, path)) return;
    const l: *AddressList = @ptrCast(@alignCast(ctx));
    l.sync();
}

/// Reads the project's list. Only updates names that changed, as each one resets every lookup.
fn sync(l: *AddressList) void {
    l.syncing.lock();
    defer l.syncing.unlock();
    const next = Parsed.of(l.a, l.project) catch |err| empty: {
        l.log.write(.err, "wraith.project", if (err == error.OutOfMemory) "out of memory for the address list" else path ++ " isn't a valid address list, so none is shown");
        break :empty Parsed{ .arena = .init(l.a) };
    };
    var old = old: {
        l.lock.lock();
        defer l.lock.unlock();
        defer l.now = next;
        break :old l.now;
    };
    defer old.arena.deinit();
    var gone = old.named.keyIterator();
    while (gone.next()) |name| if (!next.named.contains(name.*)) l.names.remove(&l.owner, name.*);
    var it = next.named.iterator();
    while (it.next()) |x| {
        const name = x.key_ptr.*;
        if (old.named.get(name)) |was| if (std.mem.eql(u8, was, x.value_ptr.*)) continue;
        l.names.put(&l.owner, name, x.value_ptr.*) catch l.log.write(.err, "wraith.project", "out of memory for a name");
    }
    _ = l.changes.fetchAdd(1, .release);
}

fn load(a: std.mem.Allocator, project: *Project) error{ OutOfMemory, Broken }!Tree {
    const text = project.read(a, path) catch |err| return if (err == error.NotFound) .{ .a = a } else error.OutOfMemory;
    return Tree.parse(a, text);
}

/// Made with `a`.
pub fn rows(l: *AddressList, a: std.mem.Allocator) error{OutOfMemory}![]W.ListRow {
    l.lock.lock();
    defer l.lock.unlock();
    const out = try a.alloc(W.ListRow, l.now.rows.len);
    for (l.now.rows, out) |r, *to| to.* = try copied(a, r);
    return out;
}

fn find(l: *AddressList, a: std.mem.Allocator, id: u64) error{ OutOfMemory, NotFound }!W.ListEntry {
    l.lock.lock();
    defer l.lock.unlock();
    return copied(a, l.now.rows[l.now.places.get(id) orelse return error.NotFound].entry);
}

pub const Value = struct {
    address: ?usize = null,
    text: []const u8 = "",

    /// Why there's no value.
    problem: []const u8 = "",
};

/// The current value of `id`, allocated with `a`.
pub fn read(l: *AddressList, a: std.mem.Allocator, id: u64) error{ OutOfMemory, NotFound }!Value {
    const e = try l.find(a, id);
    if (e.group) return .{};
    var why: Names.Problem = .init(a);
    const at = l.names.eval(&l.owner, e.location.slice(), &.{}, &why) catch return .{ .problem = try a.dupe(u8, why.message()) };
    const bytes = try a.alloc(u8, entry.sizeOf(e));
    if (!mem.probe.read(at, bytes)) return .{ .address = at, .problem = try std.fmt.allocPrint(a, "can't read 0x{X}", .{at}) };
    return .{ .address = at, .text = try entry.show(a, e, bytes) };
}

/// `why` says where it isn't.
pub fn setValue(l: *AddressList, id: u64, text: []const u8, why: *Names.Problem) (Error || Names.Error)!void {
    var arena: std.heap.ArenaAllocator = .init(l.a);
    defer arena.deinit();
    const a = arena.allocator();
    const e = try l.find(a, id);
    if (e.group) return error.InvalidValue;
    const bytes = try entry.read(a, e, text);
    const at = try l.names.eval(&l.owner, e.location.slice(), &.{}, why);
    if (!mem.probe.write(at, bytes)) return error.Unwritable;
}

/// Returns their ids, allocated with `a`.
pub fn add(l: *AddressList, a: std.mem.Allocator, entries: []const W.ListEntry, parent: u64, after: u64) Error![]u64 {
    var e: Edit = try .begin(l);
    defer e.end();
    const ids = try a.dupe(u64, try e.tree.add(entries, parent, after));
    if (ids.len > 0) try e.write();
    return ids;
}

/// Adds another list in a group called `label`. Returns the names that were already taken.
pub fn merge(l: *AddressList, a: std.mem.Allocator, text: []const u8, label: []const u8) Error![]const []const u8 {
    var arena: std.heap.ArenaAllocator = .init(l.a);
    defer arena.deinit();
    return l.mergeRows(a, (try Tree.parse(arena.allocator(), text)).rows.items, label);
}

/// As `merge`, with a list's rows.
pub fn mergeRows(l: *AddressList, a: std.mem.Allocator, from: []const W.ListRow, label: []const u8) Error![]const []const u8 {
    var e: Edit = try .begin(l);
    defer e.end();
    const taken = try e.tree.merge(from, label);
    try e.write();
    const out = try a.alloc([]const u8, taken.len);
    for (taken, out) |name, *to| to.* = try a.dupe(u8, name);
    return out;
}

pub fn update(l: *AddressList, to: W.ListEntry) Error!void {
    var e: Edit = try .begin(l);
    defer e.end();
    try e.tree.update(to);
    try e.write();
}

pub fn remove(l: *AddressList, ids: []const u64) Error!void {
    var e: Edit = try .begin(l);
    defer e.end();
    if (try e.tree.remove(ids)) try e.write();
}

pub fn move(l: *AddressList, ids: []const u64, parent: u64, before: u64) Error!void {
    var e: Edit = try .begin(l);
    defer e.end();
    try e.tree.move(ids, parent, before);
    try e.write();
}

pub fn replace(l: *AddressList, to: []const W.ListRow) Error!void {
    var e: Edit = try .begin(l);
    defer e.end();
    try e.tree.replace(to);
    try e.write();
}

/// One change, from a fresh parse.
const Edit = struct {
    list: *AddressList,
    arena: *std.heap.ArenaAllocator,
    tree: Tree,

    fn begin(l: *AddressList) Error!Edit {
        l.editing.lock();
        errdefer l.editing.unlock();
        const arena = try l.a.create(std.heap.ArenaAllocator);
        errdefer l.a.destroy(arena);
        arena.* = .init(l.a);
        errdefer arena.deinit();
        return .{ .list = l, .arena = arena, .tree = try load(arena.allocator(), l.project) };
    }

    fn end(e: *Edit) void {
        e.arena.deinit();
        e.list.a.destroy(e.arena);
        e.list.editing.unlock();
    }

    /// The project tells `sync`.
    fn write(e: *Edit) error{OutOfMemory}!void {
        e.list.project.write(path, try e.tree.toText()) catch |err| return if (err == error.OutOfMemory) error.OutOfMemory else unreachable;
    }
};
