//! `Wraith.Project`: a plugin's view of the game's `Project`.

const std = @import("std");
const usage = @import("lib_usage");
const wraith = @import("wraith");
const rt = @import("skry_rt_zig");
const Answers = @import("../game/Answers.zig");
const Game = @import("../game/Game.zig");
const files = @import("lib_files");
const Manifest = @import("Manifest.zig");
const Project = @import("Project.zig");
const W = wraith.Wraith;
const skry = wraith.skry;

const gpa = usage.heap.named("project");

/// A plugin's `Game`, as its project.
pub const Api = opaque {
    pub fn read(x: *Api, path: skry.String) skry.Result(W.ProjectError, skry.ConstSlice(u8)) {
        const g = x.game();
        const a = Answers.fresh() catch |err| return .from(explained(g, err, ""));
        return .from(skry.ConstSlice(u8).from(x.project().read(a, path.slice()) catch |err| return .from(explained(g, err, path.slice()))));
    }

    pub fn write(x: *Api, path: skry.String, data: skry.ConstSlice(u8)) W.ProjectError {
        return .from(x.project().write(path.slice(), data.slice()) catch |err| @as(Project.Error!void, explained(x.game(), err, path.slice())));
    }

    pub fn remove(x: *Api, path: skry.String) void {
        x.project().remove(path.slice());
    }

    pub fn list(x: *Api, in: skry.String, suffix: skry.String) skry.ConstSlice(skry.String) {
        const a = Answers.fresh() catch return .empty;
        const found = x.project().list(a, in.slice(), suffix.slice()) catch return .empty;
        const out = a.alloc(skry.String, found.len) catch return .empty;
        for (out, found) |*to, path| to.* = .from(path);
        return .from(out);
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

    pub fn setTitle(x: *Api, title: skry.String) W.ProjectError {
        return x.say(.{ .title = title.slice() });
    }

    pub fn setScripts(x: *Api, paths: skry.ConstSlice(skry.String)) W.ProjectError {
        const a = Answers.fresh() catch |err| return .from(@as(Project.Error!void, explained(x.game(), err, "")));
        const all = a.alloc([]const u8, paths.len) catch |err| return .from(@as(Project.Error!void, explained(x.game(), err, "")));
        for (paths.slice(), all) |from, *to| to.* = from.slice();
        return x.say(.{ .scripts = all });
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

    pub fn setName(x: *Api, to: skry.String) W.ProjectError {
        return x.say(.{ .name = to.slice() });
    }

    pub fn setVersion(x: *Api, version: skry.String) W.ProjectError {
        return x.say(.{ .version = version.slice() });
    }

    fn say(x: *Api, what: Manifest.Change) W.ProjectError {
        const g = x.game();
        var arena: std.heap.ArenaAllocator = .init(gpa);
        defer arena.deinit();
        var why: []const u8 = "";
        return .from(Manifest.change(arena.allocator(), x.project(), g.player.targets.here.exe, what, &why) catch |err| @as(Project.Error!void, switch (err) {
            error.OutOfMemory => explained(g, err, ""),
            error.NotAPlugin => rt.explain(g.runtime, error.NotAPlugin, "{s}", .{why}),
        }));
    }

    pub fn replace(x: *Api, these: skry.ConstSlice(W.FileData)) W.ProjectError {
        const g = x.game();
        const all = gpa.alloc(files.File, these.len) catch |err| return .from(@as(Project.Error!void, explained(g, err, "")));
        defer gpa.free(all);
        for (these.slice(), all) |from, *to| to.* = .{ .path = from.path.slice(), .data = from.data.slice() };
        return .from(x.project().replace(all) catch |err| @as(Project.Error!void, explained(g, err, "one of these names")));
    }

    pub fn changes(x: *Api) u32 {
        return x.project().changes.load(.acquire);
    }

    pub fn problems(x: *Api) skry.ConstSlice(W.FileProblem) {
        const a = Answers.fresh() catch return .empty;
        return x.game().player.problems.get(a) catch .empty;
    }

    pub fn check(x: *Api, path: skry.String, text: skry.String) skry.Result(W.ProjectError, skry.ConstSlice(W.FileProblem)) {
        const g = x.game();
        const a = Answers.fresh() catch |err| return .from(explained(g, err, ""));
        const checker = g.player.problems.checker orelse return .from(skry.ConstSlice(W.FileProblem).empty);
        return .from(skry.ConstSlice(W.FileProblem).from(checker.check(checker.ctx, a, path.slice(), text.slice()) catch |err| return .from(explained(g, err, path.slice()))));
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

const testing = std.testing;

test "a plugin has the project's files, and hears why not" {
    var h: Game.Harness = undefined;
    try h.init();
    defer h.deinit();
    const x = h.game.project();
    const before = x.changes();
    try x.write(.from("notes/a.txt"), .from("hi")).check();
    try testing.expect(x.changes() != before);
    try testing.expectEqualStrings("hi", (try h.get(x.read(.from("notes/a.txt")))).slice());
    try testing.expectEqualStrings("notes/a.txt", x.list(.from("notes"), .from(".txt")).slice()[0].slice());
    try testing.expectError(error.InvalidPath, x.write(.from("../a"), .from("hi")).check());
    try testing.expectError(error.NotFound, x.read(.from("b.txt")).get());
    try testing.expectEqualStrings("can't find b.txt", rt.explanation(h.runtime, error.NotFound));
    try testing.expectEqual(null, x.folder().optional());
    x.remove(.from("notes/a.txt"));
    try testing.expectEqual(0, x.list(.empty, .empty).len);

    try testing.expectEqual(null, (try h.get(x.plugin())).get());
    try x.setScripts(.from(&[_]skry.String{ .from("a.lua"), .from("b.wrs") })).check();
    try testing.expectEqualStrings("b.wrs", (try h.get(x.plugin())).get().?.scripts.slice()[1].slice());
    try x.replace(.from(&[_]W.FileData{.{ .path = .from("plugin.skry"), .data = .from("const a: i32 = 1;") }})).check();
    try testing.expectError(error.NotAPlugin, x.plugin().get());
    try testing.expectError(error.NotAPlugin, x.setTitle(.from("Mine")).check());
    try testing.expectEqualStrings("plugin.skry has no Wraith.Plugin constant", rt.explanation(h.runtime, error.NotAPlugin));
    try testing.expectError(error.InvalidPath, x.replace(.from(&[_]W.FileData{.{ .path = .from("../a"), .data = .empty }})).check());
}
