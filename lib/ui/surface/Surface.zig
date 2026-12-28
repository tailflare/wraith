//! A UI without a window, thread or device. Each frame, on one thread: send input, `begin`, widgets, `end`, then `draw` gives triangles.

const std = @import("std");
const imgui = @import("lib_imgui");
const math = @import("lib_math");
const gpu = @import("lib_gpu");
const drawing = gpu.drawing;
const fonts = @import("../draw/fonts.zig");
const paint = @import("../draw/paint.zig");
const Glitch = @import("../draw/Glitch.zig");
const Theme = @import("../draw/Theme.zig");
const Widgets = @import("../widgets/Widgets.zig");

const c = imgui.c;
const log = std.log.scoped(.ui);

const Surface = @This();

pub const Options = struct {
    /// Outlives it.
    system: *const fonts.System,

    theme: Theme,

    /// Null uses Windows' clipboard, through ImGui.
    clipboard: ?Clipboard = null,
};

/// What text's copied to and pasted from. Called in its frames.
pub const Clipboard = struct {
    ctx: *anyopaque,

    /// Null if it's empty. Valid until the next call.
    get: *const fn (ctx: *anyopaque) ?[]const u8,

    set: *const fn (ctx: *anyopaque, text: []const u8) void,
};

/// The text caret for an IME, in pixels from the top left of its viewport.
pub const Caret = struct { viewport: c.ImGuiID, at: math.Vec2f, height: f32 };

pub const Button = enum(u3) { left, right, middle, x1, x2 };

pub const Mods = struct { ctrl: bool = false, shift: bool = false, alt: bool = false, super: bool = false };

a: std.mem.Allocator,
context: *c.ImGuiContext,
io: *c.ImGuiIO,
ui: Widgets,
clipboard: ?Clipboard,

/// What was last pasted, as ImGui's given it.
pasted: std.ArrayList(u8) = .empty,

/// Pixels for each one its widgets are laid out in.
scale: f32 = 1,

width: u32 = 0,
height: u32 = 0,

/// The area for widgets: everything except the window's own banner.
room: paint.Rect = .{ .x = 0, .y = 0, .w = 0, .h = 0 },

/// The target's encoding, and its SDR white in nits for HDR.
output: drawing.Output = .srgb,
white: f32 = 80,

/// While text's being typed into.
caret: ?Caret = null,

/// The viewport with the text box that has the keyboard.
typing: ?c.ImGuiID = null,

/// What's being typed in handles undo and redo itself, and its ID if it's one of ImGui's.
undoes: bool = false,
box: c.ImGuiID = 0,

// What to draw. Reused
lists: std.ArrayList(drawing.List) = .empty,
commands: std.ArrayList(drawing.Command) = .empty,

pub fn init(a: std.mem.Allocator, options: Options) !Surface {
    imgui.setAssertHandler(asserted);
    const before = c.ImGui_GetCurrentContext();
    defer c.ImGui_SetCurrentContext(before);
    const context = c.ImGui_CreateContext(null) orelse return error.OutOfMemory;
    c.ImGui_SetCurrentContext(context);
    const io = c.ImGui_GetIO();
    io.*.IniFilename = null;
    io.*.ConfigFlags |= c.ImGuiConfigFlags_NavEnableKeyboard;
    io.*.BackendFlags |= c.ImGuiBackendFlags_RendererHasTextures | c.ImGuiBackendFlags_RendererHasVtxOffset | c.ImGuiBackendFlags_HasMouseCursors;
    const platform = c.ImGui_GetPlatformIO();
    platform.*.Platform_SetImeDataFn = onCaret;
    if (options.clipboard != null) {
        platform.*.Platform_GetClipboardTextFn = onPaste;
        platform.*.Platform_SetClipboardTextFn = onCopy;
    }
    return .{ .a = a, .clipboard = options.clipboard, .context = context, .io = io, .ui = .{ .a = a, .said = .init(a), .theme = options.theme, .faces = .add(options.system) } };
}

