//! What every panel shares. Tool's thread only.

const std = @import("std");
const skry = @import("wraith_ui").skry;
const lib_view = @import("lib_view");
const plugins_shared = @import("plugins_shared");
const Common = plugins_shared.Common;
const Facts = plugins_shared.Facts;
const Calls = @import("Calls.zig");
const Checks = @import("Checks.zig");
const Debugging = @import("Debugging.zig");
const Declarations = @import("panels/declarations/Declarations.zig");
const Described = @import("Described.zig");
const Keys = @import("Keys.zig");
const Edits = @import("Edits.zig");
const Explore = @import("Explore.zig");
const Loops = @import("Loops.zig");
const Patches = @import("places/Patches.zig");
const Listed = @import("Listed.zig");
const Rendering = @import("Rendering.zig");
const Replacing = @import("Replacing.zig");
const Rewrites = @import("Rewrites.zig");
const Running = @import("Running.zig");
const Starts = @import("Starts.zig");
const Symbols = @import("Symbols.zig");
const Taken = @import("panels/rendering/Taken.zig");
const Tweaks = @import("shared_tweaks");
const Watching = @import("Watching.zig");
const Ui = @import("wraith_ui").Wraith.Ui;
const W = @import("wraith").Wraith;

const Page = plugins_shared.Page;
pub const Details = plugins_shared.Details;

const Shared = @This();

/// A script's id, or a language for a new console. Valid for the frame.
pub const Console = union(enum) { script: []const u8, new: []const u8 };

a: std.mem.Allocator,
api: W.Api,
tool: W.Tool,
common: Common,

details: Details,

keys: Keys,

framed: std.heap.ArenaAllocator,

/// For files and types.
declarations: *Declarations = undefined,

/// Every panel and view, visible or not.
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

/// Why the last watch didn't start, and its address.
watch_problem: struct { address: usize = 0, text: lib_view.Text = .{} } = .{},

editing: lib_view.Text = .{},

picked: W.EntityId = W.game_entity,

/// Details shows tweaks as the player sees them, not for editing.
plays: bool = false,

/// The row key of the tweak at a file's cursor. 0 for none.
at_tweak: u64 = 0,

/// Opens Details at the end of the frame.
opens_details: bool = false,

/// Shown at the end of the frame, like all below.
go: ?Go = null,

/// Picked and shown in Scene.
entity: ?W.EntityId = null,

/// A type to show over memory.
over: ?Over = null,

asset: ?AssetGo = null,

/// Shown where it is now.
raise: ?*Page = null,

/// Shown in its own mode.
visit: ?*Page = null,

edit: ?Edit = null,

/// To continue in the Console.
console: ?Console = null,

new_file: bool = false,

saving: bool = false,

/// Project files that moved.
moves: std.ArrayList(Move) = .empty,

/// To add to the address list.
listing: std.ArrayList(New) = .empty,

/// Something in the game at `address`, or called `name`. The name is valid until the frame ends.
pub const New = struct {
    address: usize = 0,
    name: []const u8 = "",
    kind: W.ValueKind,

    /// In bytes.
    size: usize,

    hex: bool = false,
    big: bool = false,
};

