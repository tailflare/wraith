//! One language's code in a file or console, for the plugin that runs the language.

const std = @import("std");
const usage = @import("lib_usage");
const wraith = @import("wraith");
const Lifetime = @import("Lifetime.zig");
const PluginSkry = @import("PluginSkry.zig");
const Plugins = @import("Plugins.zig");
const ScriptFile = @import("ScriptFile.zig");
const ScriptSource = @import("ScriptSource.zig");
const Sessions = @import("Sessions.zig");
const Tasks = @import("Tasks.zig");
const W = wraith.Wraith;

const Script = @This();

const gpa = usage.heap.named("scripts");

plugins: *Plugins,
about: About,

/// What runs its language, which stays while this is here.
runner: *Plugins.Entry,

lifetime: Lifetime,
source: *ScriptSource,
raw: W.Script,

/// The same, refusing calls once it's closed.
guarded: W.Script,

sessions: Sessions.Attached = .{},

/// A script's origin and id. Owned by its maker, and outlives it.
pub const About = struct {
    id: []const u8,
    title: []const u8,
    language: []const u8,

    /// What it logs and uses is under this.
    scope: []const u8,

    /// The plugin its file is in, or the project.
    plugin: []const u8,

    kind: Kind,

    pub const Kind = union(enum) { console, file: *ScriptFile.Running };
};

pub const Error = error{
    OutOfMemory,

    /// The plugin for its language can't run it. The log has details.
    Failed,
};

/// Takes over `runner`, from `Plugins.useRunner`, even if this fails. Call from a task.
pub fn open(plugins: *Plugins, runner: *Plugins.Entry, checked: *PluginSkry.Checked, about: About) Error!*Script {
    errdefer plugins.letGo(runner);
    var arena: std.heap.ArenaAllocator = .init(gpa);
    defer arena.deinit();
    const see = try plugins.seenBy(arena.allocator(), about.plugin);
    const s = try gpa.create(Script);
    errdefer gpa.destroy(s);
    s.* = .{ .plugins = plugins, .about = about, .runner = runner, .lifetime = undefined, .source = undefined, .raw = .none, .guarded = .none };
    const l = &s.lifetime;
    try l.init(see.plugin, .{ .id = about.scope, .on_fibers = runner.plugin.?.lifetime.tasks.on_fibers, .checked = checked, .of = about.plugin, .folder = see.plugin.folder });
    errdefer _ = l.end();
    try l.settings.see(null, see.settings);
    s.source = try .create(gpa, plugins.host.fibers.io(), see.plugin.runtime, &l.locating, .{
        .main = if (about.kind == .file) about.kind.file.file.place.path else "",
        .folder = see.plugin.folder,
        .checked = checked,
        .running = if (about.kind == .file) about.kind.file else null,
        .player = plugins.host.player,
        .plugin = about.plugin,
        .files = &plugins.files,
        .language = about.language,
        .preludes = see.preludes,
    });
    errdefer s.source.destroy();
    const with = runner.plugin.?.runnerOf(about.language) orelse {
        plugins.host.log.print(.err, runner.id(), "it can't run {s}, though it says it can", .{about.language});
        return error.Failed;
    };
    var loading: Loading = .{ .s = s, .runner = with };
    l.tasks.runHere(&loading, Loading.run);
    if (s.raw.table == null) return error.Failed;
    errdefer s.raw.drop();
    s.guarded = l.guards.wrap(W.Script, "Wraith.Script", s.raw) catch return error.Failed;
    try plugins.addScript(s);
    return s;
}

const Loading = struct {
    s: *Script,
    runner: W.ScriptRunner,

    fn run(x: *Loading) void {
        defer Tasks.letGo();
        x.s.raw = x.runner.load(.from(x.s.source), .from(&x.s.lifetime.handed));
    }
};

/// Stops it and undoes what it made. Parks until done. False if a call is stuck in it.
pub fn close(s: *Script) bool {
    s.plugins.removeScript(s);
    // What it applies is undone while it still can
    s.plugins.host.scene.release(&s.lifetime.things);
    s.plugins.host.fibers.runBlocking(s, struct {
        fn run(x: *Script) void {
            x.sessions.close();
            x.lifetime.close();
        }
    }.run);
    if (s.lifetime.wait()) return true;
    s.stay();
    return false;
}

/// Something of it's still running, so what that uses stays, with what runs its language.
pub fn stay(s: *Script) void {
    s.source.running = null;
    s.lifetime.provided.stay();
    s.runner.plugin.?.unloads = false;
    s.lifetime.plugin.is_stuck = true;
    s.plugins.letGo(s.runner);
}

/// Once closed.
pub fn free(s: *Script) void {
    s.lifetime.tasks.runHere(s.raw, W.Script.drop);
    Tasks.letGo();
    s.source.destroy();
    s.lifetime.deinit();
    s.plugins.letGo(s.runner);
    gpa.destroy(s);
}

/// Runs code typed for it. None out of memory.
pub fn repl(s: *Script) W.ScriptRepl {
    const made = s.raw.repl();
    if (made.table == null) return .none;
    return s.lifetime.guards.wrap(W.ScriptRepl, "Wraith.ScriptRepl", made) catch {
        made.drop();
        return .none;
    };
}
