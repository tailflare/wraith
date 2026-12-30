//! `Wraith.AddressList`: a plugin's view of the player's `AddressList`.

const std = @import("std");
const wraith = @import("wraith");
const rt = @import("skry_rt_zig");
const Answers = @import("../game/Answers.zig");
const Game = @import("../game/Game.zig");
const Names = @import("../game/Names.zig");
const AddressList = @import("AddressList.zig");
const W = wraith.Wraith;
const skry = wraith.skry;
const Error = W.ListError.Error;

/// A plugin's `Game`, as the list.
pub const Api = opaque {
    pub fn rows(x: *Api) skry.ConstSlice(W.ListRow) {
        const a = Answers.fresh() catch return .empty;
        return .from(x.list().rows(a) catch return .empty);
    }

    pub fn read(x: *Api, id: u64) W.ListValue {
        const a = Answers.fresh() catch return nothing("out of memory");
        const v = x.list().read(a, id) catch |err| return nothing(if (err == error.NotFound) "not in the list" else "out of memory");
        return .{ .address = .from(v.address), .text = .from(v.text), .problem = .from(v.problem) };
    }

    fn nothing(why: []const u8) W.ListValue {
        return .{ .address = .from(null), .text = .empty, .problem = .from(why) };
    }

    pub fn setValue(x: *Api, id: u64, value: []const u8) W.ListError {
        var why: Names.Problem = .init(x.game().a);
        defer why.deinit();
        const set = x.list().setValue(id, value, &why);
        return .from(set catch |err| @as(Error!void, x.explained(err, why.message())));
    }

    pub fn add(x: *Api, entries: []const W.ListEntry, parent: u64, after: u64) W.ListError.Error![]const u64 {
        const a = Answers.fresh() catch |err| return x.explained(err, "");
        return x.list().add(a, entries, parent, after) catch |err| return x.explained(err, "");
    }

    pub fn merge(x: *Api, text: []const u8, label: []const u8) W.ListError.Error![]const skry.String {
        const a = Answers.fresh() catch |err| return x.explained(err, "");
        return x.named(a, x.list().merge(a, text, label));
    }

    pub fn mergeRows(x: *Api, from: []const W.ListRow, label: []const u8) W.ListError.Error![]const skry.String {
        const a = Answers.fresh() catch |err| return x.explained(err, "");
        return x.named(a, x.list().mergeRows(a, from, label));
    }

    fn named(x: *Api, a: std.mem.Allocator, given: AddressList.Error![]const []const u8) Error![]const skry.String {
        const taken = given catch |err| return x.explained(err, "");
        const out = a.alloc(skry.String, taken.len) catch |err| return x.explained(err, "");
        for (taken, out) |name, *to| to.* = .from(name);
        return out;
    }

    pub fn update(x: *Api, to: W.ListEntry) W.ListError {
        return .from(x.list().update(to) catch |err| @as(Error!void, x.explained(err, "")));
    }

    pub fn remove(x: *Api, ids: []const u64) void {
        x.list().remove(ids) catch |err| {
            const g = x.game();
            g.log.print(.err, g.owner.id, "can't remove from the address list: {t}", .{err});
        };
    }

    pub fn move(x: *Api, ids: []const u64, parent: u64, before: u64) W.ListError {
        return .from(x.list().move(ids, parent, before) catch |err| @as(Error!void, x.explained(err, "")));
    }

    pub fn replace(x: *Api, to: []const W.ListRow) W.ListError {
        return .from(x.list().replace(to) catch |err| @as(Error!void, x.explained(err, "")));
    }

    pub fn changes(x: *Api) u32 {
        return x.list().changes.load(.acquire);
    }

    fn game(x: *Api) *Game {
        return @ptrCast(@alignCast(x));
    }

    fn list(x: *Api) *AddressList {
        return &x.game().player.list;
    }

    /// `why` explains a failed lookup.
    fn explained(x: *Api, err: (AddressList.Error || Names.Error), why: []const u8) Error {
        const r = x.game().runtime;
        return switch (err) {
            error.NotFound => rt.explain(r, error.NotFound, "{s}", .{if (why.len > 0) why else "not in the list"}),
            error.InvalidName => rt.explain(r, error.InvalidName, "use letters, digits, _ and dots, and a name no other entry has", .{}),
            error.InvalidValue => rt.explain(r, error.InvalidValue, "not a valid value", .{}),
            error.TooLong => rt.explain(r, error.InvalidValue, "longer than the entry", .{}),
            error.InvalidPlace => rt.explain(r, error.InvalidPlace, "it can't go there", .{}),
            error.Unwritable => rt.explain(r, error.Unreadable, "can't write there", .{}),
            error.UnknownName, error.InvalidAddress, error.Unreadable, error.NoAddress => rt.explain(r, error.Unreadable, "{s}", .{why}),
            error.Broken => rt.explain(r, error.Failed, "{s} isn't a valid address list, so it was left alone", .{AddressList.path}),
            error.OutOfMemory => rt.explain(r, error.Failed, "out of memory", .{}),
        };
    }
};

