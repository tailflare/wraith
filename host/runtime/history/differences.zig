//! The differences between two values, as text.

const std = @import("std");
const dyn = @import("skry_dyn");
const wraith = @import("wraith");
const Stored = @import("../scene/Stored.zig");
const W = wraith.Wraith;
const skry = wraith.skry;
const Allocator = std.mem.Allocator;
const Value = dyn.Value;
const Error = Value.Error || Allocator.Error;

/// For change `change` of its step. Null for no value. Allocated with `a`.
pub fn add(a: Allocator, out: *std.ArrayList(W.HistoryDifference), change: u32, before: ?*const Stored, after: ?*const Stored) error{OutOfMemory}!void {
    const w: Walk = .{ .a = a, .out = out, .change = change };
    const x = if (before) |s| s.value else null;
    const y = if (after) |s| s.value else null;
    // Two versions of a type can have different fields
    const is_one = x == null or y == null or Stored.alike(.of(x.?), .of(y.?));
    (if (is_one) w.walk("", x, y) else w.leaf("", x, y)) catch |err| if (err == error.OutOfMemory) return error.OutOfMemory;
}

const Walk = struct {
    a: Allocator,
    out: *std.ArrayList(W.HistoryDifference),
    change: u32,

    fn walk(w: *const Walk, path: []const u8, x: ?Value, y: ?Value) Error!void {
        const one = x orelse y orelse return;
        if (x != null and y != null and try dyn.equal(x.?, y.?)) return;
        switch (one.kind()) {
            .optional => return w.walk(path, if (x) |v| try v.some() else null, if (y) |v| try v.some() else null),
            .thin => return w.walk(path, if (x) |v| try v.inner() else null, if (y) |v| try v.inner() else null),
            .@"struct" => {
                if (try one.base() != null) try w.walk(path, if (x) |v| try v.base() else null, if (y) |v| try v.base() else null);
                for (try one.fields(), 0..) |f, i| {
                    if (!f.only.contains(one.variant) or f.type == null) continue;
                    const at = if (path.len == 0) f.name else try std.mem.concat(w.a, u8, &.{ path, ".", f.name });
                    try w.walk(at, if (x) |v| try v.field(@intCast(i)) else null, if (y) |v| try v.field(@intCast(i)) else null);
                }
            },
            .any => {
                const p = if (x) |v| try v.held() else null;
                const q = if (y) |v| try v.held() else null;
                if (p == null or q == null or p.?.unit != q.?.unit or p.?.type != q.?.type) return w.leaf(path, x, y);
                return w.walk(path, p, q);
            },
            .slice, .array => if (isBytes(one)) return w.leaf(path, x, y) else return w.list(path, x, y),
            else => return w.leaf(path, x, y),
        }
    }

    /// Compares the middle of two lists, as matches at the start and end only moved.
    fn list(w: *const Walk, path: []const u8, x: ?Value, y: ?Value) Error!void {
        const n: usize = if (x) |v| @intCast(try v.len()) else 0;
        const m: usize = if (y) |v| @intCast(try v.len()) else 0;
        var start: usize = 0;
        var end: usize = 0;
        if (n != m) {
            while (start < @min(n, m) and try dyn.equal(try x.?.element(start), try y.?.element(start))) start += 1;
            while (end < @min(n, m) - start and try dyn.equal(try x.?.element(n - 1 - end), try y.?.element(m - 1 - end))) end += 1;
        }
        for (start..@max(n, m) - end) |i| {
            const at = try std.fmt.allocPrint(w.a, "{s}[{d}]", .{ path, i });
            try w.walk(at, if (i < n - end) try x.?.element(i) else null, if (i < m - end) try y.?.element(i) else null);
        }
    }

    fn leaf(w: *const Walk, path: []const u8, x: ?Value, y: ?Value) Error!void {
        const before = if (x) |v| try w.said(v) else null;
        const after = if (y) |v| try w.said(v) else null;
        if (before == null and after == null) return;
        try w.out.append(w.a, .{ .change = w.change, .field = .from(try w.a.dupe(u8, path)), .before = .from(before), .after = .from(after) });
    }

    fn said(w: *const Walk, x: Value) Error!?[]const u8 {
        var out: std.Io.Writer.Allocating = .init(w.a);
        write(&out.writer, x) catch |err| return switch (err) {
            error.WriteFailed => error.OutOfMemory,
            error.Missing => null,
            else => |e| e,
        };
        return out.written();
    }

    fn write(to: *std.Io.Writer, x: Value) !void {
        switch (x.kind()) {
            .bool => try to.writeAll(if (try x.boolean()) "true" else "false"),
            .int => try to.print("{d}", .{try x.int()}),
            .float => try to.print("{d}", .{try x.decimal()}),
            .string => try to.writeAll(try x.text() orelse return error.Missing),
            .@"enum" => if (try x.member()) |m| try to.writeAll(m) else try to.print("{d}", .{try x.int()}),
            .slice, .array => if (isBytes(x)) {
                for (0..@intCast(try x.len())) |i| try to.print("{s}{X:0>2}", .{ if (i > 0) " " else "", (try x.element(i)).ptr[0] });
            } else try dyn.json.write(to, x, .{}),
            else => try dyn.json.write(to, x, .{}),
        }
    }
};

fn isBytes(x: Value) bool {
    const child = switch (x.unit.resolved(x.type)) {
        inline .slice, .array => |l| l.child,
        else => return false,
    };
    const at: Value = .at(x.unit, x.variant, child, x.ptr);
    return at.kind() == .int and at.size() == 1;
}
