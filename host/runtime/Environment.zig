//! What reports say about Wraith, the game and its GPU. Ready in `details`, as a crash can't look things up.

const std = @import("std");
const builtin = @import("builtin");
const os = @import("lib_os");
const usage = @import("lib_usage");
const numbers = @import("lib_view").numbers;
const shared = @import("shared_crash");
const Fibers = @import("host_fibers").Fibers;
const W = @import("wraith").Wraith;
const About = @import("About.zig");
const Graphics = @import("graphics/Graphics.zig");
const Plugins = @import("Plugins.zig");

const Environment = @This();

about: *About,
plugins: *Plugins,
graphics: *Graphics,

added: Added,

/// Has the runtime's task call `update`.
wake: *Fibers.Signal,

changed: os.atomic.Value(bool) = .init(true),

/// What the helper reads as the game crashes.
details: shared.Details = .{},

/// For the current `details` and the previous.
arenas: [2]std.heap.ArenaAllocator,

turn: u1 = 0,

const Fact = W.EnvironmentFact;

pub const arch = if (@sizeOf(usize) == 8) "x64" else "x86";

pub fn init(a: std.mem.Allocator, about: *About, plugins: *Plugins, graphics: *Graphics) Environment {
    const Record = usage.heap.Record;
    return .{
        .about = about,
        .plugins = plugins,
        .graphics = graphics,
        .wake = &plugins.wake,
        .added = .{ .a = a },
        .arenas = @splat(.init(a)),
        .details = .{
            .started = about.started,
            .heaps = .{
                .first = @intFromPtr(&usage.heap.records.first_),
                .next = @offsetOf(Record, "next"),
                .owner = @offsetOf(Record, "owner"),
                .name = @offsetOf(Record, "name"),
                .live = @offsetOf(Record, "live_bytes"),
                .peak = @offsetOf(Record, "peak_bytes"),
                .count = @offsetOf(Record, "live_allocs"),
            },
        },
    };
}

/// Once no crash can be reported.
pub fn deinit(e: *Environment) void {
    for (&e.arenas) |*one| one.deinit();
    e.added.deinit();
    e.* = undefined;
}

/// A fact changed. Any thread.
pub fn touch(e: *Environment) void {
    if (!e.changed.swap(true, .acq_rel)) e.wake.set();
}

/// On the runtime's task.
pub fn update(e: *Environment) error{OutOfMemory}!void {
    if (!e.changed.swap(false, .acq_rel)) return;
    errdefer e.changed.store(true, .release);
    const arena = &e.arenas[e.turn];
    _ = arena.reset(.retain_capacity);
    const a = arena.allocator();
    const found = try e.facts(a, .steady);
    const all = try a.alloc(shared.Fact, found.len);
    for (found, all) |*from, *to| to.* = .{ .group = .of(from.group.slice()), .name = .of(from.name.slice()), .value = .of(from.value.slice()) };
    const plugins = try e.plugins.details(a);
    e.details.facts = .of(all);
    e.details.plugins = .of(plugins);
    e.turn ^= 1;
}

/// `a` should be an arena. `steady` leaves out values that always change.
pub fn facts(e: *Environment, a: std.mem.Allocator, which: enum { all, steady }) error{OutOfMemory}![]const Fact {
    var out: Facts = .{ .a = a, .group = "Wraith" };
    const about = e.about.get();
    const plugins = try e.plugins.infos(a);
    var running: usize = 0;
    for (plugins) |one| running += @intFromBool(one.state == .running);
    try out.add("Version", about.version.slice());
    try out.add("Built", @tagName(builtin.mode) ++ ", Zig " ++ builtin.zig_version_string);
    if (which == .all) try out.say("Up for", "{f}", .{numbers.Up{ .ms = about.uptime }});
    try out.say("Plugins", "{d} of {d} running", .{ running, plugins.len });
    try out.add("Runtime", about.runtime.slice());
    try out.say("Loaded at", "{X}", .{about.base});

    out.group = "Process";
    try out.say("Id", "{d}", .{std.os.windows.GetCurrentProcessId()});
    try out.add("Architecture", arch);
    if (@sizeOf(usize) == 4) try out.add("Large address aware", if (about.addressSpace > 2 << 30) "Yes, 4 GB of addresses" else "No, 2 GB of addresses");
    if (which == .all) {
        const memory = os.process.memory();
        try out.say("Memory", "{f}, {f} private", .{ numbers.Memory{ .bytes = memory.working_set }, numbers.Memory{ .bytes = memory.private } });
    }

    out.group = "Game";
    try out.add("Exe", about.exe.slice());
    if (about.install.get()) |in| {
        if (in.name.optional()) |name| try out.add("Name", name);
        try out.add("Game", in.game.optional() orelse "unknown to Wraith");
        try out.add("Install", in.id.slice());
        try out.add("From", in.store.slice());
        try out.add("Folder", in.dir.slice());
        if (in.build.optional()) |which_build| try out.add("Build", which_build);
        if (in.engine.get()) |engine| try out.add("Engine", std.mem.trimEnd(u8, try std.mem.join(a, " ", &.{ engine.label.slice(), engine.version.optional() orelse "", engine.variant.optional() orelse "" }), " "));
        for (in.anticheat.slice()) |one| try out.add("Anti-cheat", one.label.slice());
    } else try out.add("Install", "unknown");

    out.group = "Renderer";
    try e.renderer(&out);

    out.group = "Folders";
    try out.add("Roaming", about.roaming.slice());
    try out.add("Local", about.local.slice());
    try out.add("Dev plugins", about.devPlugins.slice());
    try e.added.addTo(&out);
    return out.all.items;
}

