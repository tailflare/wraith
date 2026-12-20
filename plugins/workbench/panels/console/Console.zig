//! Runs code in any supported language, in an empty session or inside a plugin's script. Output shows above the prompt.

const std = @import("std");
const wraith = @import("wraith");
const lib_view = @import("lib_view");
const Shared = @import("../../Shared.zig");
const Prompt = @import("Prompt.zig");
const Scripts = @import("Scripts.zig");
const Transcript = @import("Transcript.zig");
const W = wraith.Wraith;
const skry = wraith.skry;
const Ui = @import("wraith_ui").Wraith.Ui;
const Vec2f = @import("wraith_math").Wraith.Math.Vec2f;
const Described = @import("../../Described.zig").Described;
const Script = Scripts.Script;

const Console = @This();

view: Described(Console),
shared: *Shared,
scripts: Scripts,
transcript: Transcript,

/// Null without the memory for it.
prompt: ?Prompt = null,
runs: std.ArrayList(Run) = .empty,

/// Where the new log lines start.
next: u64 = 0,

const Run = struct { in: *Script, promise: Promise };
const Result = skry.Result(W.ScriptError, W.ScriptRan);
const Promise = wraith.Skry.Promise(Result);

pub fn open(p: *Console, shared: *Shared) void {
    p.* = .{
        .view = undefined,
        .shared = shared,
        .scripts = .{ .shared = shared, .said = .init(shared.a) },
        .transcript = .init(shared),
    };
    p.view.open(shared, p, .{ .key = .from("console"), .title = .from("Console"), .icon = .from("terminal") });
    p.prompt = @as(Prompt, undefined);
    p.prompt.?.open(p) catch {
        p.prompt = null;
    };
}

pub fn close(p: *Console) void {
    for (p.runs.items) |one| _ = one.promise.cancel();
    p.runs.deinit(p.shared.a);
    p.view.close();
    if (p.prompt) |*x| x.close();
    p.transcript.deinit();
    p.scripts.deinit();
}

/// Call each frame, visible or not, as code keeps running.
pub fn follow(p: *Console) void {
    if (p.prompt) |*x| x.words.follow();
    // Read before the log, so a script's output comes before its result
    var settled: usize = 0;
    for (0..p.runs.items.len) |i| if (p.runs.items[i].promise.settled()) {
        // In the order they were run
        const one = p.runs.orderedRemove(i);
        p.runs.insertAssumeCapacity(settled, one);
        settled += 1;
    };
    p.hearLog();
    for (p.runs.items[0..settled]) |one| p.take(one);
    p.runs.replaceRangeAssumeCapacity(0, settled, &.{});
    while (p.scripts.ended()) |one| {
        p.note(one, "stopped");
        p.changed();
    }
    if (p.scripts.pickBack()) p.changed();
    p.transcript.fit(std.math.cast(usize, p.shared.api.log().limit()) orelse std.math.maxInt(usize));
}

fn hearLog(p: *Console) void {
    while (true) {
        const page = p.shared.api.log().since(p.next);
        p.next = page.next;
        if (page.entries.slice().len == 0) return;
        for (page.entries.slice()) |e| if (p.scripts.named(e.scope.slice())) |one| p.transcript.logged(one, e.level, e.message.slice());
    }
}

/// What it came to.
fn take(p: *Console, one: Run) void {
    defer one.promise.drop();
    one.in.running -= 1;
    const ran = given(one.promise) catch |err| return p.transcript.say(one.in, .raised, p.shared.why(err));
    if (ran.raised.optional()) |why| p.transcript.say(one.in, .raised, why) else p.transcript.give(one.in, ran.values.slice());
}

fn given(promise: Promise) !W.ScriptRan {
    var out: Result = undefined;
    try promise.take(&out).check();
    return out.get();
}

fn note(p: *Console, one: *Script, comptime what: []const u8) void {
    const said = std.fmt.allocPrint(p.shared.a, "{s} " ++ what, .{one.title}) catch return p.transcript.say(one, .note, what);
    defer p.shared.a.free(said);
    p.transcript.say(one, .note, said);
}

/// Runs the typed code.
pub fn enter(p: *Console, typed: []const u8) void {
    p.run(typed) catch |err| p.failed(err);
}

fn run(p: *Console, typed: []const u8) !void {
    const code = std.mem.trim(u8, typed, " \t\r\n");
    if (code.len == 0) return;
    const one = try p.scripts.toRun();
    try p.runs.ensureUnusedCapacity(p.shared.a, 1);
    p.transcript.say(one, .code, code);
    p.transcript.following = true;
    const promise = one.session.run(.from(code));
    if (promise.table == null) return error.OutOfMemory;
    p.runs.appendAssumeCapacity(.{ .in = one, .promise = promise });
    one.running += 1;
}

/// Shows the error, if there's somewhere to.
fn failed(p: *Console, err: anyerror) void {
    if (p.scripts.picked) |one| return p.transcript.say(one, .raised, p.shared.why(err));
    std.log.scoped(.console).warn("no console: {s}", .{p.shared.why(err)});
}

