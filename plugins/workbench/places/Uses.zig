//! Sections of Details for what uses the selected memory, or what the selected instruction uses.

const std = @import("std");
const lib_view = @import("lib_view");
const W = @import("wraith").Wraith;
const Facts = @import("plugins_shared").Facts;
const Shared = @import("../Shared.zig");
const Watching = @import("../Watching.zig");
const numbers = @import("plugins_shared").numbers;
const units = @import("plugins_shared").units;
const Ui = @import("wraith_ui").Wraith.Ui;

const row_h = 21;

/// A column at the right of the first.
const Column = struct { title: []const u8 = "", width: f32, tone: Ui.Tone = .soft };

/// For the `size` bytes at `address`, which are a `kind` if that's known, `big` endian or not.
pub fn ofMemory(all: *const Facts, address: usize, size: usize, kind: ?W.ValueKind, big: bool) !void {
    const shared = Shared.of(all.common);
    const one = shared.watching.at(address, false);
    const f = all.head("uses", "What uses it");
    heading(&f, one);
    const running = one != null and one.?.running;
    const tools = f.ui.with(.{ .key = .from("tools"), .spacing = 6 }).flow();
    for ([_]Watching.For{ .writes, .reads }, [_][]const u8{ "What writes it", "What reads it" }, [_][]const u8{ "Find every instruction that writes to it", "Find every instruction that reads it" }) |what, label, tip| {
        tools.with(.{ .key = .from(@tagName(what)), .on = running and one.?.what == what, .tip = .from(tip) }).button(label, try lib_view.handlers.press(all.a, Shared.watch, .{ shared, what, address, size }));
    }
    try stopping(&f, tools, address, false, running);
    problem(&f, address);
    const x = one orelse return;
    x.look();
    const watched = x.watch.size();
    if (watched < size) f.note(.quiet, units.say(f.a, "Watching the first {d} of {d} bytes.", .{ watched, size }));
    const columns = [_]Column{ .{ .title = "Times", .width = 62 }, .{ .title = if (x.what == .writes) "Wrote" else "Read", .width = 72, .tone = .second } };
    titles(&f, "Code", &columns);
    try list(&f, x, .{ .facts = f, .address = address, .code = false, .kind = kind, .big = big });
    empty(&f, x, "Nothing yet");
}

/// Of the instruction at `address`.
pub fn ofCode(all: *const Facts, address: usize) !void {
    const shared = Shared.of(all.common);
    const one = shared.watching.at(address, true);
    const f = all.head("accesses", "What it accesses");
    heading(&f, one);
    const running = one != null and one.?.running;
    const tools = f.ui.with(.{ .key = .from("tools"), .spacing = 6 }).flow();
    tools.with(.{ .key = .from("used"), .on = running, .tip = .from("Find every address it reads or writes") }).button("What it accesses", try lib_view.handlers.press(all.a, Shared.watch, .{ shared, .used, address, @as(usize, 1) }));
    try stopping(&f, tools, address, true, running);
    problem(&f, address);
    const x = one orelse return;
    x.look();
    titles(&f, "Address", &used_columns);
    try list(&f, x, .{ .facts = f, .address = address, .code = true, .kind = null });
    empty(&f, x, "Not run yet");
}

const used_columns = [_]Column{ .{ .title = "Does", .width = 78, .tone = .quiet }, .{ .title = "Times", .width = 56 }, .{ .title = "Now", .width = 72, .tone = .second } };

fn stopping(f: *const Facts, tools: Ui.View, address: usize, code: bool, running: bool) !void {
    tools.with(.{ .key = .from("stop"), .enabled = running, .tip = .from("Keeps the results") }).button("Stop", try lib_view.handlers.press(f.a, stop, .{ Shared.of(f.common), address, code }));
}

fn stop(shared: *Shared, address: usize, code: bool) void {
    if (shared.watching.at(address, code)) |one| one.stop();
}

/// The uses, with a row each, built as they come into view.
const Listed = struct {
    facts: Facts,
    address: usize,
    code: bool,
    kind: ?W.ValueKind,
    big: bool = false,

    fn row(l: *Listed, ui: Ui.View, i: u64) void {
        l.put(ui, i) catch {};
    }

    fn put(l: *Listed, in: Ui.View, i: u64) !void {
        const f = &l.facts;
        const x = Shared.of(f.common).watching.at(l.address, l.code) orelse return;
        if (i >= x.uses.len) return;
        const use = &x.uses[@intCast(i)];
        const ui = in.with(.{ .grow = 1, .spacing = 6 }).row();
        if (l.code) {
            const bytes = Shared.of(f.common).api.memory().readAvailable(use.address, @min(use.size, 8), .live);
            const value = valueOf(Shared.of(f.common), f.a, null, false, bytes);
            const does = units.say(f.a, "{s} {d}", .{ if (!use.writes) "reads" else if (use.reads) "changes" else "writes", use.size });
            try l.first(ui, x, use.address, named(Shared.of(f.common), f.a, use.address), .{ .hex = .{ .address = use.address, .size = use.size } });
            cells(ui, &used_columns, &.{ does, units.count(f.a, use.times), value });
            return;
        }
        const at = use.instruction.get();
        const key = at orelse ipOf(&use.cpu);
        const text = if (at) |to| named(Shared.of(f.common), f.a, to) else units.say(f.a, "before {s}", .{named(Shared.of(f.common), f.a, key)});
        var raw: [8]u8 = undefined;
        std.mem.writeInt(u64, &raw, use.value, .little);
        const value = valueOf(Shared.of(f.common), f.a, l.kind, l.big, raw[0..@min(use.size, 8)]);
        try l.first(ui, x, key, text, .{ .code = key });
        cells(ui, &.{ .{ .width = 62 }, .{ .width = 72, .tone = .second } }, &.{ units.count(f.a, use.times), value });
    }

    /// The link it goes to, with the last clicked one marked.
    fn first(l: *Listed, ui: Ui.View, x: *const Watching.One, key: usize, text: []const u8, go: Facts.Go) !void {
        ui.with(.{ .key = .from("first"), .tone = if (x.picked == key) .plain else .main, .grow = 1, .cut = true }).text(text);
        ui.press(try lib_view.handlers.press(l.facts.a, goTo, .{ l, key, go }));
    }

    fn goTo(l: *Listed, key: usize, go: Facts.Go) void {
        if (Shared.of(l.facts.common).watching.at(l.address, l.code)) |x| x.picked = key;
        if (l.facts.goes) |goes| goes.to(go);
    }
};

