//! What the daemon and a game's runtime say to each other: the link conversation's types and unit.

const std = @import("std");
const Unit = @import("shared_units");

/// Generated from `link.skry`.
pub const Link = @import("wraith_link").Wraith.Link;

/// The conversation's unit, which has the API's too, for RPC.
pub fn unit(gpa: std.mem.Allocator) Unit.Error!Unit {
    return .of(gpa, "Wraith.Link");
}

/// `unit`, from what `api` has already read. `api` has to outlast it.
pub fn unitIn(api: *const Unit) error{Unsupported}!Unit {
    return api.other("Wraith.Link");
}

const tests = struct {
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
};

test {
    _ = tests;
}
