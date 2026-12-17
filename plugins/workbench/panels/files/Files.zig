//! Project: the game's files, to open, make, rename and remove, and their tweaks, to turn on and off.

const std = @import("std");
const fixed = @import("lib_view").keys.fixed;
const lib_view = @import("lib_view");
const Ui = @import("wraith_ui").Wraith.Ui;
const skry = @import("wraith").skry;
const Shared = @import("../../Shared.zig");
const described = @import("../../Described.zig");
const placeIn = @import("shared_tweaks").placeIn;
const Tree = @import("Tree.zig");
const NewFile = @import("NewFile.zig");
const Tweak = @import("Tweak.zig");
const handlers = lib_view.handlers;
const Text = lib_view.Text;

const Files = @This();

view: described.Described(Files),
shared: *Shared,

/// The project's contents, from the last read.
arena: std.heap.ArenaAllocator,
paths: [][]const u8 = &.{},
changes: ?u32 = null,

/// The tweaks' version when its rows were last built.
copies: ?u32 = null,
tree: Tree,
tweak: Tweak,

/// The value of `Shared.at_tweak` at the last check.
at_tweak: u64 = 0,
keys: std.ArrayList(u64) = .empty,
shapes: std.ArrayList(Ui.Shape) = .empty,
folded: Tree.Folded = .empty,
stale: bool = true,

/// The selected row, and the one to select and scroll to.
at: ?u64 = null,
shows: ?u64 = null,

/// Holds its rows' text and handlers until the next build.
said: std.heap.ArenaAllocator,

new: NewFile,
asking: Asking = .nothing,

/// How many times something's been asked, for its box to have the keyboard each time.
asked: u64 = 0,

/// The item being renamed or deleted, and the typed text.
of_path: Text = .{},
typed: Text = .{},

/// Why it couldn't be done, else empty.
problem: Text = .{},

/// The selected one's state when its commands were last built.
runs: Runs = .{},

const Asking = enum { nothing, rename, remove };
const Runs = struct { on: bool = false, can: bool = false, starts: bool = false };

pub fn open(p: *Files, shared: *Shared) void {
    const a = shared.a;
    p.* = .{
        .view = undefined,
        .shared = shared,
        .arena = .init(a),
        .said = .init(a),
        .tree = .{ .a = a },
        .tweak = .{ .shared = shared },
        .new = .{ .of = p },
    };
    p.view.open(shared, p, .{ .key = .from("project"), .title = .from("Project"), .icon = .from("folder-tree") });
}

pub fn close(p: *Files) void {
    const a = p.shared.a;
    p.view.close();
    p.arena.deinit();
    p.said.deinit();
    p.tree.deinit();
    p.tweak.deinit();
    p.new.deinit();
    p.keys.deinit(a);
    p.shapes.deinit(a);
    p.folded.deinit(a);
    p.of_path.deinit();
    p.typed.deinit();
    p.problem.deinit();
}

/// The file couldn't be opened. Shown until one is.
pub fn failed(p: *Files, why: []const u8) void {
    p.problem.set(p.shared.a, why) catch {};
    p.view.changed();
}

/// Each frame, before anything's drawn.
pub fn follow(p: *Files) void {
    p.read() catch {};
    // Also select the one under the cursor here
    const at = p.shared.at_tweak;
    if (at != p.at_tweak and at != 0) p.pick(at);
    p.at_tweak = at;
}

fn pick(p: *Files, key: u64) void {
    p.at = key;
    p.shows = key;
    p.view.changed();
}

pub fn seen(p: *Files) void {
    // Its commands depend on whether it's running
    const row = p.picked();
    const now: Runs = if (row == null) .{} else .{ .on = if (p.shared.running.of(row.?.path)) |x| x.state != .failed else false, .can = p.shared.running.canRun(row.?.path), .starts = p.shared.starts.has(row.?.path) };
    if (!std.meta.eql(now, p.runs)) p.view.changed();
    p.runs = now;
}

pub fn used(p: *Files) void {
    const row = p.picked() orelse return;
    const t = row.tweak orelse return p.shared.gone(p);
    p.tweak.show(t.id.slice());
    p.shared.inspect(p.inspected());
}

