//! Every asset's number, sorted by name. Kept between searches, as sorting a million takes seconds, and updated with only those whose names changed.

const std = @import("std");
const os = @import("lib_os");
const rt = @import("skry_rt_zig");
const Assets = @import("Assets.zig");
const Allocator = std.mem.Allocator;
const Order = std.math.Order;

const ByName = @This();

/// Taken before the assets' lock.
lock: os.sync.Mutex = .{},

/// Those without a name are last. Under `lock`.
sorted: std.ArrayList(u32) = .empty,

/// What `sorted` is made into when some change, then they swap. Under `lock`.
next: std.ArrayList(u32) = .empty,

/// The changed ones, while they're put in. Under `lock`.
puts: std.ArrayList(Put) = .empty,
is_put: std.DynamicBitSetUnmanaged = .{},

/// Added or renamed since, some maybe twice. This and `all_changed` are under the assets' lock.
changed: std.ArrayList(u32) = .empty,

/// `sorted` has to be made again.
all_changed: bool = true,

/// The most that are put in where they go. With more it's sorted again.
const few = 4096;

/// What one's sorted by: text, then a number.
pub const Row = struct {
    number: u32,

    /// `keyOf` its text, as reading that is slow.
    key: u128 = 0,

    text: []const u8 = "",
    value: u64 = 0,

    pub fn of(number: u32, text: []const u8, value: u64) Row {
        return .{ .number = number, .key = keyOf(text), .text = text, .value = value };
    }
};

const Put = struct {
    row: Row,

    /// Where it goes in `sorted`.
    at: usize,

    fn before(_: void, a: Put, b: Put) bool {
        return ByName.before(false, a.row, b.row);
    }
};

pub fn deinit(b: *ByName, a: Allocator) void {
    b.sorted.deinit(a);
    b.next.deinit(a);
    b.puts.deinit(a);
    b.is_put.deinit(a);
    b.changed.deinit(a);
}

/// Under the assets' lock, held alone.
pub fn note(b: *ByName, a: Allocator, number: u32) void {
    if (b.all_changed) return;
    b.changed.append(a, number) catch {
        b.all_changed = true;
    };
}

/// Sorts what's changed. False if `asker` no longer waits. Under `lock`.
pub fn update(b: *ByName, x: *Assets, asker: ?*const rt.Resolver) error{OutOfMemory}!bool {
    try b.next.ensureTotalCapacity(x.a, b.sorted.items.len + few);
    if (!x.enterAloneFor(asker)) return false;
    if (!b.all_changed and b.changed.items.len <= few) {
        {
            defer x.lock.unlock();
            try b.place(x);
        }
        b.put();
        return true;
    }
    const count = x.all.count();
    b.changed.clearRetainingCapacity();
    b.all_changed = false;
    x.lock.unlock();
    var is_done = false;
    defer if (!is_done) {
        x.lock.lock();
        b.all_changed = true;
        x.lock.unlock();
    };
    const rows = try x.a.alloc(Row, count);
    defer x.a.free(rows);
    var at: usize = 0;
    while (at < count) {
        if (!x.enterFor(asker)) return false;
        defer x.lock.unlockShared();
        const end = @min(at + Assets.stride, count);
        for (rows[at..end], x.all.values()[at..end], at..) |*to, *k, i| to.* = Assets.nameRowOf(@intCast(i), k);
        at = end;
    }
    std.sort.pdq(Row, rows, false, before);
    try b.sorted.resize(x.a, count);
    for (b.sorted.items, rows) |*to, r| to.* = r.number;
    is_done = true;
    return true;
}

/// Finds where those that changed go. Under the assets' lock, held alone, so it's quick: the game waits for that as it opens files.
fn place(b: *ByName, x: *Assets) error{OutOfMemory}!void {
    b.puts.clearRetainingCapacity();
    if (b.changed.items.len == 0) return;
    // Until they all have a place
    b.all_changed = true;
    const all = x.all.values();
    if (b.is_put.bit_length < all.len) try b.is_put.resize(x.a, x.all.capacity(), false);
    try b.puts.ensureTotalCapacity(x.a, b.changed.items.len);
    for (b.changed.items) |n| {
        if (b.is_put.isSet(n)) continue;
        b.is_put.set(n);
        b.puts.appendAssumeCapacity(.{ .row = Assets.nameRowOf(n, &all[n]), .at = 0 });
    }
    for (b.puts.items) |*one| one.at = b.placeOf(x, one.row);
    b.changed.clearRetainingCapacity();
    b.all_changed = false;
}

/// Takes out those that changed, and puts each where it goes.
fn put(b: *ByName) void {
    if (b.puts.items.len == 0) return;
    std.sort.pdq(Put, b.puts.items, {}, Put.before);
    b.next.clearRetainingCapacity();
    var from: usize = 0;
    for (b.puts.items) |one| {
        b.leave(from, one.at);
        b.next.appendAssumeCapacity(one.row.number);
        from = one.at;
    }
    b.leave(from, b.sorted.items.len);
    std.mem.swap(std.ArrayList(u32), &b.sorted, &b.next);
    for (b.puts.items) |one| b.is_put.unset(one.row.number);
}

