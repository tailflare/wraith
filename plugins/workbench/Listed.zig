//! Undo steps for the address list: changes to entries, except folding, and values that are set.

const std = @import("std");
const wraith = @import("wraith");
const copied = @import("lib_memory").copied;
const kinds = @import("kinds.zig");
const Shared = @import("Shared.zig");
const Workbench = @import("wraith_workbench").Wraith.Workbench;
const W = wraith.Wraith;
const Row = W.ListRow;
const skry = wraith.skry;

const Listed = @This();

a: std.mem.Allocator,
api: W.Api,

/// For what follows, and while the list's changed.
lock: std.Io.Mutex = .init,

/// Undo handlers for those, starting with the first.
handling: [2]wraith.Skry.Owned = @splat(.none),

/// How many changes there have been, to tell them apart in the history.
count: u64 = 0,

/// The entry changed by the last undo or redo, until it's shown. 0 if it's gone.
undone: ?u64 = null,

const io = std.Io.Threaded.global_single_threaded.io();

pub fn deinit(x: *Listed) void {
    for (x.handling) |one| if (one.table != null) one.drop();
}

/// Does `run`, with `args`, to the entries, as a step called `title`.
pub fn change(x: *Listed, title: []const u8, comptime run: anytype, args: anytype) anyerror!@typeInfo(@TypeOf(@call(.auto, run, args))).error_union.payload {
    x.lock.lockUncancelable(io);
    defer x.lock.unlock(io);
    x.handle();
    var arena: std.heap.ArenaAllocator = .init(x.a);
    defer arena.deinit();
    const list = x.api.addressList();
    const before = try copied(arena.allocator(), list.rows());
    const gave = try @call(.auto, run, args);
    x.note(title, before, try copied(arena.allocator(), list.rows()));
    return gave;
}

fn note(x: *Listed, title: []const u8, before: skry.ConstSlice(Row), after: skry.ConstSlice(Row)) void {
    if (same(before.slice(), after.slice())) return;
    x.count += 1;
    const history = x.api.history();
    history.changes(Workbench.ListChange, Workbench.ListRows).changed(.{ .number = x.count }, .from(Workbench.ListRows{ .rows = before }), .from(Workbench.ListRows{ .rows = after }));
    history.step(.from(title));
}

/// Sets the entry to the typed text, as a step called `title`.
pub fn setValue(x: *Listed, title: []const u8, entry: *const W.ListEntry, typed: []const u8) !void {
    x.lock.lockUncancelable(io);
    defer x.lock.unlock(io);
    x.handle();
    const list = x.api.addressList();
    const memory = x.api.memory();
    const id = entry.id;
    const both = try x.a.alloc(u8, kinds.sizeOf(entry) * 2);
    defer x.a.free(both);
    const before = both[0 .. both.len / 2];
    const after = both[both.len / 2 ..];
    const at = list.read(id).address.get();
    const had = if (at) |to| !std.meta.isError(memory.read(to, .from(before)).check()) else false;
    try list.setValue(id, .from(typed)).check();
    if (!had) return;
    try memory.read(at.?, .from(after)).check();
    const history = x.api.history();
    history.changes(Workbench.ListedValue, Workbench.WrittenBytes).changed(.{ .id = id }, .from(Workbench.WrittenBytes{ .bytes = .from(before) }), .from(Workbench.WrittenBytes{ .bytes = .from(after) }));
    history.step(.from(title));
}

/// Returns each undo or redo once.
pub fn takeUndone(x: *Listed) ?u64 {
    x.lock.lockUncancelable(io);
    defer x.lock.unlock(io);
    defer x.undone = null;
    return x.undone;
}

fn handle(x: *Listed) void {
    if (x.handling[0].table != null) return;
    const history = x.api.history();
    x.handling = .{
        history.changes(Workbench.ListChange, Workbench.ListRows).handle(.init(x, putRows)),
        history.changes(Workbench.ListedValue, Workbench.WrittenBytes).handle(.init(x, putValue)),
    };
}

