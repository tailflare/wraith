//! Wraith's clipboard, for a surface.

const std = @import("std");
const kit = @import("lib_ui");
const rt = @import("skry_rt_zig");
const W = @import("wraith").Wraith;

/// `api` outlives it.
pub fn of(api: *const W.Api) kit.Surface.Clipboard {
    return .{ .ctx = @constCast(api), .get = pasted, .set = copy };
}

fn pasted(ctx: *anyopaque) ?[]const u8 {
    const api: *const W.Api = @ptrCast(@alignCast(ctx));
    const text = api.clipboard().text().get() catch |err| {
        std.log.warn("can't paste: {s}", .{whyOf(api, err)});
        return null;
    };
    return text.optional();
}

fn copy(ctx: *anyopaque, text: []const u8) void {
    const api: *const W.Api = @ptrCast(@alignCast(ctx));
    api.clipboard().setText(.from(text)).check() catch |err| std.log.warn("can't copy: {s}", .{whyOf(api, err)});
}

fn whyOf(api: *const W.Api, err: anyerror) []const u8 {
    const said = rt.explanation(api.runtime(), err);
    return if (said.len > 0) said else @errorName(err);
}
