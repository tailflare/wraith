//! The new file box: its kind, name and folder. Adds the extension. Tool thread only.

const std = @import("std");
const lib_view = @import("lib_view");
const Files = @import("Files.zig");
const units = @import("../../units.zig");
const handlers = lib_view.handlers;
const Ui = @import("wraith_ui").Wraith.Ui;
const skry = @import("wraith").skry;
const Text = lib_view.Text;

const NewFile = @This();

of: *Files,
asking: bool = false,

/// Of `kinds`. It stays for the next.
kind: usize = 0,
name: Text = .{},
folder: Text = .{},

/// The last one made.
path: Text = .{},

/// Why the typed text isn't valid, or empty.
problem: Text = .{},

/// How often the name's been given the keyboard.
asked: u32 = 0,

const Kind = struct {
    label: []const u8,
    says: []const u8,
    icon: []const u8,

    /// The extension, added after the name unless it's typed too.
    end: []const u8 = "",
    hint: []const u8,

    /// What it has to begin with.
    starts: enum { nothing, script, tweak, types } = .nothing,
};

const kinds = [_]Kind{
    .{ .label = "Script", .says = "Code you run yourself", .icon = "file-code", .end = ".wrs", .hint = "Like hello", .starts = .script },
    .{ .label = "Tweak", .says = "Something to turn on and off, with a key and values", .icon = "sliders-horizontal", .end = ".wrs", .hint = "Like speed", .starts = .tweak },
    .{ .label = "Types", .says = "Structs, enums and functions to share between files", .icon = "braces", .end = ".skry", .hint = "Like car", .starts = .types },
    .{ .label = "Other", .says = "Any other file. Include the extension", .icon = "file-text", .hint = "Like data.json" },
};

const wide = 480;
const kind_h = 42;

pub fn deinit(n: *NewFile) void {
    for ([_]*Text{ &n.name, &n.folder, &n.path, &n.problem }) |t| t.deinit();
}

/// For one in `folder`, to begin with.
pub fn ask(n: *NewFile, folder: []const u8) void {
    const a = n.of.shared.a;
    if (n.asking) return;
    n.folder.set(a, folder) catch return;
    n.name.clear();
    n.problem.clear();
    n.asking = true;
    n.asked +%= 1;
}

/// Covers the whole window while it's open. `a` lasts until the next build.
pub fn build(n: *NewFile, a: std.mem.Allocator, ui: Ui.View) !void {
    if (!n.asking) return;
    const d = ui.with(.{ .key = .from("new file"), .width = wide }).dialog(.from("NEW FILE"), .init(n, cancel));
    // Its kinds are what Up and Down go through as the name's typed
    d.with(.{ .key = .from(units.say(a, "asked {d}", .{n.asked})), .on = true }).finder(.from(units.say(a, "Name, {c}{s}", .{ std.ascii.toLower(kinds[n.kind].hint[0]), kinds[n.kind].hint[1..] })), .from(n.name.get()), .{
        .count = kinds.len,
        .height = kind_h,
        .at = n.kind,
    }, .init(n, kindRow), .init(n, typed), .init(n, moved), .init(n, picked));
    const row = d.with(.{ .key = .from("folder"), .spacing = 6 }).row();
    row.with(.{ .width = 60, .tone = .soft }).text(.from("Folder"));
    row.with(.{ .grow = 1 }).field(.from("None"), .from(n.folder.get()), .init(n, setFolder), .init(n, entered), .none);
    const all = try n.folders(a);
    if (all.len > 0) {
        const list = row.with(.{ .key = .from("all"), .icon = .from("chevron-down"), .tip = .from("Existing folders") }).menu(.empty);
        for (all) |one| list.command(.from(one), .empty, try handlers.press(a, pickFolder, .{ n, one }));
    }
    const problem = n.problem.get();
    const name = trimmed(&n.name);
    d.with(.{ .key = .from("says"), .tone = if (problem.len > 0) .danger else .quiet }).text(.from(if (problem.len > 0) problem else if (name.len > 0) units.say(a, "Creates {s}", .{try pathOf(a, &kinds[n.kind], name, n.folder.get())}) else "Creates a file in the project."));
    const answers = d.with(.{ .key = .from("answers"), .spacing = 6 }).row();
    answers.gap();
    answers.with(.{ .tone = .main, .enabled = name.len > 0 }).button(.from("Create"), .init(n, finish));
    answers.button(.from("Cancel"), .init(n, cancel));
}

fn kindRow(n: *NewFile, ui: Ui.View, i: u64) void {
    if (i >= kinds.len) return;
    const kind = &kinds[@intCast(i)];
    ui.with(.{ .width = 24, .icon = .from(kind.icon), .tone = if (n.kind == i) .main else .quiet }).text(.empty);
    const in = ui.with(.{ .grow = 1, .spacing = 1 }).column();
    in.text(.from(kind.label));
    in.with(.{ .cut = true, .size = .small, .tone = .quiet }).text(.from(kind.says));
}

fn typed(n: *NewFile, text: skry.String) void {
    n.name.set(n.of.shared.a, text.slice()) catch return;
    n.problem.clear();
}

fn moved(n: *NewFile, at: u64) void {
    n.kind = @intCast(at);
    n.problem.clear();
}