/// Any thread.
fn putRows(x: *Listed, _: Workbench.ListChange, from: skry.Opt(Workbench.ListRows), to: skry.Opt(Workbench.ListRows)) void {
    const left = from.get().?.rows.slice();
    const rows = to.get().?.rows.slice();
    x.lock.lockUncancelable(io);
    defer x.lock.unlock(io);
    x.rowsBack(left, rows) catch |err| return x.failed(err);
    x.undone = for (rows) |*r| {
        if (find(left, r.entry.id)) |was| if (sameRow(was, r)) continue;
        break r.entry.id;
    } else 0;
}

fn rowsBack(x: *Listed, left: []const Row, to: []const Row) !void {
    var arena: std.heap.ArenaAllocator = .init(x.a);
    defer arena.deinit();
    const list = x.api.addressList();
    const now = list.rows().slice();
    if (!same(now, left)) return error.NotAsLeft;
    // Keeps what's folded
    const rows = try arena.allocator().dupe(Row, to);
    for (rows) |*r| if (find(now, r.entry.id)) |is| {
        r.entry.expanded = is.entry.expanded;
    };
    try list.replace(.from(rows)).check();
}

/// Where it is now. Any thread.
fn putValue(x: *Listed, of: Workbench.ListedValue, from: skry.Opt(Workbench.WrittenBytes), to: skry.Opt(Workbench.WrittenBytes)) void {
    x.lock.lockUncancelable(io);
    defer x.lock.unlock(io);
    x.valueBack(of.id, from.get().?.bytes.slice(), to.get().?.bytes) catch |err| return x.failed(err);
    x.undone = of.id;
}

fn valueBack(x: *Listed, id: u64, left: []const u8, to: skry.ConstSlice(u8)) !void {
    const memory = x.api.memory();
    const at = x.api.addressList().read(id).address.get() orelse return error.NotAsLeft;
    const now = try x.a.alloc(u8, left.len);
    defer x.a.free(now);
    try memory.read(at, .from(now)).check();
    if (!std.mem.eql(u8, now, left)) return error.NotAsLeft;
    try memory.write(at, to).check();
}

fn failed(x: *Listed, err: anyerror) void {
    _ = x.api.toasts().push(.{ .kind = .failure, .title = .from("Address list"), .text = .from(Shared.whyFrom(x.api, err)) });
}

fn find(rows: []const Row, id: u64) ?*const Row {
    return for (rows) |*r| {
        if (r.entry.id == id) break r;
    } else null;
}

/// Ignores what's folded.
fn same(x: []const Row, y: []const Row) bool {
    if (x.len != y.len) return false;
    return for (x, y) |*one, *other| {
        if (!sameRow(one, other)) break false;
    } else true;
}

fn sameRow(x: *const Row, y: *const Row) bool {
    if (x.depth != y.depth or x.parent != y.parent) return false;
    inline for (@typeInfo(W.ListEntry).@"struct".field_names) |name| {
        if (comptime std.mem.eql(u8, name, "expanded")) continue;
        const one = @field(x.entry, name);
        const other = @field(y.entry, name);
        if (comptime std.meta.hasFn(@TypeOf(one), "slice")) {
            if (!std.mem.eql(u8, one.slice(), other.slice())) return false;
        } else if (one != other) return false;
    }
    return true;
}

test "folding isn't a change" {
    const row: Row = .{ .entry = .{ .id = 1, .label = .from("Player"), .group = true }, .parent = 0, .depth = 0, .fullName = .empty };
    var other = row;
    other.entry.expanded = false;
    try std.testing.expect(same(&.{row}, &.{other}));
    other.entry.label = .from("Enemy");
    try std.testing.expect(!same(&.{row}, &.{other}));
    try std.testing.expect(!same(&.{row}, &.{}));
}
