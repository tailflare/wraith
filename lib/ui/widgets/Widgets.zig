//! The widgets. ImGui handles input, and `paint` draws each from its rectangle, the theme and its saved state.

const std = @import("std");
const c = @import("lib_imgui").c;
const fonts = @import("../draw/fonts.zig");
const paint = @import("../draw/paint.zig");
const Theme = @import("../draw/Theme.zig");
const Canvas = @import("../draw/Canvas.zig");
const Image = @import("lib_gpu").Image;
const Pictures = @import("../draw/Pictures.zig");
const List = @import("List.zig");
const Typing = @import("Typing.zig");
const imgui_chords = @import("chords.zig");
const Ui = @import("wraith_ui").Wraith.Ui;
const Color = paint.Color;
const Rect = paint.Rect;
const Vec2f = @import("lib_math").Vec2f;
const Shape = paint.Shape;
const Style = paint.Style;

const Widgets = @This();

a: std.mem.Allocator,
theme: Theme,
faces: fonts.Faces,
p: paint.Painter = undefined,

/// `title`'s colours, from `theme`.
title_stops: [4]paint.Stop = undefined,

/// Seconds, and since the last frame.
time: f64 = 0,
step: f32 = 0,
frame: u64 = 0,

/// How solid its windows' backgrounds are.
opacity: f32 = 1,

/// The last of ImGui's frames begun.
count: c_int = -1,

motions: std.hash_map.Auto(c.ImGuiID, Motion) = .empty,
canvases: Canvas.Shared = .{},

/// `scratch`'s.
said: std.heap.ArenaAllocator,

pictures: Pictures = .{},

/// `mascot`'s, once it's drawn.
ghost_image: ?*Image = null,

/// The open `List`'s.
search: List.Search = .{},

typing: Typing = .{},

mixing: @import("color.zig").Mixing = .{},

/// The last value from a `slider`, `number` or `stepper` was typed, not dragged.
typed: bool = false,

/// A tab's been dragged off `tabs`, and the mouse still has it.
torn: bool = false,

/// How far from its middle a slider's handle is held, and where the mouse was then, till it moves. For a number or a stepper, where its last step was.
grip: struct { off: f32 = 0, at: ?f32 = null } = .{},

/// What the mouse rests on that has a tip.
rests: struct { id: u64 = 0, since: f64 = 0, frame: u64 = 0 } = .{},

/// The key already used this frame, as a key only does one thing.
used_chord: c.ImGuiKeyChord = 0,

/// What's being typed in, not one of ImGui's, handles undo and redo itself.
undoes: bool = false,

/// The mouse and keyboard go through what's drawn.
through: bool = false,

/// Picks keys, if whoever it's on has the keyboard to. Its owner's.
chords: ?Chords = null,

/// Where the next key pressed comes from, for whatever wants it by its id.
pub const Chords = struct {
    ctx: *anyopaque,
    toggled: *const fn (ctx: *anyopaque, id: u32) void,

    /// Asked each frame what wants it is seen. It's over if it isn't.
    listens: *const fn (ctx: *anyopaque, id: u32) bool,

    /// The shortcut that was just pressed, as text. Returned once, in `a` or valid for this frame.
    heard: *const fn (ctx: *anyopaque, a: std.mem.Allocator, id: u32) ?[]const u8,

    pub fn toggle(s: Chords, id: u32) void {
        s.toggled(s.ctx, id);
    }

    pub fn isListening(s: Chords, id: u32) bool {
        return s.listens(s.ctx, id);
    }

    pub fn take(s: Chords, w: *Widgets, id: u32) ?[]const u8 {
        return s.heard(s.ctx, w.scratch(), id);
    }
};

/// What a widget keeps between frames, for its motion.
const Motion = struct {
    /// When the mouse last came over it.
    entered: f64 = -100,

    over: bool = false,

    /// How hovered, and how on, it looks, from 0 to 1, animated.
    hover: f32 = 0,
    on: f32 = 0,

    /// The last frame it was in.
    frame: ?u64 = null,
};

/// How many frames a motion outlasts its widget.
const outlasts = 256;

/// What a widget's drawn from.
pub const State = struct {
    clicked: bool = false,
    held: bool = false,
    hover: f32 = 0,
    on: f32 = 0,

    /// Seconds since the mouse came over it, while it is.
    entered: ?f32 = null,
};

/// The visible area around the current window: the whole surface, or the outside window it's in.
pub fn around() paint.Rect {
    const v = c.ImGui_GetWindowViewport();
    return .{ .x = v.*.Pos.x, .y = v.*.Pos.y, .w = v.*.Size.x, .h = v.*.Size.y };
}

