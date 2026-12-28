//! Making plugins: the folders they load from, how they reload, and the `wraith` command.

const kit = @import("lib_ui");
const C = @import("shared_commands").Commands;
const Machine = @import("../model/Machine.zig");
const Page = @import("Page.zig");

const Ui = kit.Ui;

pub fn show(p: Page, page: Ui.View) !void {
    const machine = &p.m.machine;
    const ui, const head = p.titled(page, "DEVELOP");
    const problems = machine.problems();
    if (problems > 0) head.with(.{ .tone = .warning }).tag(try p.print("{d} {s}", .{ problems, if (problems == 1) "PROBLEM" else "PROBLEMS" }));

    const parts = ui.with(.{ .spacing = 20 }).flow();
    const folders = parts.with(.{ .width = 420, .grow = 1.6, .top = true, .spacing = 14 }).box();
    const top = folders.row();
    top.heading("DEV FOLDERS");
    top.gap();
    top.with(.{ .enabled = machine.reloads != null }).toggle("Reload when rebuilt", machine.reloads orelse false, .init(machine, Machine.setReloads));
    top.with(.{ .tone = .main }).button("+ FOLDER", .init(machine, Machine.addFolder));
    p.note(folders, "Load plugins straight from where you build them.");
    if (machine.folders.items.len == 0) kit.parts.empty(folders, "No dev folders.", .part, .color).button("ADD A FOLDER", .init(machine, Machine.addFolder));
    for (machine.folders.items) |*f| {
        const one = folders.with(.{ .key = f.folder, .spacing = 6 }).card();
        const name = one.row();
        const folder = try p.a.dupe(u8, f.folder.slice());
        name.with(.{ .size = .small, .grow = 1, .tone = if (f.on) .plain else .quiet }).text(folder);
        name.with(.{ .tip = .from("Load the plugins in this folder") }).toggle("", f.on, try p.toggled(Machine.setFolder, .{ machine, folder }));
        name.with(.{ .tone = .danger, .icon = .from("trash"), .tip = .from("Remove") }).button("", try p.press(Machine.removeFolder, .{ machine, folder }));
        if (!f.on) {
            const n = f.plugins.slice().len;
            p.note(one, try p.print("{d} {s}, not loaded", .{ n, if (n == 1) "plugin" else "plugins" }));
            continue;
        }
        for (f.plugins.slice()) |*x| try plugin(p, one, x);
        for (f.problems.slice()) |why| one.with(.{ .tone = .danger }).text(try p.print("●  {s}", .{why.slice()}));
        if (f.plugins.slice().len == 0 and f.problems.slice().len == 0) p.note(one, "No plugins found");
    }

    const right = parts.with(.{ .width = 330, .grow = 1, .top = true, .spacing = 20 }).column();
    const command = right.with(.{ .spacing = 14 }).box();
    command.heading("THE WRAITH COMMAND");
    p.note(command, "Everything here, and more, from a terminal.");
    const term = command.with(.{ .spacing = 6 }).card();
    const pid: kit.String = if (p.m.sessions.items.len > 0) .from(try p.print("{d}", .{p.m.sessions.items[0].pid})) else .from("<pid>");
    for ([_]kit.String{
        .from("wraith dev add ."),
        .from("wraith games"),
        .from("wraith play <id> --console"),
        .from(try p.print("wraith plugins {s} reload", .{pid.slice()})),
        .from(try p.print("wraith plugins {s}", .{pid.slice()})),
    }) |line| term.with(.{ .size = .small }).text(line.slice());

    const next = right.with(.{ .spacing = 14 }).box();
    next.heading("NEXT VERSION");
    p.setting(next, "Early access", machine.early_access, "Get new versions of Wraith before everyone does, to build and test your plugins with.", "Some plugins might not work until they're updated too.", .init(machine, Machine.setEarlyAccess));
}

fn plugin(p: Page, ui: Ui.View, x: *const C.DevPlugin) !void {
    const machine = &p.m.machine;
    const id = try p.a.dupe(u8, x.id.slice());
    const r = ui.with(.{ .key = x.id, .spacing = 12 }).row();
    const name = r.with(.{ .grow = 1, .spacing = 2 }).column();
    const head = name.with(.{ .spacing = 8 }).flow();
    head.with(.{ .tone = if (x.problem.optional() != null or x.usesInstalled) .plain else .main }).text(x.title.slice());
    if (x.replaces.get()) |was| head.with(.{ .size = .small, .tone = .second }).tag(if (x.usesInstalled) switch (was) {
        .builtin => "BUILT-IN LOADS",
        else => "INSTALLED LOADS",
    } else switch (was) {
        .builtin => "REPLACES BUILT-IN",
        else => "REPLACES INSTALLED",
    });
    name.with(.{ .size = .small, .tone = .quiet }).text(x.folder.slice());
    if (x.problem.optional()) |why| name.with(.{ .tone = .danger }).text(why);
    if (x.replaces.get() != null) r.with(.{ .tip = .from("Load this build, or the other copy") }).toggle("Dev build", !x.usesInstalled, try p.toggled(useDev, .{ machine, id }));
    r.with(.{ .enabled = machine.reloads orelse false, .tip = .from(try p.print("Reload {s} as it's rebuilt", .{x.title.slice()})) }).toggle("Reload", x.reloads, try p.toggled(Machine.setPluginReloads, .{ machine, id }));
}

fn useDev(machine: *Machine, id: []const u8, on: bool) void {
    machine.useInstalled(id, !on);
}
