//! Every place in the game's memory that Wraith or a plugin uses, and whose. What looks for space asks here first.

const std = @import("std");
const sys = @import("lib_os");
const usage = @import("lib_usage");

pub const Kind = enum {
    /// Code a hook replaced, or a hooked pointer.
    hook,

    /// Bytes written over the game's.
    patch,

    /// Code we put somewhere.
    code,

    /// A plugin's memory.
    memory,

    /// A small jump to code that's far away, or its pointer.
    relay,

    /// Padding of the game's that we keep things in.
    cave,

    /// Somewhere a plugin's about to write.
    reserved,
};

/// Who's asking.
pub const Who = struct {
    /// The plugin's id, or a script's of the project.
    id: []const u8,

    /// Whose memory it can write in. All the project's scripts share theirs.
    plugin: []const u8,

    pub fn of(id: []const u8) Who {
        return .{ .id = id, .plugin = id };
    }
};

pub const Claim = struct {
    start: usize,
    len: usize,
    kind: Kind,

    /// Its `Who.id`, or for memory its `Who.plugin`. Empty for Wraith's own.
    owner: []const u8,

    fn overlaps(c: *const Claim, start: usize, len: usize) bool {
        return c.start < start +| len and start < c.start +| c.len;
    }

    fn covers(c: *const Claim, start: usize, len: usize) bool {
        return c.start <= start and start + len <= c.start + c.len;
    }
};

const gpa = usage.heap.named("claims");

/// Taken last, after any other.
var lock: sys.sync.Mutex = .{};

var claims: std.ArrayList(*Claim) = .empty;

/// Claims a place, or `error.Claimed` if it can't be shared with what's there.
pub fn add(kind: Kind, start: usize, len: usize, who: Who) error{ OutOfMemory, Claimed }!*Claim {
    const c = try gpa.create(Claim);
    errdefer gpa.destroy(c);
    c.* = .{ .start = start, .len = len, .kind = kind, .owner = try gpa.dupe(u8, if (kind == .memory) who.plugin else who.id) };
    errdefer gpa.free(c.owner);
    lock.lock();
    defer lock.unlock();
    if (blocking(kind, start, len, who) != null) return error.Claimed;
    try claims.append(gpa, c);
    return c;
}

pub fn drop(c: *Claim) void {
    {
        lock.lock();
        defer lock.unlock();
        _ = claims.swapRemove(std.mem.indexOfScalar(*Claim, claims.items, c).?);
        if (claims.items.len == 0) claims.clearAndFree(gpa);
    }
    gpa.free(c.owner);
    gpa.destroy(c);
}

/// Whether nothing's claimed there.
pub fn isFree(start: usize, len: usize) bool {
    lock.lock();
    defer lock.unlock();
    for (claims.items) |c| if (c.overlaps(start, len)) return false;
    return true;
}

/// Whether `add` would refuse.
pub fn refuses(kind: Kind, start: usize, len: usize, who: Who) bool {
    lock.lock();
    defer lock.unlock();
    return blocking(kind, start, len, who) != null;
}

/// What makes `add` refuse, allocated with `a`.
pub fn blocker(a: std.mem.Allocator, kind: Kind, start: usize, len: usize, who: Who) error{OutOfMemory}!?Claim {
    lock.lock();
    defer lock.unlock();
    return try copy(a, blocking(kind, start, len, who) orelse return null);
}

/// Those that overlap, allocated with `a`.
pub fn found(a: std.mem.Allocator, start: usize, len: usize) error{OutOfMemory}![]Claim {
    lock.lock();
    defer lock.unlock();
    var out: std.ArrayList(Claim) = .empty;
    for (claims.items) |c| if (c.overlaps(start, len)) try out.append(a, try copy(a, c));
    return out.items;
}

fn copy(a: std.mem.Allocator, c: *const Claim) error{OutOfMemory}!Claim {
    var x = c.*;
    x.owner = try a.dupe(u8, c.owner);
    return x;
}

fn blocking(kind: Kind, start: usize, len: usize, who: Who) ?*const Claim {
    for (claims.items) |c| if (c.overlaps(start, len) and !shares(kind, start, len, who, c)) return c;
    return null;
}

/// Whether a new claim can go over `c`.
fn shares(kind: Kind, start: usize, len: usize, who: Who, c: *const Claim) bool {
    const mine = std.mem.eql(u8, c.owner, if (c.kind == .memory) who.plugin else who.id);
    return switch (kind) {
        // In a page or cave that's already ours
        .code, .memory => true,
        .cave, .relay => false,
        .hook, .patch, .reserved => switch (c.kind) {
            .memory, .reserved => mine,
            .hook, .patch => mine and kind == .reserved,
            .cave => isInMemory(start, len, who.plugin),
            .code, .relay => false,
        },
    };
}

fn isInMemory(start: usize, len: usize, plugin: []const u8) bool {
    for (claims.items) |c| if (c.kind == .memory and c.covers(start, len) and std.mem.eql(u8, c.owner, plugin)) return true;
    return false;
}

const tests = struct {
    test "a place is refused by what can't share it, till that goes" {
        const testing = std.testing;
        var arena: std.heap.ArenaAllocator = .init(testing.allocator);
        defer arena.deinit();
        const a = arena.allocator();
        // Nothing reads what's there
        const at = 0x1000;
        const reserved = try add(.reserved, at, 5, .of("a"));
        try testing.expect(!isFree(at + 4, 8));
        try testing.expect(isFree(at + 5, 8));
        try testing.expectError(error.Claimed, add(.relay, at + 4, 6, .of("a")));
        try testing.expectError(error.Claimed, add(.patch, at, 5, .of("b")));
        try testing.expectEqualStrings("a", (try blocker(a, .patch, at, 5, .of("b"))).?.owner);
        const patch = try add(.patch, at, 5, .of("a"));
        try testing.expectError(error.Claimed, add(.patch, at + 1, 1, .of("a")));
        drop(try add(.reserved, at, 5, .of("a")));
        try testing.expectEqual(2, (try found(a, at, 1)).len);
        drop(patch);
        drop(reserved);

        const cave = try add(.cave, at, 64, .of("a"));
        try testing.expectError(error.Claimed, add(.patch, at + 8, 1, .of("a")));
        const memory = try add(.memory, at, 32, .of("a"));
        drop(try add(.patch, at + 8, 1, .of("a")));
        try testing.expectError(error.Claimed, add(.patch, at + 40, 1, .of("a")));
        drop(memory);
        drop(cave);

        // Two of the project's scripts share its memory, but not the game's code
        const one: Who = .{ .id = "a.wrs", .plugin = "project" };
        const two: Who = .{ .id = "b.wrs", .plugin = "project" };
        const shared = try add(.memory, at, 32, one);
        const first = try add(.reserved, at, 8, one);
        drop(try add(.reserved, at + 8, 8, two));
        try testing.expectError(error.Claimed, add(.reserved, at, 8, two));
        try testing.expectError(error.Claimed, add(.reserved, at + 8, 8, .of("a")));
        drop(first);
        drop(shared);
        try testing.expect(isFree(at, 64));
    }
};

test {
    _ = tests;
}
