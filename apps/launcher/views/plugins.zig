//! Plugins to install, update and uninstall, for every game.

const std = @import("std");
const os = @import("lib_os");
const kit = @import("lib_ui");
const W = @import("wraith").Wraith;
const Model = @import("../model/Model.zig");
const Plugins = @import("../model/Plugins.zig");
const Repositories = @import("../model/Repositories.zig");
const Page = @import("Page.zig");

const Ui = kit.Ui;
const Str = kit.String;

pub fn show(p: Page, page: Ui.View) !void {
    const m = p.m;
    const l = &m.plugins;
    const ui, const head = p.titled(page, "PLUGINS");
    head.gap();
    head.button("INSTALL A FILE", .init(l, Plugins.pickFile));
    head.button("REPOSITORIES", .init(&m.repositories, Repositories.show));
    head.button("ON THE SITE", try p.press(follow, .{ m, try std.fmt.allocPrint(p.a, "{s}/plugins", .{site(l)}) }));
    const updates = l.updates();
    if (updates > 0) head.with(.{ .tone = .main, .enabled = !l.isBusy("") }).button(try p.print("UPDATE ALL · {d}", .{updates}), try p.press(Plugins.update, .{ l, "" }));

    try offer(p, ui);
    try file(p, ui);

    const bar = ui.with(.{ .spacing = 6 }).flow();
    for ([_]Plugins.Show{ .yours, .installed, .updates, .all }, [_][]const u8{ "FOR YOUR GAMES", "INSTALLED", "UPDATES", "ALL" }) |show_, label| {
        var count: usize = 0;
        for (l.all.items) |*one| count += @intFromBool(!one.builtin and switch (show_) {
            .yours => one.yours > 0 or one.installed.optional() != null,
            .installed => one.installed.optional() != null,
            .updates => Plugins.hasUpdate(one),
            .all => true,
        });
        bar.with(.{ .size = .small, .on = l.show == show_ }).button(try p.print("{s} {d}", .{ label, count }), try p.press(Plugins.setShow, .{ l, show_ }));
    }
    bar.gap();
    bar.with(.{ .width = 260 }).field("Find a plugin", l.find.items, try p.typed(Plugins.setFind, .{l}), .none, .none);

    if (!l.all.heard) return p.note(ui, "Loading…");
    const shown = try l.picked(p.a, false);
    if (shown.len == 0) p.note(ui, if (l.find.items.len > 0) "No matches." else switch (l.show) {
        .yours => "None for your games.",
        .installed => "None installed.",
        .updates => "All up to date.",
        .all => "None.",
    });
    for (shown) |one| try card(p, ui, one);

    const rest = try l.picked(p.a, true);
    if (rest.len == 0) return;
    const fold = ui.box().with(.{ .folded = true, .spacing = 12 }).section("BUILT-INS");
    for (rest) |one| try card(p, fold, one);
}

/// What a link from the site offers to install.
fn offer(p: Page, ui: Ui.View) !void {
    const l = &p.m.plugins;
    if (l.offer.items.len == 0) return;
    const box = ui.with(.{ .tone = .main, .spacing = 10 }).card();
    if (!l.all.heard) return box.text("Loading…");
    const one = l.listingOf(l.offer.items) orelse {
        box.text(try p.print("There's no plugin {s} in the catalog.", .{l.offer.items}));
        return box.button("OK", .init(l, Plugins.dismiss));
    };
    const about = &one.manifest.plugin;
    const version = if (l.offer_version.items.len > 0) l.offer_version.items else one.manifest.plugin.version.slice();
    const have = one.installed.optional();
    if (l.isBusy(one.id.slice())) return box.text(try p.print("Installing {s} {s}…", .{ about.title.slice(), version }));
    if (have != null and std.mem.eql(u8, have.?, version)) {
        box.text(try p.print("{s} {s} is installed.", .{ about.title.slice(), version }));
        return box.button("OK", .init(l, Plugins.dismiss));
    }
    box.heading(try p.print("Install {s} {s}?", .{ about.title.slice(), version }));
    if (about.author.optional()) |by| box.with(.{ .size = .small, .tone = .quiet }).text(try p.print("by {s}", .{by}));
    if (about.summary.optional()) |summary| box.text(summary);
    box.with(.{ .size = .small, .tone = .quiet }).text((try forWhat(p, one.manifest.games.slice(), one.yours)).slice());
    if (have) |v| box.text(try p.print("You have {s}.", .{v}));
    if (try alsoInstalls(p, &one.manifest)) |also| box.text(also.slice());
    const acts = box.with(.{ .spacing = 10 }).row();
    acts.with(.{ .tone = .main }).button("INSTALL", .init(l, Plugins.installOffered));
    acts.button("NOT NOW", .init(l, Plugins.dismiss));
}

