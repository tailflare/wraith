//! A plugin's memory, code, hooks, names and claims in the game. Unloading undoes them all.

const std = @import("std");
const os = @import("lib_os");
const usage = @import("lib_usage");
const Fibers = @import("host_fibers").Fibers;
const mem = @import("host_mem");
const hook = @import("host_hook");
const wraith = @import("wraith");
const skry_rt = @import("skry_rt");
const rt = @import("skry_rt_zig");
const Answers = @import("Answers.zig");
const Originals = @import("Originals.zig");
const Tasks = @import("../Tasks.zig");
const Memory = @import("Memory.zig").Memory;
const Calls = @import("Calls.zig");
const Reservation = @import("Reservation.zig");
const Code = @import("Code.zig").Code;
const Hooks = @import("Hooks.zig").Hooks;
const Addresses = @import("Addresses.zig").Addresses;
const Claims = @import("Claims.zig").Claims;
pub const Names = @import("Names.zig");
pub const Player = @import("../player/Player.zig");
const ProjectApi = @import("../player/ProjectApi.zig").Api;
const ListApi = @import("../player/ListApi.zig").Api;
const TargetsApi = @import("../player/TargetsApi.zig").Api;
const SyntaxApi = @import("../player/Syntax.zig").Api;
const Log = @import("shared_log");
const Api = @import("shared_units");
const W = wraith.Wraith;

const Game = @This();

/// `fn(cpu: *Cpu) void`, as the API hands it over.
pub const MidCallback = @typeInfo(@TypeOf(W.Hooks.mid)).@"fn".param_types[2].?;

/// A hook's detour, which the host sees as `fn() void`.
pub const Detour = @typeInfo(@typeInfo(@FieldType(W.Hooks.Table, "add")).pointer.child).@"fn".param_types[3].?;

a: std.mem.Allocator,

/// Its plugin, by its id.
owner: Names.Owner,

/// The plugin its code belongs to, if that's another id, as a script's of the project is.
plugin: []const u8 = "",

log: *Log,

/// Makes its promises and explains its errors.
runtime: rt.Runtime,

tasks: *Tasks,

/// Everyone's in the game.
names: *Names,

/// Their project and list, for this game.
player: *Player,

/// What `plugin.skry` is read with.
api: *const Api,

/// Null in tests of only the game.
calls: ?*Calls = null,

/// Guards the fields below.
lock: os.sync.Mutex = .{},

/// Oldest first.
changes: std.DoublyLinkedList = .{},

/// Changes undone while closing, kept until none of the plugin's code runs, as it can still drop them.
undone: std.DoublyLinkedList = .{},

closing: bool = false,

/// Memory it has, by where it starts.
held: std.hash_map.Auto(usize, Held) = .empty,

reservations: std.DoublyLinkedList = .{},

/// Reserved space.
rooms: u32 = 0,

/// In `everyone`, from `enter` to `deinit`.
node: std.DoublyLinkedList.Node = .{},

/// Its code's library, while it's loaded. Under `everyone`'s lock.
image: ?mem.Search.Span = null,

/// Set once a call's never left one of its hooks, so its code and this have to stay. Read once closed.
stuck: bool = false,

pub fn memory(g: *Game) W.Memory {
    return .from(@as(*Memory, @ptrCast(g)));
}

pub fn code(g: *Game) W.Code {
    return .from(@as(*Code, @ptrCast(g)));
}

pub fn hooks(g: *Game) W.Hooks {
    return .from(@as(*Hooks, @ptrCast(g)));
}

pub fn addresses(g: *Game) W.Addresses {
    return .from(@as(*Addresses, @ptrCast(g)));
}

pub fn claims(g: *Game) W.Claims {
    return .from(@as(*Claims, @ptrCast(g)));
}

pub fn project(g: *Game) W.Project {
    return .from(@as(*ProjectApi, @ptrCast(g)));
}

pub fn syntax(g: *Game) W.Syntax {
    return .from(@as(*SyntaxApi, @ptrCast(g)));
}

pub fn targets(g: *Game) W.Targets {
    return .from(@as(*TargetsApi, @ptrCast(g)));
}

pub fn addressList(g: *Game) W.AddressList {
    return .from(@as(*ListApi, @ptrCast(g)));
}

/// Finds what its generated code has `At` a location. Any thread.
pub fn locate(context: ?*anyopaque, name: [*:0]const u8, where: *const W.At, slot: *usize) callconv(.c) usize {
    const g: *Game = @ptrCast(@alignCast(context.?));
    return g.find(std.mem.span(name), where.location.slice(), slot);
}

