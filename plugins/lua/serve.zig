//! Native calls into Lua, each on a pooled Lua thread. Async functions run later in their own task.

const std = @import("std");
const script = @import("shared_script");
const c = @import("lua");
const values = @import("values.zig");
const Engine = @import("Engine.zig");

const Core = values.Core;
const Call = values.Call;
const Fail = script.Fail;
const State = *c.lua_State;
const Pending = values.S.Serve.Pending;

/// The function to call, at `at` in the thread, with `selves` before its arguments.
pub const Callee = struct { at: c_int, selves: c_int };

pub fn closed(core: *Core) bool {
    return Engine.of(core).stopping.load(.acquire);
}

pub fn serveOn(core: *Core) State {
    return Engine.of(core).takeThread();
}

pub fn serveOff(core: *Core, T: State) void {
    Engine.of(core).giveThread(T);
}

/// The function `held`, or its `method` and it as `self`. Null if it has none.
pub fn callee(cx: *Call, held: c_int, method: ?[]const u8) Fail!?Callee {
    const T = cx.on;
    c.lua_pushcclosure(T, values.traced, 0);
    const at = c.lua_gettop(T) + 1;
    _ = c.lua_rawgeti(T, c.LUA_REGISTRYINDEX, held);
    const name = method orelse return .{ .at = at, .selves = 0 };
    values.field(T, at, (try cx.scratch.dupeSentinel(u8, name, 0)).ptr);
    if (c.lua_type(T, -1) != c.LUA_TFUNCTION) return null;
    c.lua_rotate(T, at, 1);
    return .{ .at = at, .selves = 1 };
}

/// The thread is emptied when it's returned.
pub fn dropCallee(_: State, _: Callee) void {}

/// Calls it with the arguments after it on the thread. Returns where its results are, or its error.
pub fn invoke(cx: *Call, f: Callee, args: []const c_int) Fail!script.Invoked(c_int) {
    const T = cx.on;
    if (c.lua_pcallk(T, @as(c_int, @intCast(args.len)) + f.selves, 1, f.at - 1, 0, null) == c.LUA_OK) return .{ .ok = c.lua_gettop(T) };
    const full = values.topText(T);
    const message = if (std.mem.indexOf(u8, full, "\nstack traceback:")) |end| full[0..end] else full;
    return .{ .thrown = .{ .message = script.withoutPosition(message), .full = full } };
}

pub fn returned(T: State, at: c_int) c_int {
    c.lua_pushvalue(T, at);
    return c.lua_gettop(T);
}

pub fn dropResult(_: State, _: c_int) void {}

pub fn serveAsync(cx: *Call, f: Callee, args: []const c_int, pending: Pending) void {
    const core = cx.core;
    const job = core.gpa.create(Job) catch return pending.fail();
    job.* = .{ .T = cx.on, .callee = f, .args = @intCast(args.len), .pending = pending };
    // If it can't, it's dropped, which fails it
    _ = pending.life.tasks.spawn(.owned(job, Job.run, Job.drop));
}

const Job = struct {
    T: State,
    callee: Callee,
    args: usize,
    pending: Pending,
    ran: bool = false,

    fn run(j: *Job) void {
        j.ran = true;
        const core = j.pending.core;
        const e = Engine.of(core);
        e.enter();
        defer e.leave();
        defer e.giveThread(j.T);
        if (closed(core) or j.pending.life.is_over) return j.pending.fail();
        var cx = core.begin(j.T) catch return j.pending.fail();
        defer core.end(&cx);
        cx.life = j.pending.life;
        // They're on the thread already
        const none: []const c_int = @as([*]const c_int, undefined)[0..j.args];
        const outcome = invoke(&cx, j.callee, none) catch return j.pending.fail();
        values.S.Serve.settle(&cx, j.pending, outcome);
    }

    fn drop(j: *Job) void {
        // Its thread isn't reused, as the plugin's unloading
        if (!j.ran) j.pending.fail();
        j.pending.core.gpa.destroy(j);
    }
};