fn read(p: *Files) !void {
    const project = p.shared.api.project();
    const now = project.changes();
    if (p.changes != now) {
        p.changes = now;
        p.stale = true;
        _ = p.arena.reset(.retain_capacity);
        const a = p.arena.allocator();
        p.paths = &.{};
        p.tree.rows.clearRetainingCapacity();
        const all = project.list(.empty, .empty).slice();
        var paths: std.ArrayList([]const u8) = try .initCapacity(a, all.len);
        for (all) |from| if (!Shared.isWraiths(from.slice())) paths.appendAssumeCapacity(try a.dupe(u8, from.slice()));
        p.paths = paths.items;
    }
    const tweaks = &p.shared.tweaks;
    if (p.copies != tweaks.copies) p.stale = true;
    if (!p.stale) return;
    p.copies = tweaks.copies;
    p.keys.clearRetainingCapacity();
    p.shapes.clearRetainingCapacity();
    try p.tree.build(p.paths, tweaks.all, &p.folded);
    for (p.tree.rows.items) |row| {
        try p.keys.append(p.shared.a, row.key());
        try p.shapes.append(p.shared.a, .{ .depth = row.depth, .folds = row.folds, .open = row.folds and !p.folded.contains(row.key()), .fixed = row.tweak == null });
    }
    p.stale = false;
    p.view.changed();
}

pub fn build(p: *Files, a: std.mem.Allocator, ui_: Ui.View) !void {
    const ui = ui_.with(.{ .spacing = 0 }).column();
    if (p.asking != .nothing) try p.ask(a, ui) else if (p.problem.get().len > 0) ui.with(.{ .key = .from("problem"), .padding = 8 }).column().with(.{ .tone = .danger }).text(.from(p.problem.get()));
    // Each is read when it's drawn
    ui.live(1, .init(p, rows));
    const tools = ui.with(.{ .key = .from("tools") }).toolbar();
    tools.with(.{ .key = .from("new"), .icon = .from("plus"), .tip = .from(try lib_view.keys.tipped(a, "A file in the project", p.shared.keys.any.now.newFile.slice())) }).button(.from("New"), .init(p, askNew));
    const said = p.shared.tweaks.says(a);
    tools.gap();
    if (said.len > 0) tools.with(.{ .key = .from("says"), .tone = .quiet }).text(.from(said));
    try p.commands(a, ui_);
}

fn rows(p: *Files, ui: Ui.View) void {
    _ = p.said.reset(.retain_capacity);
    // Not laid out, if there wasn't the memory
    if (p.stale) return;
    const t = ui.with(.{ .size = .small }).tableOf(.from(&[_]Ui.Column{.{ .sorts = false }}), .from(@as([]const u64, p.keys.items)), .init(p, rowOf));
    t.empty(.from("No files yet. Use New to add one."));
    t.tree(.from(@as([]const Ui.Shape, p.shapes.items)));
    t.picked(.init(p, setPicks));
    t.opened(.init(p, opened));
    t.folded(.init(p, setFolded));
    t.dragged(.init(p, drop));
    if (p.shows) |key| t.show(.from(&[_]u64{key}));
}

fn rowOf(p: *Files, ui: Ui.View, i: u64) void {
    if (i < p.tree.rows.items.len) p.put(ui, &p.tree.rows.items[@intCast(i)]) catch {};
}

fn put(p: *Files, in: Ui.View, row: *const Tree.Row) !void {
    const a = p.said.allocator();
    const ui = in.with(.{ .grow = 1, .spacing = 4 }).row();
    if (row.tweak) |t| {
        const id = t.id.slice();
        if (t.kind == .action) ui.with(.{ .key = .from("run"), .tone = .quiet, .icon = .from("play") }).button(.empty, try handlers.press(a, run, .{ p, id })) else ui.with(.{ .key = .from("on"), .partly = t.isPartOn }).toggle(.empty, t.on, try handlers.toggled(a, setOn, .{ p, id }));
    } else if (!row.folder) ui.with(.{ .key = .from("file"), .icon = .from("file-code"), .tone = if (p.isEdited(row)) .main else .quiet }).text(.empty);
    ui.with(.{ .key = .from("name"), .grow = 1, .cut = true, .tone = p.toneOf(row) }).text(.from(row.name()));
    const note = p.noteOf(a, row);
    if (note.text.len > 0) ui.with(.{ .key = .from("note"), .tone = note.tone }).text(.from(note.text));
}