/// Use for every ImGui window, as children don't inherit their parent's.
pub fn inputFlags(w: *const Widgets) c.ImGuiWindowFlags {
    return if (w.through) c.ImGuiWindowFlags_NoInputs else 0;
}

/// Ctrl or Shift is held, so a click on a value types it, not drags or picks it.
pub fn typesInstead() bool {
    const io = c.ImGui_GetIO();
    return io.*.KeyCtrl or io.*.KeyShift;
}

/// The background for windows, panels, tabs and table titles. Replaces what's under it so all are equally see-through. Clear windows only.
pub fn ground(w: *const Widgets, r: paint.Rect, color: paint.Color) void {
    if (w.opacity >= 1) return w.p.fill(r, color);
    w.p.replace(r, paint.fade(color, w.opacity));
}

/// The opacity that looks the same as `opacity` when blended in linear light.
pub fn inLinear(opacity: f32) f32 {
    return 1 - std.math.pow(f32, 1 - opacity, 2.2);
}

/// Memory for this frame, reused by the next.
pub fn scratch(w: *Widgets) std.mem.Allocator {
    return w.said.allocator();
}

/// Paints in `list` with the theme.
pub fn painter(w: *const Widgets, list: *c.ImDrawList) paint.Painter {
    return .{ .list = list, .lit = w.theme.glow };
}

/// The shadow under `r`, which floats above everything else.
pub fn shadow(w: *const Widgets, r: paint.Rect) void {
    const as: paint.Painter = .{ .list = w.p.list };
    const color = paint.fade(paint.rgb(0), w.theme.shadow);
    const down = 8;
    as.glow(paint.Shape.rect(.{ .x = r.x, .y = r.y + down, .w = r.w, .h = r.h }).slice(), color, 28);
    // A glow has nothing inside its edges, where it's as dark as half of it
    as.fill(.{ .x = r.x, .y = r.bottom(), .w = r.w, .h = down }, paint.fade(color, 0.5));
}

/// In the current window, which can be one after another in a frame.
pub fn begin(w: *Widgets) void {
    w.p = w.painter(c.ImGui_GetWindowDrawList().?);
    const count = c.ImGui_GetFrameCount();
    if (w.count == count) return;
    w.count = count;
    _ = w.said.reset(.retain_capacity);
    const now = c.ImGui_GetTime();
    w.step = @floatCast(now - w.time);
    w.time = now;
    w.frame += 1;
    w.used_chord = 0;
    w.undoes = false;
    const t = &w.theme.colors;
    w.title_stops = .{ .{ .at = 0.2, .color = t.text }, .{ .at = 0.48, .color = t.accent }, .{ .at = 0.52, .color = t.second }, .{ .at = 0.9, .color = t.third } };
    if (w.frame % outlasts != 0) return;
    var it = w.motions.iterator();
    while (it.next()) |k| if (k.value_ptr.frame.? + outlasts < w.frame) w.motions.removeByPtr(k.key_ptr);
}

pub fn deinit(w: *Widgets) void {
    w.motions.deinit(w.a);
    w.search.text.deinit();
    w.typing.text.deinit();
    w.said.deinit();
    w.canvases.deinit(w.a);
    w.pictures.deinit(w.a);
    if (w.ghost_image) |image| image.release();
}

/// Ready for the mouse and keyboard at `r`.
pub fn item(w: *Widgets, id: [*:0]const u8, r: Rect, on: bool) State {
    c.ImGui_SetCursorScreenPos(.{ .x = r.x, .y = r.y });
    const clicked = c.ImGui_InvisibleButton(id, .{ .x = r.w, .y = r.h }, c.ImGuiButtonFlags_EnableNav);
    const over = c.ImGui_IsItemHovered(0);
    if (over) c.ImGui_SetMouseCursor(c.ImGuiMouseCursor_Hand);
    const slot = w.motions.getOrPut(w.a, c.ImGui_GetItemID()) catch return .{ .clicked = clicked, .hover = if (over) 1 else 0, .on = if (on) 1 else 0 };
    const k = slot.value_ptr;
    if (!slot.found_existing) k.* = .{};
    // Nothing moves as it first shows
    if (k.frame == null) k.on = if (on) 1 else 0;
    k.frame = w.frame;
    if (over and !k.over) k.entered = w.time;
    k.over = over;
    k.hover = w.ease(k.hover, over);
    k.on = w.ease(k.on, on);
    return .{ .clicked = clicked, .held = c.ImGui_IsItemActive(), .hover = k.hover, .on = k.on, .entered = if (over) @floatCast(w.time - k.entered) else null };
}

