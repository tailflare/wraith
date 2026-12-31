//! An asset's text, if that's what its bytes are.

const std = @import("std");
const wraith = @import("wraith");
const Of = @import("views.zig").Of;
const Common = @import("../../Common.zig");
const Text = @import("lib_view").Text;
const ids = @import("../ids.zig");
const Ui = @import("wraith_ui").Wraith.Ui;
const W = wraith.Wraith;
const Skry = wraith.Skry;

const Written = @This();

const io = @import("shared_builtin").io;

/// How much says whether it's text.
const start = 256 << 10;

/// More than this is only shown as bytes, as an editor has all of it at once.
const most = 16 << 20;

common: *Common,
page: W.ToolPage,
number: u32,

/// Its item, or null for the asset's own.
item: ?u64,

/// The ending of its name, which says its language.
language: Text = .{},

group: W.TaskGroup,

/// Between its task and the tool's thread.
lock: std.Io.Mutex = .init,

/// Its text, once it's read.
text: ?[]const u8 = null,

editor: Ui.Editor = .none,

pub fn has(of: Of) bool {
    return of.items.len == 0 and !of.hasPicture() and !of.hasSound() and !of.hasAnimation();
}

pub fn open(v: *Written, of: Of) !void {
    const s = of.common;
    var said: std.heap.ArenaAllocator = .init(s.a);
    defer said.deinit();
    const item = of.file();
    const name = if (item != null) of.item.?.name.slice() else ids.nameOf(said.allocator(), of.asset.ids.slice());
    const ending = std.fs.path.extension(name);
    v.* = .{ .common = s, .page = of.page, .number = of.asset.number, .item = item, .group = s.api.tasks().group() };
    if (ending.len > 1) try v.language.set(s.a, ending[1..]);
    of.page.setShown(false);
    if (v.group.table != null) _ = v.group.start(.init(v, read));
}

pub fn drop(v: *Written) void {
    // Waits for what's running
    v.group.drop();
    v.editor.drop();
    if (v.text) |t| v.common.a.free(t);
    v.language.deinit();
    v.page.drop();
    v.common.a.destroy(v);
}

/// In a task.
fn read(v: *Written) void {
    // Its bytes say why if it can't be read
    const text = (v.tryRead() catch return) orelse return;
    {
        v.lock.lockUncancelable(io);
        defer v.lock.unlock(io);
        v.text = text;
    }
    v.page.setShown(true);
    v.page.changed();
}

/// Null if it isn't text.
fn tryRead(v: *Written) !?[]const u8 {
    const assets = v.common.api.assets();
    if (v.item) |item| {
        const blob = try assets.readItem(v.number, item);
        defer blob.owner.drop();
        return v.textOf(blob.bytes.slice());
    }
    const reader = try assets.open(v.number);
    defer reader.drop();
    const first = try reader.read(0, start);
    defer first.owner.drop();
    const had = first.bytes.slice();
    if (had.len < start) return v.textOf(had);
    if (!isText(had, true)) return null;
    // One more says it's too long
    const all = try reader.read(0, most + 1);
    defer all.owner.drop();
    return v.textOf(all.bytes.slice());
}

fn textOf(v: *Written, all: []const u8) !?[]const u8 {
    if (all.len == 0 or all.len > most or !isText(all, false)) return null;
    const a = v.common.a;
    if (isWide(all)) return try fromWide(a, all[utf16_mark..]);
    return try a.dupe(u8, if (std.mem.startsWith(u8, all, utf8_mark)) all[utf8_mark.len..] else all);
}

const utf8_mark = "\xEF\xBB\xBF";

const utf16_mark = 2;

fn fromWide(a: std.mem.Allocator, all: []const u8) ![]u8 {
    // Copied, as it can be at any address
    const letters = try a.alloc(u16, all.len / 2);
    defer a.free(letters);
    @memcpy(std.mem.sliceAsBytes(letters), all);
    return std.unicode.wtf16LeToWtf8Alloc(a, letters);
}

/// UTF-16, which says so in its first two bytes.
fn isWide(all: []const u8) bool {
    return all.len >= 2 and all.len % 2 == 0 and all[0] == 0xFF and all[1] == 0xFE;
}

/// Whether it's UTF-8 or UTF-16 text. The last letter of one that's `cut` can be partly there.
fn isText(all: []const u8, cut: bool) bool {
    if (isWide(all)) {
        for (0..all.len / 2) |i| {
            const c = std.mem.readInt(u16, all[i * 2 ..][0..2], .little);
            if (c < 0x80 and isControl(@intCast(c))) return false;
        }
        return true;
    }
    for (all) |c| if (isControl(c)) return false;
    var end = all.len;
    if (cut) {
        end = boundary(all, all.len - @min(all.len, 1));
        if (all.len - end >= (std.unicode.utf8ByteSequenceLength(all[end]) catch return false)) end = all.len;
    }
    return std.unicode.utf8ValidateSlice(all[0..end]);
}

fn isControl(c: u8) bool {
    return c < 0x20 and c != '\t' and c != '\r' and c != '\n' and c != 0x0C;
}

/// `at`, or the start of the character it's in.
fn boundary(text: []const u8, at: usize) usize {
    var i = at;
    while (i > 0 and text[i] & 0xC0 == 0x80) i -= 1;
    return i;
}

pub fn build(v: *Written, ui: Ui.View, _: Ui.View) void {
    if (v.editor.table == null) v.makeEditor();
    if (v.editor.table != null) _ = ui.editor(v.editor, 0);
}

fn makeEditor(v: *Written) void {
    const text = take: {
        v.lock.lockUncancelable(io);
        defer v.lock.unlock(io);
        defer v.text = null;
        break :take v.text orelse return;
    };
    defer v.common.a.free(text);
    v.editor = v.common.api.editors().make(.{ .text = .from(text), .language = .from(v.language.get()), .numbers = true, .readOnly = true });
    if (v.editor.table != null) v.editor.select(.{ .start = 0, .end = 0 });
}

const tests = struct {
    const testing = std.testing;

    test isText {
        try testing.expect(isText("<a b=\"1\">\r\n\t\xC3\xA9</a>", false));
        try testing.expect(isText("\xFF\xFEa\x00\n\x00", false));
        // Cut in the middle of a letter
        try testing.expect(isText("a\xC3", true));
        try testing.expect(isText("a\xC3\xA9", true));
        try testing.expect(!isText("a\xC3", false));
        for ([_][]const u8{ "DDS \x00", "a\x01", "\x89PNG", "\xFF\xFE\x01\x00" }) |x| try testing.expect(!isText(x, false));
    }
};

test {
    _ = tests;
}
