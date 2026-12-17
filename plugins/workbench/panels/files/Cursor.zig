//! What's at the cursor in an open file, for the Inspector: a tweak and its value, or a declaration.

const std = @import("std");
const copied = @import("lib_memory").copied;
const Declarations = @import("../declarations/Declarations.zig");
const Declared = @import("../declarations/Inspector.zig");
const Listing = @import("../declarations/Listing.zig");
const Facts = @import("../../places/Facts.zig");
const Shared = @import("../../Shared.zig");
const Source = @import("Source.zig");
const Tweak = @import("Tweak.zig");
const Written = @import("Written.zig");
const units = @import("../../units.zig");
const Ui = @import("wraith_ui").Wraith.Ui;
const W = @import("wraith").Wraith;

const Cursor = @This();

shared: *Shared,

/// Its file.
file: File,

/// The panel listing the project's types, and the lookups for a type that's shown.
from: *Declarations,
group: W.TaskGroup = .none,
made: ?Declared = null,

/// Of `from`, when its answers were last looked at.
copies: u32 = 0,
tweak: Tweak,
written: Written,

/// Holds `parts`: the cursor's parents, outermost first. Between declarations it stays on the last one.
arena: std.heap.ArenaAllocator,
parts: []const W.SyntaxPart = &.{},

/// The file's version and caret at the last check, and the text `parts` are from.
changes: ?u32 = null,
caret: u32 = 0,
read: u32 = 0,

pub const File = struct {
    ctx: *anyopaque,
    source: *Source,

    /// Called after it edits `source`.
    changed: *const fn (ctx: *anyopaque) void,
};

pub fn init(shared: *Shared, file: File, from: *Declarations) Cursor {
    return .{ .shared = shared, .file = file, .from = from, .tweak = .{ .shared = shared }, .written = .{ .shared = shared }, .arena = .init(shared.a) };
}

pub fn deinit(x: *Cursor) void {
    // Waits for running lookups
    if (x.group.table != null) x.group.drop();
    if (x.made) |*one| one.deinit();
    x.tweak.deinit();
    x.written.deinit();
    x.arena.deinit();
}

/// Skry's in files of this name.
pub fn reads(path: []const u8) bool {
    return std.ascii.endsWithIgnoreCase(path, ".skry") or std.ascii.endsWithIgnoreCase(path, ".wrs");
}

/// As the file's in use.
pub fn follow(x: *Cursor) void {
    const b = x.file.source;
    const caret = b.caret();
    if (x.changes == b.changes and x.caret == caret) return;
    // Apply typed text first, as it's for the old one
    if (x.written.isBusy()) return;
    x.changes = b.changes;
    x.caret = caret;
    // With a syntax error, it stays as it was
    const found = (x.shared.api.syntax().around(.from(b.text.items), caret).get() catch return).slice();
    if (found.len == 0) return;
    const was = if (x.last()) |p| std.hash.Wyhash.hash(0, p.name.slice()) else 0;
    _ = x.arena.reset(.retain_capacity);
    x.parts = &.{};
    const parts = x.arena.allocator().alloc(W.SyntaxPart, found.len) catch return;
    for (parts, found) |*to, one| to.* = copied(x.arena.allocator(), one) catch return;
    x.parts = parts;
    x.read = b.changes;
    if (was != std.hash.Wyhash.hash(0, x.last().?.name.slice())) x.written.clear();
}

/// Each frame, before anything's drawn.
pub fn step(x: *Cursor) void {
    x.written.unseen +|= 1;
}

fn last(x: *const Cursor) ?*const W.SyntaxPart {
    return if (x.parts.len > 0) &x.parts[x.parts.len - 1] else null;
}

/// The closest tweak, group or action around it.
pub fn tweakAt(x: *const Cursor, a: std.mem.Allocator, path: []const u8) ?*const W.TweakInfo {
    var i = x.parts.len;
    while (i > 0) {
        i -= 1;
        if (x.parts[i].kind != .namespace and x.parts[i].kind != .function) continue;
        const id = std.fmt.allocPrint(a, "{s}/{s}", .{ path, x.parts[i].name.slice() }) catch return null;
        std.mem.replaceScalar(u8, id[path.len..], '.', '/');
        // A group's has no file
        if (x.shared.tweaks.of(id) orelse x.shared.tweaks.of(id[path.len..])) |t| return t;
    }
    return null;
}

/// The full name of the closest named parent, or empty.
pub fn name(x: *const Cursor) []const u8 {
    var i = x.parts.len;
    while (i > 0) {
        i -= 1;
        if (x.parts[i].kind != .code) return x.parts[i].name.slice();
    }
    return "";
}

