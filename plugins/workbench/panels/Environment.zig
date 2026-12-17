//! Environment: the Wraith version, process, game and folders, to copy into a report.

const std = @import("std");
const builtin = @import("builtin");
const rt = @import("skry_rt_zig");
const Shared = @import("../Shared.zig");
const units = @import("../units.zig");
const listing = @import("Rows.zig");
const described = @import("../Described.zig");
const Ui = @import("wraith_ui").Wraith.Ui;

const Environment = @This();

const io = std.Io.Threaded.global_single_threaded.io();

view: described.Described(Environment),
shared: *Shared,
rows: listing.Rows(Row),

const columns = [_]Ui.Column{
    .{ .title = .from("Name"), .part = 30, .sorts = false },
    .{ .title = .from("Value"), .part = 70, .sorts = false },
};

const Row = struct {
    key: u64,

    /// A heading for the rows after it, without a `value`.
    heading: bool = false,
    name: []const u8,
    value: []const u8 = "",

    pub fn text(r: Row, column: usize, _: std.mem.Allocator) []const u8 {
        return if (column == 0) r.name else r.value;
    }

    pub fn tone(r: Row, column: usize) Ui.Tone {
        return if (r.heading) .second else if (column == 0) .quiet else .soft;
    }

    /// Keeps their original order.
    pub fn order(_: Row, _: Row, _: usize) std.math.Order {
        return .eq;
    }
};

pub const arch = if (@sizeOf(usize) == 8) "x64" else "x86";

pub fn open(p: *Environment, shared: *Shared) void {
    p.* = .{
        .view = undefined,
        .shared = shared,
        .rows = .init(shared.a, shared.api.clipboard(), &columns, null),
    };
    p.view.open(shared, p, .{ .key = .from("environment"), .title = .from("Environment"), .icon = .from("server") });
}

pub fn close(p: *Environment) void {
    p.view.close();
    p.rows.deinit();
}

