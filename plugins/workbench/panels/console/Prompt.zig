//! The console's input box. Enter runs complete code, and Up and Down go through the history. Tool thread only.

const std = @import("std");
const lib_view = @import("lib_view");
const Console = @import("Console.zig");
const Words = @import("Words.zig");
const Ui = @import("wraith_ui").Wraith.Ui;
const Text = lib_view.Text;

const Prompt = @This();

a: std.mem.Allocator,
of: *Console,
editor: Ui.Editor,
words: Words = .{},

/// Everything entered, oldest first, and which one is shown. Past the end is the text being typed.
history: std.ArrayList([]const u8) = .empty,
at: usize = 0,

/// The text being typed, saved while an older entry is shown.
draft: Text = .{},

/// Where it stays.
pub fn open(p: *Prompt, of: *Console) !void {
    p.* = .{ .a = of.shared.a, .of = of, .editor = of.shared.api.editors().make(.{ .hint = .from("[[key:Enter]] runs, [[key:Shift+Enter]] adds a line") }) };
    if (p.editor.table == null) return error.Closing;
}

pub fn close(p: *Prompt) void {
    p.words.deinit();
    p.editor.drop();
    for (p.history.items) |h| p.a.free(h);
    p.history.deinit(p.a);
    p.draft.deinit();
}

/// As tall as it gets before it scrolls.
const most_h = 160;

pub fn build(p: *Prompt, ui: Ui.View) void {
    const does = ui.editor(p.editor, most_h);
    does.changed(.init(p, changed));
    does.entered(.init(p, entered));
    does.stepped(.init(p, recall));
    does.completes(.init(p, completes));
}

/// Only a script can say what could be typed.
fn changed(p: *Prompt, _: bool) void {
    _ = p.of.scripts.toRun() catch {};
    p.follow();
}

/// Highlights in the language of the script it runs in.
pub fn follow(p: *Prompt) void {
    p.editor.setLanguage(if (p.of.scripts.picked) |one| one.language else "");
}

fn completes(p: *Prompt, text: []const u8, caret: u32) Words.Completions {
    const one = p.of.scripts.picked orelse return .none;
    const from, const to = lib_view.names.around(text, caret);
    return p.words.ask(p.of.shared.api.runtime(), one.session, text[from..to]);
}

fn entered(p: *Prompt, text: []const u8) bool {
    if (p.of.scripts.picked) |one| if (!one.session.isComplete(text)) return false;
    p.enter(text);
    return true;
}

/// Whether or not it's whole.
pub fn run(p: *Prompt) void {
    p.enter(p.editor.text());
}

fn enter(p: *Prompt, code: []const u8) void {
    p.remember(code);
    p.of.enter(code);
    p.editor.set("");
}

/// To be recalled.
fn remember(p: *Prompt, code: []const u8) void {
    defer p.at = p.history.items.len;
    if (std.mem.trim(u8, code, " \t\r\n").len == 0) return;
    if (p.history.items.len > 0 and std.mem.eql(u8, p.history.items[p.history.items.len - 1], code)) return;
    const copy = p.a.dupe(u8, code) catch return;
    p.history.append(p.a, copy) catch p.a.free(copy);
}

/// Replaces the text with the previous or next entry.
fn recall(p: *Prompt, by: i32) void {
    const n = p.history.items.len;
    if (if (by < 0) p.at == 0 else p.at >= n) return;
    if (p.at == n) p.draft.set(p.a, p.editor.text()) catch return;
    if (by < 0) p.at -= 1 else p.at += 1;
    p.editor.set(if (p.at == n) p.draft.get() else p.history.items[p.at]);
}

/// `code` to be changed and run, with the keyboard.
pub fn set(p: *Prompt, code: []const u8) void {
    p.editor.set(code);
    p.at = p.history.items.len;
    const end = p.editor.caret();
    p.editor.select(.{ .start = end, .end = end });
}

const tests = struct {
    const wraith = @import("wraith");
    const skry = wraith.skry;

    const testing = std.testing;

    /// An editor that just holds its text.
    const Fake = struct {
        in: Text = .{},

        pub fn text(f: *Fake) skry.String {
            return .from(f.in.get());
        }

        pub fn set(f: *Fake, to: []const u8) void {
            f.in.set(testing.allocator, to) catch unreachable;
        }

        pub fn replace(_: *Fake, _: Ui.TextRange, _: []const u8) void {}

        pub fn caret(_: *Fake) u32 {
            return 0;
        }

        pub fn selection(_: *Fake) Ui.TextRange {
            return .{ .start = 0, .end = 0 };
        }

        pub fn select(_: *Fake, _: Ui.TextRange) void {}
        pub fn mark(_: *Fake, _: []const Ui.Mark) void {}
        pub fn setLanguage(_: *Fake, _: []const u8) void {}
        pub fn drop(_: *Fake) void {}
    };

    test "what was entered is gone through, and what was being typed is there after it" {
        var fake: Fake = .{};
        defer fake.in.deinit();
        var p: Prompt = .{ .a = testing.allocator, .of = undefined, .editor = .from(&fake) };
        defer {
            for (p.history.items) |h| p.a.free(h);
            p.history.deinit(p.a);
            p.draft.deinit();
        }
        for ([_][]const u8{ "one", "two", "two", " " }) |code| p.remember(code);
        try testing.expectEqual(2, p.history.items.len);
        p.editor.set("typed");
        for ([_]struct { i32, []const u8 }{ .{ 1, "typed" }, .{ -1, "two" }, .{ -1, "one" }, .{ -1, "one" }, .{ 1, "two" }, .{ 1, "typed" } }) |x| {
            p.recall(x[0]);
            try testing.expectEqualStrings(x[1], p.editor.text());
        }
    }
};

test {
    _ = tests;
}