/// The address of `name`, whose location is `text`. 0 if not found, logged once. Kept in `slot`, if there is one.
pub fn find(g: *Game, name: []const u8, text: []const u8, slot: ?*usize) usize {
    var why: Names.Problem = .init(g.a);
    defer why.deinit();
    const found = g.names.locate(&g.owner, name, text, slot, &why);
    if (found.lost) g.log.print(.warn, g.owner.id, "can't find {s}: {s}", .{ name, why.message() });
    return found.at;
}

/// Every plugin's, as there's only one game.
var everyone: struct {
    lock: os.sync.Mutex = .{},
    list: std.DoublyLinkedList = .{},
} = .{};

/// Call once it's in its final place, so its changes can be reported.
pub fn enter(g: *Game) void {
    everyone.lock.lock();
    defer everyone.lock.unlock();
    everyone.list.append(&g.node);
}

/// Its code is in the library at `address`, or null before that's unloaded.
pub fn setImage(g: *Game, address: ?usize) void {
    const image = if (address) |at| imageOf(at) else null;
    everyone.lock.lock();
    defer everyone.lock.unlock();
    g.image = image;
}

fn imageOf(address: usize) ?mem.Search.Span {
    const base = os.module.containingBase(address) orelse return null;
    return .{ .start = base, .len = os.module.imageSize(base) catch return null };
}

/// Wraith's library and every plugin's, allocated with `a`.
pub fn images(a: std.mem.Allocator) error{OutOfMemory}![]mem.Search.Span {
    var out: std.ArrayList(mem.Search.Span) = .empty;
    errdefer out.deinit(a);
    if (imageOf(@intFromPtr(&images))) |i| try out.append(a, i);
    everyone.lock.lock();
    defer everyone.lock.unlock();
    var node = everyone.list.first;
    while (node) |n| : (node = n.next) if (@as(*Game, @fieldParentPtr("node", n)).image) |i| try out.append(a, i);
    return out.toOwnedSlice(a);
}

/// Removes its hooks and patches, newest first, and refuses more. Waits for running calls. May block.
pub fn close(g: *Game) void {
    while (true) {
        const c = next: {
            g.lock.lock();
            defer g.lock.unlock();
            g.closing = true;
            const c: *Change = .of(g.changes.pop() orelse return);
            c.tracked = false;
            g.undone.append(&c.node);
            break :next c;
        };
        if (!c.undo()) g.stay(null);
    }
}

/// Frees the rest, once nothing of the plugin's runs. Not if it's `stuck`.
pub fn deinit(g: *Game) void {
    {
        everyone.lock.lock();
        defer everyone.lock.unlock();
        everyone.list.remove(&g.node);
    }
    g.names.removeOwner(&g.owner);
    while (g.undone.popFirst()) |n| g.a.destroy(Change.of(n));
    var it = g.held.valueIterator();
    while (it.next()) |h| h.free();
    g.held.deinit(g.a);
    while (g.reservations.popFirst()) |n| Reservation.of(n).free();
}

/// Whose a hook or patch is.
pub fn by(g: *Game) hook.Hook.By {
    return .{ .owner = @ptrCast(g), .name = g.owner.id, .plugin = g.plugin };
}

/// A hook or patch, as its `Wraith.Hook` or `Wraith.Patch`.
pub const Change = struct {
    game: *Game,
    what: hook.Patch.Replacement,

    /// Patches made with it, in `game.a`, undone with it.
    also: []hook.Patch.Replacement = &.{},

    /// What a mid hook calls.
    callback: MidCallback = .none,

    /// What a hook calls.
    detour: Detour = .none,

    node: std.DoublyLinkedList.Node = .{},

    /// In `changes`, under the lock.
    tracked: bool = true,

    fn of(n: *std.DoublyLinkedList.Node) *Change {
        return @fieldParentPtr("node", n);
    }

    pub fn setEnabled(c: *Change, on: bool) void {
        c.game.lock.lock();
        defer c.game.lock.unlock();
        if (c.tracked) c.what.hook.setEnabled(on);
    }

    pub fn original(c: *Change) wraith.skry.Opt(usize) {
        return .from(switch (c.what) {
            .patch => null,
            .hook => |h| h.target.bottom,
        });
    }

    pub fn drop(c: *Change) void {
        const g = c.game;
        {
            g.lock.lock();
            defer g.lock.unlock();
            // It's being closed
            if (!c.tracked) return;
            g.changes.remove(&c.node);
        }
        g.tasks.fibers.runBlocking(c, struct {
            fn run(x: *Change) void {
                x.end();
            }
        }.run);
    }

    /// Undoes and frees it, off the list.
    fn end(c: *Change) void {
        if (c.undo()) c.game.a.destroy(c) else c.game.stay(c);
    }

    /// False if a call's never left it. Then it's left there doing nothing.
    fn undo(c: *Change) bool {
        // Newest first
        var done = true;
        var i = c.also.len;
        while (i > 0) {
            i -= 1;
            done = c.also[i].destroy() and done;
        }
        if (!c.what.destroy() or !done) return false;
        c.game.a.free(c.also);
        c.callback.drop();
        c.detour.drop();
        return true;
    }
};

