//! `Wraith.Project`: a plugin's view of the game's `Project`.

const std = @import("std");
const usage = @import("lib_usage");
const wraith = @import("wraith");
const rt = @import("skry_rt_zig");
const Answers = @import("../game/Answers.zig");
const Game = @import("../game/Game.zig");
const files = @import("lib_files");
const folders = @import("shared_plugins");
const Manifest = @import("Manifest.zig");
const Project = @import("Project.zig");
const W = wraith.Wraith;
const skry = wraith.skry;

const gpa = usage.heap.named("project");

/// A plugin's `Game`, as its project.
pub const Api = opaque {
    pub fn read(x: *Api, path: []const u8) W.ProjectError.Error![]const u8 {
        const g = x.game();
        const a = Answers.fresh() catch |err| return explained(g, err, "");
        return x.project().read(a, path) catch |err| return explained(g, err, path);
    }

    pub fn write(x: *Api, path: []const u8, data: []const u8) W.ProjectError {
        return .from(x.project().write(path, data) catch |err| @as(Project.Error!void, explained(x.game(), err, path)));
    }

    pub fn remove(x: *Api, path: []const u8) void {
        x.project().remove(path);
    }

    pub fn list(x: *Api, in: []const u8, suffix: []const u8) []const skry.String {
        const a = Answers.fresh() catch return &.{};
        const found = x.project().list(a, in, suffix) catch return &.{};
        const out = a.alloc(skry.String, found.len) catch return &.{};
        for (out, found) |*to, path| to.* = .from(path);
        return out;
    }

    pub fn folder(x: *Api) skry.String {
        return .from(x.project().folder);
    }

    pub fn plugin(x: *Api) skry.Result(W.ProjectError, skry.Opt(W.Plugin)) {
        const g = x.game();
        const a = Answers.fresh() catch |err| return .from(explained(g, err, ""));
        const found = Manifest.read(a, g.api, x.project()) catch |err| return .from(explained(g, err, ""));
        return .from(skry.Opt(W.Plugin).from(switch (found orelse return .from(skry.Opt(W.Plugin).none)) {
            .ok => |d| d.plugin.*,
            .bad => |why| return .from(rt.explain(g.runtime, error.NotAPlugin, "{f}", .{why})),
        }));
    }

    pub fn setPlugin(x: *Api, to: W.Plugin) W.ProjectError {
        return x.say(.{ .plugin = &to });
    }

    pub fn games(x: *Api) W.ProjectError.Error![]const W.PluginGame {
        const g = x.game();
        const a = Answers.fresh() catch |err| return explained(g, err, "");
        const found = Manifest.read(a, g.api, x.project()) catch |err| return explained(g, err, "");
        return switch (found orelse return &.{}) {
            .ok => |d| folders.Manifest.gamesOf(a, d.games) catch |err| explained(g, err, ""),
            .bad => |why| rt.explain(g.runtime, error.NotAPlugin, "{f}", .{why}),
        };
    }

    pub fn setGames(x: *Api, to: []const W.PluginGame) W.ProjectError {
        return x.say(.{ .games = to });
    }

    pub fn uses(x: *Api) []const W.Dependency {
        const a = Answers.fresh() catch return &.{};
        const checker = x.game().player.problems.checker orelse return &.{};
        return checker.uses(checker.ctx, a) catch &.{};
    }

    pub fn name(x: *Api) skry.Result(W.ProjectError, skry.String) {
        const g = x.game();
        const a = Answers.fresh() catch |err| return .from(explained(g, err, ""));
        const found = Manifest.read(a, g.api, x.project()) catch |err| return .from(explained(g, err, ""));
        return .from(switch (found orelse return .from(skry.String.empty)) {
            .ok => |d| skry.String.from(d.name),
            .bad => |why| return .from(rt.explain(g.runtime, error.NotAPlugin, "{f}", .{why})),
        });
    }

    pub fn setName(x: *Api, to: []const u8) W.ProjectError {
        return x.say(.{ .name = to });
    }

    fn say(x: *Api, what: Manifest.Change) W.ProjectError {
        const g = x.game();
        var arena: std.heap.ArenaAllocator = .init(gpa);
        defer arena.deinit();
        var why: []const u8 = "";
        return .from(Manifest.change(arena.allocator(), g.api, x.project(), g.player.targets.here.exe, what, &why) catch |err| @as(Project.Error!void, switch (err) {
            error.OutOfMemory => explained(g, err, ""),
            error.NotAPlugin => rt.explain(g.runtime, error.NotAPlugin, "{s}", .{why}),
        }));
    }

    pub fn replace(x: *Api, these: []const W.FileData) W.ProjectError {
        const g = x.game();
        const all = gpa.alloc(files.File, these.len) catch |err| return .from(@as(Project.Error!void, explained(g, err, "")));
        defer gpa.free(all);
        for (these, all) |from, *to| to.* = .{ .path = from.path.slice(), .data = from.data.slice() };
        return .from(x.project().replace(all) catch |err| @as(Project.Error!void, explained(g, err, "one of these names")));
    }

    pub fn changes(x: *Api) u32 {
        return x.project().changes.load(.acquire);
    }

    pub fn problems(x: *Api) skry.ConstSlice(W.FileProblem) {
        const a = Answers.fresh() catch return .empty;
        return x.game().player.problems.get(a) catch .empty;
    }

    pub fn check(x: *Api, path: []const u8, text: []const u8) W.ProjectError.Error![]const W.FileProblem {
        const g = x.game();
        const a = Answers.fresh() catch |err| return explained(g, err, "");
        const checker = g.player.problems.checker orelse return &.{};
        return checker.check(checker.ctx, a, path, text) catch |err| return explained(g, err, path);
    }

    pub fn checks(x: *Api) u32 {
        return x.game().player.problems.changes.load(.acquire);
    }

    fn game(x: *Api) *Game {
        return @ptrCast(@alignCast(x));
    }

    fn project(x: *Api) *Project {
        return &x.game().player.project;
    }
};

