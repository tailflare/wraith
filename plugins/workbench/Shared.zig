//! What every panel has. The tool's thread's.

const std = @import("std");
const skry = @import("wraith_ui").skry;
const rt = @import("skry_rt_zig");
const lib_view = @import("lib_view");
const Calls = @import("Calls.zig");
const Checks = @import("Checks.zig");
const Debugging = @import("Debugging.zig");
const Described = @import("Described.zig");
const Keys = @import("Keys.zig");
const Edits = @import("Edits.zig");
const Explore = @import("Explore.zig");
const Loops = @import("Loops.zig");
const Patches = @import("places/Patches.zig");
const Player = @import("Player.zig");
const Listed = @import("Listed.zig");
const Rendering = @import("Rendering.zig");
const Replacing = @import("Replacing.zig");
const Rewrites = @import("Rewrites.zig");
const Running = @import("Running.zig");
const Starts = @import("Starts.zig");
const Symbols = @import("Symbols.zig");
const Tweaks = @import("shared_tweaks");
const Watching = @import("Watching.zig");
const Ui = @import("wraith_ui").Wraith.Ui;
const W = @import("wraith").Wraith;

const Page = Described.Page;

const Shared = @This();

/// A script by its id, or a new console in a language. Good for the frame.
pub const Console = union(enum) { script: []const u8, new: []const u8 };

a: std.mem.Allocator,
api: W.Api,
tool: W.Tool,
keys: Keys,

/// Every panel, seen or not.
following: std.ArrayList(Described.Following) = .empty,

loops: Loops,
symbols: Symbols,
calls: Calls,
patches: Patches,
listed: Listed,
checks: Checks,
project: *Edits,
explore: *Explore,
starts: Starts,
running: Running,
rewrites: Rewrites = .{},
tweaks: Tweaks,
watching: Watching,
debugging: Debugging,
rendering: Rendering,
replacing: Replacing,
player: Player,

/// Why the last watch didn't start, and where that was to be.
watch_problem: struct { address: usize = 0, text: lib_view.Text = .{} } = .{},

/// The path of the file last used, or empty.
editing: lib_view.Text = .{},

/// The entity selected in Scene.
picked: W.EntityId = W.game_entity,

/// The Inspector shows tweaks as the player gets them, not to edit.
plays: bool = false,

/// The tweak the cursor's in in a file, by its row's key, or 0.
at_tweak: u64 = 0,

/// What the Inspector can show, the last used at the end.
inspected: std.ArrayList(Inspected) = .empty,

/// Opens the Inspector on the last of them, at the end of the frame.
inspecting: bool = false,

/// Somewhere in the game to show, likewise.
go: ?Go = null,

/// An entity to pick in Scene and show there, likewise.
entity: ?W.EntityId = null,

/// A type to show over memory, likewise.
over: ?Over = null,

/// One of the game's assets to show, likewise.
asset: ?AssetGo = null,

/// Textures are opened upside down, as the last was.
flips_textures: bool = false,

/// Textures are opened without tone mapping, as the last was.
clips_textures: bool = false,

/// One to be shown where it is, likewise.
raise: ?*Page = null,

/// A panel to be shown in the mode it's planned in, likewise.
visit: ?*Page = null,

/// A file of the project's to open, likewise.
edit: ?Edit = null,

/// What to continue in the Console, at the end of the frame.
console: ?Console = null,

/// Opens the dialog for a new one, at the end of the frame.
new_file: bool = false,

/// The project's to be saved, likewise.
saving: bool = false,

/// Files of the project's that have moved, likewise.
moves: std.ArrayList(Move) = .empty,

/// To add to the address list, at the end of the frame.
listing: std.ArrayList(New) = .empty,

/// A page with details of what's selected in it. Exists until `gone`.
pub const Inspected = struct {
    ctx: *anyopaque,
    page: *Page,

    /// Builds it, each frame it's visible, with memory that lasts until the next.
    build: *const fn (ctx: *anyopaque, a: std.mem.Allocator, ui: Ui.View) anyerror!void,

    /// Changes when it needs rebuilding, for contents that follow the game.
    moves: ?*const fn (ctx: *anyopaque) u64 = null,

    /// Its commands there, if it has any.
    commands: ?*const fn (ctx: *anyopaque, a: std.mem.Allocator, ui: Ui.View) anyerror!void = null,
};

