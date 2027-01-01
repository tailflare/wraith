//! Names that can have aliases, like those of bones.

const std = @import("std");
const Ui = @import("wraith_ui").Wraith.Ui;
const W = @import("wraith").Wraith;

const Allocator = std.mem.Allocator;

/// The alias of one of the names in `S`, a `NameSet`, in `a`.
pub fn aliasOf(a: Allocator, api: W.Api, comptime S: type, name: []const u8) error{OutOfMemory}!?[]const u8 {
    return try a.dupe(u8, api.aliases().of(S, name) orelse return null);
}

/// For where only plain text fits. In `a`, or `name` itself.
pub fn both(a: Allocator, alias: ?[]const u8, name: []const u8) error{OutOfMemory}![]const u8 {
    return std.fmt.allocPrint(a, "{s} ({s})", .{ alias orelse return name, name });
}

/// Both as a label, filling the rest of `row`.
pub fn show(row: Ui.View, alias: ?[]const u8, name: []const u8, tone: Ui.Tone) void {
    if (alias) |x| row.with(.{ .key = .from("alias"), .tone = tone }).text(x);
    row.with(.{ .key = .from("name"), .tone = if (alias != null) .quiet else tone, .grow = 1, .cut = true }).text(name);
}

pub fn matches(alias: ?[]const u8, name: []const u8, wanted: []const u8) bool {
    if (std.ascii.findIgnoreCase(name, wanted) != null) return true;
    return std.ascii.findIgnoreCase(alias orelse return false, wanted) != null;
}

const tests = struct {
    test "either name is found, and both are shown" {
        const testing = std.testing;
        try testing.expect(matches("Left hand", "j_te_l", "HAND") and matches("Left hand", "j_te_l", "te_l") and !matches(null, "j_te_l", "hand"));
        const text = try both(testing.allocator, "Left hand", "j_te_l");
        defer testing.allocator.free(text);
        try testing.expectEqualStrings("Left hand (j_te_l)", text);
        try testing.expectEqualStrings("j_te_l", try both(testing.allocator, null, "j_te_l"));
    }
};

test {
    _ = tests;
}
