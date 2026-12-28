//! A UI library on Dear ImGui, for the game overlay and our programs: drawing, themes, fonts, icons, widgets, a `Surface` to put them on and a `Window` to show it.

/// What plugins and programs describe a panel and draw on a `Canvas` with, from `skry`.
pub const Ui = @import("wraith_ui").Wraith.Ui;

/// Text for these functions.
pub const String = @import("wraith_ui").skry.String;

pub const paint = @import("draw/paint.zig");
pub const fonts = @import("draw/fonts.zig");
pub const icons = @import("draw/icons.zig");
pub const brands = @import("draw/brands.zig");
pub const prompts = @import("draw/prompts.zig");
pub const icon = @import("draw/icon.zig");
pub const Glitch = @import("draw/Glitch.zig");
pub const motion = @import("draw/motion.zig");
pub const Theme = @import("draw/Theme.zig");
pub const Widgets = @import("widgets/Widgets.zig");
pub const Dialog = @import("widgets/Dialog.zig");
pub const Following = @import("widgets/Following.zig");
pub const List = @import("widgets/List.zig");
pub const Lines = @import("widgets/Lines.zig");
pub const Menu = @import("widgets/Menu.zig");
pub const Table = @import("widgets/Table.zig");
pub const Tools = @import("widgets/Tools.zig");
pub const Values = @import("widgets/Values.zig");
pub const CodeEditor = @import("code/CodeEditor.zig");
pub const Canvas = @import("draw/Canvas.zig");
pub const Panel = @import("panel/Panel.zig");
pub const Editor = @import("panel/Editor.zig");

/// `Wraith.Ui`'s key as ImGui's, for `Surface.key`.
pub const keyOf = @import("widgets/chords.zig").keyOf;

pub const parts = @import("lib_view").parts;
pub const handlers = @import("lib_view").handlers;
pub const strip = @import("overlay/strip.zig");
pub const Windows = @import("overlay/Windows.zig");
pub const Peek = @import("overlay/Peek.zig");
pub const Toasts = @import("overlay/Toasts.zig");
pub const Bar = @import("overlay/Bar.zig");
pub const DevBar = @import("overlay/DevBar.zig");
pub const Dock = @import("dock/Dock.zig");
pub const Surface = @import("surface/Surface.zig");
pub const Shown = @import("surface/Shown.zig");
pub const Window = @import("surface/Window.zig");
pub const PopupMenu = @import("surface/PopupMenu.zig");
pub const ToastWindow = @import("surface/ToastWindow.zig");
pub const PanelWindow = @import("surface/PanelWindow.zig");
pub const frame = @import("surface/frame.zig");
pub const shoot = @import("surface/shoot.zig").shoot;
pub const Shot = @import("surface/shoot.zig").Options;

test {
    _ = paint;
    _ = fonts;
    _ = icons;
    _ = brands;
    _ = prompts;
    _ = icon;
    _ = Glitch;
    _ = Theme;
    _ = Widgets;
    _ = Lines;
    _ = Menu;
    _ = List;
    _ = Table;
    _ = Tools;
    _ = Values;
    _ = CodeEditor;
    _ = Canvas;
    _ = @import("draw/Pictures.zig");
    _ = @import("draw/marks.zig");
    _ = Panel;
    _ = Editor;
    _ = @import("panel/Tree.zig");
    _ = @import("widgets/chords.zig");
    _ = @import("draw/caps.zig");
    _ = @import("widgets/mascot.zig");
    _ = @import("widgets/numbers.zig");
    _ = @import("panel/lines.zig");
    _ = @import("panel/tables.zig");
    _ = @import("panel/markdown.zig");
    _ = @import("panel/tests.zig");
    _ = Windows;
    _ = Peek;
    _ = Toasts;
    _ = Bar;
    _ = DevBar;
    _ = Dock;
    _ = Surface;
    _ = @import("surface/messages.zig");
    _ = Window;
    _ = PopupMenu;
    _ = ToastWindow;
    _ = PanelWindow;
}
