//! A file of the project's in its document. Edits go to the project right away, so they survive a crash. Runs `.wrs` files and marks errors.

const std = @import("std");
const skry = @import("wraith_ui").skry;
const lib_view = @import("lib_view");
const Ui = @import("wraith_ui").Wraith.Ui;
const W = @import("wraith").Wraith;
const Opened = @import("../../Opened.zig");
const Shared = @import("../../Shared.zig");
const Cursor = @import("Cursor.zig");
const Marks = @import("Marks.zig");
const Source = @import("Source.zig");
const Tree = @import("Tree.zig");
const units = @import("plugins_shared").units;

const Editor = @This();

/// Its name is its path.
pub const subject = "wraith.workbench.file";
pub const label = "Text";
pub const icon = "file-code";

/// Where to go in it.
pub const To = struct {
    problem: ?W.FileProblem = null,

    /// A byte of it.
    place: ?u32 = null,
};

in: *Opened,
shared: *Shared,
source: Source,
marks: Marks,
cursor: Cursor,

/// The project's version at the last check.
changes: ?u32 = null,

/// The same for running files, and for the project's checks.
ran: ?u32 = null,
checked: ?u32 = null,

/// Why the last couldn't be written, else empty.
problem: lib_view.Text = .{},

/// The available commands when it was last built.
can: Can = .{},

/// Why `file` can't be opened, if it can't.
pub fn check(shared: *const Shared, file: []const u8) !void {
    _ = try textOf(shared, file);
}

/// Valid until the next call.
fn textOf(shared: *const Shared, file: []const u8) ![]const u8 {
    const text = try shared.api.project().read(file);
    return if (std.mem.findScalar(u8, text, 0) != null) error.NotText else text;
}

pub fn open(f: *Editor, in: *Opened, to: ?To) !void {
    const shared = in.shared;
    const a = shared.a;
    f.* = .{ .in = in, .shared = shared, .source = try .init(a, shared.api, in.name, try textOf(shared, in.name)), .marks = .init(a), .cursor = undefined };
    f.cursor = .init(shared, .{ .ctx = f, .source = &f.source, .changed = changed }, shared.declarations);
    // A new one's caret starts at the end
    f.source.editor.select(.{ .start = 0, .end = 0 });
    f.mark();
    f.show(to orelse .{});
}

pub fn close(f: *Editor) void {
    f.source.deinit();
    f.marks.deinit();
    f.cursor.deinit();
    f.problem.deinit();
}

/// With the keyboard in it.
pub fn show(f: *Editor, to: To) void {
    const editor = f.source.editor;
    if (if (to.problem) |one| f.source.place(one).start else to.place) |at| {
        editor.select(.{ .start = at, .end = at });
    } else editor.select(editor.selection());
}

fn path(f: *const Editor) []const u8 {
    return f.in.name;
}

pub fn renamed(f: *Editor, to: []const u8) void {
    f.in.rename(to, std.fs.path.basenamePosix(to)) catch return f.in.close();
    f.in.changed();
}

pub fn used(f: *Editor) void {
    f.shared.edits(f.path());
    if (!Cursor.reads(f.path())) return;
    f.cursor.follow();
    f.shared.at_tweak = if (f.cursor.tweakAt(f.shared.framed.allocator(), f.path())) |t| Tree.tweakKey(f.path(), t.id.slice()) else 0;
}

pub fn seen(f: *Editor) void {
    if (f.shared.editing.get().len == 0) f.shared.edits(f.path());
    if (!std.meta.eql(f.canDo(), f.can)) f.in.changed();
}

/// Picks up outside changes to it, and whether it's running.
pub fn follow(f: *Editor) void {
    f.cursor.step();
    const ran = f.shared.running.changes;
    const checks = f.shared.checks.changes;
    if (f.ran != ran or f.checked != checks) f.mark();
    f.ran = ran;
    f.checked = checks;
    const project = f.shared.api.project();
    const now = project.changes();
    if (f.changes == now) return;
    f.changes = now;
    if (project.read(f.path())) |text| f.source.take(text) catch {} else |err| if (err == error.NotFound) f.in.close();
}

