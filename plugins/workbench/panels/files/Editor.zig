//! The project's open files, each in its own document. Edits go to the project right away, so they survive a crash. Runs `.wrs` files and marks errors.

const std = @import("std");
const skry = @import("wraith_ui").skry;
const lib_view = @import("lib_view");
const Ui = @import("wraith_ui").Wraith.Ui;
const W = @import("wraith").Wraith;
const described = @import("../../Described.zig");
const Shared = @import("../../Shared.zig");
const Declarations = @import("../declarations/Declarations.zig");
const Cursor = @import("Cursor.zig");
const Marks = @import("Marks.zig");
const Source = @import("Source.zig");
const Tree = @import("Tree.zig");
const units = @import("../../units.zig");

const Editor = @This();

shared: *Shared,

/// Where their declarations are listed. Set before any is open.
declarations: *Declarations = undefined,
files: std.ArrayList(*File) = .empty,

/// The project's version at the last check.
changes: ?u32 = null,

/// The same for running files, and for the project's checks.
ran: ?u32 = null,
checked: ?u32 = null,

/// Memory for one frame.
arena: std.heap.ArenaAllocator,

const File = struct {
    of: *Editor,
    view: described.Described(File),
    path: []const u8,
    source: Source,
    marks: Marks,
    cursor: Cursor,

    /// Why the last couldn't be written, else empty.
    problem: lib_view.Text = .{},

    /// The available commands when it was last built.
    can: Can = .{},

    fn from(ctx: *anyopaque) *File {
        return @ptrCast(@alignCast(ctx));
    }

    pub fn used(f: *File) void {
        const p = f.of;
        p.shared.edits(f.path);
        if (!Cursor.reads(f.path)) return;
        f.cursor.follow();
        p.shared.at_tweak = if (f.cursor.tweakAt(p.arena.allocator(), f.path)) |t| Tree.tweakKey(f.path, t.id.slice()) else 0;
        p.shared.inspect(.{ .ctx = f, .page = &f.view.page, .build = inspect });
    }

    pub fn seen(f: *File) void {
        const p = f.of;
        if (p.shared.editing.get().len == 0) p.shared.edits(f.path);
        const now = p.canDo(f);
        if (!std.meta.eql(now, f.can)) f.view.changed();
    }

    pub fn build(f: *File, a: std.mem.Allocator, ui: Ui.View) !void {
        const p = f.of;
        f.can = p.canDo(f);
        const can = f.can;
        if (can.run) {
            const keys: skry.ConstSlice(Ui.Chord) = if (can.stopped) .empty else p.shared.keys.debug.now.run;
            const corner = ui.corner();
            if (can.tweaks) {
                corner.with(.{ .key = .from("run"), .icon = .from("play"), .tone = .main, .enabled = can.stop, .tip = .from(try lib_view.keys.tipped(a, "Restart its active tweaks with the changes", keys.slice())) }).button(.from("Apply"), .init(f, run));
                corner.with(.{ .key = .from("stop"), .icon = .from("square"), .enabled = can.stop, .tip = .from("Turn off all of its tweaks") }).button(.from("Turn off"), .init(f, stop));
            } else {
                corner.with(.{ .key = .from("run"), .icon = .from("play"), .tip = .from(try lib_view.keys.tipped(a, if (can.stop) "Stop and run again" else "Run its code in the game", keys.slice())) }).button(.from("Run"), .init(f, run));
                if (can.stop) corner.with(.{ .key = .from("stop"), .icon = .from("square"), .tone = .danger, .tip = .from("Stop and remove its hooks") }).button(.from("Stop"), .init(f, stop));
            }
            ui.with(.{ .enabled = can.stop or !can.tweaks }).command(.from(if (can.tweaks) "Apply" else "Run"), keys, .init(f, run));
            ui.with(.{ .enabled = can.stop }).command(.from(if (can.tweaks) "Turn off" else "Stop"), .empty, .init(f, stop));
            ui.line();
        }
        for ([_]Shared.Way{ .undo, .redo }) |way| {
            const one = p.shared.undoing(a, way);
            ui.with(.{ .enabled = one.any }).command(.from(one.label), one.keys, try lib_view.handlers.press(a, Shared.take, .{ p.shared, way }));
        }
        ui.line();
        ui.command(.from("Copy path"), .empty, .init(f, copyPath));
        ui.editor(f.source.editor, 0).changed(.init(f, typed));
        if (p.firstIn(f)) |one| try p.wrong(a, ui, one);
        if (f.problem.get().len > 0) ui.with(.{ .key = .from("unwritten"), .tone = .danger }).text(.from(f.problem.get()));
    }

    fn typed(f: *File, goes_on: bool) void {
        f.source.read() catch return;
        f.of.write(f, "Typing in ", goes_on);
    }

    fn run(f: *File) void {
        f.marks.edited = false;
        f.of.mark(f);
        f.of.shared.running.scripts.run(.from(f.path));
    }

    fn stop(f: *File) void {
        f.of.shared.running.scripts.stop(.from(f.path));
    }

    fn copyPath(f: *File) void {
        f.of.shared.copy(f.path);
    }

    /// Closed by its x, or because it's gone from the project.
    fn closed(f: *File) void {
        const p = f.of;
        p.shared.gone(f);
        _ = p.files.orderedRemove(std.mem.findScalar(*File, p.files.items, f).?);
        p.free(f);
    }
};

