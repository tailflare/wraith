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

/// A value passed to a detour first, and the calling convention used.
pub const Context = contexts.Context;

pub const Shape = contexts.Shape;
pub const Value = contexts.Value;
const Atomic = os.atomic.Value;

/// Never dereferenced, only passed to what runs detours.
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

/// The stub finds the hook through this.
gate: gate_.Gate,

id: u64,
kind: Kind,
target: *Target,

/// Where calls come in: the hook's stub, or an inject's code.
place: mem.Placement,

detour: usize = 0,

context: ?Context = null,

mid: Mid = undefined,

/// A mid hook that replaces code, so it continues after that.
replaces: bool = false,

/// `next` for an inject, which has no stub to store it in.
inject_next: Atomic(usize) = .init(0),

/// Set while it's being destroyed. Calls that haven't started skip it.
closing: Atomic(bool) = .init(false),

/// Destroyed, but others' code still goes through its stub, which passes calls on. `by.name` is then its own copy.
stays: bool = false,

disabled: Atomic(bool) = .init(false),

/// Runs on the game's stack, not as a task.
direct: bool = false,

by: By = .{},

/// Time in its detour or callback, including what that calls, while timing is on.
time: usage.timing.Tally = .{},

/// The same, split by what each call was in. Null for an inject, or if out of memory.
record: ?*usage.timing.Record = null,

/// The DLL the address is in, which the hook keeps loaded.
library: ?os.Library = null,

/// Who owns a hook or patch, for listing and running detours. Must outlive them.
pub const By = struct {
    /// Null for the host.
    owner: ?*const Owner = null,

    name: []const u8 = "",

    /// The plugin its memory belongs to, `name` if empty.
    plugin: []const u8 = "",

    pub fn who(by: By) mem.claims.Who {
        return .{ .id = by.name, .plugin = if (by.plugin.len > 0) by.plugin else by.name };
    }
};

/// Gets the registers, with the ip at the target. Changing the ip jumps there.
pub const Mid = struct {
    ctx: *anyopaque,
    call: *const fn (ctx: *anyopaque, cpu: *asm_.Cpu) void,
};

pub const Options = struct {
    /// Runs on the game's own stack rather than as a task.
    direct: bool = false,

    /// Set to the function the detour calls to continue, before its first call. Valid until the hook is destroyed.
    original: ?*usize = null,

    /// Makes the detour take a value first, then the function's arguments.
    context: ?Context = null,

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
    code: usize,

    /// Runs the original instructions, then continues.
    original: ?usize,

    /// Just after the targeted instructions. Runs any others the patch covered first.
    resume_at: usize,

    /// A trial build to find the size. It's built again for real.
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

    /// Data the code reads, so the code has to be placed near it.
    reach: []const usize = &.{},

    /// From `Placement.placeGroup`, sized by `injectRoom`. The hook owns it, even on failure.
    place: ?mem.Placement = null,
};

/// For placing an inject's code in advance.
pub fn injectRoom(target: usize, code: InjectBuild, options: InjectOptions) usize {
    return registry.injectRoom(target, code, options.replace, options.reach);
}

/// Jumps from the target to code of its own. Calls aren't counted, so `destroy` waits for threads to leave it.
pub fn createInject(target: usize, code: InjectBuild, options: InjectOptions, by: By) !*Hook {
    return registry.add(.{ .kind = .inject, .address = target, .code = code, .replace = options.replace, .reach = options.reach, .place = options.place, .options = .{ .by = by } });
}

/// Waits for its calls, then frees it. False if some never finished, and then it leaks.
/// If someone else hooked its stub, the stub stays so their hook still runs.
pub fn destroy(h: *Hook) bool {
    return registry.remove(h);
}

/// The hook before this one, or the real code.
pub fn next(h: *Hook) *Atomic(usize) {
    return if (h.kind == .inject) &h.inject_next else gate_.nextIn(h.place.code);
}

pub fn address(h: *const Hook) usize {
    return h.gate.address;
}

/// When off, calls pass through but it stays in the chain. Not for injects.
pub fn setEnabled(h: *Hook, on: bool) void {
    h.disabled.store(!on, .release);
}

pub fn passes(h: *const Hook) bool {
    // seq_cst pairs with the store then wait in `destroy`, so a call is either counted or sees `closing`
    return h.closing.load(.seq_cst) or h.disabled.load(.acquire);
}

pub fn begin(h: *Hook) ?usage.timing.Span {
    return if (usage.timing.callsTimed()) usage.timing.begin(h.record) else null;
}

pub fn end(h: *Hook, span: ?usage.timing.Span) void {
    if (span) |s| h.time.add(s.end());
}

pub fn active(h: *const Hook) u32 {
    return h.gate.active.load(.seq_cst);
}

pub fn entry(h: *const Hook) usize {
    return @intFromPtr(h.place.code.ptr);
}

pub fn range(h: *const Hook) os.freeze.CodeRange {
    return .{ .start = h.entry(), .len = h.place.code.len };
}

pub fn waitForCalls(h: *const Hook, ms: u32) bool {
    var waited: u32 = 0;
    while (h.active() != 0) : (waited += 1) {
        if (waited >= ms) return false;
        os.thread.sleepMs(1);
    }
    return true;
}