/// True if any of `keys` was pressed and nothing else used it this frame. While `typing`, text keys don't count, except Escape once text is done with it.
pub fn hears(w: *Widgets, keys: []const Ui.Chord, o: struct { typing: bool = false, escaped: bool = false }) bool {
    for (keys) |key| {
        const chord_ = imgui_chords.of(key);
        if (o.typing and imgui_chords.isTyping(chord_) and !(o.escaped and chord_ == c.ImGuiKey_Escape)) continue;
        if (chord_ == 0 or w.used_chord == chord_ or !c.ImGui_IsKeyChordPressed(chord_)) continue;
        w.used_chord = chord_;
        return true;
    }
    return false;
}

/// A part drawn with `Wraith.Ui.Draw`, until it's closed.
pub fn canvas(w: *Widgets, id: [*:0]const u8, r: Rect, options: Canvas.Options) Canvas {
    return .open(w, id, r, options);
}

/// `of` filling `r`, as much as is inside a convex outline.
pub fn picture(w: *Widgets, p: paint.Painter, of: Pictures.Picture, points: []const Vec2f, r: Rect, color: Color, sharp: bool) void {
    p.picture(points, &(w.pictures.ref(w.a, of, .{ .x = r.w, .y = r.h }) orelse return), r, color, sharp);
}

/// A clickable place, and whether the mouse is on it. Controls in it must come after.
pub fn press(w: *Widgets, id: [*:0]const u8, r: Rect) struct { clicked: bool, over: bool } {
    c.ImGui_SetNextItemAllowOverlap();
    const s = w.item(id, r, false);
    return .{ .clicked = s.clicked, .over = s.entered != null };
}

/// From 0 to 1, slow at either end.
pub fn smooth(t: f32) f32 {
    return t * t * (3 - 2 * t);
}

/// Over 180 ms.
pub fn ease(w: *const Widgets, from: f32, up: bool) f32 {
    const by = w.step / 0.18;
    return std.math.clamp(if (up) from + by else from - by, 0, 1);
}

/// One of `fonts/`'s, `size` big in the middle of `r`.
pub fn icon(w: *const Widgets, r: Rect, size: f32, color: Color, of: u21) void {
    w.p.icon(&w.faces, r, size, color, of);
}

// Text

/// `style` with the keys and icons in its text drawn, as `marks` has them.
pub fn marked(w: *const Widgets, style: Style) Style {
    var out = style;
    out.marks = &w.faces;
    return out;
}

pub fn body(w: *const Widgets, size: f32) Style {
    return .{ .face = w.faces.text, .size = size, .color = w.theme.colors.text };
}

pub fn strong(w: *const Widgets, size: f32) Style {
    return .{ .face = w.faces.strong, .size = size, .color = w.theme.colors.text };
}

pub fn mono(w: *const Widgets, size: f32) Style {
    return .{ .face = w.faces.mono, .size = size, .color = w.theme.colors.text };
}

pub fn display(w: *const Widgets, size: f32, spacing: f32) Style {
    return .{ .face = w.faces.display, .size = size, .spacing = spacing, .color = w.theme.colors.text };
}

pub fn heavy(w: *const Widgets, size: f32, spacing: f32) Style {
    return .{ .face = w.faces.heavy, .size = size, .spacing = spacing, .color = w.theme.colors.text };
}

pub fn heading(w: *const Widgets, size: f32) Style {
    var s = w.display(size, 4);
    s.glow = .{ .color = w.theme.colors.second, .radius = 14 };
    return s;
}

/// Like `title`, but for something there's only one of.
pub fn bigTitle(w: *const Widgets) Style {
    var s = w.heavy(56, 2);
    s.glow = .{ .color = fade(w.theme.colors.second, 0.8), .radius = 24 };
    return s;
}

/// What a page is.
pub fn title(w: *const Widgets) Style {
    var s = w.heavy(34, 4);
    s.stops = &w.title_stops;
    s.glow = .{ .color = fade(w.theme.colors.second, 0.65), .radius = 12 };
    return s;
}

const fade = paint.fade;

/// The height of controls in a panel, like a button or a slider.
pub const control_h = 36;

// Each in its own file

pub const labelStyle = @import("label.zig").labelStyle;
pub const labelWidth = @import("label.zig").labelWidth;
pub const labelRoom = @import("label.zig").labelRoom;
pub const labelled = @import("label.zig").labelled;

pub const Kind = @import("button.zig").Kind;
pub const button = @import("button.zig").button;
pub const buttonWidth = @import("button.zig").buttonWidth;
pub const button_h = @import("button.zig").button_h;
pub const big_button_h = @import("button.zig").big_button_h;
pub const busy = @import("button.zig").busy;