fn list(f: *const Facts, x: *const Watching.One, of: Listed) !void {
    const l = try f.a.create(Listed);
    l.* = of;
    if (x.uses.len > 0) f.ui.with(.{ .key = .from("list") }).list(x.uses.len, row_h, .init(l, Listed.row));
}

/// How long it's been.
fn heading(f: *const Facts, one: ?*const Watching.One) void {
    const x = one orelse return;
    f.ui.corner().with(.{ .tone = if (x.running) .success else .quiet }).text(units.say(f.a, "{s}{d:.0} s", .{ if (x.running) "for " else "stopped after ", @floor(x.lasted()) }));
}

fn problem(f: *const Facts, address: usize) void {
    const said = &Shared.of(f.common).watch_problem;
    if (said.address == address and said.text.get().len > 0) f.note(.danger, said.text.get());
}

fn empty(f: *const Facts, x: *const Watching.One, text: []const u8) void {
    if (x.uses.len == 0) f.note(.quiet, text);
    if (x.missed > 0) f.note(.warning, units.say(f.a, "missed {s} uses, they came too fast", .{units.count(f.a, x.missed)}));
    if (x.ousted) f.note(.quiet, "Stopped to make room. The CPU has four debug registers.");
}

/// The first column fills the space left by the others.
fn titles(f: *const Facts, first: []const u8, others: []const Column) void {
    const ui = f.ui.with(.{ .key = .from("titles"), .spacing = 6 }).row();
    ui.with(.{ .grow = 1, .tone = .quiet }).text(first);
    for (others) |one| right(ui, one.width, .quiet, one.title);
}

fn cells(ui: Ui.View, columns: []const Column, texts: []const []const u8) void {
    for (columns, texts) |one, text| right(ui, one.width, one.tone, text);
}

fn right(ui: Ui.View, width: f32, tone: Ui.Tone, text: []const u8) void {
    const cell = ui.with(.{ .width = width, .spacing = 0 }).row();
    cell.gap();
    cell.with(.{ .tone = tone }).text(text);
}

pub fn named(shared: *const Shared, a: std.mem.Allocator, address: usize) []const u8 {
    if (shared.api.addresses().nameOf(address)) |name| return a.dupe(u8, name) catch "";
    return units.say(a, "{X}", .{address});
}

pub fn ipOf(cpu: *const W.Cpu) usize {
    return if (@hasField(W.Cpu, "rip")) cpu.rip else cpu.eip;
}

/// `bytes` as a `kind`, or as the number they look most like.
pub fn valueOf(shared: *const Shared, a: std.mem.Allocator, kind: ?W.ValueKind, big: bool, bytes: []const u8) []const u8 {
    if (bytes.len == 0) return "??";
    if (kind) |k| {
        const text = shared.api.searches().show(k, bytes, big);
        if (text.len > 0) return a.dupe(u8, text) catch "";
    }
    return guess(a, bytes);
}

fn guess(a: std.mem.Allocator, bytes: []const u8) []const u8 {
    const size: u8 = if (bytes.len >= 8) 8 else if (bytes.len >= 4) 4 else if (bytes.len >= 2) 2 else 1;
    const float = switch (size) {
        4 => seemsFloat(@as(f32, @bitCast(std.mem.readInt(u32, bytes[0..4], .little)))),
        8 => seemsFloat(@as(f64, @bitCast(std.mem.readInt(u64, bytes[0..8], .little)))),
        else => false,
    };
    return numbers.say(.{ .as = if (float) .float else .signed, .size = size }, bytes, a);
}

/// One a game would have, where an integer's bits make a tiny or huge one.
fn seemsFloat(x: anytype) bool {
    return std.math.isFinite(x) and @abs(x) >= 1e-4 and @abs(x) < 1e9;
}

const tests = struct {
    test "what bytes look most like" {
        var arena: std.heap.ArenaAllocator = .init(std.testing.allocator);
        defer arena.deinit();
        const a = arena.allocator();
        const eq = std.testing.expectEqualStrings;
        try eq("87.5", guess(a, std.mem.asBytes(&@as(f32, 87.5))));
        try eq("-3", guess(a, std.mem.asBytes(&@as(i32, -3))));
        try eq("1200", guess(a, std.mem.asBytes(&@as(u32, 1200))));
        try eq("0", guess(a, &@as([4]u8, @splat(0))));
        try eq("0.25", guess(a, std.mem.asBytes(&@as(f64, 0.25))));
        try eq("7", guess(a, &.{7}));
    }
};

test {
    _ = tests;
}
