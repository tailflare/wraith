//! Drawn only with `Wraith.Ui.Draw`, like a plugin would.

const std = @import("std");
const Ui = @import("lib_ui").Ui;
const math = @import("lib_math");
const Vec2f = math.Vec2f;

var clicks: u32 = 0;
var joints = [_]Joint{
    .{ .name = "Head", .at = .{ .x = 170, .y = 50 }, .parent = 1 },
    .{ .name = "Chest", .at = .{ .x = 170, .y = 120 }, .parent = 2 },
    .{ .name = "Hips", .at = .{ .x = 170, .y = 210 }, .parent = null },
    .{ .name = "Left hand", .at = .{ .x = 70, .y = 170 }, .parent = 1 },
    .{ .name = "Right hand", .at = .{ .x = 270, .y = 170 }, .parent = 1 },
    .{ .name = "Left foot", .at = .{ .x = 120, .y = 320 }, .parent = 2 },
    .{ .name = "Right foot", .at = .{ .x = 220, .y = 320 }, .parent = 2 },
};
var dragged: Vec2f = .{};

const Joint = struct { name: []const u8, at: Vec2f, parent: ?usize };

pub fn draw(d: Ui.Draw, size: Vec2f, time: f64) void {
    d.shade(&box(.{}, size), .{}, size, &[_]Ui.ColorStop{ .{ .at = 0, .color = 0x120C24FF }, .{ .at = 1, .color = 0x07101CFF } });
    title(d, .{ .x = 40, .y = 30 }, "GRAPH");
    graph(d.within(.{ .x = 40, .y = 60 }, .{ .x = 560, .y = 220 }), .{ .x = 560, .y = 220 }, time);
    title(d, .{ .x = 660, .y = 30 }, "DRAG A JOINT");
    skeleton(d.within(.{ .x = 660, .y = 60 }, .{ .x = 340, .y = 370 }));
    title(d, .{ .x = 40, .y = 310 }, "SHAPES");
    shapes(d.within(.{ .x = 40, .y = 340 }, .{ .x = 560, .y = 150 }));
    title(d, .{ .x = 40, .y = 520 }, "TEXT");
    title(d, .{ .x = 660, .y = 560 }, "KEYS");
    keys(d.within(.{ .x = 660, .y = 590 }, .{ .x = 580, .y = 300 }));
    words(d.within(.{ .x = 40, .y = 550 }, .{ .x = 560, .y = 300 }));
    const ghosts = d.within(.{ .x = 1020, .y = 60 }, .{ .x = 220, .y = 380 });
    for ([_]Ui.Ghost{ .color, .plain }, [_]f32{ 100, 290 }) |look, y| {
        ghosts.rect(.{ .x = 20, .y = y - 90 }, .{ .x = 180, .y = 180 }, d.colors().line, 0, 1);
        ghosts.mascot(.{ .x = 110, .y = y }, 180, look, false);
    }
    title(d, .{ .x = 660, .y = 460 }, "A BUTTON");
    var buf: [32]u8 = undefined;
    const label = if (clicks == 0) "TELEPORT" else std.fmt.bufPrint(&buf, "TELEPORTED {d}", .{clicks}) catch unreachable;
    if (pill(d, 100, .{ .x = 660, .y = 495 }, .{ .x = 260, .y = 44 }, label)) clicks += 1;
}

fn keys(d: Ui.Draw) void {
    const all = "Press [[key:Ctrl+F8]] or [[key:Insert]] to open it, and [[key:Escape]] to close it. [[key:Ctrl]] adds. [[key:Ctrl+Shift+Z]] [[key:Left]] [[key:7]] [[key:Slash]] Hold [[key:MouseRight]] to look, [[key:MouseWheelY]] for speed, [[key:MouseX1]]. " ++
        "[[key:Pad1.A]] [[key:Pad1.B]] [[key:Pad1.X]] [[key:Pad1.Y]] [[key:Pad1.LeftShoulder]] [[key:Pad1.RightTrigger]] [[key:Pad1.DpadUp]] [[key:Pad1.Start]] [[key:Pad1.LeftStick]] [[key:Pad1.LeftX]] [[key:Pad2.Back]] and [[icon:ghost]] [[icon:github]] [[icon:wraith]] [[icon:trash]], but not [[this]].";
    var y: f32 = 0;
    for ([_]f32{ 13, 16, 24 }) |size| y += d.text(.{ .y = y }, all, .{ .size = size, .marked = true, .room = 580, .fit = .wrap }).y + 14;
}

fn title(d: Ui.Draw, at: Vec2f, text: []const u8) void {
    const color = d.colors().second;
    _ = d.text(at, text, .{ .font = .heading, .spacing = 3, .color = d.colors().text, .glow = 12, .glowColor = color });
}