fn run(p: *Files, id: []const u8) void {
    p.did(p.shared.tweaks.api.run(.from(id)).check());
}

fn setOn(p: *Files, id: []const u8, on: bool) void {
    p.did(p.shared.tweaks.api.setOn(.from(id), on).check());
}

fn isEdited(p: *const Files, row: *const Tree.Row) bool {
    return std.mem.eql(u8, row.path, p.shared.editing.get());
}

fn toneOf(p: *const Files, row: *const Tree.Row) Ui.Tone {
    const is_picked = p.at == row.key();
    if (row.tweak) |t| return if (t.state == .failed) .danger else if (t.kind == .group) .second else if (is_picked) .plain else .soft;
    return if (row.folder or is_picked or p.isEdited(row)) .plain else .soft;
}

const Note = struct { text: []const u8 = "", tone: Ui.Tone = .quiet };

/// The text at the right of a row: its state, or else its key.
fn noteOf(p: *const Files, a: std.mem.Allocator, row: *const Tree.Row) Note {
    if (row.folder) return .{};
    if (row.tweak) |t| return switch (t.state) {
        .failed => .{ .text = "failed", .tone = .danger },
        .starting => .{ .text = "starting" },
        .stopping => .{ .text = "stopping" },
        else => .{ .text = p.tweak.keyOf(a, t) },
    };
    const problems = p.shared.checks.count(row.path);
    if (problems > 0) return .{ .text = std.fmt.allocPrint(a, "{d} problem{s}", .{ problems, if (problems == 1) "" else "s" }) catch "", .tone = .danger };
    const one = p.shared.running.of(row.path) orelse return if (p.shared.starts.has(row.path)) .{ .text = "runs at start" } else .{};
    if (one.state == .failed) return .{ .text = "failed", .tone = .danger };
    // Its tweaks say which of them are on
    if (p.shared.tweaks.has(row.path)) return .{};
    return .{ .text = if (one.state == .running) "running" else "starting", .tone = if (one.state == .running) .success else .quiet };
}

fn setPicks(p: *Files, all: skry.ConstSlice(u64)) void {
    p.shows = null;
    p.at = if (all.len > 0) all.slice()[@intCast(all.len - 1)] else null;
}

fn opened(p: *Files, key: u64) void {
    const row = p.rowAt(key) orelse return;
    if (row.folder) p.fold(key) else p.goTo(row);
}

fn setFolded(p: *Files, key: u64, _: bool) void {
    p.fold(key);
}

fn fold(p: *Files, key: u64) void {
    if (!p.folded.remove(key)) p.folded.put(p.shared.a, key, {}) catch return;
    p.stale = true;
    p.read() catch {};
}

/// Its file, at its line if it's a tweak.
fn goTo(p: *Files, row: Tree.Row) void {
    p.shared.edit = .{ .path = row.path, .problem = if (row.tweak) |t| (if (placeIn(t, row.path)) |at| .{ .file = at.file, .line = at.line, .message = .empty } else null) else null };
}

/// Dropping one on another puts it next to that, in the group they share.
fn drop(p: *Files, key: u64, to: u64, place: Ui.RowPlace) void {
    const moved = (p.rowAt(key) orelse return).tweak orelse return;
    const at = (p.rowAt(to) orelse return).tweak orelse return;
    p.did(p.shared.tweaks.drop(moved, at, place == .after));
}

/// Shows an error if it failed.
fn did(p: *Files, result: anyerror!void) void {
    if (result) p.problem.clear() else |err| p.failed(p.shared.why(err));
}

