//! What setup does: Wraith's newest release installed for this user and registered with Windows, and all of it taken out again.

const std = @import("std");
const os = @import("lib_os");
const installing = @import("shared_install");

const Install = installing.Install;
const Why = installing.Why;
const releases = installing.releases;
const desktop = installing.desktop;

pub const Error = Why.Error;

pub const shortcut_name = "Wraith.lnk";
const about = "Plugins and tools for your games";

/// Where it registers, all under this user. Tests point them elsewhere.
pub const Places = struct {
    /// Where the install's folder is said.
    key: []const u8 = "Software\\Wraith",
    uninstall_key: []const u8 = "Software\\Microsoft\\Windows\\CurrentVersion\\Uninstall\\Wraith",

    /// `wraith://` links, which open the launcher.
    scheme_key: []const u8 = "Software\\Classes\\wraith",

    /// `.wrp` files, which the launcher installs.
    files: desktop.Files = .{},

    /// Where the launcher's put to start with Windows, if the player asked.
    run_key: []const u8 = desktop.run_key,

    /// The Start menu's programs folder. Null for no shortcut.
    start_menu: ?[]const u8 = null,

    /// The desktop, where a shortcut goes if asked. Null for none.
    desktop: ?[]const u8 = null,

    /// Whether the user's PATH can change.
    path: bool = true,
};

pub const dir_value = "InstallDir";

pub const Choices = struct {
    dir: []const u8,
    on_path: bool,

    /// A shortcut on the desktop, or none, taking out one that's there.
    on_desktop: bool,
    places: Places,
    source: releases.Source = .{ .by = .setup },
};

pub const Step = enum(u8) { finding, downloading, installing, registering };

/// Told as it goes.
pub const Report = struct {
    ctx: ?*anyopaque = null,

    /// As each step starts, with the version once it's known.
    step: *const fn (ctx: ?*anyopaque, step: Step, version: []const u8) void = ignore,
    progress: releases.Progress = .{},

    fn ignore(_: ?*anyopaque, _: Step, _: []const u8) void {}
};

/// The install the registry names, if Wraith's there.
pub fn registered(a: std.mem.Allocator, io: std.Io, places: Places) error{OutOfMemory}!?Install {
    const dir = os.registry.stringAlloc(a, .user, .native, places.key, dir_value) catch |err| return if (err == error.OutOfMemory) error.OutOfMemory else null;
    const i: Install = .{ .dir = dir orelse return null };
    return if (try i.version(a, io) != null) i else null;
}

/// The current release into `c.dir`, made current and registered. Gives its version. `a` is an arena.
pub fn install(a: std.mem.Allocator, io: std.Io, c: Choices, report: Report, why: *Why) Error![]const u8 {
    report.step(report.ctx, .finding, "");
    const version = try releases.find(a, io, c.source, .current, why);
    const release = try releases.release(a, io, c.source, version, why);
    report.step(report.ctx, .downloading, version);
    const i: Install = .{ .dir = c.dir };
    const Unpacking = struct {
        report: Report,
        version: []const u8,

        fn now(ctx: ?*anyopaque) void {
            const u: *@This() = @ptrCast(@alignCast(ctx.?));
            u.report.step(u.report.ctx, .installing, u.version);
        }
    };
    var unpacking: Unpacking = .{ .report = report, .version = version };
    try i.add(a, io, c.source, release, .{ .progress = report.progress, .unpacking = .{ .ctx = &unpacking, .func = Unpacking.now } }, why);
    report.step(report.ctx, .installing, version);
    try i.use(a, io, version, why);

    report.step(report.ctx, .registering, version);
    const entry = try i.entry(a);
    try register(a, c.places, c.dir, entry, why);
    const cwd = std.Io.Dir.cwd();
    if (c.places.start_menu) |menu| {
        cwd.createDirPath(io, menu) catch {};
        os.shell.shortcut(a, try std.fs.path.join(a, &.{ menu, shortcut_name }), entry, about) catch return why.fail("the Start menu shortcut can't be made", .{});
    }
    if (c.places.desktop) |folder| if (c.on_desktop) {
        os.shell.shortcut(a, try std.fs.path.join(a, &.{ folder, shortcut_name }), entry, about) catch return why.fail("the desktop shortcut can't be made", .{});
    };
    if (c.places.path and c.on_path) try setOnPath(a, try i.cliDir(a), true, why);
    return version;
}