/// After `release`, if it's been drawn.
pub fn deinit(s: *Surface) void {
    s.ui.deinit();
    s.pasted.deinit(s.a);
    s.lists.deinit(s.a);
    s.commands.deinit(s.a);
    c.ImGui_DestroyContext(s.context);
    s.* = undefined;
}

fn asserted(expr: [*:0]const u8, file: [*:0]const u8, line: c_int) void {
    log.err("ImGui: {s}, at {s}:{d}", .{ expr, std.fs.path.basename(std.mem.span(file)), line });
}

fn onPaste(_: ?*c.ImGuiContext) callconv(.c) ?[*:0]const u8 {
    const s: *Surface = @ptrCast(@alignCast(c.ImGui_GetIO().*.UserData orelse return null));
    const on = s.clipboard.?;
    const text = on.get(on.ctx) orelse return null;
    s.pasted.clearRetainingCapacity();
    s.pasted.ensureTotalCapacity(s.a, text.len + 1) catch return null;
    s.pasted.appendSliceAssumeCapacity(text);
    s.pasted.appendAssumeCapacity(0);
    return s.pasted.items[0..text.len :0];
}

fn onCopy(_: ?*c.ImGuiContext, text: ?[*:0]const u8) callconv(.c) void {
    const s: *Surface = @ptrCast(@alignCast(c.ImGui_GetIO().*.UserData orelse return));
    const on = s.clipboard.?;
    on.set(on.ctx, std.mem.span(text orelse return));
}

fn onCaret(_: ?*c.ImGuiContext, viewport: ?*c.ImGuiViewport, data: ?*c.ImGuiPlatformImeData) callconv(.c) void {
    const s: *Surface = @ptrCast(@alignCast(c.ImGui_GetIO().*.UserData orelse return));
    const d = data.?;
    const v: *c.ImGuiViewport = viewport orelse c.ImGui_GetMainViewport();
    s.typing = if (d.WantTextInput) v.ID else null;
    s.caret = if (d.WantVisible) .{ .viewport = v.ID, .at = .{ .x = (d.InputPos.x - v.Pos.x) * s.scale, .y = (d.InputPos.y - v.Pos.y) * s.scale }, .height = d.InputLineHeight * s.scale } else null;
}

// The last one sent

/// Where the mouse is, in pixels, or null once it's left.
pub fn mouse(s: *Surface, at: ?math.Vec2f) void {
    const none = -std.math.floatMax(f32);
    if (at) |p| c.ImGuiIO_AddMousePosEvent(s.io, p.x / s.scale, p.y / s.scale) else c.ImGuiIO_AddMousePosEvent(s.io, none, none);
}

pub fn button(s: *Surface, b: Button, down: bool) void {
    c.ImGuiIO_AddMouseButtonEvent(s.io, @backingInt(b), down);
}

/// Notches, right and up.
pub fn wheel(s: *Surface, x: f32, y: f32) void {
    c.ImGuiIO_AddMouseWheelEvent(s.io, -x, y);
}

/// One of ImGui's keys.
pub fn key(s: *Surface, k: c.ImGuiKey, down: bool) void {
    c.ImGuiIO_AddKeyEvent(s.io, k, down);
}

/// Call before each key, as modifiers may have been pressed elsewhere.
pub fn mods(s: *Surface, m: Mods) void {
    s.key(c.ImGuiMod_Ctrl, m.ctrl);
    s.key(c.ImGuiMod_Shift, m.shift);
    s.key(c.ImGuiMod_Alt, m.alt);
    s.key(c.ImGuiMod_Super, m.super);
}

pub fn char(s: *Surface, letter: u21) void {
    c.ImGuiIO_AddInputCharacter(s.io, letter);
}

/// Half of one at a time, as Windows sends them.
pub fn charUtf16(s: *Surface, unit: u16) void {
    c.ImGuiIO_AddInputCharacterUTF16(s.io, unit);
}

/// Losing it lets every key go.
pub fn focus(s: *Surface, on: bool) void {
    c.ImGuiIO_AddFocusEvent(s.io, on);
}

// Its frames

