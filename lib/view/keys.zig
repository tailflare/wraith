//! Keys as text, and as code.

const std = @import("std");
const skry = @import("wraith_ui").skry;
const Ui = @import("wraith_ui").Wraith.Ui;

/// Controllers there can be.
pub const max_pads = 8;

const mods = .{ "ctrl", "shift", "alt", "super" };

/// Ones that can't be changed, like `fixed("Ctrl+Enter, F5")`.
pub fn fixed(comptime text: []const u8) skry.ConstSlice(Ui.Chord) {
    const all = comptime blk: {
        @setEvalBranchQuota(100_000);
        var out: []const Ui.Chord = &.{};
        var each = std.mem.splitScalar(u8, text, ',');
        while (each.next()) |one| out = out ++ .{parse(one) orelse @compileError(one ++ " isn't a key")};
        break :blk out[0..out.len].*;
    };
    return .from(&all);
}

/// Like `Ctrl+Shift+F8`.
pub fn write(w: *std.Io.Writer, c: Ui.Chord) std.Io.Writer.Error!void {
    inline for (mods) |m| if (@field(c.mods, m)) {
        try name(w, m);
        try w.writeByte('+');
    };
    try writeControl(w, c.control);
}

/// One of `all` is `c`.
pub fn has(all: []const Ui.Chord, c: Ui.Chord) bool {
    for (all) |one| if (one.mods == c.mods and std.meta.eql(one.control.get(), c.control.get())) return true;
    return false;
}

/// What `write` writes, in any case and spacing.
pub fn parse(text: []const u8) ?Ui.Chord {
    var held: Ui.Mods = .{};
    var parts = std.mem.splitScalar(u8, text, '+');
    while (parts.next()) |word| {
        const part = std.mem.trim(u8, word, " ");
        if (parts.peek() == null) return .{ .control = parseControl(part) orelse return null, .mods = held };
        inline for (mods) |m| {
            if (std.ascii.eqlIgnoreCase(part, m)) {
                @field(held, m) = true;
                break;
            }
        } else return null;
    }
    return null;
}

/// Keys that are only held, like `Ctrl+Shift`, as a chord whose control is none.
pub fn parseHeld(text: []const u8) ?Ui.Chord {
    var held: Ui.Mods = .{};
    var parts = std.mem.splitScalar(u8, text, '+');
    while (parts.next()) |part| {
        inline for (mods) |m| {
            if (std.ascii.eqlIgnoreCase(part, m)) {
                @field(held, m) = true;
                break;
            }
        } else return null;
    }
    return .{ .control = .{ .tag = @fromBackingInt(-1), .payload = .{ .key = .tab } }, .mods = held };
}

/// Like `Ctrl+F8, Escape`, in `a`.
pub fn listed(a: std.mem.Allocator, all: []const Ui.Chord) error{OutOfMemory}![]const u8 {
    var out: std.Io.Writer.Allocating = .init(a);
    errdefer out.deinit();
    for (all, 0..) |one, i| {
        if (i > 0) out.writer.writeAll(", ") catch return error.OutOfMemory;
        write(&out.writer, one) catch return error.OutOfMemory;
    }
    return out.toOwnedSlice();
}

/// `text` with the keys that do it, like `Run [[key:F5]]`, in `a`. For what's `marked`.
pub fn tipped(a: std.mem.Allocator, text: []const u8, all: []const Ui.Chord) error{OutOfMemory}![]const u8 {
    var out: std.Io.Writer.Allocating = .init(a);
    errdefer out.deinit();
    out.writer.writeAll(text) catch return error.OutOfMemory;
    for (all) |one| {
        if (out.written().len > 0) out.writer.writeByte(' ') catch return error.OutOfMemory;
        out.writer.writeAll("[[key:") catch return error.OutOfMemory;
        write(&out.writer, one) catch return error.OutOfMemory;
        out.writer.writeAll("]]") catch return error.OutOfMemory;
    }
    return out.toOwnedSlice();
}

