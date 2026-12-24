//! One of the game's shaders, opened as text: its source on OpenGL, or its bytecode disassembled.

const std = @import("std");
const lib_view = @import("lib_view");
const disk = @import("../../disk.zig");
const names = @import("names.zig");
const Described = @import("../../Described.zig").Described;
const Facts = @import("../../places/Facts.zig");
const Settings = @import("wraith_workbench").Wraith.Workbench;
const Shared = @import("../../Shared.zig");
const units = @import("../../units.zig");
const Text = lib_view.Text;
const Ui = @import("wraith_ui").Wraith.Ui;
const wraith = @import("wraith");
const W = wraith.Wraith;
const Skry = wraith.Skry;
const String = wraith.skry.String;

const Program = @This();

const io = @import("shared_builtin").io;
const Reading = @TypeOf(@as(W.Shaders, undefined).disassembleAsync(""));

view: Described(Program),
shared: *Shared,
what: W.SeenShader = undefined,
title: Text = .{},

/// Its bytecode or source, once it's saved.
code: ?Skry.Blob = null,

reading: ?Reading = null,
text: ?Ui.Editor = null,

/// Why there's no text, or how saving it went.
problem: Text = .{},

/// What asks where to save it.
group: W.TaskGroup,
lock: std.Io.Mutex = .init,
saving: ?As = null,

const As = enum { code, text };

pub fn open(p: *Program, shared: *Shared) void {
    p.* = .{ .view = undefined, .shared = shared, .group = shared.api.tasks().group() };
    p.view.open(shared, p, .{ .key = .from("game shader"), .title = .from("Shader"), .icon = .from("code"), .document = true });
}

pub fn close(p: *Program) void {
    // Waits for one being saved
    p.group.drop();
    p.view.close();
    if (p.reading) |x| x.drop();
    if (p.text) |x| x.drop();
    if (p.code) |x| x.owner.drop();
    p.title.deinit();
    p.problem.deinit();
}

pub fn shows(p: *const Program, what: W.SeenShader) bool {
    return p.what.handle == what.handle and std.meta.eql(p.what.stage, what.stage);
}

pub fn show(p: *Program, what: W.SeenShader) void {
    p.what = what;
    var arena: std.heap.ArenaAllocator = .init(p.shared.a);
    defer arena.deinit();
    p.title.set(p.shared.a, names.shaderTitle(arena.allocator(), &what)) catch return;
    p.view.page.entitle(p.title.get());
    p.load();
}

fn isOn(p: *const Program, api: W.GraphicsApi) bool {
    return (p.shared.api.graphics().api() orelse return false) == api;
}

fn load(p: *Program) void {
    const code = p.shared.api.graphics().shaderCode(p.what.hash) orelse return;
    p.code = code;
    if (p.isOn(.opengl)) return p.showText(code.bytes.slice(), "glsl");
    if (p.isOn(.vulkan)) return p.fail("SPIR-V can't be shown as text, but it can be saved.");
    const x = p.shared.api.shaders().disassembleAsync(code.bytes.slice());
    if (x.table != null) p.reading = x;
}

fn fail(p: *Program, why: []const u8) void {
    p.lock.lockUncancelable(io);
    defer p.lock.unlock(io);
    p.problem.set(p.shared.a, why) catch {};
}

fn showText(p: *Program, text: []const u8, language: []const u8) void {
    const editor = p.shared.api.editors().make(.{ .text = .from(text), .language = .from(language), .numbers = true, .readOnly = true });
    if (editor.table == null) return;
    editor.select(.{ .start = 0, .end = 0 });
    p.text = editor;
}

pub fn used(p: *Program) void {
    p.shared.inspect(.{ .ctx = p, .page = &p.view.page, .build = inspect });
}

pub fn seen(p: *Program) void {
    // It's made again, like after loading a level
    if (p.code == null) {
        p.load();
        if (p.code != null) p.view.changed();
        return;
    }
    const got = lib_view.answered(&p.reading) orelse return;
    defer p.view.changed();
    const text = got catch |err| return p.fail(p.shared.why(err));
    p.showText(text, "");
}