/// Starts a frame of `width` by `height` pixels, `seconds` after the last. Makes its context current on this thread until another surface's `begin`.
pub fn begin(s: *Surface, width: u32, height: u32, scale: f32, seconds: f32) void {
    c.ImGui_SetCurrentContext(s.context);
    s.width = width;
    s.height = height;
    s.scale = scale;
    s.io.UserData = s;
    s.io.DisplaySize = .{ .x = @as(f32, @floatFromInt(width)) / scale, .y = @as(f32, @floatFromInt(height)) / scale };
    s.room = .{ .x = 0, .y = 0, .w = s.io.DisplaySize.x, .h = s.io.DisplaySize.y };
    s.io.DisplayFramebufferScale = .{ .x = scale, .y = scale };
    s.io.DeltaTime = std.math.clamp(seconds, 0.0001, 0.25);
    c.ImGui_NewFrame();
}

/// Applies `g` to all that's been painted this frame, in each of its windows. Call just before `end`.
pub fn glitch(s: *Surface, g: *const Glitch) void {
    if (g.at >= 1 and g.alpha >= 1) return;
    const Each = struct {
        s: *Surface,
        g: *const Glitch,

        fn apply(ctx: ?*anyopaque, list: ?*c.ImDrawList, in: ?*const c.ImGuiViewport, covers: bool) callconv(.c) void {
            const e: *const @This() = @ptrCast(@alignCast(ctx.?));
            const r: paint.Rect = .{ .x = in.?.Pos.x, .y = in.?.Pos.y, .w = in.?.Size.x, .h = in.?.Size.y };
            e.g.apply(e.s.ui.painter(list.?), .{ .vertex = 0, .index = 0 }, r, if (covers) &e.s.ui.theme.colors else null);
        }
    };
    var each: Each = .{ .s = s, .g = g };
    c.wraith_every_list(Each.apply, &each);
}

pub fn end(s: *Surface) void {
    s.ui.canvases.settle();
    c.ImGui_Render();
    s.undoes = c.wraith_box_undoes(&s.box) or s.ui.undoes;
}

/// What the mouse shows over it, one of ImGui's cursors.
pub fn cursor(s: *Surface) c.ImGuiMouseCursor {
    c.ImGui_SetCurrentContext(s.context);
    return c.ImGui_GetMouseCursor();
}

/// Draws the last frame over `target`. Always use the same drawer until `release`.
pub fn draw(s: *Surface, drawer: anytype, target: anytype) !void {
    c.ImGui_SetCurrentContext(s.context);
    for (imgui.items(c.ImGui_GetPlatformIO().*.Textures)) |t| try upload(drawer, t.?);
    try s.ui.pictures.upload(s.a, drawer);
    var f = try s.frameOf(c.ImGui_GetDrawData(), null);
    f.width = s.width;
    f.height = s.height;
    f.output = s.output;
    f.white = s.white;
    try drawer.draw(target, f);
}

/// Maps the textures `draw` made to another drawer's.
pub const Names = std.hash_map.Auto(drawing.Texture, drawing.Texture);

/// Every texture `draw`'s drawer has, for another to have too: `each(ctx, texture, levels)`.
pub fn textures(s: *Surface, ctx: anytype, each: anytype) !void {
    c.ImGui_SetCurrentContext(s.context);
    for (imgui.items(c.ImGui_GetPlatformIO().*.Textures)) |t| {
        if (t.*.TexID != 0) try each(ctx, t.*.TexID, &levelsOf(t.?));
    }
    var it = s.ui.pictures.all.iterator();
    while (it.next()) |e| if (e.value_ptr.texture != 0) switch (e.value_ptr.what) {
        .image => |p| try each(ctx, e.value_ptr.texture, p.levels),
        .shown, .cube => {},
    };
}

/// Frees its textures before `drawer` goes. They're remade if it's drawn again.
pub fn release(s: *Surface, drawer: anytype) void {
    c.ImGui_SetCurrentContext(s.context);
    for (imgui.items(c.ImGui_GetPlatformIO().*.Textures)) |t| forget(drawer, t.?);
    s.ui.pictures.forget(s.a, drawer);
}

