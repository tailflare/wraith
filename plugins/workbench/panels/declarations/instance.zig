//! Finds a class's singleton, like `static Instance`: a static of its own type, or a getter returning one. Checks its bases too, like `Singleton<Game>`.

const std = @import("std");
const Rows = @import("Rows.zig");
const W = @import("wraith").Wraith;

pub const Instance = struct {
    /// Finds the static or function.
    full: []const u8,

    /// It has to be called.
    called: bool,

    /// Where it is, as location text. Only a static's.
    pub fn location(x: Instance, a: std.mem.Allocator) error{OutOfMemory}![]const u8 {
        for (x.full) |ch| switch (ch) {
            'a'...'z', 'A'...'Z', '0'...'9', '_', '.', ':' => {},
            else => return std.fmt.allocPrint(a, "['{s}']", .{x.full}),
        };
        return std.fmt.allocPrint(a, "[{s}]", .{x.full});
    }
};

/// The likeliest way to get an instance of class `name`, judging by names. Null if there's none, or it's still loading.
pub fn of(rows: *Rows, source: []const u8, name: []const u8) ?Instance {
    var best: ?Instance = null;
    var best_fit: u32 = 0;
    var class = name;
    // Deeper than any real one
    for (0..32) |_| {
        const answer = rows.outlines.get(rows.group, source, class) orelse return null;
        const o = answer.is orelse break;
        for (o.rows.slice()) |*r| {
            const fit = fitOf(r, name);
            if (fit <= best_fit) continue;
            best = in(r);
            best_fit = fit;
        }
        class = o.base.slice();
        if (class.len == 0) break;
    }
    return best;
}

/// `full`, of class `name`'s own, if it's one.
pub fn at(rows: *Rows, source: []const u8, name: []const u8, full: []const u8) ?Instance {
    const answer = rows.outlines.found(source, name) orelse return null;
    const o = answer.is orelse return null;
    for (o.rows.slice()) |*r| if (std.mem.eql(u8, r.fullName.slice(), full)) return if (fitOf(r, name) > 0) in(r) else null;
    return null;
}

fn in(r: *const W.TypeRow) Instance {
    return .{ .full = r.fullName.slice(), .called = r.kind == .function };
}

/// Higher for likelier ones, 0 if it isn't one.
fn fitOf(r: *const W.TypeRow, name: []const u8) u32 {
    if (!r.pointer or r.items.get() != null or r.fullName.len == 0 or !std.mem.eql(u8, r.opens.slice(), name)) return 0;
    const called = switch (r.kind) {
        .variable => false,
        .function => if (r.params.len == 0) true else return 0,
        else => return 0,
    };
    const named: u32 = for ([_][]const u8{ "instance", "singleton" }) |word| {
        if (std.ascii.findIgnoreCase(r.name.slice(), word) != null) break 2;
    } else 0;
    // Reading a static runs nothing of the game's
    return 1 + named + @intFromBool(!called);
}

const tests = struct {
    const testing = std.testing;

    fn rowOf(kind: W.TypeRowKind, name: []const u8, opens: []const u8, pointer: bool) W.TypeRow {
        return .{ .kind = kind, .name = .from(name), .fullName = .from(name), .doc = .empty, .type = .empty, .params = .empty, .offset = .from(null), .size = 8, .holds = .structure, .opens = .from(opens), .pointer = pointer, .items = .from(null), .bit = 0, .bits = 0, .value = .from(null) };
    }

    test "a static called instance is likelier than its getter, and either than others" {
        const all = [_]W.TypeRow{
            rowOf(.variable, "<Instance>k__BackingField", "Game", true),
            rowOf(.function, "get_Instance", "Game", true),
            rowOf(.variable, "last", "Game", true),
            rowOf(.function, "Clone", "Game", true),
            rowOf(.variable, "instance", "Other", true),
        };
        var before: u32 = 100;
        for (&all) |*r| {
            const fit = fitOf(r, "Game");
            try testing.expect(fit < before);
            before = fit;
        }
        try testing.expectEqual(0, before);
    }

    test "location text has what's more than a name in quotes" {
        const a = testing.allocator;
        for ([_][2][]const u8{ .{ "Game.Player:instance", "[Game.Player:instance]" }, .{ "Single<Game>:it", "['Single<Game>:it']" } }) |x| {
            const text = try (Instance{ .full = x[0], .called = false }).location(a);
            defer a.free(text);
            try testing.expectEqualStrings(x[1], text);
        }
    }
};

test {
    _ = tests;
}