fn register(a: std.mem.Allocator, p: Places, dir: []const u8, entry: []const u8, why: *Why) Error!void {
    const quoted = try std.fmt.allocPrint(a, "\"{s}\"", .{entry});
    const strings = [_][2][]const u8{
        .{ "DisplayName", "Wraith" },
        .{ "Publisher", "Tailflare" },
        .{ "DisplayIcon", entry },
        .{ "InstallLocation", dir },
        .{ "UninstallString", try std.fmt.allocPrint(a, "{s} --uninstall", .{quoted}) },
        .{ "QuietUninstallString", try std.fmt.allocPrint(a, "{s} --uninstall --quiet", .{quoted}) },
    };
    os.registry.setString(a, .user, p.key, dir_value, dir, .plain) catch return why.fail("Wraith can't be added to the registry", .{});
    for (strings) |s| os.registry.setString(a, .user, p.uninstall_key, s[0], s[1], .plain) catch return why.fail("Wraith can't be added to Windows' apps", .{});
    for ([_][]const u8{ "NoModify", "NoRepair" }) |name| os.registry.setDword(a, .user, p.uninstall_key, name, 1) catch return why.fail("Wraith can't be added to Windows' apps", .{});
    const scheme = [_][3][]const u8{
        .{ p.scheme_key, "", "URL:Wraith" },
        .{ p.scheme_key, "URL Protocol", "" },
        .{ try std.fmt.allocPrint(a, "{s}\\DefaultIcon", .{p.scheme_key}), "", try std.fmt.allocPrint(a, "{s},0", .{quoted}) },
        // What browsers name it as they ask to open a link, which is otherwise the setup's description
        .{ try std.fmt.allocPrint(a, "{s}\\shell\\open", .{p.scheme_key}), "FriendlyAppName", "Wraith" },
        .{ try std.fmt.allocPrint(a, "{s}\\shell\\open\\command", .{p.scheme_key}), "", try std.fmt.allocPrint(a, "{s} \"%1\"", .{quoted}) },
    };
    for (scheme) |s| os.registry.setString(a, .user, s[0], s[1], s[2], .plain) catch return why.fail("wraith:// links can't be registered", .{});
    p.files.register(a, entry) catch |err| return if (err == error.OutOfMemory) error.OutOfMemory else why.fail(".wrp files can't be registered", .{});
}

fn setOnPath(a: std.mem.Allocator, dir: []const u8, on: bool, why: *Why) Error!void {
    desktop.setPath(a, dir, on) catch |err| return switch (err) {
        error.OutOfMemory => error.OutOfMemory,
        error.Unreadable => why.fail("PATH can't be read", .{}),
        error.Unwritable => why.fail("PATH can't be changed", .{}),
    };
}

pub const Removal = struct {
    dir: []const u8,
    places: Places,

    /// The player's settings, plugins and logs, if they asked for them to go too.
    data: []const []const u8 = &.{},
};

/// Wraith stopped and taken out of `r.dir` and Windows. Only what setup made goes, then the folder if it's empty. `a` is an arena.
pub fn uninstall(a: std.mem.Allocator, io: std.Io, r: Removal, why: *Why) Error!void {
    stopAll(a, io, r.dir);
    const p = r.places;
    os.registry.deleteKey(a, .user, p.uninstall_key) catch return why.fail("Wraith can't be removed from Windows' apps", .{});
    os.registry.deleteKey(a, .user, p.scheme_key) catch return why.fail("wraith:// links can't be unregistered", .{});
    p.files.unregister(a) catch return why.fail(".wrp files can't be unregistered", .{});
    os.registry.deleteValue(a, .user, p.run_key, desktop.run_value) catch return why.fail("Wraith can't be removed from Windows' startup list", .{});
    os.registry.deleteKey(a, .user, p.key) catch return why.fail("Wraith can't be removed from the registry", .{});
    const i: Install = .{ .dir = r.dir };
    if (p.path) try setOnPath(a, try i.cliDir(a), false, why);
    const cwd = std.Io.Dir.cwd();
    for ([_]?[]const u8{ p.start_menu, p.desktop }) |folder| if (folder) |f| cwd.deleteFile(io, try std.fs.path.join(a, &.{ f, shortcut_name })) catch {};

    // What was stopped may hold its files for a moment
    var tries: u32 = 0;
    while (try removeFiles(a, io, r.dir)) |left| : (tries += 1) {
        if (tries == 20) return why.fail("{s} is in use and can't be deleted", .{left});
        io.sleep(.fromMilliseconds(250), .awake) catch {};
    }
    cwd.deleteDir(io, r.dir) catch {};
    for (r.data) |d| cwd.deleteTree(io, d) catch |err| return why.fail("{s} can't be deleted: {t}", .{ d, err });
}

