//! What the CLI and the launcher ask of the daemon: the commands conversation's types and unit.

const std = @import("std");
const Unit = @import("shared_units");

/// Generated from `commands.skry`.
pub const Commands = @import("wraith_commands").Wraith.Commands;

/// The conversation's unit, which has the link's and the API's too, for RPC.
pub fn unit(gpa: std.mem.Allocator) Unit.Error!Unit {
    return .of(gpa, "Wraith.Commands");
}

const tests = struct {
    test "the daemon's traits can cross" {
        var u = try unit(std.testing.allocator);
        defer u.deinit();
        const check = @import("skry_rpc").check;
        for ([_][]const u8{ "Wraith.Commands.Daemon", "Wraith.Link.Daemon", "Wraith.PluginControl" }) |name| {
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