fn graph(d: Ui.Draw, size: Vec2f, time: f64) void {
    d.rect(.{}, size, 0xFFFFFF08, 0, 0);
    var y: f32 = 44;
    while (y < size.y) : (y += 44) d.rect(.{ .x = 0, .y = y }, .{ .x = size.x, .y = 1 }, 0xFFFFFF14, 0, 0);
    var points: [141]Vec2f = undefined;
    for (&points, 0..) |*p, i| {
        const x = @as(f32, @floatFromInt(i)) * 4;
        const at: f32 = @floatCast(time * 1.5);
        p.* = .{ .x = x, .y = size.y * (0.5 - 0.22 * @sin(x / 40 + at) - 0.12 * @sin(x / 13 + at * 1.7)) };
        d.shade(&box(.{ .x = x, .y = p.y }, .{ .x = 4, .y = size.y - p.y }), .{ .x = 0, .y = p.y }, .{ .x = 0, .y = size.y }, &[_]Ui.ColorStop{ .{ .at = 0, .color = 0x3DF2FF40 }, .{ .at = 1, .color = 0x3DF2FF00 } });
    }
    d.path(&points, d.colors().accent, 2, false);
    d.rect(.{}, size, d.colors().dim, 0, 1);
}

fn skeleton(d: Ui.Draw) void {
    for (joints) |j| if (j.parent) |p| d.line(joints[p].at, j.at, d.colors().dim, 3);
    for (&joints, 0..) |*j, i| {
        const g = d.grab(i, j.at, 14);
        if (g.pressed) dragged = .{ .x = j.at.x - g.from.x, .y = j.at.y - g.from.y };
        if (g.held) j.at = .{ .x = g.at.x + dragged.x, .y = g.at.y + dragged.y };
        const lit = d.ease(i, if (g.hovered or g.held) 1 else 0, 0.15);
        d.circle(j.at, 6 + 3 * lit, if (g.held) d.colors().second else d.colors().accent, 0);
        if (lit > 0) {
            d.circle(j.at, 14, d.colors().accent, 1.5);
            _ = d.text(.{ .x = j.at.x + 20, .y = j.at.y - 9 }, j.name, .{});
        }
    }
}

fn shapes(d: Ui.Draw) void {
    d.rect(.{ .x = 10, .y = 20 }, .{ .x = 90, .y = 90 }, d.colors().accent, 16, 0);
    d.rect(.{ .x = 120, .y = 20 }, .{ .x = 90, .y = 90 }, d.colors().second, 16, 4);
    d.circle(.{ .x = 275, .y = 65 }, 45, d.colors().warn, 3);
    var star: [10]Vec2f = undefined;
    for (&star, 0..) |*p, i| {
        const angle = std.math.tau * @as(f32, @floatFromInt(i)) / star.len - std.math.pi / 2.0;
        const out: f32 = if (i % 2 == 0) 50 else 21;
        p.* = .{ .x = 385 + @cos(angle) * out, .y = 68 + @sin(angle) * out };
    }
    d.shape(&star, d.colors().danger);
    var gem: [6]Vec2f = undefined;
    for (&gem, 0..) |*p, i| {
        const angle = std.math.tau * @as(f32, @floatFromInt(i)) / gem.len;
        p.* = .{ .x = 495 + @cos(angle) * 48, .y = 65 + @sin(angle) * 48 };
    }
    d.glow(&gem, d.colors().second, 18);
    d.shade(&gem, .{ .x = 460, .y = 30 }, .{ .x = 530, .y = 100 }, &[_]Ui.ColorStop{ .{ .at = 0, .color = 0x3DF2FFFF }, .{ .at = 0.5, .color = 0xFF3EA5FF }, .{ .at = 1, .color = 0xFFC27AFF } });
}

fn words(d: Ui.Draw) void {
    const long = "Text wraps at spaces to the room it's given, is cut short, or carries on past it.\nA new line starts one.";
    var y: f32 = 0;
    const half: f32 = 260;
    for ([_]Ui.TextAlign{ .left, .center, .right }) |side| {
        const style: Ui.TextStyle = .{ .room = half, .@"align" = side, .fit = .wrap, .size = 15 };
        const size = d.measure(long, style);
        d.rect(.{ .x = 0, .y = y }, .{ .x = half, .y = size.y }, 0xFFFFFF0C, 0, 0);
        _ = d.text(.{ .x = 0, .y = y }, long, style);
        y += size.y + 10;
    }
    _ = d.text(.{ .x = 300, .y = 0 }, long, .{ .room = half, .fit = .cut, .color = d.colors().warn });
    _ = d.text(.{ .x = 300, .y = 56 }, "0x7FF6A1B2C3D4", .{ .font = .code, .color = d.colors().accent });
    _ = d.text(.{ .x = 300, .y = 90 }, "HEADING", .{ .font = .heading, .size = 34, .spacing = 5, .glow = 16, .glowColor = d.colors().accent });
}

/// Made like Wraith's button.
fn pill(d: Ui.Draw, id: u64, at: Vec2f, size: Vec2f, label: []const u8) bool {
    const g = d.grabIn(id, at, size);
    const lit = d.ease(id, if (g.hovered) 1 else 0, 0.15);
    d.rect(at, size, d.colors().accent, size.y / 2, 1 + lit);
    _ = d.text(.{ .x = at.x, .y = at.y + 12 }, label, .{ .font = .heading, .spacing = 2, .room = size.x, .@"align" = .center, .glow = 10 * lit, .glowColor = d.colors().accent });
    return g.released and g.hovered;
}

fn box(at: Vec2f, size: Vec2f) [4]Vec2f {
    return .{ at, .{ .x = at.x + size.x, .y = at.y }, .{ .x = at.x + size.x, .y = at.y + size.y }, .{ .x = at.x, .y = at.y + size.y } };
}
