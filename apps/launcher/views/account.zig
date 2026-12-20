//! The account page: who's signed in on this PC, managing it on the site, and what's free.

const std = @import("std");
const os = @import("lib_os");
const kit = @import("lib_ui");
const Model = @import("../model/Model.zig");
const Account = @import("../model/Account.zig");
const Page = @import("Page.zig");
const colors = @import("colors.zig");
const Vec2f = @import("lib_math").Vec2f;

const Ui = kit.Ui;

/// What's free, with no account.
const free = [_][]const u8{
    "Wraith, the launcher and every plugin",
    "Installing from wraith.io and any other source",
    "Tweaks and the overlay",
    "Publishing plugins on wraith.io",
};

pub fn show(p: Page, page: Ui.View) !void {
    const m = p.m;
    const ui, const head = p.titled(page, "ACCOUNT");
    const info = m.account.info();
    const name = if (info) |x| x.name.optional() else null;
    if (name != null) {
        head.gap();
        head.button(.from("Manage on wraith.io"), try p.press(manage, .{m}));
        head.with(.{ .tone = .danger }).button(.from("Sign out"), .init(&m.account, Account.wantSignOut));
    }

    const you = ui.with(.{ .spacing = 20 }).row();
    you.with(.{ .width = 96 }).canvas(96, .init(&m.account, drawPicture));
    const about = you.with(.{ .spacing = 6, .grow = 1 }).column();
    about.heading(.from(name orelse "Guest"));
    if (name != null) {
        about.text(.from("Signed in on this PC."));
    } else if (info != null and info.?.signingIn) {
        about.text(.from("Finish signing in in the browser."));
    } else {
        about.text(.from("Sign in to link this PC to your wraith.io account."));
        about.with(.{ .tone = .main }).button(.from("Sign in"), .init(&m.account, Account.wantSignIn));
    }
    if (info) |x| if (x.problem.optional()) |why| about.with(.{ .tone = .danger }).text(.from(why));

    const card = p.box(ui.with(.{ .width = 520 }).column(), "FREE, ALWAYS");
    card.text(.from("Everything that runs on your PC is open source and needs no account."));
    for (free) |line| card.text(try p.print("•  {s}", .{line}));
}

fn manage(m: *Model) void {
    const page = if (m.account.info()) |x| x.page.slice() else "";
    if (page.len == 0) return;
    os.process.open(m.a, page) catch m.say("The account page can't be opened.");
}

/// Their picture, or a person in its place.
fn drawPicture(acc: *Account, d: Ui.Draw, size: Vec2f) void {
    const image = acc.look();
    defer if (image) |i| i.release();
    if (image) |i| return d.picture(.from(i), .zero, size, 0xFFFFFFFF, false);
    d.rect(.zero, size, colors.fade(d.colors().accent, 0.18), 0, 0);
    d.icon(.from("user"), size.scale(0.5), size.y * 0.45, d.colors().accent);
}
