//! Mouse and controller buttons from Kenney's Input Prompts (CC0), by name. The build makes their font from the SVGs in `prompts`. Our own key caps are in `caps.zig`.
const made = @import("prompts_made");
const os = @import("lib_os");
const icons = @import("icons.zig");
const Ui = @import("wraith_ui").Wraith.Ui;

pub const ttf = made.ttf;

/// Sorted. None share a name or codepoint with Lucide's or a brand's.
pub const all = all: {
    var out: [made.names.len]icons.Icon = undefined;
    for (&out, made.names, made.first..) |*one, name, codepoint| one.* = .{ .name = name, .codepoint = codepoint };
    break :all out;
};

/// Whose buttons a controller's are shown as.
pub const Brand = enum(u8) { xbox, playstation };

/// For the whole process, on any thread.
var brand: os.atomic.Value(Brand) = .init(.xbox);

pub fn show(as: Brand) void {
    brand.store(as, .monotonic);
}

pub fn ofMouse(b: Ui.MouseButton) []const u8 {
    return switch (b) {
        .left => "mouse-button-left",
        .right => "mouse-button-right",
        .middle => "mouse-button-middle",
        .x1 => "mouse-button-back",
        .x2 => "mouse-button-forward",
        else => "mouse-move",
    };
}

pub fn ofMouseAxis(a: Ui.MouseAxis) []const u8 {
    return switch (a) {
        .moveX => "mouse-across",
        .moveY => "mouse-along",
        else => "mouse-wheel",
    };
}

pub fn ofPad(b: Ui.PadButton) []const u8 {
    if (brand.load(.monotonic) == .playstation) switch (b) {
        .a => return "ps-cross",
        .b => return "ps-circle",
        .x => return "ps-square",
        .y => return "ps-triangle",
        .leftShoulder => return "ps-l1",
        .rightShoulder => return "ps-r1",
        .leftTrigger => return "ps-l2",
        .rightTrigger => return "ps-r2",
        .start => return "ps-options",
        .back => return "ps-create",
        else => {},
    };
    return switch (b) {
        .a => "pad-a",
        .b => "pad-b",
        .x => "pad-x",
        .y => "pad-y",
        .leftShoulder => "pad-lb",
        .rightShoulder => "pad-rb",
        .leftTrigger => "pad-lt",
        .rightTrigger => "pad-rt",
        .dpadUp => "pad-up",
        .dpadDown => "pad-down",
        .dpadLeft => "pad-left",
        .dpadRight => "pad-right",
        .start => "pad-menu",
        .back => "pad-view",
        .leftStick => "pad-l-press",
        .rightStick => "pad-r-press",
        else => "pad-guide",
    };
}

pub fn ofPadAxis(a: Ui.PadAxis) []const u8 {
    return switch (a) {
        .leftX => "pad-l-across",
        .leftY => "pad-l-along",
        .rightX => "pad-r-across",
        .rightY => "pad-r-along",
        .leftTrigger => ofPad(.leftTrigger),
        else => ofPad(.rightTrigger),
    };
}

/// PlayStation's home button has no picture, so it's a cap.
pub fn isGuideCap(b: Ui.PadButton) bool {
    return b == .guide and brand.load(.monotonic) == .playstation;
}

const tests = struct {
    const std = @import("std");
    const brands = @import("brands.zig");

    test "sorted, and clear of the other icons" {
        for (all[0 .. all.len - 1], all[1..]) |a, b| try std.testing.expect(std.mem.order(u8, a.name, b.name) == .lt);
        for (all) |one| {
            for (icons.all) |other| try std.testing.expect(one.codepoint != other.codepoint and !std.mem.eql(u8, one.name, other.name));
            for (brands.all) |other| try std.testing.expect(one.codepoint != other.codepoint and !std.mem.eql(u8, one.name, other.name));
        }
    }

    test "every button has a picture, for either controller" {
        const find = @import("icon.zig").find;
        defer show(.xbox);
        for ([_]Brand{ .xbox, .playstation }) |b| {
            show(b);
            for (std.enums.values(Ui.PadButton)) |x| try std.testing.expect(find(ofPad(x)) != null);
            for (std.enums.values(Ui.PadAxis)) |x| try std.testing.expect(find(ofPadAxis(x)) != null);
        }
        for (std.enums.values(Ui.MouseButton)) |x| try std.testing.expect(find(ofMouse(x)) != null);
        for (std.enums.values(Ui.MouseAxis)) |x| try std.testing.expect(find(ofMouseAxis(x)) != null);
    }
};

test {
    _ = tests;
}
