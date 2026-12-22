//! The File menu: save, clear, import and export, with their dialogs. Tool thread only.

const std = @import("std");
const lib_view = @import("lib_view");
const handlers = lib_view.handlers;
const copied = @import("lib_memory").copied;
const wraith = @import("wraith");
const Edits = @import("Edits.zig");
const Shared = @import("Shared.zig");
const units = @import("units.zig");
const Ui = @import("wraith_ui").Wraith.Ui;
const W = wraith.Wraith;
const String = wraith.skry.String;
const Text = lib_view.Text;

const File = @This();

const Reading = wraith.Skry.Promise(wraith.skry.Result(W.PackageError, W.PluginPackage));
const Installing = wraith.Skry.Promise(Changed);
const Picked = wraith.Skry.Promise(wraith.skry.Result(W.FilesError, wraith.skry.String));
const Changed = wraith.skry.Result(W.CatalogError, wraith.skry.Slice(W.PluginChange));

shared: *Shared,
asking: Asking = .nothing,

/// What to do once it's saved or discarded.
then: Then = .empty,

/// The package's path, as typed. Remembered for the next time.
path: Text = .{},

/// What the project's a package as.
title: Text = .{},
name: Text = .{},
version: Text = .{},

/// How many times the first of them has been focused.
asked: u32 = 0,

reading: Reading = .none,
installing: Installing = .none,

/// The package's path, being picked.
picking: Picked = .none,

/// It's what the project depends on that's being installed, not `package`.
is_needed: bool = false,

/// The package to confirm, if it's one, in `arena`.
arena: std.heap.ArenaAllocator,
package: ?W.PluginPackage = null,

/// What to confirm has, and which of its paths are also in the project, in `arena` or the project's.
import: Edits.Import = .{},
both: []const []const u8 = &.{},

/// There's nothing in the project to add it to.
is_first: bool = false,

/// The project's files become its.
takes: bool = false,

/// Why the last couldn't be, else empty, or how it went.
problem: Text = .{},
told: Text = .{},

/// The game's title, once it's known.
game: Text = .{},

const Then = enum {
    empty,
    revert,

    /// It becomes `import`.
    import,
};

const Asking = enum {
    nothing,

    /// Whether what isn't saved can go.
    unsaved,

    /// Which file.
    open,

    /// Whether to install a package or edit it.
    package,

    /// Whether it's added to the project or replaces it.
    editing,
    exporting,

    /// It's done, with something to say of it.
    told,

    /// It failed, which is shown until it's closed.
    failed,
};

pub fn init(shared: *Shared) File {
    return .{ .shared = shared, .arena = .init(shared.a) };
}

pub fn deinit(f: *File) void {
    if (f.reading.table != null) f.reading.drop();
    if (f.installing.table != null) f.installing.drop();
    if (f.picking.table != null) f.picking.drop();
    f.arena.deinit();
    for ([_]*Text{ &f.path, &f.title, &f.name, &f.version, &f.problem, &f.told, &f.game }) |t| t.deinit();
}

/// The package is done with.
fn drop(f: *File) void {
    f.package = null;
    f.import = .{};
    f.both = &.{};
    _ = f.arena.reset(.free_all);
}

fn isIdle(f: *const File) bool {
    return !f.shared.project.isBusy() and f.installing.table == null and f.reading.table == null;
}

pub fn commands(f: *File, a: std.mem.Allocator, ui: Ui.View) !void {
    const idle = f.isIdle();
    const unsaved = f.shared.project.unsaved();
    ui.with(.{ .enabled = idle, .tip = .from("Empty") }).command("New project", f.shared.keys.any.now.newProject.slice(), try handlers.press(a, want, .{ f, Then.empty }));
    ui.with(.{ .enabled = idle, .tip = .from("") }).command("New file...", f.shared.keys.any.now.newFile.slice(), .init(f, newFile));
    ui.line();
    ui.with(.{ .enabled = idle and unsaved }).command("Save", f.shared.keys.any.now.save.slice(), .init(f, saveFirst));
    ui.with(.{ .enabled = idle and unsaved }).command("Revert to saved", &.{}, try handlers.press(a, want, .{ f, Then.revert }));
    ui.line();
    ui.with(.{ .enabled = idle, .tip = .from("Add a file to the project, or start from it") }).command("Import...", f.shared.keys.any.now.importFile.slice(), try handlers.press(a, ask, .{ f, Asking.open }));
    ui.with(.{ .enabled = idle, .tip = .from("Save the project as a .wrp to share") }).command("Export...", f.shared.keys.any.now.exportProject.slice(), .init(f, askExport));
}

