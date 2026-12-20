//! The about page: the logo, Wraith's version, where to read more, a check for updates and the licences.

const std = @import("std");
const os = @import("lib_os");
const kit = @import("lib_ui");
const Model = @import("../model/Model.zig");
const Updates = @import("../model/Updates.zig");
const Page = @import("Page.zig");

const about = @import("lib_view").about;
const Vec2f = @import("lib_math").Vec2f;

pub fn show(p: Page, page: kit.Ui.View) !void {
    const m = p.m;
    const ui, _ = p.titled(page, "ABOUT");
    // In the middle of the page, under its title
    const middle = ui.row();
    middle.gap();
    const in = middle.with(.{ .spacing = 16, .width = 520 }).column();
    middle.gap();
    // A copy, as it's drawn on the window's thread
    const version = try p.a.dupe(u8, if (m.updates.info()) |x| x.version.slice() else "");
    const shown = try p.a.create(Shown);
    shown.* = .{ .version = version };
    in.with(.{ .spill = about.logo_spill }).canvas(about.logo_height, .init(shown, drawLogo));
    in.canvas(about.what_height, .from(about.what));
    const row = in.row();
    for (&about.links) |*l| {
        const card = row.with(.{ .key = .from(l.label), .grow = 1, .tip = .from(l.url) }).card();
        card.press(try p.press(follow, .{ m, l }));
        card.with(.{ .spill = 16 }).canvas(52, .init(l, about.Link.draw));
    }
    const last = in.row();
    last.gap();
    if (m.updates.offered()) |newest| {
        last.with(.{ .tone = .main }).button(try p.print("Update to {s}", .{newest}), .init(&m.updates, Updates.want));
    } else {
        last.button(.from(if (m.updates.checking) "Checking for updates" else if (m.updates.looked) "Up to date, check again" else "Check for updates"), .init(m, Model.checkUpdates));
    }
    last.button(.from("Licences"), .init(m, Model.showLicenses));
    last.gap();
    in.canvas(about.whose_height, .from(about.whose));
}

fn follow(m: *Model, l: *const about.Link) void {
    os.process.open(m.a, l.url) catch |err| {
        const why = std.fmt.allocPrint(m.a, "{s} can't be opened: {t}", .{ l.url, err }) catch return m.say("A link can't be opened.");
        defer m.a.free(why);
        m.say(why);
    };
}

const Shown = struct { version: []const u8 };

fn drawLogo(s: *const Shown, d: kit.Ui.Draw, size: Vec2f) void {
    about.logo(d, size, s.version, @as(f64, @floatFromInt(os.time.nanos())) / std.time.ns_per_s);
}