/// About rendering, from the last frame.
fn renderer(e: *Environment, out: *Facts) error{OutOfMemory}!void {
    const api = nameOf(e.graphics.currentApi());
    const f = e.graphics.currentFrame() orelse return out.add("Graphics", api);
    const is_ex = if (f.device.get()) |d| d == .d3d9 and d.d3d9.isEx else false;
    try out.add("Graphics", if (is_ex) "D3D9Ex" else api);
    const unknown = "unknown";
    try out.add("GPU", f.gpu.optional() orelse unknown);
    try out.say("Back buffer", "{d} x {d}", .{ f.size.width, f.size.height });
    try out.add("Pixel format", f.format.optional() orelse unknown);
    try out.add("Color space", switch (f.colorSpace) {
        .srgb => "sRGB, SDR",
        .scrgb => "scRGB, HDR, linear",
        .hdr10 => "HDR10, BT.2020 with PQ",
        _ => unknown,
    });
    if (f.colorSpace != .srgb) try out.say("SDR white", "{d:.0} nits", .{f.sdrWhite});
    if (f.buffers > 0) try out.say("Back buffers", "{d}", .{f.buffers});
    try out.add("Presents", f.presents.optional() orelse unknown);
    if (f.interval.get()) |n| switch (n) {
        0 => try out.add("Vsync", "Off"),
        1 => try out.add("Vsync", "On"),
        else => try out.say("Vsync", "Every {d} refreshes", .{n}),
    } else try out.add("Vsync", unknown);
    if (f.samples > 0) try if (f.samples == 1) out.add("Multisampling", "Off") else out.say("Multisampling", "{d}x", .{f.samples});
    try out.add("Fullscreen", if (f.fullscreen) "Exclusive" else "No");
    try out.say("Scale", "{d:.0}%", .{f.dpiScale * 100});
}

fn nameOf(api: ?W.GraphicsApi) []const u8 {
    return switch (api orelse return "none yet") {
        .d3d8 => "D3D8",
        .d3d9 => "D3D9",
        .d3d10 => "D3D10",
        .d3d11 => "D3D11",
        .d3d12 => "D3D12",
        .opengl => "OpenGL",
        .vulkan => "Vulkan",
        _ => "another",
    };
}

pub fn isSame(one: *const W.Frame, other: *const W.Frame) bool {
    inline for (.{ "colorSpace", "size", "buffers", "samples", "sdrWhite", "dpiScale", "fullscreen" }) |name| {
        if (!std.meta.eql(@field(one, name), @field(other, name))) return false;
    }
    inline for (.{ "gpu", "format", "presents" }) |name| {
        if (!std.mem.eql(u8, @field(one, name).slice(), @field(other, name).slice())) return false;
    }
    return one.interval.get() == other.interval.get() and one.device.tag == other.device.tag;
}