/// Something in the game at `address`, or called `name`. The name is valid until the frame ends.
pub const New = struct {
    address: usize = 0,
    name: []const u8 = "",
    kind: W.ValueKind,

    /// How many bytes it has.
    size: usize,

    hex: bool = false,
    big: bool = false,
};

/// Its text is valid until the frame ends.
pub const Edit = struct {
    path: []const u8,

    /// The problem or byte to go to in it.
    problem: ?W.FileProblem = null,

    place: ?u32 = null,
};

pub const Move = struct { from: []const u8, to: []const u8 };

pub const Go = struct {
    pub const In = enum { hex, disassembly };

    in: In,
    address: usize,
    size: usize = 1,
    source: W.CodeSource = .live,

    /// In a new view, instead of the last used one.
    new: bool = false,
};

/// `number` is an `W.Asset.number`. `item` is an `W.AssetItem.id`, to open only that part of it.
pub const AssetGo = struct { number: u32, in: enum { browser, use, opened }, item: ?u64 = null };

/// Its text is valid until the frame ends.
pub const Over = struct {
    source: []const u8,
    name: []const u8,
    at: ?usize = null,

    /// In another tab, if it's open already.
    new: bool = false,
};

pub fn init(a: std.mem.Allocator, api: W.Api, tool: W.Tool, project: *Edits, explore: *Explore) Shared {
    return .{ .a = a, .api = api, .tool = tool, .keys = .init(a, api), .loops = .{ .api = api }, .symbols = .init(a, api), .calls = .{ .api = api }, .patches = .{ .a = a, .api = api }, .listed = .{ .a = a, .api = api }, .checks = .init(a, api.project()), .project = project, .explore = explore, .starts = .init(a, project, api.project()), .running = .init(a, api.scripts()), .tweaks = .init(a, api.tweaks()), .watching = .{ .a = a, .api = api }, .debugging = .init(a, api), .rendering = .init(a, api), .replacing = .{ .a = a, .api = api }, .player = .{ .api = api } };
}

/// Each frame, before anything's built.
pub fn follow(s: *Shared) void {
    s.debugging.keys = s.keys.debug.now;
    s.checks.follow();
    s.starts.follow();
    s.running.follow();
    s.tweaks.follow();
    s.debugging.follow();
    s.symbols.follow();
    s.player.follow();
    if (s.replacing.follow()) {
        if (s.replacing.takeShown()) |what| s.rendering.unmark(&what);
        s.again();
    }
}

/// The file at `path` is the one in use.
pub fn edits(s: *Shared, path: []const u8) void {
    if (!std.mem.eql(u8, s.editing.get(), path)) s.editing.set(s.a, path) catch {};
}

pub fn deinit(s: *Shared) void {
    s.player.deinit();
    s.rewrites.deinit();
    s.replacing.deinit();
    s.rendering.deinit();
    s.calls.stop();
    s.patches.deinit();
    s.listed.deinit();
    s.checks.deinit();
    s.starts.deinit();
    s.running.deinit();
    s.tweaks.deinit();
    s.watching.deinit();
    s.debugging.deinit();
    s.watch_problem.text.deinit();
    s.editing.deinit();
    s.listing.deinit(s.a);
    s.inspected.deinit(s.a);
    s.following.deinit(s.a);
    s.moved();
    s.moves.deinit(s.a);
    s.symbols.deinit();
    s.keys.deinit();
}

/// It's the page in use, so the Inspector shows it.
pub fn inspect(s: *Shared, one: Inspected) void {
    const all = &s.inspected;
    if (all.items.len > 0 and all.items[all.items.len - 1].ctx == one.ctx) return;
    s.gone(one.ctx);
    all.append(s.a, one) catch {};
}

/// Follows every visible panel. One can open or close others.
pub fn followPanels(s: *Shared) void {
    var i: usize = 0;
    while (i < s.following.items.len) : (i += 1) {
        const one = s.following.items[i];
        one.func(one.ctx);
    }
}

/// Rebuilds every panel, as something they all show has changed.
pub fn again(s: *Shared) void {
    for (s.following.items) |one| if (one.page.panel.table != null) one.page.panel.changed();
}

