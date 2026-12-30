//! Tweaks as rows: grouped by plugin, with any errors.

const std = @import("std");
const W = @import("wraith").Wraith;

const Rows = @This();

pub const Row = struct {
    tweak: *const W.TweakInfo,
    what: union(enum) {
        tweak,
        problem,

        /// The title of the plugin that the following tweaks are from.
        plugin,
    } = .tweak,
    depth: u32,

    /// It has contents, shown or not.
    folds: bool = false,

    pub fn key(r: Row) u64 {
        return switch (r.what) {
            .tweak => keyOf(r.tweak.id.slice(), ""),
            .problem => keyOf(r.tweak.id.slice(), "!"),
            .plugin => pluginKey(r.tweak),
        };
    }
};

/// Of the tweak `id`, or what `name` says is of it.
pub fn keyOf(id: []const u8, name: []const u8) u64 {
    var h: std.hash.Wyhash = .init(0);
    h.update(id);
    h.update(&.{0});
    h.update(name);
    return h.final();
}

fn pluginKey(t: *const W.TweakInfo) u64 {
    return keyOf(t.plugin.slice(), ":");
}

pub const Turned = std.hash_map.Auto(u64, void);

pub const Filter = struct {
    /// Finds it in titles and files, and shows matches without their groups.
    text: []const u8 = "",

    only_on: bool = false,

    pub fn any(f: Filter) bool {
        return f.text.len > 0 or f.only_on;
    }

    fn lets(f: Filter, t: *const W.TweakInfo) bool {
        if (f.only_on and !isActive(t)) return false;
        if (f.text.len == 0) return true;
        if (t.kind == .group) return false;
        if (std.ascii.findIgnoreCase(t.title.slice(), f.text) != null) return true;
        for (t.places.slice()) |at| if (std.ascii.findIgnoreCase(at.file.slice(), f.text) != null) return true;
        return false;
    }
};

a: std.mem.Allocator,
all: std.ArrayList(Row) = .empty,

pub fn deinit(r: *Rows) void {
    r.all.deinit(r.a);
}

pub fn isActive(t: *const W.TweakInfo) bool {
    return t.on or t.isPartOn or t.state == .starting or t.state == .running;
}

/// `tweaks` come after their group, with each plugin's together, and must outlive the rows. Plugin titles are skipped if they're all the project's.
pub fn build(r: *Rows, tweaks: []const W.TweakInfo, filter: Filter, turned: *const Turned) error{OutOfMemory}!void {
    r.all.clearRetainingCapacity();
    const titled = for (tweaks) |*t| {
        if (t.plugin.len > 0) break true;
    } else false;
    var last: ?*const W.TweakInfo = null;
    for (tweaks) |*t| {
        if (!filter.lets(t)) continue;
        if (titled) {
            if (last == null or !std.mem.eql(u8, last.?.plugin.slice(), t.plugin.slice())) try r.all.append(r.a, .{ .tweak = t, .what = .plugin, .depth = 0, .folds = true });
            last = t;
            if (filter.text.len == 0 and turned.contains(pluginKey(t))) continue;
        }
        var depth: u32 = @intFromBool(titled);
        if (filter.text.len == 0 and t.parent.slice().len > 0) {
            // Hidden if its parent is, or is folded
            const in = r.rowOf(t.parent.slice()) orelse continue;
            r.all.items[in].folds = true;
            if (turned.contains(r.all.items[in].key())) continue;
            depth = r.all.items[in].depth + 1;
        }
        try r.all.append(r.a, .{ .tweak = t, .depth = depth });
        if (t.problem.slice().len > 0) try r.all.append(r.a, .{ .tweak = t, .what = .problem, .depth = depth + 1 });
    }
}

/// `tweaks` with Wraith's own first, under one title. In `a`.
pub fn arranged(a: std.mem.Allocator, tweaks: []const W.TweakInfo) error{OutOfMemory}![]const W.TweakInfo {
    var out: std.ArrayList(W.TweakInfo) = try .initCapacity(a, tweaks.len);
    for ([_]bool{ true, false }) |first| for (tweaks) |*t| {
        const is_ours = std.mem.eql(u8, t.plugin.slice(), "wraith.shell");
        if (is_ours != first) continue;
        out.appendAssumeCapacity(t.*);
        if (!first) continue;
        out.items[out.items.len - 1].plugin = .from("wraith");
        out.items[out.items.len - 1].pluginTitle = .from("Wraith");
    };
    return out.items;
}

