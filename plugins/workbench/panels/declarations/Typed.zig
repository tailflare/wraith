//! An open declaration: a type over memory, a static or a function, with editable values. Details shows the selected one's bytes.

const std = @import("std");
const Declarations = @import("Declarations.zig");
const Declared = @import("Details.zig");
const Tree = @import("Tree.zig");
const Bytes = @import("../hex/Details.zig");
const Opened = @import("../../Opened.zig");
const Shared = @import("../../Shared.zig");
const W = @import("wraith").Wraith;
const Ui = @import("wraith_ui").Wraith.Ui;

const Typed = @This();

pub const subject = "wraith.workbench.type";
pub const label = "Values";
pub const icon = "braces";

pub const To = Shared.Over;

in: *Opened,
shared: *Shared,

/// The lookups for what it shows.
group: W.TaskGroup,
made: Declared,
bytes: Bytes,

/// Of `Shared.declarations`, when its answers were last looked at.
copies: u32,

/// Without `to`, it's found by its document's name, as `nameOf` has it.
pub fn open(p: *Typed, in: *Opened, to: ?To) !void {
    const over = to orelse parsed(in.name) orelse return error.NotFound;
    const shared = in.shared;
    const group = shared.api.tasks().group();
    p.* = .{
        .in = in,
        .shared = shared,
        .group = group,
        .made = .init(shared, group),
        .bytes = .init(shared),
        .copies = shared.declarations.copies,
    };
    errdefer p.close();
    try p.show(over);
}

pub fn close(p: *Typed) void {
    // Waits for running lookups
    p.group.drop();
    p.made.deinit();
    p.bytes.deinit();
}

pub fn show(p: *Typed, over: To) !void {
    try p.made.show(over.source, over.name, over.at);
}

/// Its document's name, in `a`.
pub fn nameOf(a: std.mem.Allocator, over: To) error{OutOfMemory}![]const u8 {
    return std.mem.concat(a, u8, &.{ over.source, ":", over.name });
}

fn parsed(name: []const u8) ?To {
    const source, const rest = std.mem.cutScalar(u8, name, ':') orelse return null;
    return .{ .source = source, .name = rest };
}

pub fn shows(p: *const Typed, over: To) bool {
    return p.made.shows(over.source, over.name);
}

pub fn seen(p: *Typed) void {
    const from = p.shared.declarations;
    from.refresh();
    if (p.copies != from.copies) from.forget(&p.made, p.copies +% 1 == from.copies);
    p.copies = from.copies;
    const go = p.made.go orelse return;
    p.made.go = null;
    // It has its own document, opened before this is built again
    const a = p.in.arena.allocator();
    const source = a.dupe(u8, from.listed.whoHas(p.made.source.get(), go.name)) catch return;
    p.shared.over = .{ .source = source, .name = a.dupe(u8, go.name) catch return, .at = go.at };
}

pub fn build(p: *Typed, _: std.mem.Allocator, ui: Ui.View, _: Ui.View) !void {
    // Each value is read when it's shown
    ui.with(.{ .padding = 8 }).column().live(1, .init(p, describe));
}

fn describe(p: *Typed, ui: Ui.View) void {
    if (p.group.table == null) return;
    p.made.build(ui, &p.shared.declarations.listed) catch ui.with(.{ .tone = .danger }).text("Out of memory.");
}

pub fn details(p: *Typed, a: std.mem.Allocator, ui: Ui.View) !void {
    const row = p.made.picked();
    const at = (if (row) |x| x.at else null) orelse return ui.with(.{ .tone = .quiet }).text("Set an address to see its bytes.");
    try p.bytes.build(a, ui, at, @max(row.?.slot.size, 1), .live, p.shared.common.goes.?);
}

const tests = struct {
    test "its document's name says which it is" {
        const testing = std.testing;
        const name = try nameOf(testing.allocator, .{ .source = "example.tools", .name = "Foo::Bar" });
        defer testing.allocator.free(name);
        const over = parsed(name).?;
        try testing.expectEqualStrings("example.tools", over.source);
        try testing.expectEqualStrings("Foo::Bar", over.name);
        try testing.expectEqual(null, parsed("Foo"));
    }
};

test {
    _ = tests;
}
