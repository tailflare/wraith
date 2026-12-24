//! An entity's components in a small panel, as the workbench's Inspector has them.

const std = @import("std");
const kit = @import("lib_ui");
const Ui = kit.Ui;
const Rect = kit.paint.Rect;
const String = kit.String;

var panel: *kit.Panel = undefined;
var number: f64 = 12.5;
var on: bool = true;

pub fn init(a: std.mem.Allocator) !void {
    panel = try .create(.{ .a = a, .build = .from(build), .wake = .{ .ctx = undefined, .func = woken }, .padding = .{ .x = 10, .y = 8 }, .look = .small });
}

pub fn deinit() void {
    panel.destroy();
}

fn woken(_: *anyopaque) void {}

pub fn draw(w: *kit.Widgets, r: Rect) void {
    panel.run();
    panel.show(w, r);
}

fn build(ui: Ui.View) void {
    const top = ui.row();
    top.with(.{ .grow = 1, .tone = .quiet }).text("Entity 5, from granbluerelink");
    top.with(.{ .tone = .quiet, .icon = .from("eye"), .on = true }).button("", .none);
    top.with(.{ .tone = .quiet, .icon = .from("plus") }).button("", .none);
    ui.heading("Camera");

    const place = ui.section("Transform");
    vector(place, "Position", false, &.{ 102.437, 18, -44.125 }, "");
    vector(place, "Rotation", true, &.{ 12.5, -90, 0 }, "°");
    vector(place, "Scale", false, &.{ 1, 1, 1 }, "");

    const camera = ui.section("Camera");
    camera.corner().with(.{ .tone = .quiet, .icon = .from("x") }).button("", .none);
    const view = camera.with(.{ .size = .small }).section("View");
    view.corner().with(.{ .tone = .quiet, .grow = 1 }).text("4 by 4");
    for (0..4) |i| {
        const row = view.with(.{ .spacing = 4 }).row();
        for (0..4) |j| row.with(.{ .grow = 1 }).number("", if (i == j) 1 else 0, .{}, .none);
    }
    camera.with(.{ .size = .small, .folded = true }).section("Projection").corner().with(.{ .tone = .quiet, .grow = 1 }).text("4 by 4");
    const fov = camera.named("Field of view");
    fov.with(.{ .grow = 1 }).slider("", 1.2, .{ .min = 0, .max = 3, .step = 0.01, .unit = .from("rad") }, .none);
    fov.with(.{ .tone = .quiet, .icon = .from("undo-2") }).button("", .none);
    camera.named("Near").with(.{ .grow = 1 }).number("", number, .{}, .from(setNumber));
    camera.named("Level").with(.{ .grow = 1 }).number("", 34, .{ .step = 1 }, .none);

    camera.named("Money").with(.{ .grow = 1 }).stepper("", number, .{ .step = 1000, .min = 0, .max = 9999999 }, .from(setNumber));

    const other = ui.section("Follow");
    other.corner().with(.{ .tone = .quiet, .icon = .from("x") }).button("", .none);
    other.with(.{ .tone = .warning }).text("This needs Health, which isn't here.");
    other.named("Keeps its height").with(.{ .grow = 1 }).toggle("", on, .from(setOn));
    other.named("Says").with(.{ .grow = 1 }).field("", "Hello", .none, .none, .none);
    const target = other.named("Target");
    target.with(.{ .grow = 1 }).find("", "Ferry", 2, .none, .none);
    target.with(.{ .tone = .quiet, .icon = .from("arrow-right") }).button("", .none);
    target.with(.{ .tone = .quiet, .icon = .from("crosshair") }).button("", .none);
    other.named("Up").with(.{ .grow = 1 }).choice("", &[_]String{ .from("X"), .from("Y") }, 1, .none);
    const none = other.named("Second");
    none.with(.{ .grow = 1, .tone = .quiet }).text("None");
    none.with(.{ .tone = .quiet, .icon = .from("plus") }).button("", .none);
}

fn setNumber(to: f64) void {
    number = to;
}

fn setOn(to: bool) void {
    on = to;
}

fn vector(ui: Ui.View, label: []const u8, back: bool, values: []const f64, unit: []const u8) void {
    const s = ui.with(.{ .size = .small, .folded = true }).section(label);
    const corner = s.corner();
    for (values, [_][]const u8{ "X", "Y", "Z" }, [_]Ui.Tone{ .danger, .success, .main }) |v, l, tone| corner.with(.{ .grow = 1, .tone = tone }).number(l, v, .{ .unit = .from(unit) }, .none);
    if (back) corner.with(.{ .tone = .quiet, .icon = .from("undo-2") }).button("", .none);
    s.named("X").text("1");
}
