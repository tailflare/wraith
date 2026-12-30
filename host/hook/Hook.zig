//! A hook on code or a function pointer. The newest on a target runs first.

const Hook = @This();

const std = @import("std");
const asm_ = @import("host_asm");
const os = @import("lib_os");
const mem = @import("host_mem");
const usage = @import("lib_usage");
const gate_ = @import("gate.zig");
const registry = @import("registry.zig");
const Target = @import("Target.zig");
const contexts = @import("context.zig");

/// A detour that takes a value first, and how the call it's on is shaped.
pub const Context = contexts.Context;

pub const Shape = contexts.Shape;
pub const Value = contexts.Value;
const Atomic = os.atomic.Value;

/// Never followed, only handed to what runs detours.
pub const Owner = opaque {};

pub const Kind = enum {
    /// A detour of the function's type.
    function,

    /// A detour swapped into a function pointer.
    slot,

    /// A callback anywhere in code, with the registers.
    mid,

    /// Runs its own code, which jumps back.
    inject,
};

/// What its stub finds it by.
gate: gate_.Gate,

id: u64,
kind: Kind,
target: *Target,

/// Where calls come in: its stub, or an inject's code.
place: mem.Placement,

/// A function's.
detour: usize = 0,

/// What a function's detour takes first.
context: ?Context = null,

/// A mid hook's.
mid: Mid = undefined,

/// A mid hook that replaces code, so it carries on past it.
replaces: bool = false,

/// What `next` is for an inject, which has no stub to hold it.
inject_next: Atomic(usize) = .init(0),

/// Set as it's destroyed. Calls that haven't started go straight on.
closing: Atomic(bool) = .init(false),

/// Destroyed, but others' code still goes through its stub, which passes calls on. `by.name` is its copy then.
stays: bool = false,

/// While set, calls skip it, but it stays in the chain.
disabled: Atomic(bool) = .init(false),

/// Runs on the game's stack, not as a task.
direct: bool = false,

by: By = .{},

/// Calls into its detour or callback, what that calls included, while they're timed.
time: usage.timing.Tally = .{},

/// The same by what each call was in. Null for an inject, or out of memory.
record: ?*usage.timing.Record = null,

/// What its address is in, which it keeps loaded, as it would be gone under it.
library: ?os.Library = null,

/// Who owns a hook or patch, for who's where and what runs its detour. It outlives them.
pub const By = struct {
    /// Null is the host.
    owner: ?*const Owner = null,

    name: []const u8 = "",

    /// Whose memory it's in, `name` if empty.
    plugin: []const u8 = "",

    pub fn who(by: By) mem.claims.Who {
        return .{ .id = by.name, .plugin = if (by.plugin.len > 0) by.plugin else by.name };
    }
};

/// Gets the registers, with the ip at the target. Moving it jumps there.
pub const Mid = struct {
    ctx: *anyopaque,
    call: *const fn (ctx: *anyopaque, cpu: *asm_.Cpu) void,
};

pub const Options = struct {
    /// Runs on the game's own stack rather than as a task.
    direct: bool = false,

    /// Set to the function the detour calls to continue, before its first call. Valid until it's destroyed.
    original: ?*usize = null,

    /// A detour that takes a value first, then the function's arguments.
    context: ?Context = null,

    /// Off makes it pass calls through until it's enabled.
    enabled: bool = true,

    by: By = .{},
};

/// Hooks the function at `target` with `detour`, of the same type.
pub fn createFn(target: usize, detour: usize, options: Options) !*Hook {
    return registry.add(.{ .kind = .function, .address = target, .detour = detour, .options = options });
}

/// Hooks the function pointer at `slot`, like a vtable entry. Direct calls aren't caught.
pub fn createSlot(slot: usize, detour: usize, options: Options) !*Hook {
    return registry.add(.{ .kind = .slot, .address = slot, .detour = detour, .options = options });
}

