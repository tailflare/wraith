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
    top.heading(.from("DEV FOLDERS"));
    top.gap();
    top.with(.{ .enabled = machine.reloads != null }).toggle(.from("Reload when rebuilt"), machine.reloads orelse false, .init(machine, Machine.setReloads));
    top.with(.{ .tone = .main }).button(.from("+ FOLDER"), .init(machine, Machine.addFolder));
    p.note(folders, "Load plugins straight from where you build them.");
    if (machine.folders.items.len == 0) p.note(folders, "No dev folders.");
    for (machine.folders.items) |*f| {
        const one = folders.with(.{ .key = f.folder, .spacing = 6 }).card();
        const name = one.row();
        name.with(.{ .size = .small, .grow = 1 }).text(f.folder);
        name.with(.{ .tone = .danger, .icon = .from("trash"), .tip = .from("Remove") }).button(.from(""), try p.press(Machine.removeFolder, .{ machine, f.folder.slice() }));
        for (f.plugins.slice()) |*x| try plugin(p, one, x);
        for (f.problems.slice()) |why| one.with(.{ .tone = .danger }).text(try p.print("●  {s}", .{why.slice()}));
        if (f.plugins.slice().len == 0 and f.problems.slice().len == 0) p.note(one, "No plugins found");
    }

    const command = parts.with(.{ .width = 330, .grow = 1, .top = true, .spacing = 14 }).box();
    command.heading(.from("THE WRAITH COMMAND"));
    p.note(command, "Everything here, and more, from a terminal.");
    const term = command.with(.{ .spacing = 6 }).card();
    const pid: kit.String = if (p.m.sessions.items.len > 0) try p.print("{d}", .{p.m.sessions.items[0].pid}) else .from("<pid>");
    for ([_]kit.String{
        .from("wraith dev add ."),
        .from("wraith games"),
        .from("wraith play <id> --console"),
        try p.print("wraith plugins {s} reload", .{pid.slice()}),
        try p.print("wraith plugins {s}", .{pid.slice()}),
    }) |line| term.with(.{ .size = .small }).text(line);
}

fn plugin(p: Page, ui: Ui.View, x: *const C.DevPlugin) !void {
    const machine = &p.m.machine;
    const id = try p.a.dupe(u8, x.id.slice());
    const r = ui.with(.{ .key = x.id, .spacing = 12 }).row();
    const name = r.with(.{ .grow = 1, .spacing = 2 }).column();
    const head = name.with(.{ .spacing = 8 }).flow();
    head.with(.{ .tone = if (x.problem.optional() != null or x.usesInstalled) .plain else .main }).text(x.title);
    if (x.replaces.get()) |was| head.with(.{ .size = .small, .tone = .second }).tag(.from(if (x.usesInstalled) switch (was) {
        .builtin => "BUILT-IN LOADS",
        else => "INSTALLED LOADS",
    } else switch (was) {
        .builtin => "REPLACES BUILT-IN",
        else => "REPLACES INSTALLED",
    }));
    name.with(.{ .size = .small, .tone = .quiet }).text(x.folder);
    if (x.problem.optional()) |why| name.with(.{ .tone = .danger }).text(.from(why));
    if (x.replaces.get() != null) r.with(.{ .tip = .from("Load this build, or the other copy") }).toggle(.from("Dev build"), !x.usesInstalled, try p.toggled(useDev, .{ machine, id }));
    r.with(.{ .enabled = machine.reloads orelse false, .tip = try p.print("Reload {s} as it's rebuilt", .{x.title.slice()}) }).toggle(.from("Reload"), x.reloads, try p.toggled(Machine.setPluginReloads, .{ machine, id }));
}

fn useDev(machine: *Machine, id: []const u8, on: bool) void {
    machine.useInstalled(id, !on);
}