pub fn build(f: *Editor, a: std.mem.Allocator, ui: Ui.View, tools: Ui.View) !void {
    f.can = f.canDo();
    const can = f.can;
    if (can.run) {
        const keys: skry.ConstSlice(Ui.Chord) = if (can.stopped) .empty else f.shared.keys.debug.now.run;
        if (can.tweaks) {
            tools.with(.{ .key = .from("run"), .icon = .from("play"), .tone = .main, .enabled = can.stop, .marked = true, .tip = .from(try lib_view.keys.tipped(a, "Restart its active tweaks with the changes", keys.slice())) }).button("Apply", .init(f, run));
            tools.with(.{ .key = .from("stop"), .icon = .from("square"), .enabled = can.stop, .tip = .from("Turn off all of its tweaks") }).button("Turn off", .init(f, stop));
        } else {
            tools.with(.{ .key = .from("run"), .icon = .from("play"), .marked = true, .tip = .from(try lib_view.keys.tipped(a, if (can.stop) "Stop and run again" else "Run its code in the game", keys.slice())) }).button("Run", .init(f, run));
            if (can.stop) tools.with(.{ .key = .from("stop"), .icon = .from("square"), .tone = .danger, .tip = .from("Stop and remove its hooks") }).button("Stop", .init(f, stop));
        }
        ui.with(.{ .enabled = can.stop or !can.tweaks }).command(if (can.tweaks) "Apply" else "Run", keys.slice(), .init(f, run));
        ui.with(.{ .enabled = can.stop }).command(if (can.tweaks) "Turn off" else "Stop", &.{}, .init(f, stop));
        ui.line();
    }
    for ([_]Shared.Way{ .undo, .redo }) |way| {
        const one = f.shared.undoing(a, way);
        ui.with(.{ .enabled = one.any }).command(one.label, one.keys.slice(), try lib_view.handlers.press(a, Shared.take, .{ f.shared, way }));
    }
    ui.line();
    ui.command("Copy path", &.{}, .init(f, copyPath));
    ui.editor(f.source.editor, 0).changed(.init(f, typed));
    if (f.first()) |one| try f.wrong(a, ui, one);
    if (f.problem.get().len > 0) ui.with(.{ .key = .from("unwritten"), .tone = .danger }).text(f.problem.get());
}

fn typed(f: *Editor, goes_on: bool) void {
    f.source.read() catch return;
    f.write("Typing in ", goes_on);
}

fn run(f: *Editor) void {
    f.marks.edited = false;
    f.mark();
    f.shared.running.scripts.run(f.path());
}

fn stop(f: *Editor) void {
    f.shared.running.scripts.stop(f.path());
}

fn copyPath(f: *Editor) void {
    f.shared.copy(f.path());
}

/// `stop` while it's running, and `stopped` while a thread is, as F5's for that then.
const Can = struct { run: bool = false, stop: bool = false, tweaks: bool = false, stopped: bool = false, undoes: u64 = 0 };

fn mark(f: *Editor) void {
    f.marks.read(&f.source, f.path(), &f.shared.checks, &f.shared.running);
    f.source.editor.mark(f.marks.all.items);
    f.in.changed();
}

pub fn hasDetails(f: *const Editor) bool {
    return Cursor.reads(f.path());
}

pub fn details(f: *Editor, a: std.mem.Allocator, ui: Ui.View) !void {
    // An edit made here or undone, while the file itself isn't focused
    f.cursor.follow();
    try f.cursor.build(a, ui, f.path());
}

fn changed(ctx: *anyopaque) void {
    const f: *Editor = @ptrCast(@alignCast(ctx));
    f.write("Edit ", false);
}

/// Its first problem: from its last run if it hasn't been edited since, or else from the check.
fn first(f: *const Editor) ?W.FileProblem {
    if (!f.marks.edited) if (f.shared.running.of(f.path())) |one| if (one.problems.len > 0) return one.problems.slice()[0];
    return f.shared.checks.first(f.path());
}

/// The first problem in the file. Clicking it goes there.
fn wrong(f: *Editor, a: std.mem.Allocator, ui: Ui.View, one: W.FileProblem) !void {
    const row = ui.with(.{ .key = .from("wrong") }).row();
    const said = one.message.slice();
    const file = one.file.slice();
    const text = row.with(.{ .tone = .danger, .grow = 1, .cut = true });
    if (one.line == 0) return text.text(said);
    text.text(units.say(a, "{s}:{d}: {s}", .{ std.fs.path.basenamePosix(file), one.line, said }));
    // It may be read again before it's clicked
    const at: W.FileProblem = .{ .file = .from(try a.dupe(u8, file)), .line = one.line, .column = one.column, .message = .empty };
    row.press(try lib_view.handlers.press(a, goTo, .{ f.shared, at }));
}

fn goTo(shared: *Shared, at: W.FileProblem) void {
    shared.edit = .{ .path = at.file.slice(), .problem = at };
}

/// A step to undo, `what` with the file's name, or more of the last if it `goes_on`.
fn write(f: *Editor, what: []const u8, goes_on: bool) void {
    f.problem.clear();
    // What it ran into says nothing of it now
    f.marks.edited = true;
    f.tryWrite(what, goes_on) catch |err| f.problem.set(f.shared.a, f.shared.why(err)) catch {};
    f.in.changed();
}

fn tryWrite(f: *Editor, what: []const u8, goes_on: bool) !void {
    const a = f.shared.a;
    const project = f.shared.api.project();
    const title = try std.mem.concat(a, u8, &.{ what, std.fs.path.basenamePosix(f.path()) });
    defer a.free(title);
    const before = try a.dupe(u8, (try project.read(f.path())));
    defer a.free(before);
    try project.write(f.path(), f.source.text.items);
    f.shared.rewrites.note(f.shared, f.path(), before, f.source.text.items);
    const history = f.shared.api.history();
    if (goes_on) history.join(title) else history.step(title);
}

fn canDo(f: *const Editor) Can {
    const is_on = if (f.shared.running.of(f.path())) |one| one.state != .failed else false;
    return .{ .run = f.shared.running.canRun(f.path()), .stop = is_on, .tweaks = f.shared.tweaks.has(f.path()), .stopped = f.shared.debugging.any(), .undoes = f.shared.undoable() };
}
