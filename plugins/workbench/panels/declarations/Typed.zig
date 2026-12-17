//! An open declaration: a type over memory, a static or a function, with editable values. The Inspector shows the selected one's bytes.

const std = @import("std");
const Declarations = @import("Declarations.zig");
const Inspector = @import("Inspector.zig");
const Tree = @import("Tree.zig");
const Bytes = @import("../hex/Inspector.zig");
const Shared = @import("../../Shared.zig");
const W = @import("wraith").Wraith;
const Ui = @import("wraith_ui").Wraith.Ui;
const described = @import("../../Described.zig");

const Typed = @This();

pub const label = "Type";

view: described.Described(Typed),
shared: *Shared,

/// Its sources, once it's shown.
from: ?*Declarations = null,

/// The lookups for what it shows.
group: W.TaskGroup,
made: Inspector,
bytes: Bytes,

/// Of `from`, when its answers were last looked at.
copies: u32 = 0,

pub fn open(p: *Typed, shared: *Shared) void {
    const group = shared.api.tasks().group();
    p.* = .{
        .view = undefined,
        .shared = shared,
        .group = group,
        .made = .init(shared, group),
        .bytes = .init(shared),
    };
    p.view.open(shared, p, .{ .key = .from(label), .title = .from(label), .icon = .from("braces"), .document = true });
}

pub fn close(p: *Typed) void {
    // Waits for running lookups
    if (p.group.table != null) p.group.drop();
    p.view.close();
    p.made.deinit();
    p.bytes.deinit();
}

pub fn show(p: *Typed, from: *Declarations, over: Shared.Over) !void {
    if (p.from == null) p.copies = from.copies;
    p.from = from;
    try p.made.show(over.source, over.name, over.at);
    p.view.page.entitle(Tree.shortOf(p.made.name.get()));
}

pub fn shows(p: *const Typed, over: Shared.Over) bool {
    return p.made.shows(over.source, over.name);
}

pub fn used(p: *Typed) void {
    p.shared.inspect(.{ .ctx = p, .page = &p.view.page, .build = inspect });
}

pub fn seen(p: *Typed) void {
    const from = p.from orelse return;
    defer p.refresh(from);
    const go = p.made.go orelse return;
    p.made.go = null;
    const a = p.shared.a;
    const in = a.dupe(u8, from.listed.whoHas(p.made.source.get(), go.name)) catch return;
    defer a.free(in);
    const name = a.dupe(u8, go.name) catch return;
    defer a.free(name);
    p.show(from, .{ .source = in, .name = name, .at = go.at }) catch {};
}

/// Asks again for the ones that changed.
fn refresh(p: *Typed, from: *Declarations) void {
    from.refresh();
    if (p.copies != from.copies) from.forget(&p.made, p.copies +% 1 == from.copies);
    p.copies = from.copies;
}

pub fn build(p: *Typed, _: std.mem.Allocator, ui: Ui.View) !void {
    // Each value is read when it's shown
    ui.with(.{ .padding = 8 }).column().live(1, .init(p, describe));
}

fn describe(p: *Typed, ui: Ui.View) void {
    const from = p.from orelse return;
    if (p.group.table == null) return;
    p.made.build(ui, &from.listed) catch ui.with(.{ .tone = .danger }).text(.from("Out of memory."));
}

fn inspect(ctx: *anyopaque, a: std.mem.Allocator, ui: Ui.View) !void {
    const p: *Typed = @ptrCast(@alignCast(ctx));
    const row = p.made.picked();
    const at = (if (row) |x| x.at else null) orelse return ui.with(.{ .tone = .quiet }).text(.from("Set an address to see its bytes."));
    try p.bytes.build(a, ui, at, @max(row.?.slot.size, 1), .live, .usual(p.shared));
}