/// What setup put in `dir` deleted. Gives the first that couldn't be.
fn removeFiles(a: std.mem.Allocator, io: std.Io, dir: []const u8) error{OutOfMemory}!?[]const u8 {
    const cwd = std.Io.Dir.cwd();
    for ([_][]const u8{ "versions", Install.cli_dir }) |sub| {
        const path = try std.fs.path.join(a, &.{ dir, sub });
        cwd.deleteTree(io, path) catch return path;
    }
    var folder = cwd.openDir(io, dir, .{ .iterate = true }) catch return null;
    defer folder.close(io);
    var it = folder.iterate();
    while (it.next(io) catch null) |e| {
        if (!std.ascii.startsWithIgnoreCase(e.name, Install.entry_name)) continue;
        folder.deleteFile(io, e.name) catch return try std.fs.path.join(a, &.{ dir, e.name });
    }
    return null;
}

/// The daemon asked to stop, then whatever still runs from `dir` ended.
fn stopAll(a: std.mem.Allocator, io: std.Io, dir: []const u8) void {
    _ = io;
    const i: Install = .{ .dir = dir };
    stop: {
        const cli = std.fs.path.join(a, &.{ i.cliDir(a) catch break :stop, "wraith.exe" }) catch break :stop;
        const started = os.process.spawn(a, cli, &.{ "--quiet", "stop" }, .{ .detached = true }) catch break :stop;
        defer started.close();
        _ = os.process.exitsWithin(started.pid, 20_000);
    }
    const prefix = std.fmt.allocPrint(a, "{s}\\", .{std.mem.trimEnd(u8, dir, "\\/")}) catch return;
    const me = std.os.windows.GetCurrentProcessId();
    var all = os.process.Processes.init() catch return;
    defer all.deinit();
    while (all.next()) |e| {
        if (e.pid == me) continue;
        const image = os.process.imagePathAlloc(a, e.pid) catch continue;
        if (!std.ascii.startsWithIgnoreCase(image, prefix)) continue;
        if (os.process.kill(e.pid)) _ = os.process.exitsWithin(e.pid, 5000);
    }
}