/// What the `.wrp` to install is.
fn file(p: Page, ui: Ui.View) !void {
    const l = &p.m.plugins;
    if (l.file_path.items.len == 0) return;
    const box = ui.with(.{ .key = .from("file"), .tone = .main, .spacing = 10 }).card();
    if (l.file.items.len == 0) return box.text("Loading…");
    const one = &l.file.items[0];
    const about = &one.manifest.plugin;
    const named = try p.print("{s} {s}", .{ about.title.slice(), about.version.slice() });
    if (l.isBusy(one.manifest.id.slice())) return box.text(try p.print("Installing {s}…", .{named}));
    if (l.file_installed) {
        box.text(try p.print("{s} is installed.", .{named}));
        return box.button("OK", .init(l, Plugins.dismissFile));
    }
    box.heading(try p.print("Install {s}?", .{named}));
    box.with(.{ .size = .small, .tone = .quiet }).text(if (about.author.optional()) |by| try p.print("by {s} · {s}", .{ by, l.file_path.items }) else try p.a.dupe(u8, l.file_path.items));
    if (about.summary.optional()) |summary| box.text(summary);
    box.with(.{ .size = .small, .tone = .quiet }).text((try forWhat(p, one.manifest.games.slice(), 0)).slice());
    if (one.installed.optional()) |v| box.text(if (v.len > 0) try p.print("Replaces {s}, which you have.", .{v}) else "Replaces the one you have.");
    if (try alsoInstalls(p, &one.manifest)) |also| box.text(also.slice());
    if (one.disabled.optional()) |why| box.with(.{ .tone = .danger }).text(try p.print("Turned off where it's from: {s}", .{why}));
    if (one.repository.optional()) |r| {
        box.text(try p.print("It's the same file as on {s}.", .{r}));
    } else {
        const compiled = about.native.get() != null or about.dotnet.get() != null;
        box.with(.{ .tone = .warning }).text(if (compiled) "It isn't from wraith.io or your repositories, and has compiled code, which can do anything on your PC. Only install it if you trust who made it." else "It isn't from wraith.io or your repositories. Only install it if you trust who made it.");
    }
    const acts = box.with(.{ .spacing = 10 }).row();
    acts.with(.{ .tone = .main }).button("INSTALL", .init(l, Plugins.installFile));
    acts.button("NOT NOW", .init(l, Plugins.dismissFile));
}

/// Like "Also installs Granite.", for what `m` needs in any game that isn't installed, directly or through others.
fn alsoInstalls(p: Page, m: *const W.PluginManifest) !?Str {
    var seen: std.ArrayList([]const u8) = .empty;
    var next: std.ArrayList([]const W.Dependency) = .empty;
    try addNeeds(p, &next, m);
    var titles: std.ArrayList([]const u8) = .empty;
    while (next.pop()) |all| for (all) |dep| {
        const id = dep.id.slice();
        if (for (seen.items) |s| {
            if (std.mem.eql(u8, s, id)) break true;
        } else false) continue;
        try seen.append(p.a, id);
        const l = p.m.plugins.listingOf(id) orelse {
            try titles.append(p.a, id);
            continue;
        };
        if (l.installed.optional() != null) continue;
        try titles.append(p.a, l.manifest.plugin.title.slice());
        try addNeeds(p, &next, &l.manifest);
    };
    if (titles.items.len == 0) return null;
    var out: std.ArrayList(u8) = .empty;
    try out.appendSlice(p.a, "Also installs ");
    for (titles.items, 0..) |t, i| try out.print(p.a, "{s}{s}", .{ if (i == 0) "" else if (i + 1 == titles.items.len) " and " else ", ", t });
    try out.append(p.a, '.');
    return .from(out.items);
}

