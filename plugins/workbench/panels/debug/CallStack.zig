//! What a thread or a task is in: where it is, then what that returns to, and so on.

const std = @import("std");
const Ui = @import("wraith_ui").Wraith.Ui;
const Shared = @import("../../Shared.zig");
const listing = @import("../Rows.zig");
const units = @import("../../units.zig");

const CallStack = @This();

shared: *Shared,
rows: listing.Rows(Row),

/// What it was of when it was last built, and how many it's been of.
was: Of = .{ .whose = .stopped, .changes = 0 },
times: u64 = 0,

/// The one that was last gone to, by its key.
at: ?u64 = null,

pub const Whose = union(enum) {
    /// The selected stopped thread.
    stopped,
    thread: u32,

    /// A waiting task.
    task: u64,
};

const Of = struct { whose: Whose, changes: u32 };

const columns = [_]Ui.Column{
    .{ .title = .from("Call stack"), .part = 70, .digits = 12, .sorts = false },
    .{ .title = .from("Address"), .part = 30, .digits = 12, .sorts = false, .extra = true },
};

const Row = struct {
    /// How far up it is, from 0.
    key: u64,
    address: usize,
    name: []const u8,

    pub fn text(r: Row, column: usize, a: std.mem.Allocator) []const u8 {
        return if (column == 0) r.name else units.say(a, "{X}", .{r.address});
    }

    pub fn tone(r: Row, column: usize) Ui.Tone {
        return if (column == 0 and r.key == 0) .plain else .soft;
    }

    pub fn order(a: Row, b: Row, _: usize) std.math.Order {
        return std.math.order(a.key, b.key);
    }
};

pub fn init(shared: *Shared) CallStack {
    return .{ .shared = shared, .rows = .init(shared.a, shared.api.clipboard(), &columns, null) };
}

pub fn deinit(x: *CallStack) void {
    x.rows.deinit();
}

/// Why nothing's known of a thread.
pub const no_thread = "The thread is gone, or belongs to the workbench.";

pub fn build(x: *CallStack, ui: Ui.View, whose: Whose) void {
    const now: Of = .{ .whose = whose, .changes = if (whose == .stopped) x.shared.debugging.changes else 0 };
    if (!std.meta.eql(x.was, now)) {
        x.times +%= 1;
        x.rows.picks.clearRetainingCapacity();
        x.at = null;
    }
    x.was = now;
    x.rows.restart();
    x.take(whose) catch {};
    // Another one's stack is a new table, with nothing selected
    x.rows.table(ui.with(.{ .key = .from(std.mem.asBytes(&x.times)) }).column(), switch (whose) {
        .stopped => "Can't read it.",
        .thread => no_thread,
        .task => "It's finished or running right now.",
    }, .init(x, goTo)) catch {};

    const one = x.rows.picked();
    // Selecting a frame of a stopped thread goes to it, by click or keyboard
    const at: ?u64 = if (one) |row| row.key else null;
    if (whose == .stopped and at != null and at != x.at) x.goTo(at.?);
    x.at = at;
    if (whose == .stopped) {
        ui.with(.{ .enabled = one != null and one.?.key > 0 and x.shared.debugging.can(.into), .tip = .from("Run until it returns here") }).command(.from("Run to here"), .empty, .init(x, runTo));
        ui.line();
    }
    x.rows.copying(ui, x.shared.keys.panel.now.copy);
    ui.with(.{ .enabled = one != null }).command(.from("Copy address"), x.shared.keys.panel.now.copyAddress, .init(x, copyAddress));
    ui.line();
    Shared.places(ui, one != null, x, spot);
}

fn goTo(x: *CallStack, key: u64) void {
    if (x.rows.find(key)) |row| x.shared.go = .{ .in = .disassembly, .address = row.address };
}

fn spot(x: *CallStack) ?Shared.Spot {
    return .{ .address = (x.rows.picked() orelse return null).address };
}

fn runTo(x: *CallStack) void {
    if (x.rows.picked()) |one| x.shared.debugging.runTo(one.address);
}

fn copyAddress(x: *CallStack) void {
    if (x.rows.picked()) |one| x.shared.copyAddress(one.address);
}

fn take(x: *CallStack, whose: Whose) !void {
    const its = x.shared.api.debugger();
    const a = x.rows.arena.allocator();
    const found = switch (whose) {
        .stopped => its.callStack((x.shared.debugging.current() orelse return).thread),
        .thread => |id| its.callStack(id),
        .task => |id| its.taskStack(id),
    };
    const all = try a.dupe(usize, found.slice());
    for (all, 0..) |address, i| try x.rows.add(.{ .key = i, .address = address, .name = x.shared.code(a, address, i > 0) });
}
