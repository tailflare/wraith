//! `Wraith.Graphics` for one plugin.

const std = @import("std");
const wraith = @import("wraith");
const gfx = @import("host_gfx");
const Answers = @import("../game/Answers.zig");
const Bytes = @import("../files/Bytes.zig");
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

    pub fn live(d: *Drawing, key: []const u8) W.LivePicture {
        return LivePicture.create(d.things(), key) catch .none;
    }

    pub fn read(d: *Drawing, texture: W.GameTexture) Skry.Promise(Images.Captured) {
        return Images.read(d.things(), texture);
    }

    pub fn textures(d: *Drawing) skry.ConstSlice(W.SeenTexture) {
        const seen = d.things().display.graphics.resources() orelse return .from(&.{});
        return .from(seen.listTextures(Answers.fresh() catch return .from(&.{})) catch &.{});
    }

    pub fn shaders(d: *Drawing) skry.ConstSlice(W.SeenShader) {
        const seen = d.things().display.graphics.resources() orelse return .from(&.{});
        return .from(seen.listShaders(Answers.fresh() catch return .from(&.{})) catch &.{});
    }

    pub fn countUses(d: *Drawing) Skry.Owned {
        const s = d.things();
        return .from(s.display.graphics.counts_asked.say(s, true) catch return .none);
    }

    pub fn markTexture(d: *Drawing, handle: u64, how: W.Mark) Skry.Owned {
        return d.mark(.{ .what = .{ .texture = handle }, .how = how });
    }

    pub fn markShader(d: *Drawing, shader: W.SeenShader, how: W.Mark) Skry.Owned {
        const stage = shader.stage.get() orelse return .none;
        if (stage == .compute and how != .hide) return .none;
        return d.mark(.{ .what = .{ .shader = .{ .handle = shader.handle, .stage = stage } }, .how = how });
    }

    fn mark(d: *Drawing, what: gfx.Resources.Marked) Skry.Owned {
        const g = &d.things().display.graphics;
        switch (g.currentApi() orelse return .none) {
            .d3d9, .d3d11 => {},
            else => return .none,
        }
        return .from(g.marks_asked.say(d.things(), what) catch return .none);
    }

    pub fn saveShaders(d: *Drawing) Skry.Owned {
        const s = d.things();
        return .from(s.display.graphics.saves_asked.say(s, true) catch return .none);
    }

    pub fn shaderCode(d: *Drawing, hash: u64) skry.Opt(Skry.Blob) {
        const seen = d.things().display.graphics.resources() orelse return .none;
        return .from(Bytes.blobOf(d.things(), seen.codeOf(hash) orelse return .none) catch null);
    }

    pub fn calls(d: *Drawing) W.FrameCalls {
        const seen = d.things().display.graphics.resources() orelse return .{};
        return .{ .draws = seen.last_draws.load(.monotonic), .dispatches = seen.last_dispatches.load(.monotonic) };
    }
};
