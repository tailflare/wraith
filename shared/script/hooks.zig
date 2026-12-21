//! Hooks for script languages: `hook(target, handler, options)` and `hookAt(address, target, handler, options)`.
//! Handlers get the function's arguments. A parameter named `hook` gets the hook, and `context` gets `options.context`.
//! A hook has `original`, `disable`, `enable` and `remove`.

const std = @import("std");
const atomic = @import("lib_atomic");
const lang = @import("skry_lang");
const dyn = @import("skry_dyn");
const script = @import("root.zig");
const serving = @import("serve.zig");

const Unit = lang.Unit;
const DeclId = Unit.DeclId;
const W = script.W;
const Skry = script.Skry;
const Fail = script.Fail;

/// A hook's detour, which takes the hook first.
const Detour = @typeInfo(@typeInfo(@FieldType(W.Hooks.Table, "add")).pointer.child).@"fn".param_types[3].?;

/// Any function, as hooks see it.
const AnyFn = fn () callconv(.c) void;

pub fn Hooks(comptime S: type, comptime L: type) type {
    return struct {
        const Call = S.Call;
        const Core = S.Core;

        /// What a handler's parameter gets: the next argument, the hook, or the context.
        const Use = enum { arg, hook, context };

        /// What `wraith.hooks()` has beyond the API's.
        pub const Extra = enum { hook, hookAt };

        pub fn extra(trait: []const u8, name: []const u8) ?Extra {
            if (!std.mem.eql(u8, trait, "Wraith.Hooks")) return null;
            return std.meta.stringToEnum(Extra, name);
        }

        /// A script's hook. Lasts as long as the script, since it can still refer to it, but its resources go with `life`.
        pub const Hooked = struct {
            core: *Core,
            life: *script.Life,
            name: []const u8,
            signature: Unit.Signature,
            handler: L.Held,
            context: ?L.Held = null,

            /// The script's object for it, for a `hook` parameter.
            object: ?L.Held = null,
            uses: []const Use,
            plan: *const dyn.Plan,
            closure: *dyn.Closure = undefined,

            /// Its detour's, which calls `closure`.
            calls: Detour.Table = undefined,

            /// Its hook and original. None for a `.wrs`'s own function.
            made: W.Detour(AnyFn) = .{ .hook = .none, .original = undefined },

            /// It's a function of a `.wrs`'s own, which its next start has again.
            in_script: bool = false,
            enabled: atomic.Value(bool) = .init(false),
            removed: bool = false,
            answers: serving.Answers,

            /// Handlers of it running, under the lock.
            inside: u32 = 0,
            next: ?*Hooked,
            prev: ?*Hooked = null,
        };

        /// `hook(target, handler, options)`, or `hookAt(address, ...)` if `at`, on `self`. Under the lock.
        pub fn add(cx: *Call, self: ?*const script.Object, target: L.Value, at: ?L.Value, handler: L.Value, options: L.Value) Fail!*Hooked {
            const o = self orelse return cx.fail("call hook on wraith's hooks", .{});
            const is_hooks = switch (o.type) {
                .trait => |d| std.mem.eql(u8, cx.core.unit.decl(d).name, "Wraith.Hooks"),
                .function => false,
            };
            if (!is_hooks) return cx.fail("call hook on wraith's hooks, not on a {s}", .{cx.core.objectName(o)});
            if (o.life.is_over) return cx.fail("these hooks' script has stopped", .{});
            cx.life = o.life;
            return addTo(cx, .{ .self = @ptrFromInt(o.pair[0]), .table = @ptrFromInt(o.pair[1]) }, target, at, handler, options);
        }

        fn addTo(cx: *Call, hooks: W.Hooks, target: L.Value, at: ?L.Value, handler: L.Value, options: L.Value) Fail!*Hooked {
            const core = cx.core;
            const on = cx.on;
            const what = if (at == null) "hook" else "hookAt";
            const f = L.functionAt(on, target) orelse return cx.fail("{s} takes a function from the .skry, like Game.spawn", .{what});
            if (!L.isCallable(on, handler)) return cx.fail("{s} takes a handler function", .{what});
            const x = core.unit.decl(f);
            const address = if (at) |v| try S.address(cx, v) else try S.Game.addressOf(cx, f);

            if (!L.isNil(on, options) and !L.isRecord(on, options)) return cx.fail("{s}'s options are {s}", .{ what, L.record_name });
            const names = try L.paramNames(cx, handler);
            const uses = try core.arena.allocator().alloc(Use, names.len);
            for (names, uses) |n, *u| u.* = if (std.mem.eql(u8, n, "hook")) .hook else if (std.mem.eql(u8, n, "context")) .context else .arg;
            const hk = try create(cx, f, handler, uses, .detour);
            if (!L.isNil(on, options)) {
                const c = L.recordGet(on, options, "context");
                defer L.drop(on, c);
                if (!L.isNil(on, c)) hk.context = try L.hold(on, c);
            }
            hk.enabled.store(!flag(on, options, "disabled"), .release);
            hk.calls = .{ .drop = null, .call = @ptrFromInt(hk.closure.code) };
            const shape = try shapeOf(core, hk.signature);
            const detour_: Detour = .{ .self = hk, .table = &hk.calls };
            const o: W.HookOptions = .{ .direct = flag(on, options, "direct") };
            const made = if (flag(on, options, "pointer"))
                hooks.table.?.addSlot(hooks.self, shape, @ptrFromInt(address), detour_, &hk.made, o)
            else
                hooks.table.?.add(hooks.self, shape, @ptrFromInt(address), detour_, &hk.made, o);
            made.check() catch |err| {
                hk.removed = true;
                return S.raise(cx, x.name, @errorName(err));
            };
            return hk;
        }

        /// The native function `handler` is, as `f` or its detour, in no hook yet.
        fn create(cx: *Call, f: DeclId, handler: L.Value, uses: []const Use, as: enum { function, detour }) Fail!*Hooked {
            const core = cx.core;
            const name = core.unit.decl(f).name;
            const hk = try core.arena.allocator().create(Hooked);
            const signature = S.Game.signatureOf(core, f);
            const plan = try core.planOf(cx, name, .{ .hook = f }, signature, .object);
            hk.* = .{ .core = core, .life = cx.life, .name = name, .signature = signature, .handler = try L.hold(cx.on, handler), .uses = uses, .plan = plan, .answers = .init(core.gpa), .next = core.hooked };
            const closure = switch (as) {
                .function => dyn.Closure.make(core.gpa, &core.stubs, plan, &called, hk),
                .detour => dyn.Closure.make(core.gpa, &core.stubs, try core.planOf(cx, name, .{ .detour = f }, signature, .object), &detour, hk),
            };
            hk.closure = closure catch |err| {
                L.unhold(core, hk.handler);
                return err;
            };
            if (core.hooked) |head| head.prev = hk;
            core.hooked = hk;
            return hk;
        }

        /// Hooks what `part`'s function `name` is found at, with `handler`.
        pub fn hookPart(cx: *Call, part: u32, name: []const u8, handler: L.Value) Fail!void {
            const f = try S.Parts.functionOf(cx, part, name);
            cx.life = cx.core.parts.get(part).?.life;
            const none = L.nil(cx.on);
            defer L.drop(cx.on, none);
            const function = L.partOf(cx.on, .{ .function = f });
            defer L.drop(cx.on, function);
            _ = try addTo(cx, cx.life.wraith.hooks(), function, null, handler, none);
        }

        /// `part`'s function `name`, its own, is `handler`.
        pub fn make(cx: *Call, part: u32, name: []const u8, handler: L.Value) Fail!void {
            const core = cx.core;
            const f = try S.Parts.functionOf(cx, part, name);
            cx.life = core.parts.get(part).?.life;
            try core.made.ensureUnusedCapacity(core.gpa, 1);
            const hk = if (core.made.get(f)) |hk| blk: {
                const before = hk.handler;
                hk.handler = try L.hold(cx.on, handler);
                L.unhold(core, before);
                hk.life = cx.life;
                break :blk hk;
            } else try create(cx, f, handler, &.{}, .function);
            hk.in_script = true;
            hk.enabled.store(true, .release);
            core.made_lock.lock();
            defer core.made_lock.unlock();
            core.made.putAssumeCapacity(f, hk);
        }

        /// Where a `.wrs`'s own function in this language is, while its part's started. Any thread.
        pub fn madeAt(core: *Core, f: DeclId) ?usize {
            core.made_lock.lock();
            defer core.made_lock.unlock();
            const hk = core.made.get(f) orelse return null;
            return if (hk.enabled.load(.acquire)) hk.closure.code else null;
        }

        /// Calls one of a part's own that takes nothing.
        pub fn act(cx: *Call, hk: *Hooked) Fail!void {
            const callee, const args = try prepare(cx, hk, hk.signature, &.{});
            switch (try L.invoke(cx, callee, args)) {
                .ok => |v| L.dropResult(cx.on, v),
                .thrown => |t| {
                    cx.message = t.full;
                    return error.Raise;
                },
            }
        }

        /// None of `life`'s handlers are called any more.
        pub fn disable(core: *Core, life: *const script.Life) void {
            var at = core.hooked;
            while (at) |hk| : (at = hk.next) if (hk.life == life) enable(hk, false);
        }

        /// Frees the resources of `life`'s removed hooks. Its own functions stay for the next start.
        pub fn forget(core: *Core, life: *const script.Life) void {
            var at = core.hooked;
            while (at) |hk| {
                at = hk.next;
                if (hk.life != life or hk.in_script) continue;
                hk.removed = true;
                if (hk.prev) |p| p.next = hk.next else core.hooked = hk.next;
                if (hk.next) |n| n.prev = hk.prev;
                L.unhold(core, hk.handler);
                if (hk.context) |v| L.unhold(core, v);
                if (hk.object) |v| L.unhold(core, v);
                hk.closure.destroy(core.gpa, &core.stubs);
                hk.answers.deinit();
            }
        }

        /// `sig`'s shape, which the host calls a detour by.
        fn shapeOf(core: *Core, sig: Unit.Signature) error{OutOfMemory}!*const Skry.FnShape {
            const a = core.arena.allocator();
            const params = try a.alloc(Skry.ValueShape, sig.params.len);
            for (sig.params, params) |p, *v| v.* = valueShape(core, p.type);
            const platform = core.unit.variants[core.variant].platform;
            const x86 = platform.arch() == .x86;
            const shape = try a.create(Skry.FnShape);
            shape.* = .{
                .convention = switch (sig.convention) {
                    .c => .c,
                    .system => if (x86 and platform.os() == .windows) .stdcall else .c,
                    .stdcall => .stdcall,
                    .thiscall => .thiscall,
                    .fastcall => .fastcall,
                    .vectorcall => .vectorcall,
                },
                .params = .from(params),
                .result = valueShape(core, sig.ret),
                .variadic = sig.variadic,
            };
            return shape;
        }

        fn valueShape(core: *const Core, t: Unit.TypeId) Skry.ValueShape {
            const u = core.unit;
            const kind: Skry.ValueKind = switch (u.resolved(t)) {
                .void => return .{ .kind = .none, .size = 0, .alignment = 1 },
                .float => .float,
                .optional => |c| if (u.nullable(c)) .int else .aggregate,
                .slice, .string, .error_union, .function => .aggregate,
                .decl => |x| switch (u.decl(x).kind) {
                    .@"struct", .@"union", .trait, .bitfield => .aggregate,
                    else => .int,
                },
                else => .int,
            };
            const m = u.mem(t, core.variant);
            return .{ .kind = kind, .size = @intCast(m.size), .alignment = @intCast(m.alignment) };
        }

        fn flag(on: L.On, options: L.Value, name: [*:0]const u8) bool {
            if (L.isNil(on, options)) return false;
            const v = L.recordGet(on, options, name);
            defer L.drop(on, v);
            return L.truthy(on, v);
        }

        /// Calls go to its handler, or pass straight on to its original.
        pub fn enable(hk: *Hooked, on: bool) void {
            hk.enabled.store(on and !hk.removed and !hk.life.is_over, .release);
        }

        /// Removes it and waits for its calls, without the lock. From inside its own handler, only disables it until the script stops.
        pub fn remove(cx: *Call, hk: *Hooked) void {
            enable(hk, false);
            if (hk.removed or hk.inside > 0 or hk.life.is_over) return;
            hk.removed = true;
            const lent = L.letGo(cx.core);
            defer L.takeBack(cx.core, lent);
            hk.made.hook.drop();
        }

        /// `hook.original(...)`: the hook before it, or the game's function.
        pub fn callOriginal(cx: *Call, hk: *Hooked, args: L.Args) Fail!L.Ret {
            if (hk.removed) return cx.fail("{s}'s hook has been removed", .{hk.name});
            cx.life = hk.life;
            return S.Game.callAt(cx, hk.name, hk.signature, hk.plan, if (hk.in_script) 0 else @intFromPtr(hk.made.original), args);
        }

        /// Once Wraith's taken them all out, after the engine.
        pub fn freeAll(core: *Core) void {
            while (core.hooked) |hk| {
                core.hooked = hk.next;
                hk.closure.destroy(core.gpa, &core.stubs);
                hk.answers.deinit();
            }
        }

        /// Every hooked call, on the calling thread, with the hook first.
        fn detour(data: ?*anyopaque, args: []const *anyopaque, result: *anyopaque) void {
            called(data, args[1..], result);
        }

        /// Every call of a `.wrs`'s own function or hooked one, on the calling thread.
        fn called(data: ?*anyopaque, args: []const *anyopaque, result: *anyopaque) void {
            const hk: *Hooked = @ptrCast(@alignCast(data));
            if (hk.enabled.load(.acquire) and handled(hk, args, result)) return;
            if (hk.in_script) return @memset(@as([*]u8, @ptrCast(result))[0..hk.plan.ret_size], 0);
            dyn.call(hk.plan, @intFromPtr(hk.made.original), @ptrCast(args), result);
        }

        /// Whether the handler replaced the call. If not, the original runs.
        fn handled(hk: *Hooked, args: []const *anyopaque, result: *anyopaque) bool {
            const core = hk.core;
            L.enter(core);
            defer L.leave(core);
            if (L.closed(core) or !hk.enabled.load(.monotonic)) return false;
            const on = L.serveOn(core);
            defer L.serveOff(core, on);
            var cx = core.begin(on) catch return false;
            defer core.end(&cx);
            cx.life = hk.life;
            hk.inside += 1;
            defer hk.inside -= 1;
            handle(&cx, hk, args, result) catch |err| {
                if (!L.closed(core) and !hk.life.is_over) core.log(.err, if (err == error.Raise) cx.message else "out of memory");
                return false;
            };
            return true;
        }

        /// Runs the handler with the call's arguments. Its result replaces the call's.
        fn handle(cx: *Call, hk: *Hooked, given: []const *anyopaque, result: *anyopaque) Fail!void {
            const core = hk.core;
            const sig = hk.signature;
            const callee, const args = try prepare(cx, hk, sig, given);
            const outcome = try L.invoke(cx, callee, args);
            cx.scratch = hk.answers.next();
            const x = core.valueAt(sig.ret, result);
            @memset(x.ptr[0..core.sizeOf(sig.ret)], 0);
            try S.Serve.answer(cx, hk.name, outcome, x, null);
            cx.handOver();
        }

        /// The handler and its arguments by parameter name, then any without one.
        fn prepare(cx: *Call, hk: *Hooked, sig: Unit.Signature, given: []const *anyopaque) Fail!struct { L.Callee, []const L.Value } {
            const callee = (try L.callee(cx, hk.handler, null)).?;
            const args = try cx.scratch.alloc(L.Value, given.len + hk.uses.len);
            var made: usize = 0;
            errdefer {
                for (args[0..made]) |v| L.discard(cx.on, v);
                L.dropCallee(cx.on, callee);
            }
            var next: usize = 0;
            for (hk.uses) |u| {
                args[made] = switch (u) {
                    .hook => L.fromHeld(cx.on, hk.object orelse try objectOf(cx, hk)),
                    .context => if (hk.context) |c| L.fromHeld(cx.on, c) else L.nil(cx.on),
                    .arg => if (next < given.len) try gameArg(cx, sig, given, &next) else L.nil(cx.on),
                };
                made += 1;
            }
            while (next < given.len) : (made += 1) args[made] = try gameArg(cx, sig, given, &next);
            return .{ callee, args[0..made] };
        }

        fn gameArg(cx: *Call, sig: Unit.Signature, given: []const *anyopaque, next: *usize) Fail!L.Value {
            const i = next.*;
            next.* += 1;
            cx.in_game = true;
            defer cx.in_game = false;
            return S.push(cx, cx.core.valueAt(sig.params[i].type, given[i]));
        }

        /// The script's object for `hk`, made once.
        fn objectOf(cx: *Call, hk: *Hooked) Fail!L.Held {
            const v = L.hookObject(cx.on, hk);
            defer L.drop(cx.on, v);
            hk.object = try L.hold(cx.on, v);
            return hk.object.?;
        }
    };
}