fn addNeeds(p: Page, to: *std.ArrayList([]const W.Dependency), m: *const W.PluginManifest) !void {
    try to.append(p.a, m.plugin.depends.slice());
    for (m.games.slice()) |g| try to.append(p.a, g.depends.slice());
}

fn site(l: *const Plugins) []const u8 {
    for (l.all.items) |*one| if (one.page.optional()) |page| return page[0 .. std.mem.lastIndexOf(u8, page, "/plugins/") orelse page.len];
    return "https://wraith.io";
}

fn card(p: Page, ui: Ui.View, one: *const W.PluginListing) !void {
    const l = &p.m.plugins;
    const id = try p.a.dupe(u8, one.id.slice());
    const c = ui.with(.{ .key = one.id, .tone = if (one.installed.optional() != null) .main else .plain, .spacing = 8 }).card();
    const top = c.with(.{ .spacing = 14 }).row();
    const name = top.with(.{ .grow = 1, .spacing = 2 }).column();
    const about = &one.manifest.plugin;
    name.heading(about.title.slice());
    name.with(.{ .size = .small, .tone = .quiet }).text(if (about.author.optional()) |by| try p.print("by {s} · {s}", .{ by, one.manifest.plugin.version.slice() }) else one.manifest.plugin.version.slice());
    try chips(p, top.with(.{ .spacing = 6 }).flow(), one);
    if (about.summary.optional()) |summary| c.text(summary);
    const other = if (one.repository.optional()) |r| if (std.mem.eql(u8, r, "wraith.io")) null else r else null;
    if (one.disabled.optional()) |why| c.with(.{ .tone = .danger }).text(try p.print("Turned off where it's from: {s}", .{why}));
    if (other) |r| c.with(.{ .size = .small, .tone = .quiet }).text(try p.print("From {s}", .{r}));

    const foot = c.with(.{ .spacing = 10 }).row();
    foot.with(.{ .grow = 1, .size = .small, .tone = .quiet }).text((try forWhat(p, one.manifest.games.slice(), one.yours)).slice());
    const busy = l.isBusy(id);
    if (busy) return foot.with(.{ .size = .small, .tone = .main }).text("WORKING…");
    if (Plugins.hasUpdate(one)) foot.with(.{ .tone = .main }).button(try p.print("UPDATE {s}", .{one.manifest.plugin.version.slice()}), try p.press(Plugins.update, .{ l, id }));
    if (one.installed.optional() == null and !one.builtin) foot.with(.{ .tone = .main }).button("INSTALL", try p.press(Plugins.install, .{ l, id }));
    if (!one.builtin and !one.byHand and one.repositories.len > 1) {
        const menu = foot.with(.{ .key = .from("from"), .icon = .from("chevron-down"), .tip = .from("Install it from another repository") }).menu("");
        for (one.repositories.slice()) |r| {
            if (one.installed.optional() != null and std.mem.eql(u8, r.slice(), one.repository.slice())) continue;
            const from = try p.a.dupe(u8, r.slice());
            menu.command(try p.print("Install from {s}", .{from}), &.{}, try p.press(Plugins.installFrom, .{ l, id, @as(?[]const u8, from) }));
        }
    }
    try uninstallButton(p, foot, one);
    if (one.page.optional()) |page| foot.button("ON THE SITE", try p.press(follow, .{ p.m, try p.a.dupe(u8, page) }));
    try uninstallWarning(p, c, one);
}

/// UNINSTALL, if it can be, asking first when others need it or it's essential.
pub fn uninstallButton(p: Page, ui: Ui.View, one: *const W.PluginListing) !void {
    if (one.installed.optional() == null or one.builtin or one.byHand) return;
    const l = &p.m.plugins;
    const id = try p.a.dupe(u8, one.id.slice());
    const ask = one.neededBy.slice().len > 0 or one.essential;
    ui.with(.{ .tone = .danger, .on = std.mem.eql(u8, l.warning.items, id) }).button(if (ask) "UNINSTALL…" else "UNINSTALL", if (ask) try p.press(Plugins.warn, .{ l, id }) else try p.press(Plugins.uninstall, .{ l, id }));
}