fn newFile(f: *File) void {
    f.shared.new_file = true;
}

/// If there's anything to save.
pub fn save(f: *File) void {
    if (f.isIdle() and f.shared.project.unsaved()) f.start(.save);
}

/// What replaces all there is, so it asks first if that isn't saved.
fn want(f: *File, what: Then) void {
    f.then = what;
    if (!f.shared.project.unsaved()) return f.go();
    f.problem.clear();
    f.asking = .unsaved;
}

/// On to `then`.
fn go(f: *File) void {
    f.asking = .nothing;
    switch (f.then) {
        .revert => f.start(.revert),
        .empty => f.shared.project.clear() catch |err| f.fail(err),
        .import => f.finish(if (f.shared.project.become(f.import)) |_| 0 else |err| err),
    }
}

fn ask(f: *File, what: Asking) void {
    f.problem.clear();
    f.asking = what;
    f.asked +%= 1;
}

fn askExport(f: *File) void {
    var arena: std.heap.ArenaAllocator = .init(f.shared.a);
    defer arena.deinit();
    f.fill(arena.allocator()) catch |err| return f.fail(err);
    f.ask(.exporting);
}

fn fill(f: *File, x: std.mem.Allocator) !void {
    const a = f.shared.a;
    const is = f.shared.project.identity(x);
    try f.name.set(a, is.name);
    try f.version.set(a, if (is.version.len > 0) is.version else "1.0.0");
    const plugin = (f.shared.api.project().plugin() catch null) orelse return f.title.set(a, f.game.get());
    const called = plugin.title.slice();
    try f.title.set(a, called);
}

fn start(f: *File, what: Edits.Doing) void {
    f.problem.clear();
    f.shared.project.start(what, f.path.get()) catch |err| f.fail(err);
}

/// Shows the error in the open dialog, or in its own.
pub fn fail(f: *File, err: anyerror) void {
    f.problem.set(f.shared.a, f.shared.why(err)) catch {};
    switch (f.asking) {
        .open, .package, .editing, .exporting => f.asked +%= 1,
        else => f.asking = .failed,
    }
}

/// Cleans up the typed path, and adds `.wrp` if there's no extension. Explorer copies paths in quotes.
fn settlePath(f: *File) !void {
    const a = f.shared.a;
    const typed = std.mem.trim(u8, f.path.get(), " \"");
    const whole = try std.mem.concat(a, u8, &.{ typed, if (std.fs.path.extension(typed).len > 0) "" else ".wrp" });
    defer a.free(whole);
    try f.path.set(a, whole);
}

fn read(f: *File) void {
    if (!f.isReady()) return;
    f.problem.clear();
    f.settlePath() catch |err| return f.fail(err);
    f.drop();
    if (!std.ascii.eqlIgnoreCase(std.fs.path.extension(f.path.get()), ".wrp")) return f.start(.import);
    f.reading = f.shared.api.plugins().readPackage(f.path.get());
}

fn exportIt(f: *File) void {
    if (!f.isReady()) return;
    f.settlePath() catch |err| return f.fail(err);
    const version = std.mem.trim(u8, f.version.get(), " ");
    f.shared.project.identify(f.title.get(), .{ .name = std.mem.trim(u8, f.name.get(), " "), .version = version }) catch |err| return f.fail(err);
    f.start(.exportTo);
}

/// Asks for the path of what's imported or exported.
fn browse(f: *File) void {
    if (!f.isIdle() or f.picking.table != null) return;
    f.startBrowse() catch |err| f.fail(err);
}

fn startBrowse(f: *File) !void {
    var arena: std.heap.ArenaAllocator = .init(f.shared.a);
    defer arena.deinit();
    const a = arena.allocator();
    const wrp: W.FileKind = .{ .name = .from("Plugins"), .extensions = .from(&[_]String{.from("wrp")}) };
    const saves = f.asking == .exporting;
    const typed = std.mem.trim(u8, f.path.get(), " \"");
    const start_at = if (typed.len > 0 or !saves) typed else f.name.get();
    f.picking = f.shared.api.files().pickPathAsync(.{
        .what = if (saves) .save else .open,
        .title = .from(f.heading()),
        .kinds = .from(if (saves) try a.dupe(W.FileKind, &.{wrp}) else try f.shared.project.importers.kindsWith(a, wrp)),
        .start = .from(start_at),
        .tag = .from("wrp"),
    });
}

fn gotPath(f: *File) void {
    const p = f.picking;
    f.picking = .none;
    defer p.drop();
    var out: wraith.skry.Result(W.FilesError, String) = undefined;
    const path: anyerror!String = if (p.take(&out)) |_| out.get() else |err| err;
    const picked = (path catch |err| return f.fail(err)).optional() orelse return;
    f.path.set(f.shared.a, picked) catch |err| f.fail(err);
}