/// Calls `callback` at `target`. With `replace`, skips that many bytes of whole instructions instead of running them.
pub fn createMid(target: usize, callback: Mid, replace: u8, options: Options) !*Hook {
    return registry.add(.{ .kind = .mid, .address = target, .mid = callback, .replace = replace, .options = options });
}

/// Where injected code goes, and its jump targets.
pub const InjectSite = struct {
    /// Where the code starts.
    code: usize,

    /// Runs the original instructions, then continues.
    original: ?usize,

    /// Just after the targeted instructions, running any others the patch covered first.
    resume_at: usize,

    /// Only a trial build for sizing. It's built again for real.
    trial: bool = false,
};

/// Writes the code for `site` into `out` and returns how many bytes.
pub const InjectBuild = struct {
    context: ?*anyopaque = null,
    build: *const fn (context: ?*anyopaque, site: InjectSite, out: []u8) anyerror!usize,
};

pub const InjectOptions = struct {
    /// Bytes the code replaces, ending between instructions. 0 puts the code before the instruction.
    replace: u8 = 0,

    /// Data the code reads, which it has to be placed near.
    reach: []const usize = &.{},

    /// Where the code goes, from `Placement.placeGroup`, sized by `injectRoom`. Owned by the hook, even on failure.
    place: ?mem.Placement = null,
};

/// Room an inject's code takes, for placing it ahead.
pub fn injectRoom(target: usize, code: InjectBuild, options: InjectOptions) usize {
    return registry.injectRoom(target, code, options.replace, options.reach);
}

/// Jumps from the target to code of its own. Calls aren't counted, so `destroy` waits for threads to leave it.
pub fn createInject(target: usize, code: InjectBuild, options: InjectOptions, by: By) !*Hook {
    return registry.add(.{ .kind = .inject, .address = target, .code = code, .replace = options.replace, .reach = options.reach, .place = options.place, .options = .{ .by = by } });
}

/// Removes it, waits for its calls, then frees it. False if some never finished, and then it's leaked.
/// If someone else hooked its stub, that stays so theirs still runs.
pub fn destroy(h: *Hook) bool {
    return registry.remove(h);
}

/// The hook before this one, or the real code.
pub fn next(h: *Hook) *Atomic(usize) {
    return if (h.kind == .inject) &h.inject_next else gate_.nextIn(h.place.code);
}

/// The hooked code or slot.
pub fn address(h: *const Hook) usize {
    return h.gate.address;
}

/// Off passes calls through, keeping its place in the chain. Not for injects.
pub fn setEnabled(h: *Hook, on: bool) void {
    h.disabled.store(!on, .release);
}

/// Whether calls go straight on.
pub fn passes(h: *const Hook) bool {
    // seq_cst pairs with `destroy`'s store-then-wait: a call is either counted or sees it
    return h.closing.load(.seq_cst) or h.disabled.load(.acquire);
}

/// Starts timing a call, if they're timed.
pub fn begin(h: *Hook) ?usage.timing.Span {
    return if (usage.timing.callsTimed()) usage.timing.begin(h.record) else null;
}

/// Counts it.
pub fn end(h: *Hook, span: ?usage.timing.Span) void {
    if (span) |s| h.time.add(s.end());
}

/// How many calls are running in it.
pub fn active(h: *const Hook) u32 {
    return h.gate.active.load(.seq_cst);
}

/// Where calls jump to.
pub fn entry(h: *const Hook) usize {
    return @intFromPtr(h.place.code.ptr);
}

pub fn range(h: *const Hook) os.freeze.CodeRange {
    return .{ .start = h.entry(), .len = h.place.code.len };
}

/// Waits up to `ms` for running calls to finish.
pub fn waitForCalls(h: *const Hook, ms: u32) bool {
    var waited: u32 = 0;
    while (h.active() != 0) : (waited += 1) {
        if (waited >= ms) return false;
        os.thread.sleepMs(1);
    }
    return true;
}
