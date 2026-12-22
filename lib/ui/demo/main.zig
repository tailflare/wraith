//! Shows Wraith's UI without a game: `zig build ui-demo`. Options, after `--`:
//!
//! - `--bar left`, `--bar right`, `--developer bottom`: other bars.
//! - `--canvas`, `--panel`, `--tab <n>`, `--values`, `--dock`, `--picker <open|save|folder>`: what to show.
//! - `--shot <bmp>`, `--size <w>,<h>`: save a picture.
//! - `--mouse <x>,<y>`, `--click`, `--menu`, `--drag <x>,<y>`: mouse input for it.
//! - `--scale <n>`, `--theme <n>`: display scale and theme.

const std = @import("std");
const c = @import("lib_imgui").c;
const kit = @import("lib_ui");
const os = @import("lib_os");
const math = @import("lib_math");
const resources = @import("shared_resources");
const camera = @import("camera.zig");
const canvas = @import("canvas.zig");
const dock = @import("dock.zig");
const overlay = @import("overlay.zig");
const picker = @import("picker.zig");
const values = @import("values.zig");
const settings = @import("settings.zig");
const paint = kit.paint;
const Surface = kit.Surface;
const Theme = kit.Theme;
const Rect = paint.Rect;

/// The index of one of our themes.
var theme: usize = 0;
var page: enum { overlay, canvas, panel, values, dock, picker } = .overlay;

pub fn main(init: std.process.Init) !void {
    const arena = init.arena.allocator();
    var shot: ?[]const u8 = null;
    var o: kit.Shot = .{ .width = 1280, .height = 900, .surface = undefined, .draw = .{ .ctx = undefined, .func = draw } };
    var args = try init.minimal.args.iterateAllocator(arena);
    _ = args.skip();
    while (args.next()) |arg| {
        if (std.mem.eql(u8, arg, "--canvas")) page = .canvas;
        if (std.mem.eql(u8, arg, "--panel")) page = .panel;
        if (std.mem.eql(u8, arg, "--values")) page = .values;
        if (std.mem.eql(u8, arg, "--tab")) camera.tab = try std.fmt.parseInt(u32, args.next() orelse "", 10);
        if (std.mem.eql(u8, arg, "--dock")) page = .dock;
        if (std.mem.eql(u8, arg, "--picker")) {
            page = .picker;
            picker.what = std.meta.stringToEnum(@TypeOf(picker.what), args.next() orelse "") orelse return error.NoSuchPicker;
        }
        if (std.mem.eql(u8, arg, "--bar")) settings.bar = std.meta.stringToEnum(kit.Bar.Place, args.next() orelse "") orelse return error.NoSuchPlace;
        if (std.mem.eql(u8, arg, "--developer")) settings.developer = std.meta.stringToEnum(kit.Ui.DevBarPlace, args.next() orelse "") orelse return error.NoSuchPlace;
        if (std.mem.eql(u8, arg, "--shot")) shot = args.next();
        if (std.mem.eql(u8, arg, "--scale")) o.scale = try std.fmt.parseFloat(f32, args.next() orelse "");
        if (std.mem.eql(u8, arg, "--click")) o.press = .left;
        if (std.mem.eql(u8, arg, "--menu")) o.press = .right;
        // The frame number to capture, at 60 a second, to catch an animation
        if (std.mem.eql(u8, arg, "--frames")) o.frames = try std.fmt.parseInt(u32, args.next() orelse "", 10);
        // How many frames the mouse has been there, to catch something moving
        if (std.mem.eql(u8, arg, "--hovered")) o.hovered = try std.fmt.parseInt(u32, args.next() orelse "", 10);
        if (std.mem.eql(u8, arg, "--mouse")) o.mouse = try pair(args.next());
        if (std.mem.eql(u8, arg, "--drag")) o.drag = try pair(args.next());
        if (std.mem.eql(u8, arg, "--theme")) theme = @min(try std.fmt.parseInt(usize, args.next() orelse "", 10), resources.themes.len - 1);
        if (std.mem.eql(u8, arg, "--size")) {
            const size = try pair(args.next());
            o.width = @intFromFloat(size.x);
            o.height = @intFromFloat(size.y);
        }
    }

    try camera.open(init.gpa);
    defer camera.close();
    try values.init(init.gpa);
    defer values.deinit();
    try overlay.open(init.gpa);
    defer overlay.close();
    try dock.open(init.gpa);
    defer dock.close();
    if (page == .picker) try picker.open(init.gpa);
    defer picker.close();
    var system: kit.fonts.System = .open(init.io);
    defer system.close(init.io);
    o.surface = .{ .system = &system, .theme = try Theme.parse(arena, resources.themes[theme].json) };
    if (shot) |path| return kit.shoot(init.gpa, init.io, path, o);
    const HiDpi = os.sys.Win32.UI.HiDpi;
    _ = HiDpi.SetProcessDpiAwarenessContext(HiDpi.DPI_AWARENESS_CONTEXT_PER_MONITOR_AWARE_V2);
    const window: *kit.Window = try .open(init.gpa, .{ .title = "Wraith UI demo", .width = o.width, .height = o.height, .surface = o.surface, .draw = o.draw });
    defer window.close();
    window.wait();
}