/// A call's still in a hook, with `c` if it's on no list.
fn stay(g: *Game, c: ?*Change) void {
    g.lock.lock();
    defer g.lock.unlock();
    g.stuck = true;
    if (c) |x| g.undone.append(&x.node);
}

/// Allocated first, so the change can always be tracked.
pub fn newChange(g: *Game) error{OutOfMemory}!*Change {
    return g.a.create(Change);
}

/// Tracks `c`, from `newChange`. Undoes it again if closing.
pub fn track(g: *Game, c: *Change) error{Closing}!void {
    c.tracked = true;
    c.node = .{};
    {
        g.lock.lock();
        defer g.lock.unlock();
        if (!g.closing) return g.changes.append(&c.node);
    }
    c.tracked = false;
    c.end();
    return error.Closing;
}

/// Memory we allocated.
pub const Held = union(enum) {
    pages: struct { bytes: os.memory.PageSlice, claimed: *mem.claims.Claim },
    data: mem.Placement,

    /// `size` bytes of 0 for `plugin`, near `near` if there's room. 0 is anywhere.
    pub fn make(plugin: []const u8, size: usize, near: usize) !Held {
        if (near != 0) {
            const p = try mem.Placement.place(.{ .target = near, .data = size, .owner = plugin });
            // A cave had padding in it
            @memset(p.data, 0);
            return .{ .data = p };
        }
        return claimed(plugin, try os.memory.allocAny(size));
    }

    /// The same, at `address`.
    pub fn makeAt(plugin: []const u8, size: usize, address: usize) !Held {
        return claimed(plugin, try os.memory.allocAt(address, size) orelse return error.InUse);
    }

    fn claimed(plugin: []const u8, bytes: os.memory.PageSlice) !Held {
        errdefer os.memory.free(bytes);
        return .{ .pages = .{ .bytes = bytes, .claimed = try mem.claims.add(.memory, @intFromPtr(bytes.ptr), bytes.len, .of(plugin)) } };
    }

    pub fn free(h: Held) void {
        switch (h) {
            .pages => |p| {
                mem.claims.drop(p.claimed);
                os.memory.free(p.bytes);
            },
            .data => |p| {
                var x = p;
                x.free();
            },
        }
    }

    pub fn slice(h: Held) []const u8 {
        return switch (h) {
            .pages => |p| p.bytes,
            .data => |d| d.data,
        };
    }

    pub fn start(h: Held) usize {
        return @intFromPtr(h.slice().ptr);
    }
};

/// Tracks `h` until it's freed. On an error the caller still owns it.
pub fn hold(g: *Game, h: Held) error{OutOfMemory}!void {
    g.lock.lock();
    defer g.lock.unlock();
    try g.held.ensureUnusedCapacity(g.a, g.rooms + 1);
    g.held.putAssumeCapacity(h.start(), h);
}

/// Keeps room for `n` more, so `holdIn` can't fail.
pub fn room(g: *Game, n: u32) error{OutOfMemory}!void {
    g.lock.lock();
    defer g.lock.unlock();
    try g.held.ensureUnusedCapacity(g.a, g.rooms + n);
    g.rooms += n;
}

/// Releases space reserved for `n`.
pub fn unroom(g: *Game, n: u32) void {
    g.lock.lock();
    defer g.lock.unlock();
    g.rooms -= n;
}

/// Like `hold`, but uses reserved space.
pub fn holdIn(g: *Game, h: Held) void {
    g.lock.lock();
    defer g.lock.unlock();
    g.rooms -= 1;
    g.held.putAssumeCapacity(h.start(), h);
}

/// What starts at `address`, the caller's to free.
pub fn letGo(g: *Game, address: usize) ?Held {
    g.lock.lock();
    defer g.lock.unlock();
    return if (g.held.fetchRemove(address)) |kv| kv.value else null;
}

