//! Builds an asset's names from its ids, for showing and copying.

const std = @import("std");
const lib_view = @import("lib_view");
const Common = @import("../Common.zig");
const units = @import("../units.zig");
const paths = @import("../paths.zig");
const Ui = @import("wraith_ui").Wraith.Ui;
const W = @import("wraith").Wraith;
const Allocator = std.mem.Allocator;

pub fn textOf(a: Allocator, id: W.AssetId) []const u8 {
    return switch (id.kind) {
        .hash => units.say(a, "{X:0>16}", .{id.value}),
        .number => units.say(a, "{d}", .{id.value}),
        else => id.text.slice(),
    };
}

pub fn kindName(kind: W.AssetIdKind) [:0]const u8 {
    return switch (kind) {
        .path => "Path",
        .name => "Name",
        .key => "Key",
        .hash => "Hash",
        .guid => "GUID",
        .number => "Number",
        else => "ID",
    };
}

/// The one that reads best: a path, then a name, then whichever's first.
fn best(all: []const W.AssetId) W.AssetId {
    for ([_]W.AssetIdKind{ .path, .name }) |kind| for (all) |id| if (id.kind == kind) return id;
    return all[0];
}

pub fn nameOf(a: Allocator, all: []const W.AssetId) []const u8 {
    const id = best(all);
    return if (id.kind == .path) paths.nameOf(id.text.slice()) else textOf(a, id);
}

/// `nameOf`, and after a file's, what it's called if that's something else, like `123.wem (Theme)`.
pub fn fullNameOf(a: Allocator, all: []const W.AssetId) []const u8 {
    const file = nameOf(a, all);
    if (best(all).kind != .path) return file;
    for (all) |id| {
        const name = id.text.slice();
        if (id.kind == .name and !std.ascii.eqlIgnoreCase(name, file) and !std.ascii.eqlIgnoreCase(name, std.fs.path.stem(file))) return std.fmt.allocPrint(a, "{s} ({s})", .{ file, name }) catch file;
    }
    return file;
}

pub fn hasName(all: []const W.AssetId) bool {
    const id = best(all);
    return id.kind == .path or id.kind == .name;
}

pub fn folderOf(all: []const W.AssetId) []const u8 {
    const id = best(all);
    return if (id.kind == .path) paths.folderOf(id.text.slice()) else "";
}

/// Its given type, or its path's extension.
pub fn typeOf(said: []const u8, all: []const W.AssetId) []const u8 {
    if (said.len > 0) return said;
    const id = best(all);
    const extension = if (id.kind == .path) std.fs.path.extension(paths.nameOf(id.text.slice())) else "";
    return if (extension.len > 1) extension[1..] else "";
}

/// The ids that aren't its name, each with its container.
pub fn others(a: Allocator, all: []const W.AssetId) []const u8 {
    const name = best(all);
    var out: []const u8 = "";
    for (all) |id| {
        if (std.meta.eql(id, name) and id.scope.len == 0) continue;
        out = units.say(a, "{s}{s}{s}", .{ out, if (out.len > 0) ", " else "", scoped(a, id) });
    }
    return out;
}

pub fn scoped(a: Allocator, id: W.AssetId) []const u8 {
    return if (id.scope.len > 0) units.say(a, "{s}:{s}", .{ id.scope.slice(), textOf(a, id) }) else textOf(a, id);
}

/// Commands to copy each, with their text in `a`.
pub fn copies(a: Allocator, ui: Ui.View, common: *const Common, all: []const W.AssetId) !void {
    for (all) |id| ui.command(copyName(id.kind), &.{}, try lib_view.handlers.press(a, Common.copy, .{ common, textOf(a, id) }));
}

fn copyName(kind: W.AssetIdKind) [:0]const u8 {
    return switch (kind) {
        .path => "Copy path",
        .name => "Copy name",
        .key => "Copy key",
        .hash => "Copy hash",
        .guid => "Copy GUID",
        .number => "Copy number",
        else => "Copy ID",
    };
}

pub fn order(a: []const W.AssetId, b: []const W.AssetId) std.math.Order {
    const x = best(a);
    const y = best(b);
    const text = std.ascii.orderIgnoreCase(if (x.kind == .path) paths.nameOf(x.text.slice()) else x.text.slice(), if (y.kind == .path) paths.nameOf(y.text.slice()) else y.text.slice());
    return if (text != .eq) text else std.math.order(x.value, y.value);
}

const tests = struct {
    test "an asset's name, type and the rest of its ids" {
        var arena: std.heap.ArenaAllocator = .init(std.testing.allocator);
        defer arena.deinit();
        const a = arena.allocator();
        const hash: W.AssetId = .{ .kind = .hash, .scope = .from("chara"), .text = .empty, .value = 0xAB };
        const path: W.AssetId = .{ .kind = .path, .scope = .empty, .text = .from("model/a.tex"), .value = 0 };
        try std.testing.expectEqualStrings("a.tex", nameOf(a, &.{ hash, path }));
        try std.testing.expectEqualStrings("model", folderOf(&.{ hash, path }));
        try std.testing.expectEqualStrings("tex", typeOf("", &.{ hash, path }));
        try std.testing.expectEqualStrings("chara:00000000000000AB", others(a, &.{ hash, path }));
        try std.testing.expectEqualStrings("00000000000000AB", nameOf(a, &.{hash}));
        try std.testing.expectEqualStrings("Mesh", typeOf("Mesh", &.{hash}));
        try std.testing.expect(hasName(&.{ hash, path }) and !hasName(&.{hash}));
    }
};

test {
    _ = tests;
}