fn upload(drawer: anytype, t: *c.ImTextureData) !void {
    switch (t.Status) {
        c.ImTextureStatus_WantCreate => {
            const made = try drawer.create(&levelsOf(t));
            c.ImTextureData_SetTexID(t, made);
        },
        c.ImTextureStatus_WantUpdates => for (imgui.items(t.Updates)) |r| {
            try drawer.update(t.TexID, .{ .x = r.x, .y = r.y, .width = r.w, .height = r.h }, @ptrCast(c.ImTextureData_GetPixelsAt(t, r.x, r.y).?), @intCast(c.ImTextureData_GetPitch(t)));
        },
        // Once no frame's still drawn with it
        c.ImTextureStatus_WantDestroy => return if (t.UnusedFrames > 0) forget(drawer, t),
        else => return,
    }
    c.ImTextureData_SetStatus(t, c.ImTextureStatus_OK);
}

fn levelsOf(t: *c.ImTextureData) [1]drawing.Pixels {
    return .{.{ .width = @intCast(t.Width), .height = @intCast(t.Height), .data = @ptrCast(c.ImTextureData_GetPixels(t).?) }};
}

fn forget(drawer: anytype, t: *c.ImTextureData) void {
    drawer.destroy(t.TexID);
    c.ImTextureData_SetTexID(t, 0);
    c.ImTextureData_SetStatus(t, c.ImTextureStatus_Destroyed);
}

comptime {
    for ([_][2][]const u8{ .{ "pos", "pos" }, .{ "uv", "uv" }, .{ "col", "color" } }) |f| std.debug.assert(@offsetOf(c.ImDrawVert, f[0]) == @offsetOf(drawing.Vertex, f[1]));
    std.debug.assert(@sizeOf(c.ImDrawVert) == @sizeOf(drawing.Vertex) and @sizeOf(c.ImDrawIdx) == @sizeOf(drawing.Index));
}

/// One viewport's frame after `draw`, with textures mapped by `names` if it's for another drawer. Valid until the next one. The caller may change its size.
pub fn frameOf(s: *Surface, data: *c.ImDrawData, names: ?*const Names) !drawing.Frame {
    s.lists.clearRetainingCapacity();
    s.commands.clearRetainingCapacity();
    const lists = imgui.items(data.CmdLists);
    var count: usize = 0;
    for (lists) |l| count += imgui.items(l.*.CmdBuffer).len;
    try s.lists.ensureTotalCapacity(s.a, lists.len);
    try s.commands.ensureTotalCapacity(s.a, count);
    for (lists) |l| {
        const from = s.commands.items.len;
        var erase = false;
        var sharp = false;
        for (imgui.items(l.*.CmdBuffer)) |cmd| {
            if (cmd.UserCallback) |func| {
                erase = func == &paint.erasing;
                sharp = func == &paint.sharpening;
            }
            if (cmd.UserCallback != null or cmd.ElemCount == 0) continue;
            const texture = if (cmd.TexRef._TexData) |t| t.*.TexID else s.ui.pictures.textureOf(cmd.TexRef._TexID);
            s.commands.appendAssumeCapacity(.{
                .clip = .{ cmd.ClipRect.x, cmd.ClipRect.y, cmd.ClipRect.z, cmd.ClipRect.w },
                .texture = if (names) |n| n.get(texture) orelse 0 else texture,
                .first = cmd.IdxOffset,
                .count = cmd.ElemCount,
                .vertex = cmd.VtxOffset,
                .erase = erase,
                .sharp = sharp,
            });
        }
        s.lists.appendAssumeCapacity(.{ .vertices = @ptrCast(imgui.items(l.*.VtxBuffer)), .indices = @ptrCast(imgui.items(l.*.IdxBuffer)), .commands = s.commands.items[from..] });
    }
    return .{
        .lists = s.lists.items,
        .origin = .{ data.DisplayPos.x, data.DisplayPos.y },
        .scale = s.scale,
        .width = @intFromFloat(@round(data.DisplaySize.x * s.scale)),
        .height = @intFromFloat(@round(data.DisplaySize.y * s.scale)),
    };
}

