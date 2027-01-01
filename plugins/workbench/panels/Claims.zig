//! Claims: everything Wraith and its plugins changed in the game's memory, with each hook's call count and time.

const std = @import("std");
const Rates = @import("../Rates.zig");
const Shared = @import("../Shared.zig");
const units = @import("plugins_shared").units;
const bytes = @import("plugins_shared").bytes;
const listing = @import("plugins_shared").Rows;
const described = @import("../Described.zig");
const Ui = @import("wraith_ui").Wraith.Ui;
const wraith = @import("wraith");
const W = wraith.Wraith;

const Claims = @This();

view: described.Described(Claims),
shared: *Shared,
rows: listing.Rows(Row),
kind: u32 = 0,

/// Call rates, by hook key.
rates: Rates,

const kinds = [_]wraith.skry.String{ .from("Everything"), .from("Hooks"), .from("Patches"), .from("Code and memory"), .from("Breakpoints"), .from("Outside") };

const columns = [_]Ui.Column{
    .{ .title = .from("Where"), .part = 28, .digits = 12 },
    .{ .title = .from("What"), .part = 15, .digits = 6 },
    .{ .title = .from("Whose"), .part = 19, .digits = 9 },
    .{ .title = .from("Size"), .part = 10, .digits = 6, .@"align" = .right, .down = true },
    .{ .title = .from("Calls/s"), .part = 14, .digits = 6, .@"align" = .right, .down = true },
    .{ .title = .from("Each"), .part = 14, .digits = 8, .@"align" = .right, .down = true },
    .{ .title = .from("Running"), .part = 10, .digits = 7, .@"align" = .right, .down = true },
    .{ .title = .from("Active"), .part = 23, .digits = 8, .extra = true },
    .{ .title = .from("Hooked"), .part = 24, .digits = 8, .extra = true },
    .{ .title = .from("Calls"), .part = 14, .digits = 9, .@"align" = .right, .down = true, .extra = true },
    .{ .title = .from("Time"), .part = 14, .digits = 9, .@"align" = .right, .down = true, .extra = true },
};

const Row = struct {
    key: u64,
    start: usize,
    size: usize,
    where: []const u8,

    /// Order among hooks on one function. 0 runs first.
    depth: u32,

    what: []const u8,
    whose: []const u8,

    /// The original contents, or the claim's reason.
    there: []const u8,
    changes: bool,

    /// The function it hooks or is for, if any.
    hooked: []const u8,

    target: ?usize,

    /// Calls per second, then total calls and time.
    second: f32,
    calls: u64,
    total: u64,

    /// Calls inside it right now.
    running: u32,

    /// Removed, but something may still run through it.
    left: bool,

    fn each(r: Row) u64 {
        return r.total / @max(r.calls, 1);
    }

    pub fn text(r: Row, column: usize, a: std.mem.Allocator) []const u8 {
        return switch (column) {
            0 => r.where,
            1 => r.what,
            2 => r.whose,
            3 => units.count(a, r.size),
            4 => if (r.calls == 0) "" else if (r.second > 0 and r.second < 10) units.say(a, "{d:.1}", .{r.second}) else units.count(a, @round(r.second)),
            5 => if (r.calls > 0) units.time(a, r.each()) else "",
            6 => if (r.running > 0) units.count(a, r.running) else "",
            7 => r.there,
            8 => r.hooked,
            9 => if (r.calls > 0) units.count(a, r.calls) else "",
            else => if (r.calls > 0) units.time(a, r.total) else "",
        };
    }

    pub fn tone(r: Row, column: usize) Ui.Tone {
        return switch (column) {
            0 => .plain,
            1 => if (r.left) .warning else .quiet,
            2 => .second,
            5 => .main,
            6 => if (r.left) .warning else .soft,
            7 => if (r.changes) .warning else .soft,
            else => .soft,
        };
    }

    pub fn order(a: Row, b: Row, column: usize) std.math.Order {
        const by = switch (column) {
            0 => std.math.order(a.start, b.start),
            1 => listing.words(a.what, b.what),
            2 => listing.words(a.whose, b.whose),
            3 => std.math.order(a.size, b.size),
            4 => std.math.order(a.second, b.second),
            5 => std.math.order(a.each(), b.each()),
            6 => std.math.order(a.running, b.running),
            7 => listing.words(a.there, b.there),
            8 => listing.words(a.hooked, b.hooked),
            9 => std.math.order(a.calls, b.calls),
            else => std.math.order(a.total, b.total),
        };
        // Hooks on one function, in running order
        return if (by == .eq and a.start == b.start) std.math.order(a.depth, b.depth) else by;
    }
};

pub fn open(p: *Claims, shared: *Shared) void {
    p.* = .{
        .view = undefined,
        .shared = shared,
        .rows = .init(shared.a, shared.api.clipboard(), &columns, .{ .column = 0 }),
        .rates = .init(shared.a),
    };
    p.view.open(shared, p, .{ .key = .from("claims"), .title = .from("Claims"), .icon = .from("shield") });
}