const tests = struct {
    const testing = std.testing;
    const Com = os.sys.Win32.System.Com;

    test "installed from a signed release, registered, and taken out again" {
        var arena: std.heap.ArenaAllocator = .init(testing.allocator);
        defer arena.deinit();
        const a = arena.allocator();
        const io = testing.io;
        _ = Com.CoInitializeEx(null, @bitCast(Com.COINIT{ .COINIT_APARTMENTTHREADED = true }));
        defer Com.CoUninitialize();
        var tmp = testing.tmpDir(.{});
        defer tmp.cleanup();
        const top = try tmp.dir.realPathFileAlloc(io, ".", a);
        const site: installing.FakeSite = .init(a, io, top);
        try site.publish("1.2.3");
        try site.makeCurrent("1.2.3");
        try site.publish("1.3.0");

        const key = try std.fmt.allocPrint(a, "Software\\WraithTest-{d}", .{std.os.windows.GetCurrentProcessId()});
        const places: Places = .{
            .key = key,
            .uninstall_key = try std.fmt.allocPrint(a, "{s}\\Uninstall", .{key}),
            .scheme_key = try std.fmt.allocPrint(a, "{s}\\Scheme", .{key}),
            .files = .{ .extension_key = try std.fmt.allocPrint(a, "{s}\\Extension", .{key}), .kind_key = try std.fmt.allocPrint(a, "{s}\\Kind", .{key}) },
            .run_key = try std.fmt.allocPrint(a, "{s}\\Run", .{key}),
            .start_menu = try std.fs.path.join(a, &.{ top, "menu" }),
            .desktop = top,
            .path = false,
        };
        defer os.registry.deleteKey(a, .user, key) catch {};
        const dir = try std.fs.path.join(a, &.{ top, "Programs", "Wraith" });
        var why: Why = .{ .a = a };
        errdefer std.debug.print("{s}\n", .{why.text});
        const choices: Choices = .{ .dir = dir, .on_path = false, .on_desktop = true, .places = places, .source = try site.source() };
        try testing.expectEqualStrings("1.2.3", try install(a, io, choices, .{}, &why));

        try testing.expectEqualStrings(dir, (try registered(a, io, places)).?.dir);
        try testing.expectEqualStrings("1.2.3", try tmp.dir.readFileAlloc(io, "Programs/Wraith/bin/wraith.exe", a, .limited(64)));
        _ = try tmp.dir.statFile(io, "Programs/Wraith/Wraith.exe", .{});
        _ = try tmp.dir.statFile(io, "menu/Wraith.lnk", .{});
        _ = try tmp.dir.statFile(io, "Wraith.lnk", .{});
        const uninstall_string = (try os.registry.stringAlloc(a, .user, .native, places.uninstall_key, "UninstallString")).?;
        try testing.expect(std.mem.endsWith(u8, uninstall_string, "Wraith.exe\" --uninstall"));
        const command = (try os.registry.stringAlloc(a, .user, .native, try std.fmt.allocPrint(a, "{s}\\shell\\open\\command", .{places.scheme_key}), "")).?;
        try testing.expect(std.mem.endsWith(u8, command, "Wraith.exe\" \"%1\""));
        const kind = (try os.registry.stringAlloc(a, .user, .native, places.files.extension_key, "")).?;
        try testing.expectEqualStrings(places.files.kind, kind);
        const opens = (try os.registry.stringAlloc(a, .user, .native, try std.fmt.allocPrint(a, "{s}\\shell\\open\\command", .{places.files.kind_key}), "")).?;
        try testing.expectEqualStrings(command, opens);

        // Started with Windows, which uninstalling undoes
        try os.registry.setString(a, .user, places.run_key, desktop.run_value, "x", .plain);
        // Something of the player's in the folder stays, and so does the folder
        try tmp.dir.writeFile(io, .{ .sub_path = "Programs/Wraith/notes.txt", .data = "mine" });
        try tmp.dir.createDirPath(io, "data");
        try uninstall(a, io, .{ .dir = dir, .places = places, .data = &.{try std.fs.path.join(a, &.{ top, "data" })} }, &why);
        try testing.expectEqual(null, try registered(a, io, places));
        for ([_][]const u8{ "Programs/Wraith/Wraith.exe", "Programs/Wraith/versions", "Programs/Wraith/bin", "menu/Wraith.lnk", "Wraith.lnk", "data" }) |gone| {
            try testing.expectError(error.FileNotFound, tmp.dir.statFile(io, gone, .{}));
        }
        _ = try tmp.dir.statFile(io, "Programs/Wraith/notes.txt", .{});
        try testing.expectEqual(null, try os.registry.stringAlloc(a, .user, .native, places.uninstall_key, "UninstallString"));
        try testing.expectEqual(null, try os.registry.stringAlloc(a, .user, .native, places.scheme_key, "URL Protocol"));
        for ([_][]const u8{ places.files.kind_key, places.files.extension_key }) |gone| try testing.expectEqual(null, try os.registry.stringAlloc(a, .user, .native, gone, ""));
        try testing.expectEqual(null, try os.registry.stringAlloc(a, .user, .native, places.run_key, desktop.run_value));
    }
};

test {
    _ = tests;
}
