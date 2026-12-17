//! `Wraith.Addresses`: a plugin's view of the game's `Names`.

const std = @import("std");
const os = @import("lib_os");
const wraith = @import("wraith");
const rt = @import("skry_rt_zig");
const Answers = @import("Answers.zig");
const Game = @import("Game.zig");
const Names = @import("Names.zig");
const W = wraith.Wraith;
const skry = wraith.skry;

/// A plugin's `Game`, as its addresses.
pub const Addresses = opaque {
    pub fn get(x: *Addresses, name: skry.String) skry.Result(W.AddressError, usize) {
        const g = x.game();
        var why: Names.Problem = .init(g.a);
        defer why.deinit();
        return .from(g.names.get(&g.owner, name.slice(), &why) catch |err| x.fail(err, &why));
    }

    pub fn find(x: *Addresses, location: skry.String, names: skry.ConstSlice(W.AddressName)) skry.Result(W.AddressError, usize) {
        const g = x.game();
        var why: Names.Problem = .init(g.a);
        defer why.deinit();
        return .from(g.names.eval(&g.owner, location.slice(), names.slice(), &why) catch |err| x.fail(err, &why));
    }

    pub fn add(x: *Addresses, name: skry.String, location: skry.String) void {
        const g = x.game();
        g.names.put(&g.owner, name.slice(), location.slice()) catch g.log.write(.err, g.owner.id, "out of memory for a name");
    }

    pub fn remove(x: *Addresses, name: skry.String) void {
        const g = x.game();
        g.names.remove(&g.owner, name.slice());
    }

    pub fn nameOf(x: *Addresses, address: usize) skry.String {
        const a = Answers.fresh() catch return .empty;
        return .from((x.game().names.nameOf(a, address) catch null) orelse return .empty);
    }

    pub fn list(x: *Addresses, part: skry.String) skry.ConstSlice(W.NamedAddress) {
        const a = Answers.fresh() catch return .empty;
        return .from(x.listed(a, part.slice()) catch return .empty);
    }

    pub fn changes(x: *Addresses) u32 {
        return x.game().names.changes.load(.acquire);
    }

    fn game(x: *Addresses) *Game {
        return @ptrCast(@alignCast(x));
    }

    fn listed(x: *Addresses, a: std.mem.Allocator, part: []const u8) error{OutOfMemory}![]W.NamedAddress {
        const found = try x.game().names.list(a, part);
        const out = try a.alloc(W.NamedAddress, found.len);
        for (out, found) |*to, f| to.* = .{ .name = .from(f.name), .location = .from(f.text), .plugin = if (f.owner.len > 0) .from(f.owner) else .empty, .address = .from(f.address), .kind = .from(if (f.address) |at| kindAt(at) else null), .problem = .from(f.problem), .hidden = f.hidden };
        return out;
    }

    fn kindAt(address: usize) W.AddressKind {
        return if (os.memory.isExecutable(address)) .function else .data;
    }

    fn fail(x: *Addresses, err: Names.Error, why: *const Names.Problem) W.AddressError.Error {
        return rt.explain(x.game().runtime, switch (err) {
            error.NoAddress => error.InvalidAddress,
            else => |e| e,
        }, "{s}", .{why.message()});
    }
};

const testing = std.testing;

test "a plugin names places, and asm uses them, till it unloads" {
    var h: Game.Harness = undefined;
    try h.init();
    defer h.deinit();
    const x = h.game.addresses();
    const before = x.changes();
    x.add(.from("Example.room"), .from("kernel32.dll + 0x10"));
    try testing.expect(x.changes() != before);
    const at = try h.get(x.get(.from("Example.room")));
    try testing.expectEqual(at + 8, try h.get(x.find(.from("Example.room + it"), .from(&[_]W.AddressName{.{ .name = .from("it"), .address = 8 }}))));
    try testing.expectEqualStrings("Example.room", x.nameOf(at).slice());
    try testing.expectEqual(null, x.nameOf(0x10).optional());
    const named = x.list(.from("ROOM")).slice();
    try testing.expectEqual(1, named.len);
    try testing.expectEqualStrings("example.game", named[0].plugin.slice());
    try testing.expectEqual(at, named[0].address.get().?);
    try testing.expect(!named[0].hidden);
    x.add(.from("Example.sleep"), .from("kernel32.dll!Sleep"));
    try testing.expectEqual(.function, x.list(.from("example.sleep")).slice()[0].kind.get().?);
    x.remove(.from("Example.sleep"));

    const code = try h.get(h.game.code().assemble(.from("mov eax, dword ptr [Example.room]"), at));
    const said = (try h.get(h.game.code().decode(code, at))).slice()[0];
    try testing.expectEqual(at, said.reference.get().?);

    try testing.expectError(error.InvalidAddress, x.find(.from(""), .empty).get());
    x.remove(.from("Example.room"));
    try testing.expectError(error.UnknownName, x.get(.from("Example.room")).get());
    try testing.expectEqualStrings("can't find Example.room", rt.explanation(h.runtime, error.UnknownName));
}