/// `stop` while it's running, and `stopped` while a thread is, as F5's for that then.
const Can = struct { run: bool = false, stop: bool = false, tweaks: bool = false, stopped: bool = false, undoes: u64 = 0 };

pub fn open(p: *Editor, shared: *Shared) void {
    p.* = .{ .shared = shared, .arena = .init(shared.a) };
}

pub fn close(p: *Editor) void {
    for (p.files.items) |f| p.free(f);
    p.files.deinit(p.shared.a);
    p.arena.deinit();
}

fn free(p: *Editor, f: *File) void {
    const a = p.shared.a;
    f.view.close();
    f.source.deinit();
    f.marks.deinit();
    f.cursor.deinit();
    f.problem.deinit();
    a.free(f.path);
    a.destroy(f);
}

/// Opens `path` and focuses it, going to `problem` or the byte `place`.
pub fn show(p: *Editor, path: []const u8, problem: ?W.FileProblem, place: ?u32) !*described.Page {
    const f = p.named(path) orelse try p.add(path);
    const editor = f.source.editor;
    if (if (problem) |one| f.source.place(one).start else place) |at| {
        editor.select(.{ .start = at, .end = at });
    } else editor.select(editor.selection());
    return &f.view.page;
}

fn named(p: *const Editor, path: []const u8) ?*File {
    for (p.files.items) |f| if (std.mem.eql(u8, f.path, path)) return f;
    return null;
}

fn add(p: *Editor, path: []const u8) !*File {
    const a = p.shared.a;
    const text = (try p.shared.api.project().read(.from(path)).get()).slice();
    if (std.mem.findScalar(u8, text, 0) != null) return error.NotText;
    try p.files.ensureUnusedCapacity(a, 1);
    const f = try a.create(File);
    errdefer a.destroy(f);
    const copy = try a.dupe(u8, path);
    errdefer a.free(copy);
    f.* = .{ .of = p, .view = undefined, .path = copy, .source = try .init(a, p.shared.api, path, text), .marks = .init(a), .cursor = undefined };
    // A new one's caret starts at the end
    f.source.editor.select(.{ .start = 0, .end = 0 });
    f.cursor = .init(p.shared, .{ .ctx = f, .source = &f.source, .changed = changed }, p.declarations);
    f.view.open(p.shared, f, .{ .key = .from("Editor"), .title = .from(std.fs.path.basenamePosix(copy)), .icon = .from("file-code"), .document = true });
    const panel = f.view.page.panel;
    if (panel.table != null) panel.closing(.init(f, File.closed));
    p.files.appendAssumeCapacity(f);
    p.mark(f);
    return f;
}

/// Keeps a renamed file open.
pub fn renamed(p: *Editor, from: []const u8, to: []const u8) void {
    const f = p.named(from) orelse return;
    const path = p.shared.a.dupe(u8, to) catch return;
    f.view.page.entitle(std.fs.path.basenamePosix(path));
    p.shared.a.free(f.path);
    f.path = path;
    f.view.changed();
}

fn mark(p: *Editor, f: *File) void {
    f.marks.read(&f.source, f.path, &p.shared.checks, &p.shared.running);
    f.source.editor.mark(.from(f.marks.all.items));
    f.view.changed();
}

