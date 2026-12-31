//! One of the game's shaders as text: its source on OpenGL, or its bytecode disassembled.

const std = @import("std");
const lib_view = @import("lib_view");
const disk = @import("plugins_shared").disk;
const names = @import("names.zig");
const Page = @import("plugins_shared").Page;
const Shared = @import("../../Shared.zig");
const units = @import("plugins_shared").units;
const Text = lib_view.Text;
const Ui = @import("wraith_ui").Wraith.Ui;
const wraith = @import("wraith");
const W = wraith.Wraith;
const Skry = wraith.Skry;
const String = wraith.skry.String;

const ShaderCode = @This();

const io = @import("shared_builtin").io;
const Reading = @TypeOf(@as(W.Shaders, undefined).disassembleAsync(""));

shared: *Shared,

/// What it's in.
page: *Page,

what: ?W.SeenShader = null,

/// Its bytecode or source, once it's saved.
code: ?Skry.Blob = null,

reading: ?Reading = null,
text: ?Ui.Editor = null,

/// Why there's no text, or how saving it went.
problem: Text = .{},

/// What asks where to save it.
group: W.TaskGroup,
lock: std.Io.Mutex = .init,
saving: ?Saving = null,

const As = enum { code, text };

/// Its own copies, as another shader can be shown meanwhile.
const Saving = struct { name: []const u8, extension: []const u8, data: []const u8 };

pub fn init(shared: *Shared, page: *Page) ShaderCode {
    return .{ .shared = shared, .page = page, .group = shared.api.tasks().group() };
}

pub fn deinit(p: *ShaderCode) void {
    // Waits for one being saved
    p.group.drop();
    p.clear();
    p.problem.deinit();
}

fn clear(p: *ShaderCode) void {
    if (p.reading) |x| x.drop();
    if (p.text) |x| x.drop();
    if (p.code) |x| x.owner.drop();
    p.reading = null;
    p.text = null;
    p.code = null;
}

fn changed(p: *ShaderCode) void {
    if (p.page.panel.table != null) p.page.panel.changed();
}

pub fn show(p: *ShaderCode, what: W.SeenShader) void {
    if (p.what) |x| if (x.handle == what.handle and x.hash == what.hash and std.meta.eql(x.stage, what.stage)) return;
    p.clear();
    p.what = what;
    p.fail("");
    p.load();
    p.changed();
}

fn isOn(p: *const ShaderCode, api: W.GraphicsApi) bool {
    return (p.shared.api.graphics().api() orelse return false) == api;
}

fn load(p: *ShaderCode) void {
    const code = p.shared.api.graphics().shaderCode(p.what.?.hash) orelse return;
    p.code = code;
    if (p.isOn(.opengl)) return p.showText(code.bytes.slice(), "glsl");
    const x = p.shared.api.shaders().disassembleAsync(code.bytes.slice());
    if (x.table != null) p.reading = x;
}

fn fail(p: *ShaderCode, why: []const u8) void {
    p.lock.lockUncancelable(io);
    defer p.lock.unlock(io);
    p.problem.set(p.shared.a, why) catch {};
}

fn showText(p: *ShaderCode, text: []const u8, language: []const u8) void {
    const editor = p.shared.api.editors().make(.{ .text = .from(text), .language = .from(language), .numbers = true, .readOnly = true });
    if (editor.table == null) return;
    editor.select(.{ .start = 0, .end = 0 });
    p.text = editor;
}

/// Each frame it's visible.
pub fn seen(p: *ShaderCode) void {
    if (p.what == null) return;
    // It's made again, like after loading a level
    if (p.code == null) {
        p.load();
        if (p.code != null) p.changed();
        return;
    }
    const got = lib_view.answered(&p.reading) orelse return;
    defer p.changed();
    const text = got catch |err| return p.fail(p.shared.why(err));
    p.showText(text, "");
}