fn installIt(f: *File) void {
    f.problem.clear();
    f.is_needed = false;
    f.installing = f.shared.api.plugins().installPackage(f.path.get());
}

/// Its files are to be the project's.
fn edit(f: *File) void {
    if (f.is_first) return f.startFresh();
    f.problem.clear();
    f.asking = .editing;
}

fn merge(f: *File) void {
    f.finish(f.shared.project.merge(f.import, f.takes));
}

/// Imported, with how many address names were taken.
fn finish(f: *File, how: anyerror!usize) void {
    const taken = how catch |err| return f.fail(err);
    f.asking = .nothing;
    defer f.drop();
    if (f.import.depends.len > 0) {
        f.is_needed = true;
        f.installing = f.shared.api.plugins().installNeeded(f.import.depends);
    }
    const said = f.import.said;
    if (taken == 0) return if (said.len > 0) f.tell("{s}", .{said});
    f.tell("Removed {d} address names the project already uses.{s}{s}", .{ taken, if (said.len > 0) "\n" else "", said });
}

fn startFresh(f: *File) void {
    if (!f.is_first) return f.want(.import);
    f.then = .import;
    f.go();
}

fn tell(f: *File, comptime fmt: []const u8, args: anytype) void {
    const text = std.fmt.allocPrint(f.shared.a, fmt, args) catch return;
    defer f.shared.a.free(text);
    f.told.set(f.shared.a, text) catch return;
    f.asking = .told;
}

/// Checks running operations, each frame.
pub fn follow(f: *File) void {
    if (f.shared.project.ended()) |how| f.did(how);
    if (f.reading.table != null and f.reading.settled()) f.took() catch |err| f.fail(err);
    if (f.picking.table != null and f.picking.settled()) f.gotPath();
    if (f.installing.table == null or !f.installing.settled()) return;
    const p = f.installing;
    f.installing = .none;
    defer p.drop();
    var out: Changed = undefined;
    const changes: anyerror!wraith.skry.Slice(W.PluginChange) = if (p.take(&out)) |_| out.get() else |err| err;
    if (f.is_needed) return f.gotNeeded(changes) catch |err| f.fail(err);
    f.installed(changes catch |err| return f.fail(err)) catch |err| return f.fail(err);
    f.drop();
}

/// Says what the project needed that wasn't here, after anything still said of the import.
fn gotNeeded(f: *File, changes: anyerror!wraith.skry.Slice(W.PluginChange)) !void {
    var arena: std.heap.ArenaAllocator = .init(f.shared.a);
    defer arena.deinit();
    const a = arena.allocator();
    const before = if (f.asking == .told) try std.fmt.allocPrint(a, "{s}\n", .{f.told.get()}) else "";
    const all = changes catch |err| return f.tell("{s}Can't install what it needs: {s}", .{ before, try a.dupe(u8, f.shared.why(err)) });
    if (all.len == 0) return;
    const ids = try a.alloc([]const u8, all.len);
    for (all.slice(), ids) |x, *id| id.* = x.id.slice();
    f.tell("{s}Installed what it needs: {s}.", .{ before, try std.mem.join(a, ", ", ids) });
}

/// Says it is, and what it needed that wasn't.
fn installed(f: *File, changes: wraith.skry.Slice(W.PluginChange)) !void {
    var arena: std.heap.ArenaAllocator = .init(f.shared.a);
    defer arena.deinit();
    const a = arena.allocator();
    const p = &f.package.?;
    var others: std.ArrayList([]const u8) = .empty;
    for (changes.slice()) |x| if (!std.mem.eql(u8, x.id.slice(), p.id.slice())) try others.append(a, x.id.slice());
    const listed = try std.mem.join(a, ", ", others.items);
    f.tell("Installed {s}{s}{s}.", .{ p.plugin.title.slice(), if (listed.len > 0) ", and what it needs: " else "", listed });
}

fn did(f: *File, how: anyerror!void) void {
    how catch |err| return f.fail(err);
    // Save first, then continue with the action
    if (f.asking == .unsaved and f.shared.project.doing == .save) return f.go();
    if (f.shared.project.doing == .import) {
        f.import = f.shared.project.imported;
        return f.confirm() catch |err| f.fail(err);
    }
    f.asking = .nothing;
}

/// Asks what to do with `import`.
fn confirm(f: *File) !void {
    f.takes = false;
    f.is_first = f.shared.project.isEmpty();
    f.both = try f.shared.project.clashes(f.arena.allocator(), f.import);
    f.ask(if (f.package != null) .package else .editing);
}