/// What uninstalling it means, if `uninstallButton` asked.
pub fn uninstallWarning(p: Page, ui: Ui.View, one: *const W.PluginListing) !void {
    const l = &p.m.plugins;
    if (!std.mem.eql(u8, l.warning.items, one.id.slice())) return;
    const id = try p.a.dupe(u8, one.id.slice());
    const box = ui.with(.{ .tone = .warning, .spacing = 10 }).card();
    const by = one.neededBy.slice().len;
    if (one.essential) box.text(try p.print("Wraith needs {s}, so it's installed again the next time you play a game it's for.", .{one.manifest.plugin.title.slice()}));
    if (by > 0) box.text((try neededSaid(p, one)).slice());
    const acts = box.with(.{ .spacing = 10 }).row();
    acts.with(.{ .tone = .danger }).button(if (by == 0) "UNINSTALL ANYWAY" else if (by == 1) "UNINSTALL BOTH" else "UNINSTALL ALL", try p.press(Plugins.uninstall, .{ l, id }));
    acts.button(if (by == 0) "KEEP IT" else "KEEP THEM", .init(l, Plugins.unwarn));
}

/// Like "Granblue Relink relies on Granite and won't start without it, so it's uninstalled too."
fn neededSaid(p: Page, one: *const W.PluginListing) !Str {
    var out: std.ArrayList(u8) = .empty;
    const by = one.neededBy.slice();
    for (by, 0..) |x, i| try out.print(p.a, "{s}{s}", .{ if (i == 0) "" else if (i + 1 == by.len) " and " else ", ", if (p.m.plugins.listingOf(x.slice())) |l| l.manifest.plugin.title.slice() else x.slice() });
    try out.print(p.a, " {s} on {s} and won't start without it, so {s} uninstalled too.", .{ if (by.len == 1) "relies" else "rely", one.manifest.plugin.title.slice(), if (by.len == 1) "it's" else "they're" });
    return .from(out.items);
}

fn chips(p: Page, ui: Ui.View, one: *const W.PluginListing) !void {
    if (one.essential) ui.with(.{ .size = .small, .tone = .warning }).tag("ESSENTIAL");
    for (one.tags.slice()) |t| ui.with(.{ .key = t.id, .size = .small, .tone = toneOf(t.tone) }).tag(try p.upper(t.title.slice()));
    if (one.builtin) ui.with(.{ .size = .small, .tone = .second }).tag("BUILT-IN");
    if (Plugins.hasUpdate(one)) ui.with(.{ .size = .small, .tone = .main, .on = true }).tag(try p.print("UPDATE {s}", .{one.manifest.plugin.version.slice()}));
    if (one.installed.optional() != null and !one.builtin) ui.with(.{ .size = .small }).tag(if (one.byHand) "BY HAND" else if (one.repository.optional() == null) "FROM A FILE" else "INSTALLED");
}

fn toneOf(t: W.TagTone) Ui.Tone {
    return switch (t) {
        .main => .main,
        .second => .second,
        .warning => .warning,
        .danger => .danger,
        else => .plain,
    };
}

/// Whether it's for every game using its engine.
fn forEngine(g: W.PluginGame) bool {
    return g.engine.optional() != null and g.ids.len == 0 and g.exes.len == 0;
}

/// The games it's for, or its engines and how many of the player's games those are.
fn forWhat(p: Page, games: []const W.PluginGame, yours: u32) !Str {
    var out: std.ArrayList(u8) = .empty;
    var named = false;
    var engined = false;
    for (games) |g| if (!forEngine(g)) {
        try out.print(p.a, "{s}{s}", .{ if (out.items.len > 0) ", " else "", g.name.slice() });
        named = true;
    };
    for (games) |g| if (forEngine(g)) {
        try out.print(p.a, "{s}{s}", .{ if (out.items.len > 0) ", " else "", p.m.plugins.engineName(g.engine.optional().?) });
        engined = true;
    };
    if (engined) try out.appendSlice(p.a, " games");
    if (out.items.len == 0) try out.appendSlice(p.a, "Any game");
    if (!named and yours > 0) try out.print(p.a, " · {d} of yours", .{yours});
    return .from(out.items);
}

fn follow(m: *Model, url: []const u8) void {
    os.process.open(m.a, url) catch |err| {
        const why = std.fmt.allocPrint(m.a, "{s} can't be opened: {t}", .{ url, err }) catch return m.say("A link can't be opened.");
        defer m.a.free(why);
        m.say(why);
    };
}