pub const filter_h = @import("filter.zig").filter_h;
pub const filter = @import("filter.zig").filter;
pub const filterWidth = @import("filter.zig").filterWidth;

pub const switch_w = @import("toggle.zig").switch_w;
pub const switch_h = @import("toggle.zig").switch_h;
pub const toggle = @import("toggle.zig").toggle;
pub const switched = @import("toggle.zig").switched;
pub const Ticked = @import("tick.zig").Ticked;
pub const tick_w = @import("tick.zig").tick_w;
pub const tick = @import("tick.zig").tick;
pub const paintTick = @import("tick.zig").paintTick;

pub const slider_w = @import("numbers.zig").slider_w;
pub const number_w = @import("numbers.zig").number_w;
pub const named_number_w = @import("numbers.zig").named_number_w;
pub const slider = @import("numbers.zig").slider;
pub const track = @import("numbers.zig").track;
pub const Number = @import("numbers.zig").Number;
pub const number = @import("numbers.zig").number;
pub const stepper_w = @import("numbers.zig").stepper_w;
pub const stepper = @import("numbers.zig").stepper;

pub const colored_w = @import("color.zig").colored_w;
pub const hdr_w = @import("color.zig").hdr_w;
pub const colored = @import("color.zig").colored;

pub const typeOver = Typing.typeOver;
pub const isTyping = Typing.isTyping;
pub const typingBox = Typing.typingBox;

pub const chord_w = @import("chord.zig").chord_w;
pub const chord = @import("chord.zig").chord;
pub const takeKey = @import("chord.zig").takeKey;
pub const takesKey = @import("chord.zig").takesKey;

pub const Text = @import("field.zig").Text;
pub const field_w = @import("field.zig").field_w;
pub const least_field_w = @import("field.zig").least_field_w;
pub const field = @import("field.zig").field;
pub const entry = @import("field.zig").entry;
pub const line = @import("field.zig").line;
pub const entered = @import("field.zig").entered;

pub const mascot = @import("mascot.zig").mascot;

pub const ghostAt = @import("ghost.zig").ghostAt;
pub const ghost = @import("ghost.zig").ghost;

pub const Scrolled = @import("scroll.zig").Scrolled;
pub const scroll = @import("scroll.zig").scroll;
pub const scrollAs = @import("scroll.zig").scrollAs;
pub const scroll_w = @import("scroll.zig").bar;
pub const scrollbar = @import("scroll.zig").scrollbar;

pub const Area = @import("area.zig").Area;
pub const area = @import("area.zig").area;

pub const section_h = @import("section.zig").section_h;
pub const fold_inset = @import("section.zig").fold_inset;
pub const section = @import("section.zig").section;
pub const fold = @import("section.zig").fold;
pub const quiet = @import("section.zig").quiet;

pub const dropdown = @import("dropdown.zig").dropdown;

pub const divider = @import("divider.zig").divider;
pub const divider_h = @import("divider.zig").divider_h;

pub const choice = @import("choice.zig").choice;
pub const choice_w = @import("choice.zig").choice_w;
pub const Choice = @import("choice.zig").Choice;
pub const isChoosing = @import("choice.zig").isChoosing;

pub const sheet = @import("sheet.zig").sheet;
pub const dialog = @import("sheet.zig").dialog;
pub const popup = @import("sheet.zig").popup;
pub const under = @import("sheet.zig").under;
pub const Modal = @import("sheet.zig").Modal;
pub const modal = @import("sheet.zig").modal;
pub const tip = @import("sheet.zig").tip;
pub const tipWith = @import("sheet.zig").tipWith;
pub const rested = @import("sheet.zig").rested;

pub const Badge = @import("nav.zig").Badge;
pub const nav = @import("nav.zig").nav;

pub const header_h = @import("header.zig").header_h;
pub const menuName = @import("header.zig").menuName;
pub const menuNameWidth = @import("header.zig").menuNameWidth;
pub const headerButton = @import("header.zig").headerButton;
pub const headerTabs = @import("header.zig").headerTabs;
pub const headerTabsWidth = @import("header.zig").headerTabsWidth;

pub const tab = @import("tab.zig").tab;
pub const tabs = @import("tab.zig").tabs;
pub const tabsWidth = @import("tab.zig").tabsWidth;

pub const progress = @import("tag.zig").progress;
pub const progress_h = @import("tag.zig").progress_h;
pub const pill = @import("tag.zig").pill;
pub const tagStyle = @import("tag.zig").tagStyle;
pub const tagSize = @import("tag.zig").tagSize;
pub const tag = @import("tag.zig").tag;

pub const panel = @import("box.zig").panel;
pub const card = @import("box.zig").card;
pub const neon = @import("box.zig").neon;
