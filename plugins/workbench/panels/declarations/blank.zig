//! An argument's starting value: zero for its type, like `null`, an enum's first member or `{"x": 0, "y": 0}`. Text starts empty.

const std = @import("std");
const Rows = @import("Rows.zig");
const W = @import("wraith").Wraith;

const Error = error{WriteFailed};

/// False while any of its types are still being read.
pub fn write(rows: *Rows, out: *std.Io.Writer, p: *const W.TypeParam) Error!bool {
    if (p.pointer or std.mem.startsWith(u8, p.type.slice(), "?")) {
        try out.writeAll("null");
        return true;
    }
    // A list, as Skry writes one, then as C# does
    const list: ?[]const u8 = if (std.mem.startsWith(u8, p.type.slice(), "[")) "[]" else if (std.mem.endsWith(u8, p.type.slice(), "]")) "null" else null;
    if (list) |text| {
        try out.writeAll(text);
        return true;
    }
    return one(rows, out, p.holds, p.opens.slice(), false);
}

fn one(rows: *Rows, out: *std.Io.Writer, holds: W.TypeHolds, opens: []const u8, in_json: bool) Error!bool {
    switch (holds) {
        .flag => try out.writeAll("false"),
        .number => try out.writeAll("0"),
        .signed, .unsigned => {
            if (opens.len == 0) {
                try out.writeAll("0");
                return true;
            }
            const answer = rows.outlines.get(rows.group, rows.source, opens) orelse return false;
            const name = if (answer.is) |o| (for (o.rows.slice()) |m| {
                if (m.kind == .member) break m.name.slice();
            } else "0") else "0";
            try if (in_json) out.print("\"{s}\"", .{name}) else out.writeAll(name);
        },
        .structure => {
            try out.writeByte('{');
            var any = false;
            if (!try fields(rows, out, opens, &any)) return false;
            try out.writeByte('}');
        },
        else => {},
    }
    return true;
}

/// The fields to fill in, the base's first. C# strings, lists and objects start as null. The rest can be left out.
fn fields(rows: *Rows, out: *std.Io.Writer, name: []const u8, any: *bool) Error!bool {
    const answer = rows.outlines.get(rows.group, rows.source, name) orelse return false;
    const o = answer.is orelse return true;
    const base = o.base.slice();
    if (base.len > 0 and o.kind == .structure) if (!try fields(rows, out, base, any)) return false;
    // A runtime's types aren't from a `.skry`, whose JSON has no null for required fields
    const csharp = !std.mem.endsWith(u8, o.file.slice(), ".skry");
    for (o.rows.slice()) |f| {
        if (f.kind != .field) continue;
        const points = if (f.items.get()) |i| i.pointed else f.pointer;
        if (points and !csharp) continue;
        if (!points and (f.items.get() != null or f.holds == .other or f.holds == .character)) continue;
        try out.print("{s}\"{s}\": ", .{ if (any.*) ", " else "", f.name.slice() });
        any.* = true;
        if (points) {
            try out.writeAll("null");
            continue;
        }
        if (!try one(rows, out, f.holds, f.opens.slice(), true)) return false;
    }
    return true;
}