fn pair(text: ?[]const u8) !math.Vec2f {
    var xy = std.mem.splitScalar(u8, text orelse "", ',');
    var at: [2]f32 = undefined;
    for (&at) |*m| m.* = try std.fmt.parseFloat(f32, xy.next() orelse "");
    return .{ .x = at[0], .y = at[1] };
}

fn draw(_: *anyopaque, s: *Surface) void {
    const w = &s.ui;
    const all = s.room;
    c.ImGui_SetNextWindowPos(.{ .x = all.x, .y = all.y }, c.ImGuiCond_Always);
    c.ImGui_SetNextWindowSize(.{ .x = all.w, .y = all.h }, c.ImGuiCond_Always);
    c.ImGui_PushStyleVarImVec2(c.ImGuiStyleVar_WindowPadding, .{ .x = 0, .y = 0 });
    c.ImGui_PushStyleVar(c.ImGuiStyleVar_WindowBorderSize, 0);
    // The overlay's own are over the game, which nothing of it is behind
    const behind = if (page == .overlay) c.ImGuiWindowFlags_NoInputs else 0;
    _ = c.ImGui_Begin("Back", null, c.ImGuiWindowFlags_NoDecoration | c.ImGuiWindowFlags_NoBackground | c.ImGuiWindowFlags_NoBringToFrontOnFocus | c.ImGuiWindowFlags_NoMove | behind);
    c.ImGui_PopStyleVarEx(2);
    w.begin();
    switch (page) {
        .overlay => {},
        .canvas => {
            var v = w.canvas("canvas", all, .{});
            defer v.close();
            canvas.draw(v.draw(), .{ .x = all.w, .y = all.h }, w.time);
        },
        .panel => {
            const r: Rect = .{ .x = 40, .y = all.y + 30, .w = 620, .h = all.h - 60 };
            w.p.fill(all, w.theme.colors.bg);
            w.panel(r);
            camera.show(w, r);
        },
        .values => {
            w.p.fill(all, w.theme.colors.panel);
            values.draw(w, all);
        },
        .dock => dock.draw(w, all),
        .picker => {
            w.p.fill(all, w.theme.colors.bg);
            picker.draw(w, all);
        },
    }
    c.ImGui_End();
    if (page == .overlay) overlay.draw(w, all);
}

test "the themes we ship" {
    var arena: std.heap.ArenaAllocator = .init(std.testing.allocator);
    defer arena.deinit();
    const t = try Theme.parse(arena.allocator(), resources.themes[0].json);
    try std.testing.expectEqual(paint.rgb(0x3df2ff), t.colors.accent);
    try std.testing.expectEqual(t.colors.third, t.neonStops()[2].color);
    for (resources.themes) |x| _ = try Theme.parse(arena.allocator(), x.json);
}
