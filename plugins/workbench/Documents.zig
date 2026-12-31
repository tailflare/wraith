//! The open documents, with the workbench's own views of project files, memory, code, types and textures.

const std = @import("std");
const handlers = @import("lib_view").handlers;
const parts = @import("lib_view").parts;
const Abouts = @import("plugins_shared").Abouts;
const Editor = @import("panels/files/Editor.zig");
const Hex = @import("panels/hex/Hex.zig");
const units = @import("plugins_shared").units;
const Disassembly = @import("panels/disassembly/Disassembly.zig");
const Picture = @import("panels/rendering/Picture.zig");
const names = @import("panels/rendering/names.zig");
const Tree = @import("panels/declarations/Tree.zig");
const Typed = @import("panels/declarations/Typed.zig");
const Shared = @import("Shared.zig");
const Views = @import("Views.zig").Views;
const Ui = @import("wraith_ui").Wraith.Ui;
const W = @import("wraith").Wraith;

const Documents = @This();

/// All of them, for Details and Search.
abouts: Abouts,

files: Views(Editor),
hex: Views(Hex),
disassembly: Views(Disassembly),
typed: Views(Typed),
textures: Views(Picture),

const views = .{ "files", "hex", "disassembly", "typed", "textures" };

/// `picked` has Details show the selection.
pub fn open(d: *Documents, shared: *Shared, picked: Abouts.Picked) void {
    inline for (views) |name| @field(d, name).open(shared);
    d.abouts = .{ .common = &shared.common, .details = &shared.details, .picked = picked, .lists = .{ .ctx = shared, .func = listed } };
}

pub fn close(d: *Documents) void {
    inline for (.{"abouts"} ++ views) |name| @field(d, name).close();
}

/// Where it's asked to go in the game. `a` lasts for the frame.
pub fn go(d: *Documents, a: std.mem.Allocator, to: Shared.Go) !void {
    switch (to.in) {
        .hex => try d.hex.goTo(a, .{ .address = to.address, .size = to.size, .source = to.source }, to.new),
        .disassembly => try d.disassembly.goTo(a, .{ .address = to.address, .source = to.source }, to.new),
    }
}

pub fn edit(d: *Documents, shared: *const Shared, to: Shared.Edit) !void {
    const place: Editor.To = .{ .problem = to.problem, .place = to.place };
    if (d.files.named(to.path)) |f| {
        f.show(place);
        return f.in.focus();
    }
    try Editor.check(shared, to.path);
    d.files.ask(to.path, std.fs.path.basenamePosix(to.path), place);
}

/// In the one that has it, unless it's to be new.
pub fn over(d: *Documents, a: std.mem.Allocator, to: Shared.Over) !void {
    if (!to.new) if (d.typed.find(to)) |p| {
        try p.show(to);
        return p.in.focus();
    };
    d.typed.ask(try d.typed.free(a, try Typed.nameOf(a, to)), Tree.shortOf(to.name), to);
}

pub fn texture(d: *Documents, a: std.mem.Allocator, what: W.SeenTexture) void {
    if (d.textures.find(what)) |p| return p.in.focus();
    // Its handle says which, as those just like it have the same title
    d.textures.ask(units.say(a, "{X}", .{what.handle}), names.titleOf(a, &what), what);
}

/// Shows an asset in Assets.
fn listed(ctx: *anyopaque, asset: u32) void {
    const shared: *Shared = @ptrCast(@alignCast(ctx));
    shared.asset = .{ .number = asset, .in = .browser };
}

/// Each frame.
pub fn follow(d: *Documents) void {
    inline for (.{"abouts"} ++ views) |name| @field(d, name).follow();
}

/// To the last view of its kind, or a new one where the game starts.
pub fn goTo(d: *Documents, shared: *Shared, in: Shared.Go.In, new: bool) void {
    if (!new) switch (in) {
        inline else => |one| if (@field(d, @tagName(one)).last()) |view| {
            return view.in.focus();
        },
    };
    shared.go = .{ .in = in, .address = if (in == .hex) shared.api.memory().main().base else entry(shared), .new = true };
}

/// Shown when nothing is open, with commands to open a view or project file. `a` lasts until the next build.
pub fn none(shared: *Shared, a: std.mem.Allocator, ui: Ui.View) !void {
    const in = middle(ui, "Nothing open. Open a file from Project or a type from Declarations.");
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

/// What to show when nothing is open. What to do about it goes in what's returned.
pub fn middle(ui: Ui.View, says: []const u8) Ui.View {
    return parts.empty(ui.with(.{ .padding = 20 }).column(), says, .page, .plain);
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