pub fn close(p: *Claims) void {
    p.view.close();
    p.rates.deinit();
    p.rows.deinit();
}

/// Times hooks while visible.
pub fn seen(p: *Claims) void {
    p.shared.calls.want();
}

pub fn build(p: *Claims, _: std.mem.Allocator, ui: Ui.View) !void {
    ui.live(described.often, .init(p, list));
    const corner = ui.corner();
    p.shared.keepsTiming(corner);
    corner.with(.{ .width = 124 }).choice("", @as([]const wraith.skry.String, &kinds), p.kind, .init(p, setKind));
    p.rows.search(corner);
    const one = p.rows.picked();
    p.rows.copying(ui, p.shared.keys.panel.now.copy);
    ui.line();
    Shared.places(ui, one != null, p, spot);
    ui.with(.{ .enabled = one != null and one.?.target != null }).command("Show what's hooked", &.{}, .init(p, showTarget));
}

fn list(p: *Claims, ui: Ui.View) void {
    p.rows.restart();
    p.rates.begin(units.nanos(p.shared.api));
    p.take() catch {};
    p.view.count(p.rows.all.items.len);
    p.rows.table(ui, "No hooks, patches or code in the game yet.", .none) catch {};
}

fn setKind(p: *Claims, to: u32) void {
    p.kind = to;
}

fn spot(p: *Claims) ?Shared.Spot {
    return .{ .address = (p.rows.picked() orelse return null).start };
}

fn showTarget(p: *Claims) void {
    const one = p.rows.picked() orelse return;
    p.shared.go = .{ .in = .disassembly, .address = one.target orelse return };
}

fn take(p: *Claims) !void {
    const api = p.shared.api;
    const all = try p.rows.arena.allocator().dupe(W.Claim, api.claims().all());
    // Its text is only valid until the next call
    for (all) |*claim| claim.plugin = .from(try p.rows.text(claim.plugin.slice()));
    for (all) |claim| {
        const key = listing.keyOf(.{ claim.start, @backingInt(claim.kind), claim.plugin.slice(), claim.depth });
        const second = try p.rates.of(key, claim.calls);
        if (!p.lets(claim)) continue;
        const hooked = if (claim.hooked.get()) |at| try p.named(at) else "";
        try p.rows.add(.{
            .key = key,
            .start = claim.start,
            .size = claim.size,
            .where = try p.named(claim.start),
            .depth = claim.depth,
            .what = if (claim.kind == .hook and claim.depth > 0) try std.fmt.allocPrint(p.rows.arena.allocator(), "{s}, {s}", .{ what(claim), units.nth(p.rows.arena.allocator(), claim.depth + 1) }) else what(claim),
            .whose = try p.rows.text(if (claim.kind == .code and claim.plugin.slice().len == 0) "shared" else units.whose(claim.plugin.slice())),
            .there = if (changes(claim)) try bytes.say(p.rows.arena.allocator(), api.memory().readAvailable(claim.start, std.math.lossyCast(u32, claim.size), .live)) else if (hooked.len > 0) try std.fmt.allocPrint(p.rows.arena.allocator(), "for {s}", .{hooked}) else "",
            .changes = changes(claim),
            .hooked = hooked,
            .target = claim.hooked.get(),
            .second = second,
            .calls = claim.calls,
            .total = claim.total,
            .running = claim.running,
            .left = claim.left,
        });
    }
}

fn lets(p: *const Claims, claim: W.Claim) bool {
    const kind = claim.kind;
    return switch (p.kind) {
        0 => true,
        1 => kind == .hook or claim.left,
        2 => kind == .patch,
        3 => switch (kind) {
            .code, .memory, .relay, .cave, .reserved => true,
            else => false,
        },
        4 => kind == .breakpoint,
        else => kind == .changed or kind == .changedBefore,
    };
}

/// Whether it changes the game's own memory.
fn changes(claim: W.Claim) bool {
    return switch (claim.kind) {
        .code, .memory, .breakpoint, .reserved => false,
        else => true,
    };
}

fn what(claim: W.Claim) []const u8 {
    if (claim.left) return if (claim.kind == .code) "leftover code" else "leftover hook";
    return switch (claim.kind) {
        .hook => switch (claim.hook.get() orelse .function) {
            .function => "hook",
            .pointer => "pointer hook",
            .mid => "mid hook",
            .inject => "inject",
            _ => "hook",
        },
        .patch => "patch",
        .code => "code",
        .memory => "memory",
        .breakpoint => "breakpoint",
        .relay => "relay",
        .cave => "cave",
        .reserved => "reserved",
        .changed, .changedBefore => "outside",
        _ => "",
    };
}

/// In the rows' arena.
fn named(p: *Claims, address: usize) ![]const u8 {
    if (p.shared.api.addresses().nameOf(address)) |name| return p.rows.text(name);
    return std.fmt.allocPrint(p.rows.arena.allocator(), "{X}", .{address});
}