/// A click's only for its kind, and the name's typed next, so it doesn't leave that.
fn picked(n: *NewFile, one: Ui.FinderPick) void {
    n.moved(one.at);
    if (one.clicked) n.asked +%= 1 else n.finish();
}

fn setFolder(n: *NewFile, text: skry.String) void {
    n.folder.set(n.of.shared.a, text.slice()) catch return;
    n.problem.clear();
}

fn pickFolder(n: *NewFile, one: []const u8) void {
    n.setFolder(.from(one));
}

fn entered(n: *NewFile, _: skry.String) void {
    n.finish();
}

fn cancel(n: *NewFile) void {
    n.asking = false;
}

fn finish(n: *NewFile) void {
    const shared = n.of.shared;
    var arena: std.heap.ArenaAllocator = .init(shared.a);
    defer arena.deinit();
    const a = arena.allocator();
    // Enter leaves it
    n.asked +%= 1;
    if (trimmed(&n.name).len == 0) return;
    n.make(a) catch |err| n.problem.set(shared.a, switch (err) {
        error.There => "That name is taken.",
        else => units.say(a, "Can't create it: {s}", .{shared.why(err)}),
    }) catch {};
}

fn trimmed(t: *const Text) []const u8 {
    return std.mem.trim(u8, t.get(), " ");
}

/// Every folder that isn't empty.
fn folders(n: *const NewFile, a: std.mem.Allocator) ![]const []const u8 {
    var all: std.ArrayList([]const u8) = .empty;
    for (n.of.paths) |path| for (path, 0..) |letter, i| if (letter == '/') {
        for (all.items) |one| {
            if (std.mem.eql(u8, one, path[0..i])) break;
        } else try all.append(a, path[0..i]);
    };
    return all.items;
}

fn make(n: *NewFile, a: std.mem.Allocator) !void {
    const kind = &kinds[n.kind];
    const path = try pathOf(a, kind, trimmed(&n.name), n.folder.get());
    if (n.of.has(path)) return error.There;
    const shared = n.of.shared;
    try n.path.set(shared.a, path);
    try shared.api.project().write(.from(path), .from(try begins(a, kind, path))).check();
    shared.edit = .{ .path = n.path.get() };
    n.asking = false;
}

fn pathOf(a: std.mem.Allocator, kind: *const Kind, name: []const u8, folder: []const u8) ![]const u8 {
    const in = std.mem.trim(u8, folder, " /\\");
    const end = if (std.ascii.endsWithIgnoreCase(name, kind.end)) "" else kind.end;
    const path = try std.mem.concat(a, u8, &.{ in, if (in.len > 0) "/" else "", std.mem.trimStart(u8, name, "/\\"), end });
    std.mem.replaceScalar(u8, path, '\\', '/');
    return path;
}

fn begins(a: std.mem.Allocator, kind: *const Kind, path: []const u8) ![]const u8 {
    return switch (kind.starts) {
        .nothing => "",
        .types => "namespace Game;\n\n",
        .script => "namespace Game;\n\ncode js {\n    print(\"running\");\n}\n",
        .tweak => blk: {
            const name = std.fs.path.stem(std.fs.path.basenamePosix(path));
            break :blk std.fmt.allocPrint(a,
                \\use Wraith;
                \\
                \\[Tweak("{s}")]
                \\namespace {s} {{
                \\    code js {{
                \\        print("on");
                \\    }}
                \\}}
                \\
            , .{ try titled(a, name), try named(a, name) });
        },
    };
}

/// The title for the player: the quoted text, capitalized.
fn titled(a: std.mem.Allocator, name: []const u8) ![]const u8 {
    const out = try a.dupe(u8, name);
    for (out) |*letter| switch (letter.*) {
        '_', '-', '.' => letter.* = ' ',
        '"' => letter.* = '\'',
        else => {},
    };
    if (out.len > 0) out[0] = std.ascii.toUpper(out[0]);
    return out;
}

/// What a namespace can be called, each word of it with a capital.
fn named(a: std.mem.Allocator, name: []const u8) ![]const u8 {
    var out: std.ArrayList(u8) = .empty;
    var starts = true;
    for (name) |letter| {
        if (!std.ascii.isAlphanumeric(letter)) {
            starts = true;
            continue;
        }
        if (out.items.len == 0 and std.ascii.isDigit(letter)) try out.append(a, 'T');
        try out.append(a, if (starts) std.ascii.toUpper(letter) else letter);
        starts = false;
    }
    return if (out.items.len > 0) out.items else "Mine";
}

const testing = std.testing;

test "what it ends with is put there, once" {
    var arena: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    for ([_]struct { usize, []const u8, []const u8, []const u8 }{
        .{ 0, "hello", "", "hello.wrs" },
        .{ 0, "hello.WRS", "scripts/", "scripts/hello.WRS" },
        .{ 2, "cars\\car", "types", "types/cars/car.skry" },
        .{ 3, "data.json", " a\\b ", "a/b/data.json" },
    }) |x| try testing.expectEqualStrings(x[3], try pathOf(a, &kinds[x[0]], x[1], x[2]));
}

test "a tweak's named after its file" {
    var arena: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena.deinit();
    const text = try begins(arena.allocator(), &kinds[1], "a/2x run-speed.wrs");
    try testing.expect(std.mem.find(u8, text, "[Tweak(\"2x run speed\")]\nnamespace T2xRunSpeed {") != null);
}
