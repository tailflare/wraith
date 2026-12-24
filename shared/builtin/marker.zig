//! How an entity's marked in the game.

const Ui = @import("wraith_ui").Wraith.Ui;
const W = @import("wraith").Wraith;

/// Its box, or a point where it is if it has none, with its name above.
pub fn mark(d: Ui.Draw, world: W.WorldDraw, scene: W.Scene, view: W.SceneView, entity: W.EntityId, color: u32, thickness: f32) void {
    const above = if (scene.components(W.Bounds).read(view, entity)) |box| above: {
        world.box(box.min, box.max, color, thickness);
        var top = box.min.lerp(box.max, 0.5);
        top.y = box.max.y;
        break :above top;
    } else if (scene.components(W.Transform).read(view, entity)) |at| above: {
        world.point(at.position, 4, color);
        break :above at.position;
    } else return;
    const to = world.project(above) orelse return;
    const name = scene.components(W.Name).read(view, entity) orelse return;
    const style: Ui.TextStyle = .{ .color = color, .glow = 4, .glowColor = 0x000000FF };
    const size = d.measure(name.text.slice(), style);
    _ = d.text(.{ .x = to.x - size.x / 2, .y = to.y - size.y - 6 }, name.text.slice(), style);
}