/// Another script was selected to run the typed code in, or none.
fn changed(p: *Console) void {
    if (p.prompt) |*x| x.follow();
}

/// The selection and its scripts can change without a notification.
pub fn seen(p: *Console) void {
    p.view.changed();
}

pub fn build(p: *Console, a: std.mem.Allocator, in: Ui.View) !void {
    if (p.scripts.all.items.len == 0 and p.shared.api.scripts().languages().len == 0)
        return in.with(.{ .tone = .quiet }).text(.from("Turn on a script plugin to use the console. Wraith comes with Lua and JavaScript."));
    const corner = in.corner();
    if (p.scripts.picked) |one| if (one.running > 0) corner.with(.{ .key = .from("interrupt"), .icon = .from("square"), .tone = .danger, .tip = .from("Stop the running code") }).button(.from("Interrupt"), try lib_view.handlers.press(a, do, .{ p, Does.interrupt }));
    const at = try p.scripts.look();
    if (p.scripts.labels.items.len > 0) corner.with(.{ .key = .from("script"), .width = 160 }).choice(.empty, .from(p.scripts.labels.items), at, .init(p, pick));
    const prompt = if (p.prompt) |*x| x else return;
    const ui = in.with(.{ .spacing = 0 }).column();
    ui.with(.{ .key = .from("transcript") }).canvas(0, .init(p, draw));
    prompt.build(ui.with(.{ .key = .from("prompt") }));
    try p.commands(a, in);
}

fn pick(p: *Console, at: u32) void {
    if (p.scripts.pick(at)) |_| p.changed() else |err| p.failed(err);
}

fn draw(p: *Console, d: Ui.Draw, size: Vec2f) void {
    const prompt = &p.prompt.?;
    if (p.transcript.draw(d, size, "Output shows here.")) |code| prompt.set(code);
}

const Does = enum { run, interrupt, reset, stop, only, clear };
const O = @import("../../offers.zig").Offers(Console, Does, do);

fn commands(p: *Console, a: std.mem.Allocator, ui: Ui.View) !void {
    const one = p.scripts.picked;
    try O.inView(p, a, ui, &.{
        .{ .does = .run, .label = "Run", .keys = p.shared.keys.panel.now.enter, .tip = "What you've typed" },
        .{ .does = .interrupt, .label = "Interrupt", .enabled = one != null and one.?.running > 0, .tip = "Stop the running code with an error" },
    });
    for (p.shared.api.scripts().languages().slice()) |l|
        ui.with(.{ .tip = .from("An empty script for the console") }).command(.from(Scripts.newLabel(a, l)), .empty, try lib_view.handlers.press(a, openNew, .{ p, try a.dupe(u8, l.id.slice()) }));
    try O.inView(p, a, ui, &.{
        .{ .does = .reset, .label = "Reset console", .enabled = one != null and one.?.console, .tip = "Start over with a new one" },
        .{ .does = .stop, .label = "Stop session", .enabled = one != null and one.?.stops, .tip = "Stop it and undo what it did in the game. A plugin's session stops its plugin too" },
        .line,
    });
    try p.transcript.commands(a, ui);
    try O.inView(p, a, ui, &.{
        .{ .does = .only, .label = "Only this script", .enabled = one != null or p.transcript.only != null, .on = p.transcript.only != null, .tip = "Hide output from other scripts" },
        .{ .does = .clear, .label = "Clear", .keys = p.shared.keys.panel.now.clear, .enabled = p.transcript.blocks.items.len > 0, .tip = "Doesn't affect scripts" },
    });
}

fn openNew(p: *Console, language: []const u8) void {
    if (p.scripts.openNew(language)) |_| p.changed() else |err| p.failed(err);
}

fn do(p: *Console, what: Does) void {
    const one = p.scripts.picked;
    switch (what) {
        .run => if (p.prompt) |*x| x.run(),
        .interrupt => if (one) |x| x.session.interrupt(),
        .reset => p.reset(one orelse return),
        .stop => p.stop(one orelse return),
        .only => {
            p.transcript.only = if (p.transcript.only == null) one else null;
            p.transcript.stale = true;
        },
        .clear => p.clear(),
    }
}

/// What the Sessions panel asked for.
pub fn goOn(p: *Console, to: Shared.Console) void {
    if (switch (to) {
        .script => |id| p.scripts.goOn(id),
        .new => |language| if (p.scripts.openNew(language)) |_| {} else |err| err,
    }) |_| p.changed() else |err| p.failed(err);
}

fn stop(p: *Console, one: *Script) void {
    // Whoever opened it
    _ = p.shared.api.scripts().end(.from(one.id));
    p.scripts.leave(one);
    p.note(one, "stopped");
    p.changed();
}

fn reset(p: *Console, one: *Script) void {
    p.stop(one);
    if (p.scripts.openNew(one.language)) |new| p.note(new, "started") else |err| p.failed(err);
}

fn clear(p: *Console) void {
    p.transcript.clear();
    // Their results aren't expanded any more
    for (p.scripts.all.items) |one| if (!one.isOver()) one.session.forget();
    p.scripts.sweep();
}