// Tests

const testing = std.testing;

/// Every colour white.
pub const test_options: Options = .{
    .system = &.{},
    .theme = .{ .name = "", .shade = .dark, .code = std.mem.zeroes(Theme.Code), .log = std.mem.zeroes(Theme.Log), .neon = @splat("accent"), .glow = 1, .shadow = 1, .cuts = .{ .card = 1, .panel = 1, .dialog = 1 }, .colors = white: {
        var all: Theme.Colors = undefined;
        for (@typeInfo(Theme.Colors).@"struct".field_names) |name| @field(all, name) = 0xFFFFFFFF;
        break :white all;
    } },
};

test "text's copied to and pasted from what it's given" {
    const Board = struct {
        text: std.ArrayList(u8) = .empty,

        fn get(ctx: *anyopaque) ?[]const u8 {
            const b: *@This() = @ptrCast(@alignCast(ctx));
            return if (b.text.items.len > 0) b.text.items else null;
        }

        fn set(ctx: *anyopaque, text: []const u8) void {
            const b: *@This() = @ptrCast(@alignCast(ctx));
            b.text.clearRetainingCapacity();
            b.text.appendSlice(testing.allocator, text) catch {};
        }
    };
    var board: Board = .{};
    defer board.text.deinit(testing.allocator);
    var options = test_options;
    options.clipboard = .{ .ctx = &board, .get = Board.get, .set = Board.set };
    var s: Surface = try .init(testing.allocator, options);
    defer s.deinit();
    s.begin(64, 64, 1, 1.0 / 60.0);
    defer s.end();
    try testing.expectEqual(null, c.ImGui_GetClipboardText());
    c.ImGui_SetClipboardText("one");
    try testing.expectEqualStrings("one", board.text.items);
    try testing.expectEqualStrings("one", std.mem.span(c.ImGui_GetClipboardText().?));
}

fn testFrame(s: *Surface, width: u32, height: u32, scale: f32) void {
    s.begin(width, height, scale, 1.0 / 60.0);
    defer s.end();
    s.ui.p = s.ui.painter(c.ImGui_GetForegroundDrawList().?);
    _ = s.ui.p.text(s.ui.body(16), 4, 4, "Wraith");
}

test "drawn the same on another device, sharper at twice the scale, beside another on its thread" {
    const D3d = gpu.d3d11.drawing;
    var s: Surface = try .init(testing.allocator, test_options);
    defer s.deinit();
    var other: Surface = try .init(testing.allocator, test_options);
    defer other.deinit();
    var seen: [3][]u8 = @splat(&.{});
    defer for (seen) |p| testing.allocator.free(p);
    for (&seen, [_]f32{ 1, 1, 2 }) |*out, scale| {
        const device: D3d.On = try .create();
        defer device.release();
        var drawer: D3d.Drawer = try .init(device);
        defer drawer.deinit();
        const size: u32 = @intFromFloat(64 * scale);
        var picture: D3d.Picture = try .init(device, size, size / 2);
        defer picture.deinit();
        defer s.release(&drawer);
        testFrame(&s, size, size / 2, scale);
        testFrame(&other, 10, 10, 1);
        drawer.clear(picture.target, .{ 0, 0, 0, 1 });
        try s.draw(&drawer, picture.target);
        out.* = try picture.read(testing.allocator);
    }
    var lit: [3]u64 = @splat(0);
    for (seen, &lit) |p, *sum| for (0..p.len / 4) |i| {
        sum.* += p[i * 4];
    };
    try testing.expect(lit[0] > 1000);
    try testing.expectEqualSlices(u8, seen[0], seen[1]);
    // Four times the pixels
    const ratio = @as(f64, @floatFromInt(lit[2])) / @as(f64, @floatFromInt(lit[0]));
    try testing.expect(ratio > 3 and ratio < 5);
}
