//! Every theme there is, for what the player picks one for.

const std = @import("std");
const kit = @import("lib_ui");
const resources = @import("shared_resources");
const W = @import("wraith").Wraith;

const Themes = @This();

/// In the order of `W.Theme`.
all: [resources.themes.len]kit.Theme,

/// They're good as long as `arena`.
pub fn read(arena: std.mem.Allocator) !Themes {
    var out: Themes = undefined;
    for (&out.all, &resources.themes) |*to, *from| to.* = try .parse(arena, from.json);
    return out;
}

/// The theme, or the first if it doesn't exist.
pub fn of(t: *const Themes, which: W.Theme) *const kit.Theme {
    const i: usize = @intCast(@backingInt(which));
    return &t.all[if (i < t.all.len) i else 0];
}

const tests = struct {
    test "each is called what the player picks it as" {
        var arena: std.heap.ArenaAllocator = .init(std.testing.allocator);
        defer arena.deinit();
        const t: Themes = try .read(arena.allocator());
        const values = std.enums.values(W.Theme);
        try std.testing.expectEqual(values.len, t.all.len);
        for (values, &resources.themes) |x, *r| {
            try std.testing.expectEqualStrings(@tagName(x), r.name);
            try std.testing.expect(std.ascii.eqlIgnoreCase(r.name, t.of(x).name));
        }
    }

    test "each is as dark or light as it says" {
        var arena: std.heap.ArenaAllocator = .init(std.testing.allocator);
        defer arena.deinit();
        const t: Themes = try .read(arena.allocator());
        for (&t.all) |*x| try std.testing.expectEqual(x.shade == .light, brightness(x.colors.bg) > brightness(x.colors.text));
    }

    fn brightness(color: u32) u32 {
        return (color & 0xFF) + ((color >> 8) & 0xFF) + ((color >> 16) & 0xFF);
    }
};

test {
    _ = tests;
}
