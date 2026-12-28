//! `Wraith.Graphics` for one plugin.

const std = @import("std");
const wraith = @import("wraith");
const presents = @import("host_gpu").presents;
const host_gpu = @import("host_gpu");
const Answers = @import("../game/Answers.zig");
const Bytes = @import("../files/Bytes.zig");
const Things = @import("../Things.zig");
const Drawn = @import("Drawn.zig");
const Graphics = @import("Graphics.zig");
const Images = @import("Images.zig");
const LivePicture = @import("LivePicture.zig");
const Preview = @import("Preview.zig");
const TextureView = @import("TextureView.zig");
const W = wraith.Wraith;
const Ui = @import("wraith_ui").Wraith.Ui;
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
        const report = presents.dlls.scan(a) catch return .from(&.{});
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

    pub fn replaceTexture(d: *Drawing, handle: u64, image: W.Image) Skry.Promise(Images.Replacing) {
        return Images.replace(d.things(), handle, image);
    }

    pub fn identifyTexture(d: *Drawing, handle: u64) Skry.Promise(Images.Identified) {
        return Images.identify(d.things(), handle);
    }

    pub fn replaceTextures(d: *Drawing, id: W.TextureId, image: W.Image) Skry.Promise(Images.Replacing) {
        return Images.replaceAll(d.things(), id, image);
    }

    pub fn record(d: *Drawing, on: bool) Skry.Owned {
        const s = d.things();
        return .from(s.display.graphics.records_asked.say(s, on) catch return .none);
    }

    pub fn textures(d: *Drawing) skry.ConstSlice(W.SeenTexture) {
        const seen = d.things().display.graphics.textures() orelse return .from(&.{});
        return .from(seen.list(Answers.fresh() catch return .from(&.{})) catch &.{});
    }

    pub fn shaders(d: *Drawing) skry.ConstSlice(W.SeenShader) {
        return switch (d.things().display.graphics.modern() orelse return .from(&.{})) {
            inline else => |x| .from(x.listShaders(Answers.fresh() catch return .from(&.{})) catch &.{}),
        };
    }

    pub fn takeFrame(d: *Drawing, how: W.FrameTaking) Skry.Promise(Drawn.Taken) {
        return Drawn.take(d.things(), how);
    }

    pub fn countUses(d: *Drawing) Skry.Owned {
        const s = d.things();
        return .from(s.display.graphics.counts_asked.say(s, true) catch return .none);
    }

    pub fn flipTextures(d: *Drawing) Skry.Owned {
        const s = d.things();
        return .from(s.display.graphics.flips_asked.say(s, true) catch return .none);
    }

    pub fn markTexture(d: *Drawing, handle: u64, how: W.Mark) Skry.Owned {
        return d.mark(.{ .what = .texture, .handle = handle, .how = how });
    }

    pub fn markShader(d: *Drawing, shader: W.SeenShader, how: W.Mark) Skry.Owned {
        const stage = shader.stage.get() orelse return .none;
        if (stage == .compute and how != .hide) return .none;
        return d.mark(.{ .handle = shader.handle, .how = how });
    }

    fn mark(d: *Drawing, what: host_gpu.Marked) Skry.Owned {
        const g = &d.things().display.graphics;
        if (g.currentApi() == null) return .none;
        return .from(g.marks_asked.say(d.things(), what) catch return .none);
    }

    pub fn shaderCode(d: *Drawing, hash: u64) skry.Opt(Skry.Blob) {
        const code = switch (d.things().display.graphics.modern() orelse return .none) {
            inline else => |x| x.findCode(hash),
        } orelse return .none;
        defer code.drop();
        return .from(Bytes.blobOf(d.things(), code.bytes) catch null);
    }

    pub fn preview(d: *Drawing, handle: u64, side: u32) Ui.Picture {
        return Preview.create(d.things(), .{ .texture = .{ .handle = handle } }, side) catch .none;
    }

    pub fn view(d: *Drawing, handle: u64, part: W.TexturePart) W.TextureView {
        return (if (part.cube) TextureView.createCube(d.things(), handle, part.layer) else TextureView.create(d.things(), .{ .texture = .{ .handle = handle, .layer = part.layer } })) catch .none;
    }

    pub fn isLate(d: *Drawing) bool {
        const g = &d.things().display.graphics;
        g.lock.lock();
        defer g.lock.unlock();
        return g.is_late;
    }

    pub fn calls(d: *Drawing) W.FrameCalls {
        return switch (d.things().display.graphics.modern() orelse return .{}) {
            inline else => |x| .{ .draws = x.uses.last_draws.load(.monotonic), .dispatches = x.uses.last_dispatches.load(.monotonic) },
        };
    }
};
