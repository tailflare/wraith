//! `Wraith.Editors`: text editors for panels, and the shared languages they're colored with.

const std = @import("std");
const kit = @import("lib_ui");
const wraith = @import("wraith");
const Things = @import("../Things.zig");
const Ui = @import("wraith_ui").Wraith.Ui;
const skry = wraith.skry;
const Skry = wraith.Skry;
const Languages = kit.CodeEditor.Languages;

const Editors = @This();

const log = std.log.scoped(.editors);

a: std.mem.Allocator,

/// Wraith's and plugins'.
languages: Languages,

pub fn init(a: std.mem.Allocator) Editors {
    return .{ .a = a, .languages = Languages.init(a) catch none: {
        log.err("Out of memory for syntax colors, showing plain text", .{});
        break :none .{ .arena = .init(a) };
    } };
}

/// Once no plugin's left.
pub fn deinit(e: *Editors) void {
    e.languages.deinit();
}

/// A plugin's editor. A panel showing it may hold it for longer.
const Made = struct {
    thing: Things.Thing,
    a: std.mem.Allocator,
    editor: *kit.Editor,

    fn create(things: *Things, options: Ui.EditorOptions) error{ OutOfMemory, Closing }!*Made {
        const from = &things.display.editors;
        const m = try from.a.create(Made);
        errdefer from.a.destroy(m);
        m.* = .{ .thing = .{ .things = things, .end = end, .destroy = destroy }, .a = from.a, .editor = try .create(from.a, &from.languages, options) };
        errdefer m.editor.release();
        m.editor.dropped = .{ .ctx = m, .func = dropped };
        try things.add(&m.thing);
        return m;
    }

    fn dropped(ctx: *anyopaque) void {
        const m: *Made = @ptrCast(@alignCast(ctx));
        m.thing.drop();
    }

    fn end(_: *Things.Thing) void {}

    fn destroy(t: *Things.Thing) void {
        const m = t.as(Made);
        m.editor.release();
        m.a.destroy(m);
    }
};

/// A language added by a plugin.
const Added = struct {
    thing: Things.Thing,
    from: *Editors,
    language: *Languages.Language,

    fn create(things: *Things, json: []const u8) !*Added {
        const from = &things.display.editors;
        const x = try from.a.create(Added);
        errdefer from.a.destroy(x);
        x.* = .{ .thing = .{ .things = things, .end = end, .destroy = destroy }, .from = from, .language = try from.languages.add(json) };
        errdefer from.languages.remove(x.language);
        try things.add(&x.thing);
        return x;
    }

    pub fn drop(x: *Added) void {
        x.thing.drop();
    }

    fn end(t: *Things.Thing) void {
        const x = t.as(Added);
        x.from.languages.remove(x.language);
    }

    fn destroy(t: *Things.Thing) void {
        const x = t.as(Added);
        x.from.a.destroy(x);
    }
};

/// A plugin's `Things`, as its `Wraith.Editors`.
pub const Api = opaque {
    pub fn make(x: *Api, options: Ui.EditorOptions) Ui.Editor {
        const things: *Things = @ptrCast(@alignCast(x));
        return .from((Made.create(things, options) catch return .none).editor);
    }

    pub fn addLanguage(x: *Api, json: []const u8) Skry.Owned {
        const things: *Things = @ptrCast(@alignCast(x));
        return .from(Added.create(things, json) catch |err| {
            if (err != error.Closing) log.err("can't read {s}'s language: {t}", .{ things.id, err });
            return .none;
        });
    }
};

const tests = struct {
    const testing = std.testing;
    const Harness = @import("../Harness.zig");

    test "an editor's there for what shows it after its plugin, whose languages go with it" {
        var h: Harness = undefined;
        try h.init(false);
        defer h.deinit();
        const editors = h.plugins[0].editors();
        const json =
            \\{ "name": "Example", "extensions": ["example"], "comments": [{ "begin": ";" }] }
        ;
        const language = editors.addLanguage(json);
        const e = editors.make(.{ .text = .from("; one"), .language = .from("example") });
        const held = kit.Editor.of(e).?;
        held.refs.retain();
        try testing.expectEqualStrings("Example", held.code.colours.?.language.is.name);
        language.drop();
        try testing.expectEqual(null, h.display.editors.languages.named("example"));
        h.plugins[0].unload();
        try testing.expectEqualStrings("; one", held.text().slice());
        held.release();
    }
};

test {
    _ = tests;
}