/// Like `F8`, `MouseX1` or `Pad1.Start`, and a digit alone for its key.
pub fn writeControl(w: *std.Io.Writer, control: Ui.Control) std.Io.Writer.Error!void {
    switch (control.get() orelse return w.writeByte('?')) {
        .key => |k| if (digitOf(k)) |d| try w.writeByte(d) else try member(w, k),
        .mouseButton => |b| {
            try w.writeAll("Mouse");
            try member(w, b);
        },
        .mouseAxis => |x| {
            try w.writeAll("Mouse");
            try member(w, x);
        },
        .padButton => |p| {
            try w.print("Pad{d}.", .{@as(u32, p.pad) + 1});
            try member(w, p.button);
        },
        .padAxis => |p| {
            try w.print("Pad{d}.", .{@as(u32, p.pad) + 1});
            try member(w, p.axis);
        },
    }
}

/// What `writeControl` writes, in any case.
pub fn parseControl(text: []const u8) ?Ui.Control {
    if (text.len == 1 and std.ascii.isDigit(text[0])) return .of(.{ .key = @fromBackingInt(@backingInt(Ui.Key.digit0) + (text[0] - '0')) });
    if (named(Ui.Key, text)) |k| return .of(.{ .key = k });
    if (std.ascii.startsWithIgnoreCase(text, "mouse")) {
        const rest = text["mouse".len..];
        if (named(Ui.MouseButton, rest)) |b| return .of(.{ .mouseButton = b });
        if (named(Ui.MouseAxis, rest)) |a| return .of(.{ .mouseAxis = a });
    }
    if (std.ascii.startsWithIgnoreCase(text, "pad")) {
        const dot = std.mem.findScalar(u8, text, '.') orelse return null;
        const n = std.fmt.parseInt(u8, text["pad".len..dot], 10) catch return null;
        if (n < 1 or n > max_pads) return null;
        const rest = text[dot + 1 ..];
        if (named(Ui.PadButton, rest)) |b| return .of(.{ .padButton = .{ .pad = n - 1, .button = b } });
        if (named(Ui.PadAxis, rest)) |a| return .of(.{ .padAxis = .{ .pad = n - 1, .axis = a } });
    }
    return null;
}

fn digitOf(k: Ui.Key) ?u8 {
    const n = @backingInt(k) - @backingInt(Ui.Key.digit0);
    return if (n < 0 or n > 9) null else '0' + @as(u8, @intCast(n));
}

/// `pageUp` as `PageUp`.
fn name(w: *std.Io.Writer, tag: []const u8) std.Io.Writer.Error!void {
    try w.writeByte(std.ascii.toUpper(tag[0]));
    try w.writeAll(tag[1..]);
}

fn member(w: *std.Io.Writer, e: anytype) std.Io.Writer.Error!void {
    if (std.enums.tagName(@TypeOf(e), e)) |tag| try name(w, tag) else try w.writeByte('?');
}

fn named(comptime E: type, text: []const u8) ?E {
    inline for (@typeInfo(E).@"enum".field_names, 0..) |n, i| if (std.ascii.eqlIgnoreCase(n, text)) return @fromBackingInt(i);
    return null;
}

const tests = struct {
    test "keys as text, and back" {
        const a = std.testing.allocator;
        for ([_][]const u8{ "Ctrl+F8", "Shift+Alt+1", "MouseX1", "Pad2.Start", "Super+PageUp", "Pad1.LeftX", "MouseWheelY" }) |text| {
            const out = try listed(a, &.{parse(text).?});
            defer a.free(out);
            try std.testing.expectEqualStrings(text, out);
        }
        for ([_][]const u8{ "Ctrl+", "Hyper+F8", "Pad9.A", "Nope", "" }) |text| try std.testing.expect(parse(text) == null);
        const out = try listed(a, fixed("ctrl + f8, Escape").slice());
        defer a.free(out);
        try std.testing.expectEqualStrings("Ctrl+F8, Escape", out);
    }

    test "a tip has its keys after what it says" {
        const a = std.testing.allocator;
        const keys = fixed("Ctrl+F8, Escape").slice();
        for ([_][]const u8{ "Run", "" }, [_][]const Ui.Chord{ keys, keys[1..] }, [_][]const u8{ "Run [[key:Ctrl+F8]] [[key:Escape]]", "[[key:Escape]]" }) |text, all, wanted| {
            const out = try tipped(a, text, all);
            defer a.free(out);
            try std.testing.expectEqualStrings(wanted, out);
        }
        const held = parseHeld("Ctrl+shift").?;
        try std.testing.expect(held.mods.ctrl and held.mods.shift and held.control.get() == null);
        try std.testing.expect(parseHeld("Ctrl+F8") == null);
    }
};

test {
    _ = tests;
}
