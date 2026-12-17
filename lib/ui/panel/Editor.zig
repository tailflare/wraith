//! A `Wraith.Ui.Editor`: a `CodeEditor` shared by its maker and the panel showing it. Each holds a reference.

const std = @import("std");
const os = @import("lib_os");
const skry = @import("wraith_ui").skry;
const Ui = @import("wraith_ui").Wraith.Ui;
const CodeEditor = @import("../code/CodeEditor.zig");
const Languages = CodeEditor.Languages;

const Editor = @This();

const log = std.log.scoped(.ui);

a: std.mem.Allocator,
refs: os.atomic.RefCount(u32) = .init(1),

/// Has to outlast it.
languages: *Languages,

/// Called as its maker drops it, in place of letting go of it.
dropped: ?Dropped = null,

/// Over all after it.
lock: os.sync.Mutex = .{},
code: CodeEditor,

/// The run of the last reported change.
said: u32 = 0,

/// The text last given.
given: std.ArrayList(u8) = .empty,

/// Has the marks.
marks: std.heap.ArenaAllocator,

/// The text they're on, while there are some.
marked: std.ArrayList(u8) = .empty,

pub const Dropped = struct { ctx: *anyopaque, func: *const fn (ctx: *anyopaque) void };

pub fn create(a: std.mem.Allocator, languages: *Languages, options: Ui.EditorOptions) error{OutOfMemory}!*Editor {
    const e = try a.create(Editor);
    errdefer a.destroy(e);
    const hint = try a.dupe(u8, options.hint.slice());
    errdefer a.free(hint);
    e.* = .{ .a = a, .languages = languages, .code = try .init(a, languages, "", options.text.slice()), .marks = .init(a) };
    e.code.hint = hint;
    e.code.small = !options.numbers;
    e.code.read_only = options.readOnly;
    e.code.buffer.undoes = options.undoes;
    e.code.setLanguage(languages, languages.named(options.language.slice()));
    return e;
}

/// The one `x` is, if it's one of these.
pub fn of(x: Ui.Editor) ?*Editor {
    if (x.table == null) return null;
    if (x.table != Ui.Editor.from(@as(*Editor, undefined)).table) {
        log.err("Can't show an editor that Wraith didn't make", .{});
        return null;
    }
    return @ptrCast(@alignCast(x.self.?));
}

pub fn release(e: *Editor) void {
    if (!e.refs.release()) return;
    e.a.free(e.code.hint);
    e.code.deinit();
    e.given.deinit(e.a);
    e.marks.deinit();
    e.marked.deinit(e.a);
    e.a.destroy(e);
}

/// How tall it would be with all of its text seen.
pub fn height(e: *Editor) f32 {
    e.lock.lock();
    defer e.lock.unlock();
    return e.code.height();
}

/// With `lock` held, as its text's been changed.
pub fn moveMarks(e: *Editor) void {
    const all = e.code.marks;
    if (all.len == 0) return;
    const now = e.code.buffer.text.items;
    CodeEditor.shift(@constCast(all), e.marked.items, now);
    e.marked.clearRetainingCapacity();
    e.marked.appendSlice(e.a, now) catch e.unmark();
}

fn unmark(e: *Editor) void {
    e.code.marks = &.{};
    _ = e.marks.reset(.retain_capacity);
}

/// It's as long as its text at most.
fn within(e: *const Editor, range: Ui.TextRange) CodeEditor.Buffer.Range {
    const len = e.code.buffer.len();
    const start = @min(range.start, len);
    return .{ .start = start, .end = std.math.clamp(range.end, start, len) };
}

// `Wraith.Ui.Editor`

pub fn text(e: *Editor) skry.String {
    e.lock.lock();
    defer e.lock.unlock();
    e.given.clearRetainingCapacity();
    e.given.appendSlice(e.a, e.code.buffer.text.items) catch {
        log.err("Out of memory for an editor's text", .{});
        return .empty;
    };
    return .from(e.given.items);
}

pub fn set(e: *Editor, to: skry.String) void {
    e.lock.lock();
    defer e.lock.unlock();
    const b = &e.code.buffer;
    b.set(to.slice()) catch return log.err("Out of memory for an editor's text", .{});
    b.move(b.len(), false);
    e.code.follow = true;
    e.code.completing.close();
    e.unmark();
}

pub fn replace(e: *Editor, range: Ui.TextRange, with: skry.String) void {
    e.lock.lock();
    defer e.lock.unlock();
    const r = e.within(range);
    e.code.buffer.edit(r.start, r.end, with.slice()) catch return log.err("Out of memory for an editor's text", .{});
    e.code.completing.close();
    e.moveMarks();
}

pub fn caret(e: *Editor) u32 {
    e.lock.lock();
    defer e.lock.unlock();
    return e.code.buffer.cursor;
}

pub fn selection(e: *Editor) Ui.TextRange {
    e.lock.lock();
    defer e.lock.unlock();
    const r = e.code.buffer.selection();
    return .{ .start = r.start, .end = r.end };
}

pub fn select(e: *Editor, range: Ui.TextRange) void {
    e.lock.lock();
    defer e.lock.unlock();
    const r = e.within(range);
    e.code.show(r.start, r.end);
}

pub fn mark(e: *Editor, all: skry.ConstSlice(Ui.Mark)) void {
    e.lock.lock();
    defer e.lock.unlock();
    e.unmark();
    e.tryMark(all.slice()) catch {
        e.unmark();
        log.err("Out of memory for an editor's marks", .{});
    };
}

fn tryMark(e: *Editor, all: []const Ui.Mark) error{OutOfMemory}!void {
    if (all.len == 0) return;
    const a = e.marks.allocator();
    const out = try a.alloc(CodeEditor.Mark, all.len);
    for (out, all) |*to, *one| {
        const r = e.within(one.range);
        to.* = .{ .start = r.start, .end = r.end, .level = if (one.level == .warn) .warn else .err, .said = try a.dupe(u8, one.message.slice()) };
    }
    e.marked.clearRetainingCapacity();
    try e.marked.appendSlice(e.a, e.code.buffer.text.items);
    e.code.marks = out;
}

pub fn setLanguage(e: *Editor, language: skry.String) void {
    e.lock.lock();
    defer e.lock.unlock();
    e.code.setLanguage(e.languages, e.languages.named(language.slice()));
}

pub fn drop(e: *Editor) void {
    if (e.dropped) |d| d.func(d.ctx) else e.release();
}
