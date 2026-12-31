//! The workbench's keys, as the player has them. The tool's thread's.

const std = @import("std");
const Copied = @import("shared_settings").Keys;
const Settings = @import("wraith_workbench").Wraith.Workbench;
const W = @import("wraith").Wraith;

const Keys = @This();

any: Copied(Settings.Keys),
debug: Copied(Settings.DebugKeys),
panel: Copied(Settings.PanelKeys),
list: Copied(Settings.ListKeys),
scene: Copied(Settings.SceneKeys),
frame: Copied(Settings.FrameKeys),

pub fn init(a: std.mem.Allocator, api: W.Api) Keys {
    var k: Keys = .{ .any = .init(a), .debug = .init(a), .panel = .init(a), .list = .init(a), .scene = .init(a), .frame = .init(a) };
    k.read(api);
    return k;
}

pub fn deinit(k: *Keys) void {
    inline for (.{ &k.any, &k.debug, &k.panel, &k.list, &k.scene, &k.frame }) |one| one.deinit();
}

pub fn read(k: *Keys, api: W.Api) void {
    inline for (.{ &k.any, &k.debug, &k.panel, &k.list, &k.scene, &k.frame }) |one| one.read(api);
}