fn took(f: *File) !void {
    const p = f.reading;
    f.reading = .none;
    defer p.drop();
    var out: wraith.skry.Result(W.PackageError, W.PluginPackage) = undefined;
    try p.take(&out);
    // It only exists until this thread gets something else
    f.package = try copied(f.arena.allocator(), try out.get());
    f.import = try Edits.fromPackage(f.arena.allocator(), &f.package.?);
    try f.confirm();
}

/// Empty without the memory for it.
pub fn gameName(f: *File) []const u8 {
    if (f.game.get().len == 0) f.nameGame() catch {};
    return f.game.get();
}

fn nameGame(f: *File) !void {
    const about = f.shared.api.about();
    const install = if (about.install.get()) |in| in.name.slice() else "";
    try f.game.set(f.shared.a, if (install.len > 0) install else std.fs.path.stem(about.exe.slice()));
}

// Dialogs

const wide = 480;
const label_w = 60;

/// Covers everything while it's open. `a` lasts until the next build.
pub fn build(f: *File, a: std.mem.Allocator, ui: Ui.View) !void {
    if (f.asking == .nothing) return;
    const d = ui.with(.{ .key = .from(@tagName(f.asking)), .width = wide }).dialog(f.heading(), .init(f, cancel));
    const body: Body = .{ .f = f, .a = a, .ui = d };
    body.say(.soft, f.says(a));
    body.say(.soft, f.saysBoth(a));
    if (f.asking == .exporting) {
        try body.line("Title", "Like Fun tools", &f.title, true);
        try body.line("Name", "Like Example.Tools. Has to be unique", &f.name, false);
        try body.line("Version", "1.0.0", &f.version, false);
    }
    if (f.asking == .open or f.asking == .exporting) try body.line("File", "C:\\games\\example.wrp", &f.path, f.asking == .open);
    if (f.asking == .editing and f.both.len > 0) d.toggle("Replace existing", f.takes, .init(f, setTakes));
    body.say(.danger, f.problem.get());
    const row = d.with(.{ .key = .from("answers"), .spacing = 6 }).row();
    // Shown while it's busy
    row.with(.{ .key = .from("busy"), .grow = 1, .tone = .quiet }).text(if (f.isIdle()) "" else "Working...");
    f.answers(row);
}

const Body = struct {
    f: *File,
    a: std.mem.Allocator,
    ui: Ui.View,

    fn say(b: *const Body, tone: Ui.Tone, text: []const u8) void {
        if (text.len > 0) b.ui.with(.{ .tone = tone }).text(text);
    }

    /// The first has the keyboard each time it's asked for.
    fn line(b: *const Body, label: []const u8, hint: []const u8, text: *Text, first: bool) !void {
        const row = b.ui.with(.{ .key = .from(label) }).row();
        row.with(.{ .width = label_w, .tone = .soft }).text(label);
        const key = if (first) units.say(b.a, "asked {d}", .{b.f.asked}) else "text";
        row.with(.{ .key = .from(key), .grow = 1, .on = first }).field(hint, text.get(), try handlers.typed(b.a, setText, .{ b.f, text }), .init(b.f, entered), .none);
        if (text == &b.f.path) row.with(.{ .key = .from("browse"), .icon = .from("folder"), .tip = .from("Browse"), .enabled = b.f.isIdle() }).button("", .init(b.f, browse));
    }
};

fn setText(f: *File, text: *Text, to: []const u8) void {
    text.set(f.shared.a, to) catch {};
}

fn setTakes(f: *File, on: bool) void {
    f.takes = on;
}

fn entered(f: *File, _: []const u8) void {
    if (f.asking == .open) f.read() else f.exportIt();
}

/// Everything needed is filled in.
fn isReady(f: *const File) bool {
    if (!f.isIdle() or f.path.get().len == 0) return false;
    return f.asking != .exporting or (f.name.get().len > 0 and f.title.get().len > 0);
}

/// Not while it's under way.
fn cancel(f: *File) void {
    if (!f.isIdle()) return;
    f.asking = .nothing;
    f.drop();
}

fn heading(f: *const File) []const u8 {
    return switch (f.asking) {
        .unsaved => if (f.then == .revert) "REVERT?" else "SAVE CHANGES?",
        .open => "IMPORT",
        .package => "INSTALL OR EDIT",
        .editing => "EDIT",
        .exporting => "EXPORT THE PROJECT",
        .told => "IMPORTED",
        else => "FAILED",
    };
}

