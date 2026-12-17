//! The sessions used here, the selected one, and the ones to choose from. Tool thread only.

const std = @import("std");
const lib_view = @import("lib_view");
const Shared = @import("../../Shared.zig");
const wraith = @import("wraith");
const W = wraith.Wraith;
const skry = wraith.skry;
const Text = lib_view.Text;

const Scripts = @This();

shared: *Shared,

/// Every script so far, including ended ones, as the transcript shows who wrote what.
all: std.ArrayList(*Script) = .empty,
picked: ?*Script = null,

/// The language for a new console, from the last one selected.
language: Text = .{},

/// The id of the selected plugin after it stopped, as it may come back.
back: Text = .{},

/// The choices from the last update, with their labels. Their text is in `said`.
choices: std.ArrayList(Choice) = .empty,
labels: std.ArrayList(skry.String) = .empty,
said: std.heap.ArenaAllocator,

pub const Script = struct {
    /// None once it's over.
    session: W.ScriptSession,
    id: []const u8,
    title: []const u8,
    language: []const u8,

    console: bool,

    /// It can be stopped here. A plugin's stops with its plugin.
    stops: bool,

    /// How much it's running for the Console.
    running: u32 = 0,

    pub fn isOver(s: *const Script) bool {
        return s.session.table == null;
    }
};

/// By the id of a script, or of the language for a new console.
const Choice = union(enum) { script: []const u8, new: []const u8 };

pub fn deinit(s: *Scripts) void {
    const a = s.shared.a;
    for (s.all.items) |one| s.free(one);
    s.all.deinit(a);
    s.language.deinit();
    s.back.deinit();
    s.choices.deinit(a);
    s.labels.deinit(a);
    s.said.deinit();
}

fn free(s: *Scripts, one: *Script) void {
    const a = s.shared.a;
    if (!one.isOver()) one.session.drop();
    for ([_][]const u8{ one.id, one.title, one.language }) |text| a.free(text);
    a.destroy(one);
}

pub fn named(s: *const Scripts, id: []const u8) ?*Script {
    for (s.all.items) |one| if (!one.isOver() and std.mem.eql(u8, one.id, id)) return one;
    return null;
}

/// One that stopped since the last call, and has been let go.
pub fn ended(s: *Scripts) ?*Script {
    for (s.all.items) |one| {
        if (one.isOver() or !one.session.isOver()) continue;
        if (s.picked == one and !one.console) s.back.set(s.shared.a, one.id) catch {};
        s.leave(one);
        return one;
    }
    return null;
}

/// Drops its session, which a console opened here ends by.
pub fn leave(s: *Scripts, one: *Script) void {
    one.session.drop();
    one.session = .none;
    if (s.picked == one) s.picked = null;
}

/// Removes ended ones that nothing shows any more.
pub fn sweep(s: *Scripts) void {
    var i = s.all.items.len;
    while (i > 0) {
        i -= 1;
        const one = s.all.items[i];
        if (one.isOver() and one.running == 0) s.free(s.all.swapRemove(i));
    }
}

/// The selected one, or a new console if there's none.
pub fn toRun(s: *Scripts) !*Script {
    if (s.picked) |one| return one;
    const all = s.shared.api.scripts().languages().slice();
    if (all.len == 0) return error.NoLanguage;
    return s.openNew(all[languageOf(all, s.language.get())].id.slice());
}

/// The one called `id`, else the first.
fn languageOf(all: []const W.ScriptLanguage, id: []const u8) usize {
    for (all, 0..) |l, i| if (std.mem.eql(u8, l.id.slice(), id)) return i;
    return 0;
}

/// What a command or choice for a new console in `l` says, in `a`'s memory.
pub fn newLabel(a: std.mem.Allocator, l: W.ScriptLanguage) []const u8 {
    return std.fmt.allocPrint(a, "New {s} console", .{l.title.slice()}) catch "New console";
}

/// Opens a console in `language` and selects it.
pub fn openNew(s: *Scripts, language: []const u8) !*Script {
    const a = s.shared.a;
    const in = try a.dupe(u8, language);
    defer a.free(in);
    const session = s.shared.api.scripts().open(.from(in));
    if (session.table == null) return error.NotRunning;
    return s.add(session, session.id().slice(), in, true, true);
}

