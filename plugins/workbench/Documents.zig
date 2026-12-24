//! The open documents: project files, memory, code, types and game assets.

const std = @import("std");
const handlers = @import("lib_view").handlers;
const Editor = @import("panels/files/Editor.zig");
const Hex = @import("panels/hex/Hex.zig");
const Disassembly = @import("panels/disassembly/Disassembly.zig");
const Opened = @import("panels/assets/Opened.zig");
const Picture = @import("panels/rendering/Picture.zig");
const Program = @import("panels/rendering/Program.zig");
const Typed = @import("panels/declarations/Typed.zig");
const Shared = @import("Shared.zig");
const Views = @import("Views.zig").Views;
const Ui = @import("wraith_ui").Wraith.Ui;

const Documents = @This();

files: Editor,
hex: Views(Hex),
disassembly: Views(Disassembly),
typed: Views(Typed),
assets: Views(Opened),
textures: Views(Picture),
shaders: Views(Program),

pub fn open(d: *Documents, shared: *Shared) void {
    inline for (@typeInfo(Documents).@"struct".field_names) |name| @field(d, name).open(shared);
}

pub fn close(d: *Documents) void {
    inline for (@typeInfo(Documents).@"struct".field_names) |name| @field(d, name).close();
}

/// Each frame.
pub fn follow(d: *Documents) void {
    inline for (@typeInfo(Documents).@"struct".field_names) |name| @field(d, name).follow();
}

/// To the last view of its kind, or a new one where the game starts.
pub fn goTo(d: *Documents, shared: *Shared, in: Shared.Go.In, new: bool) void {
    if (!new) switch (in) {
        inline else => |one| if (@field(d, @tagName(one)).last()) |view| {
            shared.raise = &view.view.page;
            return;
        },
    };
    shared.go = .{ .in = in, .address = if (in == .hex) shared.api.memory().main().base else entry(shared), .new = true };
}

/// Shown when nothing is open, with commands to open a view or project file. `a` lasts until the next build.
pub fn none(shared: *Shared, a: std.mem.Allocator, ui: Ui.View) !void {
    const in = middle(ui, "Nothing open. Open a file from Project or a type from Declarations.").with(.{ .key = .from("new"), .spacing = 6 }).flow();
    in.with(.{ .size = .small, .icon = .from("binary") }).button("Hex view", .init(shared, newHex));
    in.with(.{ .size = .small, .icon = .from("cpu") }).button("Disassembly", .init(shared, newCode));
    in.with(.{ .size = .small, .icon = .from("plus") }).button("New file", .init(shared, newFile));

    // Their keys are the View menu's
    ui.command("Hex view", &.{}, .init(shared, newHex));
    ui.command("Disassembly", &.{}, .init(shared, newCode));
    ui.line();
    ui.command("New file...", &.{}, .init(shared, newFile));
    ui.line();
    for (shared.api.project().list("", "")) |path| if (!Shared.isWraiths(path.slice())) {
        const copy = try a.dupe(u8, path.slice());
        ui.command(copy, &.{}, try handlers.press(a, openFile, .{ shared, copy }));
    };
}

/// What to show when nothing is open, with the contents of this under it.
pub fn middle(ui: Ui.View, says: []const u8) Ui.View {
    const row = ui.with(.{ .padding = 20 }).row();
    row.with(.{ .key = .from("left"), .grow = 1 }).text("");
    const in = row.with(.{ .width = 420, .spacing = 12 }).column();
    in.with(.{ .tone = .soft }).text(says);
    row.with(.{ .key = .from("right"), .grow = 1 }).text("");
    return in;
}

fn newHex(shared: *Shared) void {
    shared.go = .{ .in = .hex, .address = shared.api.memory().main().base, .new = true };
}

fn newCode(shared: *Shared) void {
    shared.go = .{ .in = .disassembly, .address = entry(shared), .new = true };
}

fn newFile(shared: *Shared) void {
    shared.new_file = true;
}

fn openFile(shared: *Shared, path: []const u8) void {
    shared.edit = .{ .path = path };
}

/// Where the game starts.
fn entry(shared: *const Shared) usize {
    return Disassembly.entryOf(shared.api.memory());
}
