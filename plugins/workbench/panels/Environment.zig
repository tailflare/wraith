//! Environment: the Wraith version, process, game and folders, to copy into a report.

const std = @import("std");
const Shared = @import("../Shared.zig");
const listing = @import("plugins_shared").Rows;
const described = @import("../Described.zig");
const Ui = @import("wraith_ui").Wraith.Ui;

const Environment = @This();

view: described.Described(Environment),
shared: *Shared,
rows: listing.Rows(Row),

const columns = [_]Ui.Column{
    .{ .title = .from("Name"), .part = 30, .sorts = false },
    .{ .title = .from("Value"), .part = 70, .sorts = false },
};

const Row = struct {
    key: u64,

    /// A heading for the rows after it, without a `value`.
    heading: bool = false,

    name: []const u8,
    value: []const u8 = "",

    pub fn text(r: Row, column: usize, _: std.mem.Allocator) []const u8 {
        return if (column == 0) r.name else r.value;
    }

    pub fn tone(r: Row, column: usize) Ui.Tone {
        return if (r.heading) .second else if (column == 0) .quiet else .soft;
    }

    /// Keeps their original order.
    pub fn order(_: Row, _: Row, _: usize) std.math.Order {
        return .eq;
    }
};

pub const arch = if (@sizeOf(usize) == 8) "x64" else "x86";

pub fn open(p: *Environment, shared: *Shared) void {
    p.* = .{
        .view = undefined,
        .shared = shared,
        .rows = .init(shared.a, shared.api.clipboard(), &columns, null),
    };
    p.view.open(shared, p, .{ .key = .from("environment"), .title = .from("Environment"), .icon = .from("server") });
}

pub fn close(p: *Environment) void {
    p.view.close();
    p.rows.deinit();
}

/// What the game draws with.
pub fn deviceName(shared: *const Shared) []const u8 {
    return switch (shared.api.graphics().api() orelse return "none yet") {
        .d3d8 => "D3D8",
        .d3d9 => "D3D9",
        .d3d10 => "D3D10",
        .d3d11 => "D3D11",
        .d3d12 => "D3D12",
        .opengl => "OpenGL",
        .vulkan => "Vulkan",
        _ => "another",
    };
}

pub fn build(p: *Environment, _: std.mem.Allocator, ui: Ui.View) !void {
    ui.live(described.often, .init(p, list));
    ui.corner().button("Copy", .init(&p.rows, listing.Rows(Row).copyPicked));
    p.rows.copying(ui, p.shared.keys.panel.now.copy);
}

fn list(p: *Environment, ui: Ui.View) void {
    p.rows.restart();
    p.take() catch {};
    p.rows.table(ui, "", .none) catch {};
}

fn take(p: *Environment) !void {
    // Its rows can ask Wraith for more, so their text is copied
    const a = p.rows.arena.allocator();
    var group: []const u8 = "";
    for (p.shared.api.environment()) |*f| {
        if (!std.mem.eql(u8, group, f.group.slice())) {
            group = try a.dupe(u8, f.group.slice());
            try p.rows.add(.{ .key = p.rows.all.items.len, .heading = true, .name = group });
        }
        try p.rows.add(.{ .key = p.rows.all.items.len, .name = try a.dupe(u8, f.name.slice()), .value = try a.dupe(u8, f.value.slice()) });
    }
}