/// Those that haven't changed stay as they are.
fn leave(b: *ByName, from: usize, to: usize) void {
    for (b.sorted.items[from..to]) |n| if (!b.is_put.isSet(n)) b.next.appendAssumeCapacity(n);
}

/// How many of `sorted` are before `row`. Those that changed aren't in order any more, so they're passed over.
fn placeOf(b: *const ByName, x: *const Assets, row: Row) usize {
    const sorted = b.sorted.items;
    var low: usize = 0;
    var high = sorted.len;
    while (low < high) {
        const middle = low + (high - low) / 2;
        const at = for (sorted[middle..high], middle..) |n, i| {
            if (!b.is_put.isSet(n)) break i;
        } else {
            high = middle;
            continue;
        };
        if (before(false, Assets.nameRowOf(sorted[at], &x.all.values()[sorted[at]]), row)) low = at + 1 else high = middle;
    }
    return low;
}

/// Ones without text go last in both directions.
pub fn before(is_down: bool, a: Row, b: Row) bool {
    if ((a.text.len == 0) != (b.text.len == 0)) return b.text.len == 0;
    if (a.key != b.key) return (a.key < b.key) != is_down;
    const text = natural(a.text, b.text);
    const by = if (text != .eq) text else std.math.order(a.value, b.value);
    return if (by == .eq) a.number < b.number else by == if (is_down) Order.gt else .lt;
}

/// The start of `text` as a number. Where two differ, they're in the order `natural` has them.
fn keyOf(text: []const u8) u128 {
    var out: [16]u8 = @splat(0);
    var n: usize = 0;
    var i: usize = 0;
    while (i < text.len and n < out.len) {
        if (!std.ascii.isDigit(text[i])) {
            out[n] = std.ascii.toLower(text[i]);
            n += 1;
            i += 1;
            continue;
        }
        const digits = digitsAt(text, &i);
        // How many there are comes first, still as a digit so it's in order with what isn't one
        out[n] = '0' + @as(u8, @intCast(@min(digits.len, 9)));
        n += 1;
        if (digits.len >= 9) break;
        const some = @min(digits.len, out.len - n);
        @memcpy(out[n..][0..some], digits[0..some]);
        n += some;
    }
    return std.mem.readInt(u128, &out, .big);
}

/// Case ignored, and numbers by how big they are, so 2 is before 10.
pub fn natural(a: []const u8, b: []const u8) Order {
    var i: usize = 0;
    var j: usize = 0;
    while (i < a.len and j < b.len) {
        if (std.ascii.isDigit(a[i]) and std.ascii.isDigit(b[j])) {
            const x = digitsAt(a, &i);
            const y = digitsAt(b, &j);
            const by = std.math.order(x.len, y.len);
            if (by != .eq) return by;
            const digits = std.mem.order(u8, x, y);
            if (digits != .eq) return digits;
            continue;
        }
        const by = std.math.order(std.ascii.toLower(a[i]), std.ascii.toLower(b[j]));
        if (by != .eq) return by;
        i += 1;
        j += 1;
    }
    return std.math.order(a.len - i, b.len - j);
}

/// Reads the digits at `at` without leading zeros, and moves past them.
fn digitsAt(text: []const u8, at: *usize) []const u8 {
    const from = at.*;
    while (at.* < text.len and std.ascii.isDigit(text[at.*])) at.* += 1;
    return std.mem.trimStart(u8, text[from..at.*], "0");
}

const tests = struct {
    const testing = std.testing;

    test natural {
        for ([_][2][]const u8{ .{ "2.gts", "10.gts" }, .{ "a", "B" }, .{ "a9", "a10b" }, .{ "a", "a1" }, .{ "0_b", "0_c" } }) |x| {
            try testing.expectEqual(.lt, natural(x[0], x[1]));
            try testing.expectEqual(.gt, natural(x[1], x[0]));
        }
        try testing.expectEqual(.eq, natural("a01", "A1"));
    }

    test "keys that differ are in the same order as what they're of" {
        var random: std.Random.DefaultPrng = .init(1);
        const r = random.random();
        const letters = "aB_.019";
        for (0..20000) |_| {
            var texts: [2][24]u8 = undefined;
            var said: [2][]const u8 = undefined;
            for (&texts, &said) |*t, *s| {
                for (t) |*c| c.* = letters[r.uintLessThan(usize, letters.len)];
                s.* = t[0..r.uintAtMost(usize, t.len)];
            }
            // Alike for a while
            const same = r.uintAtMost(usize, @min(said[0].len, said[1].len));
            @memcpy(texts[1][0..same], texts[0][0..same]);
            const x = keyOf(said[0]);
            const y = keyOf(said[1]);
            if (x != y) try testing.expectEqual(natural(said[0], said[1]), std.math.order(x, y));
        }
    }
};

test {
    _ = tests;
}
