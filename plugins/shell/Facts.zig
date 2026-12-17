//! The game's figures on the developer bar. On the render thread.

const std = @import("std");
const numbers = @import("lib_view").numbers;
const builtin = @import("builtin");
const wraith = @import("wraith");
const Ui = @import("wraith_ui").Wraith.Ui;
const W = wraith.Wraith;
const skry = wraith.skry;

const Facts = @This();

api: W.Api,
all: [8]Ui.Fact = undefined,

// What each says
frames: [26]u8 = undefined,
ticks: [26]u8 = undefined,
fps: [32]u8 = undefined,
ms: [32]u8 = undefined,
pid: [16]u8 = undefined,
clock: [8]u8 = undefined,

/// The first ones are dropped if they don't all fit.
pub fn now(x: *Facts) skry.ConstSlice(Ui.Fact) {
    const time = x.api.time();
    const stats = time.frames().stats();
    const minutes: u32 = @trunc(time.ofDay() / 60);
    x.all = .{
        .{ .name = .from("render"), .value = .from(numbers.commas(&x.frames, time.frames().count())) },
        .{ .name = .from("tick"), .value = .from(numbers.commas(&x.ticks, x.api.phases().rounds(W.Game))) },
        .{ .value = .from(say(&x.fps, "{d:.0} fps", .{stats.fps})), .tone = .main },
        .{ .value = .from(say(&x.ms, "{d:.1} ms", .{stats.average})) },
        .{ .value = .from(graphics(x.api)) },
        .{ .value = .from(arch) },
        .{ .name = .from("pid"), .value = .from(say(&x.pid, "{d}", .{std.os.windows.GetCurrentProcessId()})) },
        .{ .value = .from(say(&x.clock, "{d:0>2}:{d:0>2}", .{ minutes / 60, minutes % 60 })), .tone = .second },
    };
    return .from(&x.all);
}

const arch = switch (builtin.cpu.arch) {
    .x86 => "x86",
    .x86_64 => "x64",
    else => |other| @tagName(other),
};

fn graphics(api: W.Api) []const u8 {
    return switch (api.graphics().api().get() orelse return "no graphics") {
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

fn say(buf: []u8, comptime fmt: []const u8, args: anytype) []const u8 {
    return std.fmt.bufPrint(buf, fmt, args) catch "";
}
