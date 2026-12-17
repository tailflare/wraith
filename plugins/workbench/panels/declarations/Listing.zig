//! A copy of everything in `Types`, made in a task as there can be tens of thousands. Updated when a source changes. Tool thread only, except `run`.

const std = @import("std");
const atomic = @import("lib_atomic");
const copied = @import("lib_memory").copied;
const wraith = @import("wraith");
const rt = @import("skry_rt_zig");
const W = wraith.Wraith;

const Listing = @This();

pub const Source = struct {
    arena: std.heap.ArenaAllocator,
    info: W.TypeSourceInfo,
    changes: u32,
    all: []const W.Declared = &.{},

    /// Why there are none, else empty.
    problem: []const u8 = "",

    /// It's new or different as of the last copy.
    fresh: bool = true,

    fn free(s: *Source, a: std.mem.Allocator) void {
        s.arena.deinit();
        a.destroy(s);
    }
};

a: std.mem.Allocator,
api: W.Api,
sources: std.ArrayList(*Source) = .empty,

/// The value of `Types.changes` at the last copy.
seen: ?u32 = null,

// While they're copied, the task's
next: std.ArrayList(*Source) = .empty,
copying: bool = false,
done: atomic.Value(bool) = .init(false),

/// Its task has ended.
pub fn deinit(l: *Listing) void {
    if (l.copying) _ = l.take();
    for (l.sources.items) |s| s.free(l.a);
    l.sources.deinit(l.a);
    l.next.deinit(l.a);
}

/// True if there are new ones, and the old ones are gone. `group` runs its task.
pub fn refresh(l: *Listing, group: W.TaskGroup) bool {
    if (l.copying) {
        if (!l.done.load(.acquire)) return false;
        return l.take();
    }
    const now = l.api.types().changes();
    if (l.seen == now) return false;
    l.seen = now;
    l.done.store(false, .monotonic);
    l.copying = group.start(.init(l, run));
    return false;
}

fn take(l: *Listing) bool {
    l.copying = false;
    for (l.sources.items) |s| {
        s.fresh = false;
        if (std.mem.findScalar(*Source, l.next.items, s) == null) s.free(l.a);
    }
    std.mem.swap(std.ArrayList(*Source), &l.sources, &l.next);
    l.next.clearRetainingCapacity();
    return true;
}

fn run(l: *Listing) void {
    defer l.done.store(true, .release);
    l.copy() catch {};
}

fn copy(l: *Listing) !void {
    const types = l.api.types();
    // Valid until the next call, so copy them all first
    for (types.sources().slice()) |s| {
        try l.next.ensureUnusedCapacity(l.a, 1);
        l.next.appendAssumeCapacity(l.same(s) orelse try l.made(s));
    }
    for (l.next.items) |s| {
        if (std.mem.findScalar(*Source, l.sources.items, s) != null) continue;
        const a = s.arena.allocator();
        if (types.list(s.info.id).get()) |all| {
            s.all = (try copied(a, all)).slice();
        } else |err| {
            const why = rt.explanation(l.api.runtime(), err);
            s.problem = try a.dupe(u8, if (why.len > 0) why else @errorName(err));
        }
    }
}

/// The existing one, if it hasn't changed.
fn same(l: *const Listing, of: W.TypeSourceState) ?*Source {
    for (l.sources.items) |s| if (s.changes == of.changes and std.mem.eql(u8, s.info.id.slice(), of.info.id.slice())) return s;
    return null;
}

fn made(l: *Listing, of: W.TypeSourceState) !*Source {
    const s = try l.a.create(Source);
    s.* = .{ .arena = .init(l.a), .info = undefined, .changes = of.changes };
    errdefer s.free(l.a);
    s.info = try copied(s.arena.allocator(), of.info);
    return s;
}

/// The source of the project's public declarations. A file's private ones use this, `/` and its path.
pub const project = "project";

/// Its contents are in the project's files, public or not.
pub fn isProject(id: []const u8) bool {
    return std.mem.startsWith(u8, id, project) and (id.len == project.len or id[project.len] == '/');
}

/// Where `source`'s `name` is listed: there, or with the public ones for a project file.
pub fn whoHas(l: *const Listing, source: []const u8, name: []const u8) []const u8 {
    if (!isProject(source) or l.has(source, name) or !l.has(project, name)) return source;
    return project;
}

fn has(l: *const Listing, source: []const u8, name: []const u8) bool {
    const s = l.find(source) orelse return false;
    for (s.all) |*one| if (std.mem.eql(u8, one.name.slice(), name)) return true;
    return false;
}

pub fn find(l: *const Listing, id: []const u8) ?*const Source {
    for (l.sources.items) |s| if (std.mem.eql(u8, s.info.id.slice(), id)) return s;
    return null;
}