pub fn build(p: *ShaderCode, a: std.mem.Allocator, ui: Ui.View) !void {
    const what = p.what orelse return ui.with(.{ .key = .from("none"), .padding = 12 }).column().with(.{ .tone = .quiet }).text("Select a shader to see its code.");
    const tools = ui.with(.{ .key = .from("tools"), .spacing = 6 }).toolbar();
    tools.with(.{ .key = .from("size"), .tone = .quiet, .grow = 1, .cut = true }).text(units.say(a, "{s}  {s}", .{ names.shaderTitle(a, &what), if (what.length > 0) units.size(a, what.length) else "" }));
    const menu = tools.with(.{ .key = .from("save"), .size = .small, .enabled = p.code != null }).menu("Save");
    if (!p.isOn(.opengl)) menu.command("Bytecode...", &.{}, try lib_view.handlers.press(a, saveAs, .{ p, As.code }));
    menu.with(.{ .enabled = p.text != null }).command("Text...", &.{}, try lib_view.handlers.press(a, saveAs, .{ p, As.text }));
    {
        p.lock.lockUncancelable(io);
        defer p.lock.unlock(io);
        if (p.problem.get().len > 0) ui.with(.{ .key = .from("problem"), .padding = 8 }).row().with(.{ .tone = .soft, .grow = 1 }).text(try a.dupe(u8, p.problem.get()));
    }
    if (p.code == null) return missing(ui);
    if (p.text) |x| _ = ui.editor(x, 0);
}

/// It was made before Wraith came.
fn missing(ui: Ui.View) void {
    const in = ui.with(.{ .key = .from("missing"), .padding = 12, .spacing = 10 }).column();
    in.with(.{ .tone = .soft }).text("The game loaded this one before Wraith was attached. Start the game with Wraith to see it.");
}

// Saving

fn saveAs(p: *ShaderCode, as: As) void {
    p.lock.lockUncancelable(io);
    defer p.lock.unlock(io);
    if (p.saving != null or p.group.table == null) return;
    if (p.code == null or (as == .text and p.text == null)) return;
    p.saving = p.copied(as) catch return;
    p.problem.clear();
    if (p.group.start(.init(p, save))) return;
    p.free(p.saving.?);
    p.saving = null;
}

fn copied(p: *ShaderCode, as: As) !Saving {
    const a = p.shared.a;
    var arena: std.heap.ArenaAllocator = .init(a);
    defer arena.deinit();
    const extension = if (as == .code) (if (p.isOn(.vulkan)) "spv" else "cso") else if (p.isOn(.opengl)) "glsl" else "txt";
    const name = try std.fmt.allocPrint(a, "{s}.{s}", .{ names.shaderTitle(arena.allocator(), &p.what.?), extension });
    errdefer a.free(name);
    return .{ .name = name, .extension = extension, .data = try a.dupe(u8, if (as == .code) p.code.?.bytes.slice() else p.text.?.text()) };
}

fn free(p: *ShaderCode, x: Saving) void {
    p.shared.a.free(x.name);
    p.shared.a.free(x.data);
}

/// In a task.
fn save(p: *ShaderCode) void {
    var arena: std.heap.ArenaAllocator = .init(p.shared.a);
    defer arena.deinit();
    const wrote = p.write(arena.allocator(), p.saving.?);
    p.free(p.saving.?);
    p.lock.lockUncancelable(io);
    defer p.lock.unlock(io);
    p.saving = null;
    p.changed();
    wrote catch |err| p.problem.set(p.shared.a, p.shared.why(err)) catch {};
}

/// Asks where, and writes it there.
fn write(p: *ShaderCode, a: std.mem.Allocator, x: Saving) !void {
    const files = p.shared.api.files();
    const path = try files.pickPath(.{
        .what = .save,
        .title = .from("Save shader"),
        .kinds = .from(&[_]W.FileKind{.{ .name = .from("Shaders"), .extensions = .from(&[_]String{.from(x.extension)}) }}),
        .start = .from(x.name),
        .tag = .from("shader"),
    });
    // Cancelled
    if (path.len == 0) return;
    try disk.write(files, try a.dupe(u8, path), x.data);
}