/// `page` is gone, along with anything `ctx` follows.
pub fn left(s: *Shared, page: *const Page, ctx: *const anyopaque) void {
    for (s.following.items, 0..) |one, i| if (one.ctx == ctx) {
        _ = s.following.orderedRemove(i);
        break;
    };
    if (s.raise == page) s.raise = null;
    if (s.visit == page) s.visit = null;
}

/// There's nothing of it to inspect any more.
pub fn gone(s: *Shared, ctx: *const anyopaque) void {
    for (s.inspected.items, 0..) |one, i| if (one.ctx == ctx) {
        _ = s.inspected.orderedRemove(i);
        return;
    };
}

/// One of Wraith's own project files, like the address list, which isn't shown as a file.
pub fn isWraiths(path: []const u8) bool {
    return std.ascii.endsWithIgnoreCase(path, ".wraith");
}

/// Out of memory, it's closed where it's open.
pub fn renamed(s: *Shared, from: []const u8, to: []const u8) void {
    const one: Move = .{ .from = s.a.dupe(u8, from) catch return, .to = s.a.dupe(u8, to) catch "" };
    s.moves.append(s.a, one) catch {
        s.a.free(one.from);
        s.a.free(one.to);
    };
}

/// A name for the code at `address`, in `a`: its name, its symbol once loaded, or like `game.exe+0x1234`. `returned` for a return address, which can be past the end of its function.
pub fn code(s: *Shared, a: std.mem.Allocator, address: usize, returned: bool) []const u8 {
    const named = if (s.api.addresses().nameOf(address)) |is| a.dupe(u8, is) catch return "" else "";
    const in = s.api.memory().moduleAt(address) catch null;
    const plain = named.len == 0 or (in != null and std.ascii.startsWithIgnoreCase(named, in.?.name.slice()));
    if (plain) if (s.symbols.of(address - @intFromBool(returned))) |is| return a.dupe(u8, is) catch "";
    return if (named.len > 0) named else std.fmt.allocPrint(a, "{X}", .{address}) catch "";
}

/// They've been told.
pub fn moved(s: *Shared) void {
    for (s.moves.items) |one| {
        s.a.free(one.from);
        s.a.free(one.to);
    }
    s.moves.clearRetainingCapacity();
}

/// The key that runs a file. While a thread is stopped, it continues that instead.
pub fn runKeys(s: *const Shared) skry.ConstSlice(Ui.Chord) {
    return if (s.debugging.any()) .empty else s.keys.debug.now.run;
}

/// For a panel that says how long calls take.
pub fn keepsTiming(s: *Shared, ui: Ui.View) void {
    ui.with(.{ .tip = .from("Keep timing hooks and heaps while this is closed") }).toggle("Keep timing", s.calls.keep, .init(s, setKeep));
}

fn setKeep(s: *Shared, on: bool) void {
    s.calls.keep = on;
}

/// A place in the game that's selected in a panel.
pub const Spot = struct { address: usize, size: usize = 1 };

/// The commands that show it in the views of memory, for any panel with one, which has a `shared`.
pub fn places(ui: Ui.View, any: bool, panel: anytype, comptime spot: fn (@TypeOf(panel)) ?Spot) void {
    inline for (.{
        .{ "Show in hex", "hex", .hex, false },
        .{ "Show in disassembly", "disassembly", .disassembly, false },
        .{ "Show in a new hex view", "newHex", .hex, true },
        .{ "Show in a new disassembly", "newDisassembly", .disassembly, true },
    }) |one| ui.with(.{ .enabled = any }).command(one[0], @field(panel.shared.keys.any.now, one[1]).slice(), .init(panel, struct {
        fn go(p: @TypeOf(panel)) void {
            const at = spot(p) orelse return;
            p.shared.go = .{ .in = one[2], .address = at.address, .size = at.size, .new = one[3] };
        }
    }.go));
}

/// Watches what uses the `size` bytes at `address`, or what the instruction there uses. The inspector shows the results.
pub fn watch(s: *Shared, what: Watching.For, address: usize, size: usize) void {
    s.inspecting = true;
    s.watch_problem.address = address;
    s.watch_problem.text.clear();
    s.watching.start(what, address, size) catch |err| s.watch_problem.text.set(s.a, s.why(err)) catch {};
}