/// Opens the one called `id` and selects it.
pub fn goOn(s: *Scripts, id: []const u8) !void {
    for (s.shared.api.scripts().list().slice()) |info| if (std.mem.eql(u8, info.id.slice(), id)) {
        _ = try s.attach(info);
        return;
    };
    return error.NotRunning;
}

fn attach(s: *Scripts, info: W.ScriptInfo) !*Script {
    if (s.named(info.id.slice())) |one| {
        try s.take(one);
        return one;
    }
    const session = s.shared.api.scripts().attach(info.id);
    if (session.table == null) return error.NotRunning;
    return s.add(session, info.id.slice(), info.language.slice(), info.console, info.console or info.path.len > 0);
}

fn take(s: *Scripts, one: *Script) !void {
    try s.language.set(s.shared.a, one.language);
    s.picked = one;
    s.back.clear();
}

/// Opens `session` and selects it. Drops it if that fails.
fn add(s: *Scripts, session: W.ScriptSession, id: []const u8, language: []const u8, console: bool, stops: bool) !*Script {
    errdefer session.drop();
    const a = s.shared.a;
    const one = try a.create(Script);
    errdefer a.destroy(one);
    one.* = .{ .session = session, .id = try a.dupe(u8, id), .title = "", .language = "", .console = console, .stops = stops };
    errdefer a.free(one.id);
    one.language = try a.dupe(u8, language);
    errdefer a.free(one.language);
    one.title = try a.dupe(u8, for (s.shared.api.scripts().list().slice()) |info| {
        if (std.mem.eql(u8, info.id.slice(), one.id)) break info.title.slice();
    } else one.id);
    errdefer a.free(one.title);
    try s.all.ensureUnusedCapacity(a, 1);
    try s.take(one);
    s.all.appendAssumeCapacity(one);
    return one;
}

/// Picks the plugin that was before it stopped, once it's running again. True if it has.
pub fn pickBack(s: *Scripts) bool {
    if (s.back.get().len == 0 or s.picked != null) return false;
    for (s.shared.api.scripts().list().slice()) |info| if (info.state == .running and std.mem.eql(u8, info.id.slice(), s.back.get())) {
        _ = s.attach(info) catch return false;
        return true;
    };
    return false;
}

/// Updates the choices, and returns the selected one.
pub fn look(s: *Scripts) !u32 {
    return @intCast(try s.list(s.shared.api.scripts().list().slice(), s.shared.api.scripts().languages().slice()));
}

/// The one at `at` in the last list.
pub fn pick(s: *Scripts, at: usize) !void {
    if (at >= s.choices.items.len) return;
    switch (s.choices.items[at]) {
        .script => |id| try s.goOn(id),
        .new => |language| _ = try s.openNew(language),
    }
}

/// Fills `choices` and `labels`, and returns the selected one.
fn list(s: *Scripts, infos: []const W.ScriptInfo, languages: []const W.ScriptLanguage) !usize {
    const a = s.shared.a;
    s.choices.clearRetainingCapacity();
    s.labels.clearRetainingCapacity();
    _ = s.said.reset(.retain_capacity);
    const said = s.said.allocator();
    var at: ?usize = null;
    for ([_]bool{ true, false }) |consoles| for (infos) |info| {
        // One that's starting can't be opened, unless it already is
        if (info.console != consoles or info.state == .stopping or (info.state == .starting and s.named(info.id.slice()) == null)) continue;
        if (s.picked) |one| if (std.mem.eql(u8, one.id, info.id.slice())) {
            at = s.choices.items.len;
        };
        try s.choices.append(a, .{ .script = try said.dupe(u8, info.id.slice()) });
        try s.labels.append(a, .from(try said.dupe(u8, info.title.slice())));
    };
    const first = s.choices.items.len;
    for (languages) |l| {
        try s.choices.append(a, .{ .new = try said.dupe(u8, l.id.slice()) });
        try s.labels.append(a, .from(newLabel(said, l)));
    }
    // If none is selected, running something makes one
    return at orelse if (languages.len > 0) first + languageOf(languages, s.language.get()) else 0;
}
