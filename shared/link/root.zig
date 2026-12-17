//! What the daemon and a game's runtime say to each other: the link conversation's types and unit.

const std = @import("std");
const Unit = @import("shared_api");
const sources = @import("sources");

/// Generated from `link.skry`.
pub const Link = @import("wraith_link").Wraith.Link;

/// The conversation's unit, which has the API's too, for RPC.
pub fn unit(gpa: std.mem.Allocator) Unit.Error!Unit {
    return .of(gpa, &(Unit.libraries ++ .{sources.Link}));
}

test "the link's traits can cross" {
    var u = try unit(std.testing.allocator);
    defer u.deinit();
    const check = @import("skry_rpc").check;
    for ([_][]const u8{ "Wraith.Link.Daemon", "Wraith.Link.Helper", "Wraith.Link.ShaderFiles", "Wraith.Link.Runtime", "Wraith.PluginControl", "Wraith.Usage" }) |name| {
        if (check(&u.unit, u.decl(name))) |why| {
            std.debug.print("{s}: {s}\n", .{ name, why });
            return error.TestUnexpectedResult;
        }
    }
}