const tests = struct {
    const testing = std.testing;

    test "the list names places, and reads and writes what's there, from the project's file" {
        var h: Game.Harness = undefined;
        try h.init();
        defer h.deinit();
        const x = h.game.addressList();
        const names = h.game.addresses();
        var health: i32 = 1234;
        var buf: [32]u8 = undefined;
        const at: skry.String = .from(try std.fmt.bufPrint(&buf, "0x{x}", .{@intFromPtr(&health)}));

        const before = x.changes();
        const group = (try h.get(x.add(&[_]W.ListEntry{.{ .label = .from("Player"), .name = .from("player"), .group = true }}, 0, 0)))[0];
        const id = (try h.get(x.add(&[_]W.ListEntry{.{ .label = .from("Health"), .name = .from("hp"), .location = at }}, group, 0)))[0];
        try testing.expect(x.changes() != before);
        try testing.expectEqualStrings("player.hp", x.rows()[1].fullName.slice());
        try testing.expectEqual(@intFromPtr(&health), try h.get(names.get("player.hp")));
        const named = names.list("player.hp")[0];
        try testing.expectEqual(null, named.plugin.optional());

        try testing.expectEqualStrings("1234", x.read(id).text.slice());
        try x.setValue(id, "-5");
        try testing.expectEqual(-5, health);
        try testing.expectError(error.InvalidValue, x.setValue(id, "nope"));

        // Only updates names that changed, as each one resets every lookup
        const answers = names.changes();
        try x.update(.{ .id = group, .label = .from("Me"), .name = .from("player"), .expanded = false });
        try testing.expectEqual(answers, names.changes());
        try x.update(.{ .id = id, .label = .from("Health"), .name = .from("health"), .location = .from("[0x10]") });
        try testing.expectError(error.UnknownName, names.get("player.hp"));
        try testing.expectEqualStrings("can't read [0x10]", x.read(id).problem.slice());
        try testing.expectError(error.Unreadable, x.setValue(id, "1"));

        // The player's come before others', and a plugin's own before the player's
        try x.update(.{ .id = id, .name = .from("health"), .location = .from("0x1000") });
        try h.names.put(&other, "player.health", "0x2000");
        try testing.expectEqual(0x1000, try h.get(names.get("player.health")));
        names.add("player.health", "0x3000");
        try testing.expectEqual(0x3000, try h.get(names.get("player.health")));

        // It's as its file is
        const project = h.game.project();
        try project.write(AddressList.path, "nope");
        try testing.expectEqual(0, x.rows().len);
        try testing.expectError(error.Failed, x.add(&[_]W.ListEntry{.{}}, 0, 0));
        try testing.expectEqualStrings("nope", try h.get(project.read(AddressList.path)));
        project.remove(AddressList.path);
        _ = try h.get(x.add(&[_]W.ListEntry{.{}}, 0, 0));

        // Restores the old list, with the same ids
        _ = try h.get(x.add(&[_]W.ListEntry{.{ .label = .from("Last") }}, 0, 0));
        var arena: std.heap.ArenaAllocator = .init(testing.allocator);
        defer arena.deinit();
        const had = try @import("lib_memory").copied(arena.allocator(), x.rows());
        x.remove(&[_]u64{ had[0].entry.id, had[1].entry.id });
        try testing.expectEqual(0, x.rows().len);
        try x.replace(had);
        try testing.expectEqual(2, x.rows().len);
        try testing.expectEqual(had[1].entry.id, x.rows()[1].entry.id);
        try testing.expectEqualStrings("Last", x.rows()[1].entry.label.slice());

        // Rows are numbered again in a group, and lose names that are taken
        try x.replace(&[_]W.ListRow{row("here", 0)});
        const taken = try h.get(x.mergeRows(&[_]W.ListRow{ row("here", 0), row("there", 1) }, "Table"));
        try testing.expectEqual(1, taken.len);
        try testing.expectEqualStrings("here", taken[0].slice());
        try testing.expectEqualStrings("Table", x.rows()[1].entry.label.slice());
        try testing.expectEqualStrings("there", x.rows()[3].fullName.slice());
    }

    fn row(name: []const u8, depth: u32) W.ListRow {
        return .{ .entry = .{ .name = .from(name), .location = .from("0x1000") }, .parent = 0, .depth = depth, .fullName = .empty };
    }

    const other: Names.Owner = .{ .id = "example.other" };
};

test {
    _ = tests;
}