/// Shows and selects the tweak with this id.
pub fn seek(p: *Files, id: []const u8) void {
    const all = &p.shared.tweaks;
    const t = all.of(id) orelse return;
    if (t.places.len == 0) return;
    const path = t.places.slice()[0].file.slice();
    for (path, 0..) |letter, i| if (letter == '/') {
        _ = p.folded.remove(Tree.pathKey(path[0..i], true));
    };
    _ = p.folded.remove(Tree.pathKey(path, false));
    var in = all.of(t.parent.slice());
    while (in) |group| : (in = all.of(group.parent.slice())) _ = p.folded.remove(Tree.tweakKey(path, group.id.slice()));
    p.stale = true;
    p.pick(Tree.tweakKey(path, id));
    p.tweak.show(id);
    p.shared.inspect(p.inspected());
    p.shared.inspecting = true;
    p.shared.raise = &p.view.page;
}

fn inspected(p: *Files) Shared.Inspected {
    return .{ .ctx = p, .page = &p.view.page, .build = inspect };
}

fn inspect(ctx: *anyopaque, a: std.mem.Allocator, ui: Ui.View) !void {
    const p: *Files = @ptrCast(@alignCast(ctx));
    try p.tweak.build(a, ui, null);
}

fn picked(p: *const Files) ?Tree.Row {
    return p.rowAt(p.at orelse return null);
}

fn rowAt(p: *const Files, key: u64) ?Tree.Row {
    const i = std.mem.findScalar(u64, p.keys.items, key) orelse return null;
    return if (i < p.tree.rows.items.len) p.tree.rows.items[i] else null;
}

fn commands(p: *Files, a: std.mem.Allocator, ui: Ui.View) !void {
    const row = p.picked();
    const file = if (row) |x| !x.folder and x.tweak == null else false;
    const path = if (row) |x| x.tweak == null else false;
    if (if (row) |x| x.tweak else null) |t| {
        try p.tweak.put(a, ui, t);
        ui.line();
    }
    ui.with(.{ .enabled = if (row) |x| !x.folder else false }).command(.from("Open"), .empty, .init(p, openPicked));
    if (file and p.shared.running.canRun(row.?.path)) {
        const one = p.shared.running.of(row.?.path);
        const is_on = if (one) |x| x.state != .failed else false;
        const has_tweaks = p.shared.tweaks.has(row.?.path);
        // Does the same as its page, which may not be open
        ui.with(.{ .enabled = is_on or !has_tweaks }).command(.from(if (has_tweaks) "Apply" else "Run"), p.shared.runKeys(), .init(p, runPicked));
        ui.with(.{ .enabled = is_on }).command(.from(if (has_tweaks) "Turn off" else "Stop"), .empty, .init(p, stopPicked));
    }
    const starts = file and p.shared.starts.has(row.?.path);
    const can_start = starts or (file and p.shared.running.canRun(row.?.path) and !p.shared.tweaks.has(row.?.path));
    ui.with(.{ .on = starts, .enabled = can_start, .tip = .from("Run whenever the game starts") }).command(.from("Run at start"), .empty, .init(p, startPicked));
    ui.with(.{ .enabled = p.shared.tweaks.anyOn() }).command(.from("Turn all off"), .empty, .init(p, allOff));
    ui.line();
    ui.command(.from("New file..."), p.shared.keys.any.now.newFile, .init(p, askNew));
    ui.with(.{ .enabled = path }).command(.from("Rename..."), p.shared.keys.panel.now.change, try handlers.press(a, start, .{ p, Asking.rename }));
    ui.with(.{ .enabled = path, .tone = .danger }).command(.from("Remove..."), p.shared.keys.panel.now.delete, try handlers.press(a, start, .{ p, Asking.remove }));
    if (p.asking != .nothing) ui.command(.from("Cancel"), fixed("Escape"), .init(p, cancel));
    ui.line();
    ui.with(.{ .enabled = row != null }).command(.from("Copy path"), p.shared.keys.panel.now.copy, .init(p, copyPath));
}

fn openPicked(p: *Files) void {
    if (p.picked()) |row| p.goTo(row);
}

fn runPicked(p: *Files) void {
    if (p.picked()) |row| p.shared.running.scripts.run(.from(row.path));
}

fn stopPicked(p: *Files) void {
    if (p.picked()) |row| p.shared.running.scripts.stop(.from(row.path));
}

fn startPicked(p: *Files) void {
    if (p.picked()) |row| p.did(p.shared.starts.set(row.path, !p.shared.starts.has(row.path)));
}

fn allOff(p: *Files) void {
    p.shared.tweaks.api.allOff();
}

