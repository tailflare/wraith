//! `Wraith.Graphics` for one plugin.

const std = @import("std");
const wraith = @import("wraith");
const gfx = @import("host_gfx");
const Answers = @import("../game/Answers.zig");
const Things = @import("../Things.zig");
const Graphics = @import("Graphics.zig");
const Images = @import("Images.zig");
const LivePicture = @import("LivePicture.zig");
const W = wraith.Wraith;
const Skry = wraith.Skry;
const skry = wraith.skry;

/// A plugin's `Things`, as its `Wraith.Graphics`.
pub const Drawing = opaque {
    fn things(d: *Drawing) *Things {
        return @ptrCast(@alignCast(d));
    }

    pub fn render(d: *Drawing, renderer: W.Renderer) Skry.Owned {
        return .from(Graphics.Drawer.create(d.things(), renderer) catch {
            renderer.drop();
            return .none;
        });
    }

    pub fn frame(d: *Drawing) skry.Opt(W.Frame) {
        return .from(d.things().display.graphics.currentFrame());
    }

    pub fn api(d: *Drawing) skry.Opt(W.GraphicsApi) {
        return .from(d.things().display.graphics.currentApi());
    }

    pub fn replacedDlls(_: *Drawing) skry.ConstSlice(W.GraphicsDll) {
        const a = Answers.fresh() catch return .from(&.{});
        // Freed with the rest of the answer
        const report = gfx.dlls.scan(a) catch return .from(&.{});
        var out: std.ArrayList(W.GraphicsDll) = .empty;
        for (report.dlls) |*one| if (one.replaced()) out.append(a, .{
            .name = .from(one.name),
            .path = .from(one.path),
            .wrapper = .from(if (one.known) |k| k.label() else ""),
        }) catch break;
        return .from(out.items);
    }

    pub fn hint(d: *Drawing, space: W.ColorSpace) Skry.Owned {
        const s = d.things();
        return .from(s.display.graphics.hints.say(s, space) catch return .none);
    }

    pub fn fullscreen(d: *Drawing, how: W.Fullscreen) Skry.Owned {
        const s = d.things();
        return .from(s.display.graphics.fullscreens.say(s, how) catch return .none);
    }

    pub fn chain(d: *Drawing, signal: u64) skry.ConstSlice(u64) {
        const paths = d.things().display.graphics.paths orelse return .from(null);
        return .from(paths.chainOn(signal));
    }

    pub fn capture(d: *Drawing, with_overlay: bool) Skry.Promise(Images.Captured) {
        return Images.capture(d.things(), with_overlay);
    }

    pub fn live(d: *Drawing, key: skry.String) W.LivePicture {
        return LivePicture.create(d.things(), key.slice()) catch .none;
    }

    pub fn read(d: *Drawing, texture: W.GameTexture) Skry.Promise(Images.Captured) {
        return Images.read(d.things(), texture);
    }
};