/// What the game draws with.
pub fn deviceName(shared: *const Shared) []const u8 {
    return switch (shared.api.graphics().api().get() orelse return "none yet") {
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

pub fn build(p: *Environment, _: std.mem.Allocator, ui: Ui.View) !void {
    ui.live(described.often, .init(p, list));
    ui.corner().button(.from("Copy"), .init(&p.rows, listing.Rows(Row).copyPicked));
    p.rows.copying(ui, p.shared.keys.panel.now.copy);
}

fn list(p: *Environment, ui: Ui.View) void {
    p.rows.restart();
    p.take() catch {};
    p.rows.table(ui, "", .none) catch {};
}

fn take(p: *Environment) !void {
    const api = p.shared.api;
    const a = p.rows.arena.allocator();
    // Its text stays as long as Wraith does
    const about = api.about();
    var plugins: usize = 0;
    var running: usize = 0;
    {
        const all = (try rt.await(io, api.plugins().list())).slice();
        plugins = all.len;
        for (all) |one| running += @intFromBool(one.state == .running);
    }
    try p.heading("Wraith");
    try p.add("Version", about.version.slice());
    try p.add("Built", @tagName(builtin.mode) ++ ", Zig " ++ builtin.zig_version_string);
    try p.say("Up for", "{f}", .{Up{ .ms = about.uptime }});
    try p.say("Plugins", "{d} of {d} running", .{ running, plugins });
    try p.add("Runtime", about.runtime.slice());
    try p.say("Loaded at", "{X}", .{about.base});

    const memory = (try rt.await(io, api.usage().figures())).process;
    try p.heading("Process");
    try p.say("Id", "{d}", .{std.os.windows.GetCurrentProcessId()});
    try p.add("Architecture", arch);
    try p.say("Memory", "{s}, {s} private", .{ units.size(a, memory.workingSet), units.size(a, memory.privateBytes) });

    try p.heading("Game");
    try p.add("Exe", about.exe.slice());
    if (about.install.get()) |in| {
        if (in.name.optional()) |name| try p.add("Name", name);
        try p.add("Game", in.game.optional() orelse "unknown to Wraith");
        try p.add("Install", in.id.slice());
        try p.add("From", in.store.slice());
        try p.add("Folder", in.dir.slice());
        if (in.build.optional()) |which| try p.add("Build", which);
        if (in.engine.get()) |e| try p.add("Engine", try std.mem.join(a, " ", &.{ e.label.slice(), e.version.optional() orelse "", e.variant.optional() orelse "" }));
        for (in.anticheat.slice()) |one| try p.add("Anti-cheat", one.label.slice());
    } else try p.add("Install", "unknown");

    try p.renderer();

    try p.heading("Folders");
    try p.add("Roaming", about.roaming.slice());
    try p.add("Local", about.local.slice());
    try p.add("Dev plugins", about.devPlugins.slice());
}

/// What the game's frames are, as the last one was.
fn renderer(p: *Environment) !void {
    const graphics = p.shared.api.graphics();
    try p.heading("Renderer");
    const f = graphics.frame().get() orelse return p.add("Graphics", deviceName(p.shared));
    const is_ex = if (f.device.get()) |d| d == .d3d9 and d.d3d9.isEx else false;
    try p.add("Graphics", if (is_ex) "D3D9Ex" else deviceName(p.shared));
    const unknown = "unknown";
    try p.add("GPU", f.gpu.optional() orelse unknown);
    try p.say("Back buffer", "{d} x {d}", .{ f.size.width, f.size.height });
    // Names of Wraith's own, which stay
    try p.add("Pixel format", f.format.optional() orelse unknown);
    try p.add("Color space", switch (f.colorSpace) {
        .srgb => "sRGB, SDR",
        .scrgb => "scRGB, HDR, linear",
        .hdr10 => "HDR10, BT.2020 with PQ",
        _ => unknown,
    });
    if (f.colorSpace != .srgb) try p.say("SDR white", "{d:.0} nits", .{f.sdrWhite});
    if (f.buffers > 0) try p.say("Back buffers", "{d}", .{f.buffers});
    try p.add("Presents", f.presents.optional() orelse unknown);
    if (f.interval.get()) |n| switch (n) {
        0 => try p.add("Vsync", "Off"),
        1 => try p.add("Vsync", "On"),
        else => try p.say("Vsync", "Every {d} refreshes", .{n}),
    } else try p.add("Vsync", unknown);
    if (f.samples > 0) try if (f.samples == 1) p.add("Multisampling", "Off") else p.say("Multisampling", "{d}x", .{f.samples});
    try p.add("Fullscreen", if (f.fullscreen) "Exclusive" else "No");
    try p.say("Scale", "{d:.0}%", .{f.dpiScale * 100});
}

/// `name` is always there.
fn heading(p: *Environment, name: []const u8) !void {
    try p.rows.add(.{ .key = p.rows.all.items.len, .heading = true, .name = name });
}

/// `name` is always there, and `value` as long as the rows.
fn add(p: *Environment, name: []const u8, value: []const u8) !void {
    try p.rows.add(.{ .key = p.rows.all.items.len, .name = name, .value = value });
}

fn say(p: *Environment, name: []const u8, comptime fmt: []const u8, args: anytype) !void {
    try p.add(name, try std.fmt.allocPrint(p.rows.arena.allocator(), fmt, args));
}

const Up = struct {
    ms: u64,

    pub fn format(u: Up, w: *std.Io.Writer) std.Io.Writer.Error!void {
        const s = u.ms / std.time.ms_per_s;
        if (s >= 3600) try w.print("{d}h ", .{s / 3600});
        if (s >= 60) try w.print("{d}m ", .{(s / 60) % 60});
        try w.print("{d}s", .{s % 60});
    }
};

test Up {
    var buf: [32]u8 = undefined;
    try std.testing.expectEqualStrings("42s", try std.fmt.bufPrint(&buf, "{f}", .{Up{ .ms = 42_500 }}));
    try std.testing.expectEqualStrings("2h 0m 5s", try std.fmt.bufPrint(&buf, "{f}", .{Up{ .ms = 7_205_000 }}));
}