/// Text like `, by example.other` for whose the code at `address` is, or empty.
pub fn holder(address: usize) []const u8 {
    const a = Answers.fresh() catch return "";
    for (mem.claims.found(a, address, mem.insn.max_len) catch return "") |c| {
        if (c.owner.len > 0) return std.fmt.allocPrint(a, ", by {s}", .{c.owner}) catch "";
    }
    return "";
}

/// Text like `, by example.other` for whose claim keeps `g` out, or empty.
pub fn blocker(g: *Game, kind: mem.claims.Kind, address: usize, size: usize) []const u8 {
    const a = Answers.fresh() catch return "";
    const c = (mem.claims.blocker(a, kind, address, size, g.by().who()) catch null) orelse return "";
    return if (c.owner.len == 0) "" else std.fmt.allocPrint(a, ", by {s}", .{c.owner}) catch "";
}

/// Runs detours as tasks of their plugins'. `fibers` outlives it.
pub fn runner(fibers: *Fibers) hook.Runner {
    return .{ .ctx = fibers, .run = runDetour };
}

fn runDetour(ctx: *anyopaque, owner: ?*const hook.Hook.Owner, arg: *anyopaque, call: *const fn (*anyopaque) void) void {
    const fibers: *Fibers = @ptrCast(@alignCast(ctx));
    const C = struct {
        arg: *anyopaque,
        call: *const fn (*anyopaque) void,

        fn run(c: @This()) void {
            c.call(c.arg);
        }
    };
    const c: C = .{ .arg = arg, .call = call };
    const o = owner orelse return fibers.runHere(c, C.run);
    const g: *Game = @ptrCast(@alignCast(@constCast(o)));
    g.tasks.runDetour(c, C.run);
}

/// A plugin's game, with nothing but it.
pub const Harness = struct {
    fibers: Fibers,
    runtime: rt.Runtime,
    tasks: Tasks,
    originals: Originals,
    runner: hook.Runner,
    log: Log,
    names: Names,
    player: Player,
    api: Api,
    game: Game,

    pub fn init(h: *Harness) !void {
        const a = std.testing.allocator;
        h.runtime = .from(try skry_rt.Runtime.create(a));
        try h.fibers.init(a, .{ .workers = 2, .stack = 1 << 20 });
        h.tasks = .{ .a = a, .fibers = &h.fibers, .runtime = h.runtime, .on_fibers = true, .time = try usage.timing.find("example.game", .task, "") };
        h.log = .init(a);
        try h.names.init(a);
        h.names.wakeOn(&h.fibers);
        h.player.init(a, &h.fibers, &h.log, &h.names);
        h.api = try .init(a);
        h.game = .{ .a = a, .owner = .{ .id = "example.game" }, .log = &h.log, .runtime = h.runtime, .tasks = &h.tasks, .names = &h.names, .player = &h.player, .api = &h.api };
        h.game.enter();
        try mem.probe.init();
        h.originals.take(&h.fibers, &.{});
        h.runner = runner(&h.fibers);
        hook.setRunner(&h.runner);
    }

    /// What `r`, an error union, gave, saying why if it failed.
    pub fn get(h: *Harness, r: anytype) !@typeInfo(@TypeOf(r)).error_union.payload {
        return r catch |err| {
            std.debug.print("{t}: {s}\n", .{ err, rt.explanation(h.runtime, err) });
            return err;
        };
    }

    /// As `get`, for an error code.
    pub fn check(h: *Harness, e: anytype) !void {
        return e catch |err| {
            std.debug.print("{t}: {s}\n", .{ err, rt.explanation(h.runtime, err) });
            return err;
        };
    }

    pub fn deinit(h: *Harness) void {
        h.tasks.cancel();
        h.game.close();
        h.tasks.wait();
        h.game.deinit();
        h.api.deinit();
        h.player.deinit();
        h.names.deinit();
        h.log.deinit();
        std.testing.expect(hook.deinit()) catch @panic("a hook's left");
        hook.setRunner(null);
        h.originals.release();
        mem.probe.deinit();
        h.fibers.deinit();
        skry_rt.letGo();
        Answers.letGo();
        h.runtime.drop();
    }
};

test {
    _ = Answers;
    _ = Originals;
    _ = @import("Unpacking.zig");
    _ = @import("Memory.zig");
    _ = @import("Code.zig");
    _ = @import("Hooks.zig");
    _ = @import("Addresses.zig");
    _ = @import("Claims.zig");
    _ = Names;
    _ = @import("Managed.zig");
    _ = @import("PluginManaged.zig");
    _ = @import("SigCache.zig");
    _ = @import("Searches.zig");
    _ = @import("Watches.zig");
    _ = @import("Debugger.zig");
    _ = Player;
}