fn rowOf(r: *const Rows, id: []const u8) ?usize {
    var i = r.all.items.len;
    while (i > 0) {
        i -= 1;
        const row = r.all.items[i];
        if (row.what == .tweak and std.mem.eql(u8, row.tweak.id.slice(), id)) return i;
    }
    return null;
}

const tests = struct {
    const testing = std.testing;

    fn info(id: []const u8, parent: []const u8, kind: W.TweakKind, title: []const u8) W.TweakInfo {
        const places = comptime [_]W.TweakPlace{.{ .file = .from("a.wrs"), .line = 1 }};
        return .{ .id = .from(id), .parent = .from(parent), .kind = kind, .mode = .toggle, .title = .from(title), .help = .empty, .plugin = .empty, .pluginTitle = .empty, .places = .from(&places), .key = .none, .isDefaultKey = true, .on = false, .isPartOn = false, .state = .off, .problem = .empty, .values = .empty };
    }

    fn expect(r: *const Rows, wanted: []const u8) !void {
        var out: std.Io.Writer.Allocating = .init(testing.allocator);
        defer out.deinit();
        for (r.all.items) |row| try out.writer.print("{s}{d}{s}{s} ", .{ row.tweak.title.slice(), row.depth, switch (row.what) {
            .tweak, .plugin => "",
            .problem => "!",
        }, if (row.folds) ">" else "" });
        try testing.expectEqualStrings(wanted, out.written());
    }

    test build {
        var r: Rows = .{ .a = testing.allocator };
        defer r.deinit();
        var turned: Turned = .empty;
        defer turned.deinit(testing.allocator);
        var all = [_]W.TweakInfo{ info("g", "", .group, "Fun"), info("g/h", "g", .group, "More"), info("g/h/a", "g/h", .tweak, "Jump"), info("g/b", "g", .tweak, "Run"), info("c", "", .tweak, "Fly") };
        all[4].problem = .from("no");
        try r.build(&all, .{}, &turned);
        try expect(&r, "Fun0> More1> Jump2 Run1 Fly0 Fly1! ");

        // Folding a group hides its contents
        try turned.put(testing.allocator, keyOf("g/h", ""), {});
        try r.build(&all, .{}, &turned);
        try expect(&r, "Fun0> More1> Run1 Fly0 Fly1! ");

        // A search finds things in folded groups, and shows them without the group
        try r.build(&all, .{ .text = "jum" }, &turned);
        try expect(&r, "Jump0 ");
        try r.build(&all, .{ .text = "fun" }, &turned);
        try expect(&r, "");

        // Plugins' are under their titles, which fold too
        for (all[3..]) |*t| t.plugin = .from("example.tools");
        all[3].parent = .empty;
        for (&all, 0..) |*t, i| t.pluginTitle = .from(if (i < 3) "Project" else "Tools");
        try r.build(&all, .{}, &turned);
        try testing.expect(r.all.items[0].what == .plugin and r.all.items[3].what == .plugin);
        try expect(&r, "Fun0> Fun1> More2> Run0> Run1 Fly1 Fly2! ");
        try turned.put(testing.allocator, keyOf("example.tools", ":"), {});
        try r.build(&all, .{}, &turned);
        try expect(&r, "Fun0> Fun1> More2> Run0> ");
        // Wraith's own are first
        all[4].plugin = .from("wraith.shell");
        all[4].problem = .empty;
        const sorted = try arranged(testing.allocator, &all);
        defer testing.allocator.free(sorted);
        try testing.expectEqualStrings("Wraith", sorted[0].pluginTitle.slice());
        try r.build(sorted, .{}, &turned);
        try expect(&r, "Fly0> Fly1 Fun0> Fun1> More2> Run0> ");
        for (&all) |*t| t.plugin = .empty;
        all[3].parent = .from("g");

        _ = turned.remove(keyOf("g/h", ""));
        all[0].isPartOn = true;
        all[1].isPartOn = true;
        all[2].on = true;
        try r.build(&all, .{ .only_on = true }, &turned);
        try expect(&r, "Fun0> More1> Jump2 ");
    }
};

test {
    _ = tests;
}