fn says(f: *const File, a: std.mem.Allocator) []const u8 {
    return switch (f.asking) {
        .unsaved => if (f.then == .revert) "You'll lose your unsaved changes." else "You'll lose your changes if you don't save them.",
        .open => units.say(a, "Full path of a plugin (.wrp){s}.", .{f.shared.project.importers.listed(a) catch ""}),
        .package, .editing => f.describes(a) catch "",
        .exporting => "Exports a .wrp you can import or share.",
        .told => f.told.get(),
        else => "",
    };
}

fn describes(f: *const File, a: std.mem.Allocator) ![]const u8 {
    const in = f.import;
    var out: std.ArrayList(u8) = .empty;
    try out.appendSlice(a, in.title);
    if (f.package) |*p| {
        try out.print(a, " {s}", .{p.version.slice()});
        if (p.plugin.author.optional()) |x| try out.print(a, ", by {s}", .{x});
        if (p.plugin.summary.optional()) |x| try out.print(a, "\n{s}", .{x});
    }
    try out.print(a, "\nContains {s}", .{units.say(a, "{d} file{s}", .{ in.files.len, if (in.files.len == 1) "" else "s" })});
    if (in.rows.len > 0) try out.print(a, " and {s}", .{units.say(a, "{d} address{s}", .{ in.rows.len, if (in.rows.len == 1) "" else "es" })});
    for (in.wrs, 0..) |s, i| try out.print(a, "{s}{s}", .{ if (i == 0) ", runs " else if (i + 1 == in.wrs.len) " and " else ", ", s });
    try out.appendSlice(a, ".");
    for (in.depends, 0..) |d, i| try out.print(a, "{s}{s}", .{ if (i == 0) "\nNeeds " else ", ", d.id.slice() });
    if (in.depends.len > 0) try out.appendSlice(a, ".");
    if (f.asking != .package) return out.items;
    try out.appendSlice(a, if (f.canEdit()) "\nOnly install plugins from people you trust." else "\nIt has compiled code, so you can only install it. That code can do anything on your PC, so only install it if you trust who made it.");
    if (f.package) |*p| if (p.installed.optional()) |x| try out.print(a, "\nReplaces the installed {s}.", .{if (x.len > 0) x else "one"});
    return out.items;
}

fn saysBoth(f: *const File, a: std.mem.Allocator) []const u8 {
    if (f.asking != .editing or f.both.len == 0) return "";
    const listed = std.mem.join(a, ", ", f.both) catch return "";
    return units.say(a, "The project already has a different {s}.{s}", .{ listed, if (f.takes) " Your changes to it will be lost." else "" });
}

/// A built package has nothing to edit.
fn canEdit(f: *const File) bool {
    const p = if (f.package) |*x| x else return true;
    return p.plugin.native.get() == null and p.plugin.dotnet.get() == null;
}

fn answers(f: *File, row: Ui.View) void {
    const idle = f.isIdle();
    switch (f.asking) {
        .unsaved => if (f.then == .revert) {
            row.with(.{ .tone = .danger, .enabled = idle }).button("Revert", .init(f, go));
        } else {
            row.with(.{ .tone = .main, .enabled = idle }).button("Save", .init(f, saveFirst));
            row.with(.{ .tone = .danger, .enabled = idle }).button("Don't save", .init(f, go));
        },
        .open => row.with(.{ .tone = .main, .enabled = f.isReady() }).button("Next", .init(f, read)),
        .package => {
            row.with(.{ .tone = .main, .enabled = idle, .tip = .from("Runs as its own plugin, with what it needs") }).button("Install", .init(f, installIt));
            row.with(.{ .enabled = idle and f.canEdit(), .tip = .from("Copies its files into the project") }).button("Edit", .init(f, edit));
        },
        .editing => if (f.is_first) {
            row.with(.{ .tone = .main, .enabled = idle, .tip = .from("Copies its files so you can edit them") }).button("Import", .init(f, startFresh));
        } else {
            row.with(.{ .tone = .main, .enabled = idle, .tip = .from("Keeps what's in the project") }).button("Add to the project", .init(f, merge));
            row.with(.{ .enabled = idle, .tip = .from("Replaces everything in the project") }).button("Start fresh", .init(f, startFresh));
        },
        .exporting => row.with(.{ .tone = .main, .enabled = f.isReady() }).button("Export", .init(f, exportIt)),
        else => {},
    }
    row.with(.{ .key = .from("cancel"), .enabled = idle }).button(if (f.asking == .failed or f.asking == .told) "Close" else "Cancel", .init(f, cancel));
}

fn saveFirst(f: *File) void {
    f.start(.save);
}