fn copyPath(p: *Files) void {
    if (p.picked()) |row| p.shared.copy(row.path);
}

// What it asks, over its list

/// Asks for a new one, in the selected folder or the selected file's.
pub fn askNew(p: *Files) void {
    p.new.ask(if (p.picked()) |x| (if (x.folder) x.path else std.fs.path.dirnamePosix(x.path) orelse "") else "");
}

fn start(p: *Files, what: Asking) void {
    const a = p.shared.a;
    p.problem.clear();
    const path = if (p.picked()) |x| x.path else "";
    p.of_path.set(a, path) catch return;
    p.typed.set(a, path) catch return;
    p.asking = what;
    p.asked += 1;
}

fn ask(p: *Files, a: std.mem.Allocator, in: Ui.View) !void {
    const ui = in.with(.{ .key = .from("asking"), .padding = 8, .spacing = 6 }).column();
    const is_remove = p.asking == .remove;
    if (is_remove) ui.with(.{ .tone = .soft }).text(.from(try std.fmt.allocPrint(a, "Remove {s}?", .{p.of_path.get()}))) else ui.with(.{ .key = .from(std.mem.asBytes(&p.asked)), .on = true }).field(.empty, .from(p.typed.get()), .init(p, setTyped), .init(p, entered), .none);
    if (p.problem.get().len > 0) ui.with(.{ .key = .from("why"), .tone = .danger }).text(.from(p.problem.get()));
    const buttons = ui.with(.{ .key = .from("answers"), .spacing = 6 }).row();
    buttons.with(.{ .tone = if (is_remove) .danger else .main, .enabled = is_remove or p.typed.get().len > 0 }).button(.from(if (is_remove) "Remove" else "Rename"), .init(p, finish));
    buttons.button(.from("Cancel"), .init(p, cancel));
}

fn setTyped(p: *Files, text: skry.String) void {
    p.typed.set(p.shared.a, text.slice()) catch {};
}

fn entered(p: *Files, text: skry.String) void {
    p.setTyped(text);
    if (text.len > 0) p.finish();
}

fn finish(p: *Files) void {
    p.answer() catch |err| {
        p.problem.set(p.shared.a, switch (err) {
            error.There => "that name is taken",
            else => p.shared.why(err),
        }) catch {};
        p.asked += 1;
    };
}

fn cancel(p: *Files) void {
    p.asking = .nothing;
    p.problem.clear();
}

fn answer(p: *Files) !void {
    const project = p.shared.api.project();
    const a = p.shared.a;
    switch (p.asking) {
        .nothing => return,
        .remove => {
            for (p.paths) |path| if (p.isIn(path)) {
                project.remove(.from(path));
                try p.shared.starts.moved(path, null);
                p.shared.starts.follow();
            };
        },
        .rename => {
            const to = p.typed.get();
            const from = p.of_path.get();
            if (std.mem.eql(u8, to, from)) {
                p.asking = .nothing;
                return;
            }
            // Free every new position before moving any
            for (p.paths) |path| if (p.isIn(path)) {
                const there = try std.mem.concat(a, u8, &.{ to, path[from.len..] });
                defer a.free(there);
                if (p.has(there)) return error.There;
            };
            for (p.paths) |path| if (p.isIn(path)) {
                const there = try std.mem.concat(a, u8, &.{ to, path[from.len..] });
                defer a.free(there);
                const text = try a.dupe(u8, (try project.read(.from(path)).get()).slice());
                defer a.free(text);
                try project.write(.from(there), .from(text)).check();
                project.remove(.from(path));
                p.shared.renamed(path, there);
                try p.shared.starts.moved(path, there);
                p.shared.starts.follow();
            };
        },
    }
    p.asking = .nothing;
}

/// It's the one being asked about, or inside it.
fn isIn(p: *const Files, path: []const u8) bool {
    const of_ = p.of_path.get();
    return std.mem.startsWith(u8, path, of_) and (path.len == of_.len or path[of_.len] == '/');
}

pub fn has(p: *const Files, path: []const u8) bool {
    for (p.paths) |x| if (std.ascii.eqlIgnoreCase(x, path)) return true;
    return false;
}