pub fn build(p: *Program, a: std.mem.Allocator, in: Ui.View) !void {
    const ui = in.with(.{ .spacing = 0 }).column();
    const tools = ui.with(.{ .key = .from("tools"), .spacing = 6 }).toolbar();
    tools.with(.{ .key = .from("size"), .tone = .quiet, .grow = 1, .cut = true }).text(units.say(a, "{s}  {s}", .{ names.shaderTitle(a, &p.what), if (p.what.length > 0) units.size(a, p.what.length) else "" }));
    const menu = tools.with(.{ .key = .from("save"), .size = .small, .enabled = p.code != null }).menu("Save");
    if (!p.isOn(.opengl)) menu.command("Bytecode...", &.{}, try lib_view.handlers.press(a, saveAs, .{ p, As.code }));
    menu.with(.{ .enabled = p.text != null }).command("Text...", &.{}, try lib_view.handlers.press(a, saveAs, .{ p, As.text }));
    {
        p.lock.lockUncancelable(io);
        defer p.lock.unlock(io);
        if (p.problem.get().len > 0) ui.with(.{ .key = .from("problem"), .padding = 8 }).row().with(.{ .tone = .soft, .grow = 1 }).text(try a.dupe(u8, p.problem.get()));
    }
    if (p.code == null) return p.missing(ui);
    if (p.text) |x| _ = ui.editor(x, 0);
}

/// It was made before Wraith saved any.
fn missing(p: *Program, ui: Ui.View) void {
    const in = ui.with(.{ .key = .from("missing"), .padding = 12, .spacing = 10 }).column();
    in.with(.{ .tone = .soft }).text("The game made this one before Wraith was saving shaders, and D3D doesn't give them back. It shows up here if the game makes it again.");
    in.toggle("Save shaders from the game's start", p.shared.api.settings().of(Settings.Rendering).get().savesShaders, .init(p, setSaves));
    in.with(.{ .tone = .quiet }).text("Restart the game after turning it on. It takes some memory.");
}

fn setSaves(p: *Program, on: bool) void {
    p.shared.api.settings().of(Settings.Rendering).set(.{ .savesShaders = on });
}

fn inspect(ctx: *anyopaque, a: std.mem.Allocator, ui: Ui.View) !void {
    const p: *Program = @ptrCast(@alignCast(ctx));
    const f: Facts = .init(ui, a, p.shared, null);
    _ = f.heading("A shader of the game's", names.shaderTitle(a, &p.what));
    // As it was when it was opened, so without what's changed since
    var what = p.what;
    what.draws = .none;
    what.uses = 0;
    try names.shader(f, &what);
}

// Saving

fn saveAs(p: *Program, as: As) void {
    p.lock.lockUncancelable(io);
    defer p.lock.unlock(io);
    if (p.saving != null or p.group.table == null) return;
    if (p.code == null or (as == .text and p.text == null)) return;
    p.saving = as;
    p.problem.clear();
    if (!p.group.start(.init(p, save))) p.saving = null;
}

/// In a task.
fn save(p: *Program) void {
    var arena: std.heap.ArenaAllocator = .init(p.shared.a);
    defer arena.deinit();
    const wrote = p.write(arena.allocator(), p.saving.?);
    p.lock.lockUncancelable(io);
    defer p.lock.unlock(io);
    p.saving = null;
    p.view.changed();
    wrote catch |err| p.problem.set(p.shared.a, p.shared.why(err)) catch {};
}

/// Asks where, and writes it there.
fn write(p: *Program, a: std.mem.Allocator, as: As) !void {
    const extension = if (as == .code) (if (p.isOn(.vulkan)) "spv" else "cso") else if (p.isOn(.opengl)) "glsl" else "txt";
    const data = if (as == .code) p.code.?.bytes.slice() else try a.dupe(u8, p.text.?.text());
    const files = p.shared.api.files();
    const path = try files.pickPath(.{
        .what = .save,
        .title = .from("Save shader"),
        .kinds = .from(&[_]W.FileKind{.{ .name = .from("Shaders"), .extensions = .from(&[_]String{.from(extension)}) }}),
        .start = .from(try std.fmt.allocPrint(a, "{s}.{s}", .{ names.shaderTitle(a, &p.what), extension })),
        .tag = .from("shader"),
    });
    // Cancelled
    if (path.len == 0) return;
    try disk.write(files, try a.dupe(u8, path), data);
}
