//! The About window: the logo, Wraith's version, where to read more, the licences and the log.

const std = @import("std");
const view = @import("lib_view");
const about = @import("shared_about_page");
const wraith = @import("wraith");
const Ui = @import("wraith_ui").Wraith.Ui;
const Vec2f = @import("wraith_math").Wraith.Math.Vec2f;
const W = wraith.Wraith;

const About = @This();

pub const options: W.PanelOptions = .{ .key = .from("about"), .title = .from("About"), .icon = .from("wraith"), .size = .{ .width = 520, .height = 612 }, .fixed = true, .order = 30 };

api: W.Api,

/// The Log and Licences windows, while this is.
log: W.OverlayPanel,
licenses: W.OverlayPanel,

pub fn deinit(_: *About) void {}

pub fn build(x: *About, a: std.mem.Allocator, ui: Ui.View) !void {
    const in = ui.with(.{ .spacing = 16 }).column();
    in.with(.{ .spill = about.logo_spill }).canvas(about.logo_height, .init(x, drawLogo));
    in.canvas(about.what_height, .from(about.what));
    const row = in.row();
    for (&about.links) |*l| {
        const card = row.with(.{ .key = .from(l.label), .grow = 1, .tip = .from(l.url) }).card();
        card.press(try view.handlers.press(a, follow, .{ x, l }));
        card.with(.{ .spill = 16 }).canvas(52, .init(l, about.Link.draw));
    }
    const last = in.row();
    last.gap();
    last.button("Licences", .init(x, openLicenses));
    last.button("Open log", .init(x, openLog));
    last.gap();
    in.canvas(about.whose_height, .from(about.whose));
}

fn openLog(x: *About) void {
    x.log.setOpen(true);
}

fn openLicenses(x: *About) void {
    x.licenses.setOpen(true);
}

fn follow(x: *About, l: *const about.Link) void {
    x.api.openLink(l.url);
}

fn drawLogo(x: *About, d: Ui.Draw, size: Vec2f) void {
    about.logo(d, size, x.api.about().version.slice(), x.api.time().real());
}