const watch_tip = "";

/// The commands for that, for a panel as `places` has.
pub fn finding(ui: Ui.View, any: bool, panel: anytype, comptime spot: fn (@TypeOf(panel)) ?Spot) void {
    inline for (.{ .{ "Find what writes this", .writes, "whatWrites" }, .{ "Find what reads this", .reads, "whatReads" } }) |one| ui.with(.{ .enabled = any, .tip = .from(watch_tip) }).command(one[0], @field(panel.shared.keys.panel.now, one[2]).slice(), .init(panel, struct {
        fn find(p: @TypeOf(panel)) void {
            const at = spot(p) orelse return;
            p.shared.watch(one[1], at.address, at.size);
            // Go to its bytes, which have their own inspector
            p.shared.go = .{ .in = .hex, .address = at.address, .size = at.size };
        }
    }.find));
}

pub fn list(s: *Shared, one: New) void {
    s.listing.append(s.a, one) catch {};
}

/// Why the last call failed with `err`, valid until the next call.
pub fn why(s: *const Shared, err: anyerror) []const u8 {
    return whyFrom(s.api, err);
}

pub fn whyFrom(api: W.Api, err: anyerror) []const u8 {
    const said = rt.explanation(api.runtime(), err);
    return if (said.len > 0) said else switch (err) {
        error.AsmThere => "it has asm written over it. Use Restore original first",
        error.ChangedSince => "the file has changed since",
        error.NotAsLeft => "it has changed since",
        error.NotANumber => "not a number",
        error.NotASize => "not a number of bytes",
        error.HalfAByte => "a byte is missing a digit",
        error.NoLanguage => "no script plugin is on",
        error.NotPicked => "select a console first",
        error.NotText => "not text",
        error.NotWhole => "enter a full path, like C:\\games\\mine.wrp",
        error.NoGame => "can't save it, as the game's project isn't open",
        error.NotRunning => "it isn't running",
        error.NotHex => "not hex bytes",
        error.OutOfMemory => "out of memory",
        else => @errorName(err),
    };
}

pub const Way = enum { undo, redo };

pub fn take(s: *Shared, way: Way) void {
    const history = s.api.history();
    if (way == .undo) history.undo() else history.redo();
}

/// Changes when the result of `undoing` does.
pub fn undoable(s: *const Shared) u64 {
    const history = s.api.history();
    var h: std.hash.Wyhash = .init(0);
    h.update(history.undoes() orelse "\x00");
    h.update("\x00");
    h.update(history.redoes() orelse "\x00");
    return h.final();
}

/// The next thing to undo or redo, as a command's label, in `a`.
pub fn undoing(s: *const Shared, a: std.mem.Allocator, way: Way) struct { label: []const u8, keys: skry.ConstSlice(Ui.Chord), any: bool } {
    const keys = s.api.settings().of(W.HistorySettings).get();
    const chords = (if (way == .undo) keys.undo else keys.redo).slice();
    const said: skry.ConstSlice(Ui.Chord) = .from(a.dupe(Ui.Chord, chords) catch &.{});
    const what = if (way == .undo) "Undo" else "Redo";
    const history = s.api.history();
    const title = (if (way == .undo) history.undoes() else history.redoes()) orelse return .{ .label = what, .keys = said, .any = false };
    return .{ .label = std.mem.join(a, ": ", &.{ what, title }) catch what, .keys = said, .any = true };
}

/// The axes of the game's world.
pub fn world(s: *const Shared) W.World {
    const scene = s.api.scene();
    const v = scene.view();
    if (v.table == null) return .{};
    defer v.drop();
    return if (scene.components(W.World).read(v, W.game_entity)) |x| x.* else .{};
}

/// Like `0x1234`.
pub fn copyAddress(s: *const Shared, address: usize) void {
    var buf: [18]u8 = undefined;
    s.copy(std.fmt.bufPrint(&buf, "0x{X}", .{address}) catch unreachable);
}

/// If it fails, the clipboard doesn't change.
pub fn copy(s: *const Shared, text: []const u8) void {
    s.api.clipboard().setText(text) catch {};
}
