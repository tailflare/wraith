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

    pub fn setValue(x: *Api, id: u64, value: skry.String) W.ListError {
        var why: Names.Problem = .init(x.game().a);
        defer why.deinit();
        const set = x.list().setValue(id, value.slice(), &why);
        return .from(set catch |err| @as(Error!void, x.explained(err, why.message())));
    }

    pub fn add(x: *Api, entries: skry.ConstSlice(W.ListEntry), parent: u64, after: u64) skry.Result(W.ListError, skry.ConstSlice(u64)) {
        const a = Answers.fresh() catch |err| return .from(x.explained(err, ""));
        return .from(skry.ConstSlice(u64).from(x.list().add(a, entries.slice(), parent, after) catch |err| return .from(x.explained(err, ""))));
    }

    pub fn merge(x: *Api, text: skry.String, label: skry.String) skry.Result(W.ListError, skry.ConstSlice(skry.String)) {
        const a = Answers.fresh() catch |err| return .from(x.explained(err, ""));
        const taken = x.list().merge(a, text.slice(), label.slice()) catch |err| return .from(x.explained(err, ""));
        const out = a.alloc(skry.String, taken.len) catch |err| return .from(x.explained(err, ""));
        for (taken, out) |name, *to| to.* = .from(name);
        return .from(skry.ConstSlice(skry.String).from(out));
    }

    pub fn update(x: *Api, to: W.ListEntry) W.ListError {
        return .from(x.list().update(to) catch |err| @as(Error!void, x.explained(err, "")));
    }

    pub fn remove(x: *Api, ids: skry.ConstSlice(u64)) void {
        x.list().remove(ids.slice()) catch |err| {
            const g = x.game();
            g.log.print(.err, g.owner.id, "can't remove from the address list: {t}", .{err});
        };
    }

    pub fn move(x: *Api, ids: skry.ConstSlice(u64), parent: u64, before: u64) W.ListError {
        return .from(x.list().move(ids.slice(), parent, before) catch |err| @as(Error!void, x.explained(err, "")));
    }

    pub fn replace(x: *Api, to: skry.ConstSlice(W.ListRow)) W.ListError {
        return .from(x.list().replace(to.slice()) catch |err| @as(Error!void, x.explained(err, "")));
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
    const group = (try h.get(x.add(.from(&[_]W.ListEntry{.{ .label = .from("Player"), .name = .from("player"), .group = true }}), 0, 0))).slice()[0];
    const id = (try h.get(x.add(.from(&[_]W.ListEntry{.{ .label = .from("Health"), .name = .from("hp"), .location = at }}), group, 0))).slice()[0];
    try testing.expect(x.changes() != before);
    try testing.expectEqualStrings("player.hp", x.rows().slice()[1].fullName.slice());
    try testing.expectEqual(@intFromPtr(&health), try h.get(names.get(.from("player.hp"))));
    const named = names.list(.from("player.hp")).slice()[0];
    try testing.expectEqual(null, named.plugin.optional());

    try testing.expectEqualStrings("1234", x.read(id).text.slice());
    try x.setValue(id, .from("-5")).check();
    try testing.expectEqual(-5, health);
    try testing.expectError(error.InvalidValue, x.setValue(id, .from("nope")).check());

    // Only updates names that changed, as each one resets every lookup
    const answers = names.changes();
    try x.update(.{ .id = group, .label = .from("Me"), .name = .from("player"), .expanded = false }).check();
    try testing.expectEqual(answers, names.changes());
    try x.update(.{ .id = id, .label = .from("Health"), .name = .from("health"), .location = .from("[0x10]") }).check();
    try testing.expectError(error.UnknownName, names.get(.from("player.hp")).get());
    try testing.expectEqualStrings("can't read [0x10]", x.read(id).problem.slice());
    try testing.expectError(error.Unreadable, x.setValue(id, .from("1")).check());

    // The player's come before others', and a plugin's own before the player's
    try x.update(.{ .id = id, .name = .from("health"), .location = .from("0x1000") }).check();
    try h.names.put(&other, "player.health", "0x2000");
    try testing.expectEqual(0x1000, try h.get(names.get(.from("player.health"))));
    names.add(.from("player.health"), .from("0x3000"));
    try testing.expectEqual(0x3000, try h.get(names.get(.from("player.health"))));

    // It's as its file is
    const project = h.game.project();
    try project.write(.from(AddressList.path), .from("nope")).check();
    try testing.expectEqual(0, x.rows().len);
    try testing.expectError(error.Failed, x.add(.from(&[_]W.ListEntry{.{}}), 0, 0).get());
    try testing.expectEqualStrings("nope", (try h.get(project.read(.from(AddressList.path)))).slice());
    project.remove(.from(AddressList.path));
    _ = try h.get(x.add(.from(&[_]W.ListEntry{.{}}), 0, 0));

    // Restores the old list, with the same ids
    _ = try h.get(x.add(.from(&[_]W.ListEntry{.{ .label = .from("Last") }}), 0, 0));
    var arena: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena.deinit();
    const had = try @import("lib_memory").copied(arena.allocator(), x.rows());
    x.remove(.from(&[_]u64{ had.slice()[0].entry.id, had.slice()[1].entry.id }));
    try testing.expectEqual(0, x.rows().len);
    try x.replace(had).check();
    try testing.expectEqual(2, x.rows().len);
    try testing.expectEqual(had.slice()[1].entry.id, x.rows().slice()[1].entry.id);
    try testing.expectEqualStrings("Last", x.rows().slice()[1].entry.label.slice());
}

const other: Names.Owner = .{ .id = "example.other" };