/// From plugins. Any thread.
const Added = struct {
    a: std.mem.Allocator,
    lock: os.sync.Mutex = .{},
    all: std.ArrayList(One) = .empty,

    const One = struct {
        /// Whose it is, like a plugin's `Lifetime`.
        owner: *const anyopaque,

        /// Copies.
        group: []const u8,
        name: []const u8,
        value: []const u8,

        fn free(one: One, a: std.mem.Allocator) void {
            for ([_][]const u8{ one.group, one.name, one.value }) |text| a.free(text);
        }
    };

    fn deinit(x: *Added) void {
        for (x.all.items) |one| one.free(x.a);
        x.all.deinit(x.a);
    }

    pub fn set(x: *Added, owner: *const anyopaque, fact: Fact) error{OutOfMemory}!void {
        if (fact.value.slice().len == 0) return x.remove(owner, fact);
        const group = try x.a.dupe(u8, fact.group.slice());
        errdefer x.a.free(group);
        const name = try x.a.dupe(u8, fact.name.slice());
        errdefer x.a.free(name);
        const value = try x.a.dupe(u8, fact.value.slice());
        errdefer x.a.free(value);
        const made: One = .{ .owner = owner, .group = group, .name = name, .value = value };
        x.lock.lock();
        defer x.lock.unlock();
        for (x.all.items) |*one| if (one.owner == owner and std.mem.eql(u8, one.group, group) and std.mem.eql(u8, one.name, name)) {
            one.free(x.a);
            one.* = made;
            return;
        }
        try x.all.append(x.a, made);
    }

    fn remove(x: *Added, owner: *const anyopaque, fact: Fact) void {
        x.lock.lock();
        defer x.lock.unlock();
        for (x.all.items, 0..) |one, i| if (one.owner == owner and std.mem.eql(u8, one.group, fact.group.slice()) and std.mem.eql(u8, one.name, fact.name.slice())) return x.all.orderedRemove(i).free(x.a);
    }

    pub fn forget(x: *Added, owner: *const anyopaque) bool {
        x.lock.lock();
        defer x.lock.unlock();
        const had = x.all.items.len;
        var i: usize = 0;
        while (i < x.all.items.len) if (x.all.items[i].owner == owner) x.all.orderedRemove(i).free(x.a) else {
            i += 1;
        }
        return x.all.items.len != had;
    }

    /// Each goes after the last of its group.
    fn addTo(x: *Added, out: *Facts) error{OutOfMemory}!void {
        x.lock.lock();
        defer x.lock.unlock();
        for (x.all.items) |one| {
            out.group = try out.a.dupe(u8, one.group);
            try out.add(try out.a.dupe(u8, one.name), one.value);
            const all = out.all.items;
            var at = all.len - 1;
            while (at > 0 and !std.mem.eql(u8, all[at - 1].group.slice(), one.group)) at -= 1;
            if (at > 0) std.mem.rotate(Fact, all[at..], all.len - 1 - at);
        }
    }
};

const Facts = struct {
    a: std.mem.Allocator,
    group: []const u8,
    all: std.ArrayList(Fact) = .empty,

    fn add(f: *Facts, name: []const u8, value: []const u8) error{OutOfMemory}!void {
        try f.all.append(f.a, .{ .group = .from(f.group), .name = .from(name), .value = .from(try f.a.dupe(u8, value)) });
    }

    fn say(f: *Facts, name: []const u8, comptime fmt: []const u8, args: anytype) error{OutOfMemory}!void {
        try f.all.append(f.a, .{ .group = .from(f.group), .name = .from(name), .value = .from(try std.fmt.allocPrint(f.a, fmt, args)) });
    }
};

const tests = struct {
    const t = std.testing;

    fn of(group: []const u8, name: []const u8, value: []const u8) Fact {
        return .{ .group = .from(group), .name = .from(name), .value = .from(value) };
    }

    test "plugins' facts go with their group, and go with them" {
        var arena: std.heap.ArenaAllocator = .init(t.allocator);
        defer arena.deinit();
        var added: Added = .{ .a = t.allocator };
        defer added.deinit();
        var mine: [2]u32 = undefined;
        try added.set(&mine[0], of("Example", "Version", "1"));
        try added.set(&mine[1], of("Game", "Mods", "3"));
        try added.set(&mine[0], of("Example", "Loader", "2"));
        try added.set(&mine[0], of("Example", "Version", "4"));
        var out: Facts = .{ .a = arena.allocator(), .group = "Game" };
        try out.add("Exe", "game.exe");
        out.group = "Folders";
        try out.add("Local", "here");
        try added.addTo(&out);
        const names = [_][]const u8{ "Exe", "Mods", "Local", "Version", "Loader" };
        try t.expectEqual(names.len, out.all.items.len);
        for (names, out.all.items) |name, fact| try t.expectEqualStrings(name, fact.name.slice());
        try t.expectEqualStrings("4", out.all.items[3].value.slice());

        try added.set(&mine[0], of("Example", "Version", ""));
        try t.expectEqual(2, added.all.items.len);
        try t.expect(added.forget(&mine[0]));
        try t.expect(!added.forget(&mine[0]));
        try t.expectEqual(1, added.all.items.len);
    }
};

test {
    _ = tests;
}
