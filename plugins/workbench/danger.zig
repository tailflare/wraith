//! The Danger menu: ending or crashing the game on purpose, to try how crashes are handled.

const std = @import("std");
const Ui = @import("wraith_ui").Wraith.Ui;
const Danger = @import("wraith_workbench").Wraith.Workbench.Danger;
const W = @import("wraith").Wraith;

/// Rendering is there too, for now.
pub fn isAllowed(api: W.Api) bool {
    return api.settings().of(Danger).get().allowed;
}

pub fn commands(api: W.Api, ui: Ui.View) void {
    here = api;
    const allowed = isAllowed(api);
    ui.with(.{ .on = allowed, .tip = .from("These close or crash the game on purpose. Shows Rendering too, which isn't finished") }).command("Enable these", &.{}, .init(&here, allow));
    ui.line();
    inline for (.{
        .{ "Abort", "Close the game right away", abort },
        .{ "Crash", "Write to address 0", crashes },
        .{ "Panic", "Panic in the workbench", panics },
        .{ "Breakpoint", "Hit an unhandled int3", breaks },
    }) |one| ui.with(.{ .enabled = allowed, .tone = .danger, .tip = .from(one[1]) }).command(one[0], &.{}, .init(&here, one[2]));
}

/// Handlers only get their own argument, and one needs this.
var here: W.Api = .none;

fn allow(api: *W.Api) void {
    const setting = api.settings().of(Danger);
    setting.set(.{ .allowed = !setting.get().allowed });
}

fn abort(_: *W.Api) void {
    _ = std.os.windows.ntdll.NtTerminateProcess(std.os.windows.GetCurrentProcess(), @fromBackingInt(3));
}

fn crashes(_: *W.Api) void {
    crash();
}

fn panics(_: *W.Api) void {
    @panic("from the workbench's Danger menu");
}

fn breaks(_: *W.Api) void {
    @breakpoint();
}

noinline fn crash() void {
    const at: *allowzero volatile u8 = @ptrFromInt(0);
    at.* = 1;
}