fn explained(g: *Game, err: anyerror, path: []const u8) Project.Error {
    const r = g.runtime;
    return switch (err) {
        error.NotFound => rt.explain(r, error.NotFound, "can't find {s}", .{path}),
        error.InvalidPath => rt.explain(r, error.InvalidPath, "{s} isn't a valid project file name", .{path}),
        error.OutOfMemory => rt.explain(r, error.Failed, "out of memory", .{}),
        else => rt.explain(r, error.Failed, "{t}", .{err}),
    };
}

const tests = struct {
    const testing = std.testing;

    test "a plugin has the project's files, and hears why not" {
        var h: Game.Harness = undefined;
        try h.init();
        defer h.deinit();
        const x = h.game.project();
        const before = x.changes();
        try x.write("notes/a.txt", "hi");
        try testing.expect(x.changes() != before);
        try testing.expectEqualStrings("hi", (try h.get(x.read("notes/a.txt"))));
        try testing.expectEqualStrings("notes/a.txt", x.list("notes", ".txt")[0].slice());
        try testing.expectError(error.InvalidPath, x.write("../a", "hi"));
        try testing.expectError(error.NotFound, x.read("b.txt"));
        try testing.expectEqualStrings("can't find b.txt", rt.explanation(h.runtime, error.NotFound));
        try testing.expectEqual(null, x.folder());
        x.remove("notes/a.txt");
        try testing.expectEqual(0, x.list("", "").len);

        try testing.expectEqual(null, (try h.get(x.plugin())));
        try testing.expectEqual(0, (try x.games()).len);
        const files_run = [_]skry.String{ .from("a.lua"), .from("b.wrs") };
        const needs = [_]W.Dependency{.{ .id = .from("wraith.unity"), .min = .from("1.0.0") }};
        try x.setPlugin(.{ .title = .from("Ours"), .version = .from("1"), .wrs = .from(@constCast(&files_run)), .depends = .from(@constCast(&needs)) });
        try testing.expectEqualStrings("b.wrs", (try h.get(x.plugin())).?.wrs.slice()[1].slice());
        try testing.expectEqualStrings("wraith.unity", (try h.get(x.plugin())).?.depends.slice()[0].id.slice());
        try x.replace(&[_]W.FileData{.{ .path = .from("plugin.skry"), .data = .from("const a: i32 = 1;") }});
        try testing.expectError(error.NotAPlugin, x.plugin());
        try testing.expectError(error.NotAPlugin, x.setPlugin(.{ .title = .from("Mine"), .version = .from("1") }));
        try testing.expectEqualStrings("plugin.skry has no Wraith.Plugin constant", rt.explanation(h.runtime, error.NotAPlugin));
        try testing.expectError(error.InvalidPath, x.replace(&[_]W.FileData{.{ .path = .from("../a"), .data = .empty }}));
    }
};

test {
    _ = tests;
}