/// The file's at `path`.
pub fn build(x: *Cursor, a: std.mem.Allocator, ui: Ui.View, path: []const u8) !void {
    // Copy it, as opening a type may free its name
    if (x.made) |*made| try x.go(a, made);
    if (x.tweakAt(a, path)) |t| {
        x.tweak.show(t.id.slice());
        return x.tweak.build(a, ui, .{ .ctx = x, .func = more });
    }
    const part = x.last() orelse return ui.with(.{ .tone = .quiet }).text(.from("Put the cursor in a declaration to see it here."));
    if (x.declared(a, path)) |one| return x.buildDeclared(ui, one);
    const f: Facts = .init(ui, a, x.shared, null);
    const name_is = part.name.slice();
    const short = Written.shortOf(name_is);
    _ = f.heading(units.say(a, "{s} in {s}", .{ wordOf(part.kind), std.fs.path.basenamePosix(path) }), short);
    if (name_is.len > short.len) f.note(.main, name_is);
    if (part.doc.len > 0) f.note(.soft, part.doc.slice());
    if (x.unseen()) f.note(.quiet, "Fix the file's errors to see its tweak.");
    try more(x, &f);
}

/// Adds the file's declaration at the cursor to what's shown.
fn more(ctx: *anyopaque, f: *const Facts) !void {
    const x: *Cursor = @ptrCast(@alignCast(ctx));
    if (x.changeable()) |part| try x.written.build(f, part, x);
}

/// What can be changed there. It's only changed where it was read.
fn changeable(x: *const Cursor) ?*const W.SyntaxPart {
    const part = x.last() orelse return null;
    return if (x.read == x.file.source.changes and Written.has(part)) part else null;
}

/// Typed text replaces it.
pub fn typed(x: *Cursor, which: Written.Part, to: []const u8) void {
    const part = x.changeable() orelse return;
    if (x.written.set(x.file.source, part, which, to)) x.file.changed(x.file.ctx);
}

/// It says it's a tweak, and isn't known as one yet.
fn unseen(x: *const Cursor) bool {
    for (x.parts) |*p| for (p.attributes.slice()) |*one| for ([_][]const u8{ "Tweak", "Group", "Action" }) |said| {
        if (std.mem.eql(u8, Written.shortOf(one.name.slice()), said)) return true;
    };
    return false;
}

const One = struct { source: []const u8, name: []const u8 };

/// The closest parent that `Types` has from `path`, private or public. For a field, the type it's in.
fn declared(x: *Cursor, a: std.mem.Allocator, path: []const u8) ?One {
    x.from.refresh();
    const private = std.mem.concat(a, u8, &.{ Listing.project, "/", path }) catch return null;
    var i = x.parts.len;
    while (i > 0) {
        i -= 1;
        const p = &x.parts[i];
        switch (p.kind) {
            .type, .function, .variable, .constant => {},
            .field, .member => continue,
            else => return null,
        }
        for ([_][]const u8{ private, Listing.project }) |source| for ((x.from.listed.find(source) orelse continue).all) |*one| {
            if (std.mem.eql(u8, one.name.slice(), p.name.slice()) and std.mem.eql(u8, one.file.slice(), path)) return .{ .source = source, .name = p.name.slice() };
        };
    }
    return null;
}

fn buildDeclared(x: *Cursor, ui: Ui.View, one: One) !void {
    if (x.made == null) {
        x.group = x.shared.api.tasks().group();
        if (x.group.table == null) return;
        x.made = .init(x.shared, x.group);
        x.copies = x.from.copies;
    }
    const made = &x.made.?;
    if (!made.shows(one.source, one.name)) try made.show(one.source, one.name, null);
    if (x.copies != x.from.copies) x.from.forget(made, x.copies +% 1 == x.from.copies);
    x.copies = x.from.copies;
    try made.build(ui, &x.from.listed);
}

/// Opens a clicked link. This one always follows the cursor, so others open a document.
fn go(x: *Cursor, a: std.mem.Allocator, made: *Declared) !void {
    const to = made.go orelse return;
    made.go = null;
    const source = x.from.listed.whoHas(made.source.get(), to.name);
    x.shared.over = .{ .source = try a.dupe(u8, source), .name = try a.dupe(u8, to.name), .at = to.at };
}

fn wordOf(kind: W.SyntaxKind) []const u8 {
    return switch (kind) {
        .namespace => "Namespace",
        .type => "Type",
        .field => "Field",
        .member => "Member",
        .function => "Function",
        .variable => "Variable",
        .constant => "Constant",
        else => "Code",
    };
}

test {
    _ = Written;
    _ = Source;
}
