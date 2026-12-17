//! A thread's registers, with what each points to. A stopped thread's can be edited.

const std = @import("std");
const W = @import("wraith").Wraith;
const skry = @import("wraith").skry;
const Ui = @import("wraith_ui").Wraith.Ui;
const Debugging = @import("../../Debugging.zig");
const Shared = @import("../../Shared.zig");
const listing = @import("../Rows.zig");
const registers = @import("cpu.zig");
const units = @import("../../units.zig");

const Grid = @This();

shared: *Shared,
rows: listing.Rows(Row),
cpu: W.Cpu = std.mem.zeroes(W.Cpu),

/// The stop they're from, or 0 for a thread that isn't stopped, whose registers can't be changed.
stop: u32 = 0,

/// The one being typed over, and how many times one has been.
typing: ?usize = null,
asked: u64 = 0,
typed: std.ArrayList(u8) = .empty,

const columns = [_]Ui.Column{
    .{ .title = .from("Register"), .part = 14, .digits = 7, .sorts = false },
    .{ .title = .from("Value"), .part = 46, .digits = 2 * @sizeOf(usize) + 1, .sorts = false },
    .{ .title = .from("Is"), .part = 40, .digits = 8, .sorts = false },
};

const Row = struct {
    /// Where it is in `registers.names`.
    key: u64,
    of: *Grid,
    is: []const u8,

    fn at(r: Row) usize {
        return @intCast(r.key);
    }

    pub fn text(r: Row, column: usize, a: std.mem.Allocator) []const u8 {
        return switch (column) {
            0 => registers.names[r.at()],
            1 => registers.say(a, &r.of.cpu, r.at()),
            else => r.is,
        };
    }

    pub fn tone(r: Row, column: usize) Ui.Tone {
        return switch (column) {
            0 => .quiet,
            1 => if (r.at() == registers.ip) .warning else if (registers.get(&r.of.cpu, r.at()) == .whole) .plain else .soft,
            else => .main,
        };
    }

    pub fn tip(r: Row, column: usize, a: std.mem.Allocator) []const u8 {
        return if (column == 1) registers.explain(a, &r.of.cpu, r.at()) else "";
    }

    /// The box replaces its value.
    pub fn put(r: Row, column: usize, ui: Ui.View) bool {
        const x = r.of;
        if (column != 1 or x.typing != r.at()) return false;
        ui.with(.{ .key = .from(std.mem.asBytes(&x.asked)), .grow = 1, .on = true }).field(.empty, .from(x.typed.items), .init(x, setTyped), .init(x, entered), .none);
        return true;
    }

    pub fn order(a: Row, b: Row, _: usize) std.math.Order {
        return std.math.order(a.key, b.key);
    }
};

pub fn init(shared: *Shared) Grid {
    return .{ .shared = shared, .rows = .init(shared.a, shared.api.clipboard(), &columns, null) };
}

pub fn deinit(x: *Grid) void {
    x.rows.deinit();
    x.typed.deinit(x.shared.a);
}

/// `cpu` is what `t` has, or a thread's that isn't stopped.
pub fn build(x: *Grid, ui: Ui.View, cpu: *const W.Cpu, t: ?*const W.StoppedThread) void {
    const stop = if (t) |one| one.id else 0;
    const one = x.rows.picked();
    // Until it continues, or another is selected
    if (stop != x.stop or stop == 0 or one == null or x.typing != one.?.at()) x.typing = null;
    x.stop = stop;
    x.cpu = cpu.*;
    x.rows.restart();
    x.take() catch {};
    x.rows.table(ui, "", if (stop != 0) .init(x, opened) else .none) catch {};

    const has = one != null;
    if (stop != 0) {
        ui.with(.{ .enabled = has and one.?.at() != registers.sp, .tip = .from("Used when the thread continues") }).command(.from("Change"), x.shared.keys.panel.now.change, .init(x, change));
        ui.line();
    }
    ui.with(.{ .enabled = has }).command(.from("Copy"), x.shared.keys.panel.now.copy, .init(x, copy));
    ui.command(.from("Copy all"), .empty, .init(x, copyAll));
    ui.line();
    Shared.places(ui, x.spot() != null, x, spot);
}

/// What the whole ones are the address of, and which flags are set.
fn take(x: *Grid) !void {
    const a = x.rows.arena.allocator();
    const api = x.shared.api;
    const stack: ?W.MemoryRegion = api.memory().regionAt(Debugging.spOf(&x.cpu)).get() catch null;
    for (0..registers.names.len) |i| try x.rows.add(.{ .key = i, .of = x, .is = switch (registers.get(&x.cpu, i)) {
        .xmm => "",
        .whole => |v| if (i == registers.flags)
            registers.sayFlags(a, v)
        else if (stack != null and v >= stack.?.start and v - stack.?.start < stack.?.size)
            "stack"
        else if (api.addresses().nameOf(v).optional()) |name| try a.dupe(u8, name) else "",
    } });
}

/// It's already selected.
fn opened(x: *Grid, key: u64) void {
    if (key != registers.sp) x.change();
}

fn change(x: *Grid) void {
    const one = x.rows.picked() orelse return;
    x.typed.clearRetainingCapacity();
    x.typed.appendSlice(x.shared.a, registers.say(x.rows.arena.allocator(), &x.cpu, one.at())) catch return;
    x.typing = one.at();
    x.asked += 1;
}

fn setTyped(x: *Grid, text: skry.String) void {
    x.typed.clearRetainingCapacity();
    x.typed.appendSlice(x.shared.a, text.slice()) catch {};
}

fn entered(x: *Grid, text: skry.String) void {
    const i = x.typing orelse return;
    x.typing = null;
    const t = x.shared.debugging.current() orelse return;
    if (t.id == x.stop) x.set(t, i, text.slice());
}

/// Hex, or a name for an address.
fn set(x: *Grid, t: *const W.StoppedThread, i: usize, text: []const u8) void {
    const d = &x.shared.debugging;
    var cpu = t.cpu;
    registers.read(&cpu, i, text) catch {
        const whole = registers.get(&cpu, i) == .whole;
        const address = if (whole) x.shared.api.addresses().find(.from(std.mem.trim(u8, text, " ")), .empty).get() catch null else null;
        const said = if (address) |to| units.say(x.rows.arena.allocator(), "{X}", .{to}) else return d.say(if (whole) "Not valid hex or a name" else "Enter one, two or four numbers, or hex");
        registers.read(&cpu, i, said) catch return;
    };
    d.setCpu(t, &cpu);
}

fn spot(x: *Grid) ?Shared.Spot {
    return switch (registers.get(&x.cpu, (x.rows.picked() orelse return null).at())) {
        .whole => |v| .{ .address = v, .size = @sizeOf(usize) },
        .xmm => null,
    };
}

fn copy(x: *Grid) void {
    if (x.rows.picked()) |one| x.shared.copy(registers.say(x.rows.arena.allocator(), &x.cpu, one.at()));
}

fn copyAll(x: *Grid) void {
    const a = x.rows.arena.allocator();
    var out: std.ArrayList(u8) = .empty;
    for (x.rows.shown.items, 0..) |row, i| out.print(a, "{s}{s}\t{s}\t{s}", .{ if (i > 0) "\n" else "", row.text(0, a), row.text(1, a), row.is }) catch return;
    x.shared.copy(out.items);
}