/// Picks up outside changes to the project's files, and the state of running ones. Call each frame.
pub fn follow(p: *Editor) void {
    _ = p.arena.reset(.retain_capacity);
    if (p.files.items.len == 0) return;
    for (p.files.items) |f| f.cursor.step();
    const ran = p.shared.running.changes;
    const checks = p.shared.checks.changes;
    if (p.ran != ran or p.checked != checks) for (p.files.items) |f| p.mark(f);
    p.ran = ran;
    p.checked = checks;
    const project = p.shared.api.project();
    const now = project.changes();
    if (p.changes == now) return;
    p.changes = now;
    var i: usize = 0;
    while (i < p.files.items.len) {
        const f = p.files.items[i];
        if (project.read(.from(f.path)).get()) |text| f.source.take(text.slice()) catch {} else |err| if (err == error.NotFound) {
            f.closed();
            continue;
        }
        i += 1;
    }
}

fn inspect(ctx: *anyopaque, a: std.mem.Allocator, ui: Ui.View) !void {
    const f: *File = .from(ctx);
    // An edit made here or undone, while the file itself isn't focused
    f.cursor.follow();
    try f.cursor.build(a, ui, f.path);
}

fn changed(ctx: *anyopaque) void {
    const f: *File = .from(ctx);
    f.of.write(f, "Edit ", false);
}

/// Its first problem: from its last run if it hasn't been edited since, or else from the check.
fn firstIn(p: *const Editor, f: *const File) ?W.FileProblem {
    if (!f.marks.edited) if (p.shared.running.of(f.path)) |one| if (one.problems.len > 0) return one.problems.slice()[0];
    return p.shared.checks.first(f.path);
}

/// The first problem in the file. Clicking it goes there.
fn wrong(p: *Editor, a: std.mem.Allocator, ui: Ui.View, problem: W.FileProblem) !void {
    const row = ui.with(.{ .key = .from("wrong") }).row();
    const said = problem.message.slice();
    const path = problem.file.slice();
    const text = row.with(.{ .tone = .danger, .grow = 1, .cut = true });
    if (problem.line == 0) return text.text(.from(said));
    text.text(.from(units.say(a, "{s}:{d}: {s}", .{ std.fs.path.basenamePosix(path), problem.line, said })));
    // It may be read again before it's clicked
    const at: W.FileProblem = .{ .file = .from(try a.dupe(u8, path)), .line = problem.line, .column = problem.column, .message = .empty };
    row.press(try lib_view.handlers.press(a, goTo, .{ p.shared, at }));
}

fn goTo(shared: *Shared, at: W.FileProblem) void {
    shared.edit = .{ .path = at.file.slice(), .problem = at };
}

/// A step to undo, `what` with the file's name, or more of the last if it `goes_on`.
fn write(p: *Editor, f: *File, what: []const u8, goes_on: bool) void {
    f.problem.clear();
    // What it ran into says nothing of it now
    f.marks.edited = true;
    p.tryWrite(f, what, goes_on) catch |err| f.problem.set(p.shared.a, p.shared.why(err)) catch {};
    f.view.changed();
}

fn tryWrite(p: *Editor, f: *File, what: []const u8, goes_on: bool) !void {
    const a = p.shared.a;
    const project = p.shared.api.project();
    const title = try std.mem.concat(a, u8, &.{ what, std.fs.path.basenamePosix(f.path) });
    defer a.free(title);
    const before = try a.dupe(u8, (try project.read(.from(f.path)).get()).slice());
    defer a.free(before);
    try project.write(.from(f.path), .from(f.source.text.items)).check();
    p.shared.rewrites.note(p.shared, f.path, before, f.source.text.items);
    const history = p.shared.api.history();
    if (goes_on) history.join(.from(title)) else history.step(.from(title));
}

fn canDo(p: *const Editor, f: *const File) Can {
    const is_on = if (p.shared.running.of(f.path)) |one| one.state != .failed else false;
    return .{ .run = p.shared.running.canRun(f.path), .stop = is_on, .tweaks = p.shared.tweaks.has(f.path), .stopped = p.shared.debugging.any(), .undoes = p.shared.undoable() };
}