/// Text is valid until the frame ends.
pub const Edit = struct {
    path: []const u8,

    /// Where to go in the file.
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

/// `number` is a `W.Asset.number`.
pub const AssetGo = struct { number: u32, in: enum { browser, use, opened } };

/// Text is valid until the frame ends.
pub const Over = struct {
    source: []const u8,
    name: []const u8,
    at: ?usize = null,

    /// Even if it's open already.
    new: bool = false,
};

pub fn init(a: std.mem.Allocator, api: W.Api, tool: W.Tool, project: *Edits, explore: *Explore) Shared {
    return .{ .a = a, .api = api, .tool = tool, .common = .init(a, api, tool), .details = .init(a, tool), .framed = .init(a), .keys = .init(a, api), .loops = .{ .api = api }, .symbols = .init(a, api), .calls = .{ .api = api }, .patches = .{ .a = a, .api = api }, .listed = .{ .a = a, .api = api }, .checks = .init(a, api.project()), .project = project, .explore = explore, .starts = .init(a, project, api.project()), .running = .init(a, api.scripts()), .tweaks = .init(a, api.tweaks()), .watching = .{ .a = a, .api = api }, .debugging = .init(a, api), .rendering = .init(a, api), .replacing = .{ .a = a, .api = api } };
}

/// All the workbench's `common`s are in one.
pub fn of(common: *Common) *Shared {
    return @alignCast(@fieldParentPtr("common", common));
}

/// `s` must not move after this.
pub fn open(s: *Shared) void {
    s.common.goes = .{ .ctx = s, .func = struct {
        fn go(ctx: *anyopaque, to: Facts.Go) void {
            const x: *Shared = @ptrCast(@alignCast(ctx));
            x.goTo(to);
        }
    }.go };
    s.common.stopped = .{ .ctx = &s.rendering.taken, .func = Taken.numbered };
    const added = s.tool.details();
    added.takes(W.Player);
    added.takes(W.Author);
    s.readKeys();
    s.rendering.open(s);
}

pub fn readKeys(s: *Shared) void {
    s.keys.read(s.api);
    s.common.keys = .{ .copy = s.keys.panel.now.copy, .copy_address = s.keys.panel.now.copyAddress };
}

/// In the last used memory view.
pub fn goTo(s: *Shared, to: Facts.Go) void {
    s.go = switch (to) {
        .code => |at| .{ .in = .disassembly, .address = at },
        .hex => |x| .{ .in = .hex, .address = x.address, .size = x.size },
    };
}

/// Call each frame, before building.
pub fn follow(s: *Shared) void {
    s.common.follow();
    s.debugging.keys = s.keys.debug.now;
    s.checks.follow();
    s.starts.follow();
    s.running.follow();
    s.tweaks.follow();
    s.debugging.follow();
    s.symbols.follow();
    if (s.replacing.follow()) {
        if (s.replacing.takeShown()) |what| s.rendering.unmark(&what);
        s.again();
    }
}

pub fn edits(s: *Shared, path: []const u8) void {
    if (!std.mem.eql(u8, s.editing.get(), path)) s.editing.set(s.a, path) catch {};
}

pub fn deinit(s: *Shared) void {
    s.common.deinit();
    s.details.deinit();
    s.framed.deinit();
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
    s.following.deinit(s.a);
    s.moved();
    s.moves.deinit(s.a);
    s.symbols.deinit();
    s.keys.deinit();
}

/// Follows every visible panel. One can open or close others.
pub fn followPanels(s: *Shared) void {
    var i: usize = 0;
    while (i < s.following.items.len) : (i += 1) {
        const one = s.following.items[i];
        one.follow(one.ctx);
    }
}

/// Rebuilds every panel, as something they all show has changed.
pub fn again(s: *Shared) void {
    for (s.following.items) |one| one.changed(one.ctx);
}

/// Call when `ctx` is gone.
pub fn left(s: *Shared, ctx: *const anyopaque) void {
    for (s.following.items, 0..) |one, i| if (one.ctx == ctx) {
        _ = s.following.orderedRemove(i);
        return;
    }
}

pub fn forget(s: *Shared, page: *const Page) void {
    if (s.raise == page) s.raise = null;
    if (s.visit == page) s.visit = null;
}

/// One of Wraith's own project files, like the address list, which isn't shown as a file.
pub fn isWraiths(path: []const u8) bool {
    return std.ascii.endsWithIgnoreCase(path, ".wraith");
}

/// If out of memory, closes the file.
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

/// Call once every move was handled.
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

/// For panels that show call times.
pub fn keepsTiming(s: *Shared, ui: Ui.View) void {
    ui.with(.{ .tip = .from("Keep timing hooks and heaps while this is closed") }).toggle("Keep timing", s.calls.keep, .init(s, setKeep));
}

fn setKeep(s: *Shared, on: bool) void {
    s.calls.keep = on;
}

/// A place in the game that's selected in a panel.
pub const Spot = struct { address: usize, size: usize = 1 };

/// Commands that show the panel's `spot` in memory views. The panel needs a `shared`.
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

/// Watches what uses the `size` bytes at `address`, or what the instruction there uses. Details shows the results.
pub fn watch(s: *Shared, what: Watching.For, address: usize, size: usize) void {
    s.opens_details = true;
    s.watch_problem.address = address;
    s.watch_problem.text.clear();
    s.watching.start(what, address, size) catch |err| s.watch_problem.text.set(s.a, s.why(err)) catch {};
}

const watch_tip = "";

/// Commands that find what uses the panel's `spot`. The panel needs a `shared`.
pub fn finding(ui: Ui.View, any: bool, panel: anytype, comptime spot: fn (@TypeOf(panel)) ?Spot) void {
    inline for (.{ .{ "Find what writes this", .writes, "whatWrites" }, .{ "Find what reads this", .reads, "whatReads" } }) |one| ui.with(.{ .enabled = any, .tip = .from(watch_tip) }).command(one[0], @field(panel.shared.keys.panel.now, one[2]).slice(), .init(panel, struct {
        fn find(p: @TypeOf(panel)) void {
            const at = spot(p) orelse return;
            p.shared.watch(one[1], at.address, at.size);
            // Go to its bytes, which have their own details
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
    return switch (err) {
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
        else => Common.whyFrom(api, err),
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

pub fn world(s: *const Shared) W.World {
    return s.common.world();
}

pub fn copyAddress(s: *const Shared, address: usize) void {
    var buf: [18]u8 = undefined;
    s.copy(std.fmt.bufPrint(&buf, "0x{X}", .{address}) catch unreachable);
}

/// If it fails, the clipboard doesn't change.
pub fn copy(s: *const Shared, text: []const u8) void {
    s.common.copy(text);
}
