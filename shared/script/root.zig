//! Shared by every script language: types, values, calls, errors, game code and hooks. A language only provides how it makes and reads values, as `L`.

const std = @import("std");
const Pool = @import("lib_memory").Pool;
pub const Room = @import("lib_memory").Room;
const answer_room = @import("lib_memory").answer_room;
const atomic = @import("lib_atomic");
const lang = @import("skry_lang");
const dyn = @import("skry_dyn");
const wraith = @import("wraith");
const rt = @import("skry_rt_zig");
const serving = @import("serve.zig");
const typed = @import("repl.zig");
const parts = @import("parts.zig");

// skry_dyn's assembly, linked whatever's used, calls back into it
comptime {
    _ = dyn;
}

pub const sync = @import("sync.zig");
const runner = @import("runner.zig");
pub const Runner = runner.Runner;
pub const Options = runner.Options;
pub const fileBeside = runner.fileBeside;
pub const whyOf = runner.whyOf;
pub const unitOf = runner.unitOf;
pub const panic = @import("shared_builtin").panic;

/// A function's parameter names, from its source.
pub const params = @import("params.zig");

const Allocator = std.mem.Allocator;
pub const W = wraith.Wraith;
pub const Skry = wraith.Skry;
pub const Unit = lang.Unit;
pub const Value = dyn.Value;
pub const TypeId = Unit.TypeId;
pub const DeclId = Unit.DeclId;

pub const Outcome = typed.Outcome;
pub const quoted = typed.quoted;
pub const PartFunction = parts.Function;
pub const literal = parts.literal;

pub const Invoked = serving.Invoked;
pub const Thrown = serving.Thrown;

/// `Raise` is the script's to throw, its call's `message` saying why.
pub const Fail = error{ OutOfMemory, Raise };

/// A host object as a script holds it.
pub const Object = struct {
    /// Its data pointer and table, or a COM or Virtual object's address alone.
    pair: [2]usize,

    type: Type,

    /// What its `Skry.AnyValue`s or `Skry.Any`s are: the `T` a generic function was asked for.
    of: ?DeclId = null,

    /// The script frees this function value when it's collected.
    owned: bool = false,

    /// Whose it is.
    life: *Life,

    /// In `life.owned`, while it's that.
    node: std.DoublyLinkedList.Node = .{},

    pub const Type = union(enum) {
        trait: DeclId,
        function: TypeId,
    };
};

/// What code runs for: a part of a `.wrs`, or a whole script. Everything it's given or makes ends with it. Under the script's lock.
pub const Life = struct {
    wraith: W.Api,

    /// Its `wraith`'s.
    tasks: W.Tasks,

    is_over: bool = false,

    /// Every `Object` that's `owned`.
    owned: std.DoublyLinkedList = .{},

    /// Calls into given objects that haven't returned. A futex for ending it.
    calls: atomic.Value(u32) = .init(0),

    pub fn init(api: W.Api) Life {
        return .{ .wraith = api, .tasks = api.tasks() };
    }
};

/// Memory viewed as a struct.
pub const View = struct { at: usize, type: DeclId };

/// Promises all have the same table except for `take`, so any can be waited on as this.
pub const AnyPromise = Skry.Promise(u8);

/// The signature the game uses for `d`, for hooks. A C# method's code doesn't return the error.
pub fn hookedSignature(unit: *const Unit, d: DeclId) Unit.Signature {
    const x = unit.decl(d);
    var sig = x.kind.function.signature;
    switch (x.kind.function.found) {
        .located => |i| if (!std.mem.eql(u8, unit.decl(x.attributes[i].decl).name, "Wraith.Managed")) return sig,
        else => return sig,
    }
    switch (unit.resolved(sig.ret)) {
        .error_union => |e| sig.ret = e.payload,
        else => {},
    }
    return sig;
}

/// Function `d` with signature `sig`, as `hookedSignature` gives.
pub fn functionAs(unit: *const Unit, d: DeclId, sig: Unit.Signature) Unit.Function {
    var f = unit.decl(d).kind.function;
    f.signature = sig;
    return f;
}

/// The scripting of language `L`.
pub fn Script(comptime L: type) type {
    return struct {
        pub const Val = L.Value;
        pub const On = L.On;

        /// Native calls into its stand-ins.
        pub const Serve = serving.Serve(L, @This());

        /// Game code: namespaces, structs, views, functions and where they are.
        pub const Game = @import("game.zig").Game(@This(), L);

        /// Hooks on game functions, run by the script's handlers.
        pub const Hooks = @import("hooks.zig").Hooks(@This(), L);

        pub const Names = @import("names.zig").Names(@This(), L);

        /// Code typed for it.
        pub const Repl = typed.Repl(@This(), L);

        /// A `.wrs`'s code.
        pub const Parts = parts.Parts(@This(), L);

        /// A script's unit, API, stand-ins and calls. The language's own struct has it as `core`.
        pub const Core = struct {
            gpa: Allocator,

            /// The file's or console's, with its `wraith`.
            life: Life,

            source: W.ScriptSource,
            runtime: rt.Runtime,
            tasks: W.Tasks,
            memory: W.Memory,
            addresses: W.Addresses,

            /// The unit and everything derived from it.
            arena: std.heap.ArenaAllocator,

            unit: *const Unit,
            variant: usize,
            names: std.hash_map.String(DeclId) = .empty,

            /// Every namespace, including ones that only hold others, by name.
            spaces: std.hash_map.String(void) = .empty,

            /// Game code it's told Wraith the place of.
            named: std.hash_map.Auto(DeclId, void) = .empty,

            /// How each is called, once it has been.
            plans: std.hash_map.Auto(PlanKey, *const dyn.Plan) = .empty,

            stubs: dyn.Stubs = .{},

            /// Its stand-ins' tables, by type and by address.
            kinds: std.hash_map.Auto(Object.Type, *Serve.Kind) = .empty,
            tables: std.hash_map.Auto(usize, *Serve.Kind) = .empty,

            /// Every stand-in, newest first, and the ones for traits by their object.
            callbacks: ?*Serve.Callback = null,
            objects: std.hash_map.Auto(Serve.Identity, *Serve.Callback) = .empty,

            /// Ones native code no longer uses, freed by whoever locks next.
            dead: ?*Serve.Callback = null,

            dead_lock: sync.SpinLock = .{},

            /// Files being required, by key.
            requiring: std.hash_map.String(void) = .empty,

            /// Its hooks, newest first.
            hooked: ?*Hooks.Hooked = null,

            /// A `.wrs`'s functions in this language, once started, and its started parts, by index.
            made: std.hash_map.Auto(DeclId, *Hooks.Hooked) = .empty,
            made_lock: sync.SpinLock = .{},
            parts: std.hash_map.Auto(u32, Parts.Started) = .empty,

            /// Every `Repl` on it.
            repls: std.DoublyLinkedList = .{},

            repls_lock: sync.SpinLock = .{},

            /// Calls' scratch.
            rooms: Pool(Room),

            pub const PlanKey = union(enum) { method: *const Unit.Trait.Method, function: DeclId, hook: DeclId, detour: DeclId, value: TypeId };

            /// Takes over `arena`, which has `unit`, even on failure.
            pub fn init(core: *Core, gpa: Allocator, handed: W.Api, source: W.ScriptSource, arena: std.heap.ArenaAllocator, unit: *const Unit, variant: usize) error{OutOfMemory}!void {
                core.* = .{
                    .gpa = gpa,
                    .life = .init(handed),
                    .source = source,
                    .runtime = handed.runtime(),
                    .tasks = handed.tasks(),
                    .memory = handed.memory(),
                    .addresses = handed.addresses(),
                    .arena = arena,
                    .unit = unit,
                    .variant = variant,
                    .rooms = .{ .a = gpa, .limit = answer_room },
                };
                errdefer core.deinit();
                const a = core.arena.allocator();
                for (unit.decls, 0..) |d, i| {
                    // An attribute can have a type's name
                    if (!d.only.contains(variant) or d.kind == .attribute) continue;
                    try core.names.put(a, d.name, @fromBackingInt(@intCast(i)));
                    var space = d.name;
                    while (std.mem.lastIndexOfScalar(u8, space, '.')) |dot| {
                        space = space[0..dot];
                        if ((try core.spaces.getOrPut(a, space)).found_existing) break;
                    }
                }
            }

            /// Once nothing calls its stand-ins, after its engine.
            pub fn deinit(core: *Core) void {
                const gpa = core.gpa;
                Hooks.freeAll(core);
                while (core.callbacks) |cb| {
                    core.callbacks = cb.next;
                    cb.free(gpa);
                }
                var kinds = core.kinds.valueIterator();
                while (kinds.next()) |k| {
                    k.*.wrapper.destroy(gpa, &core.stubs);
                    gpa.destroy(k.*);
                }
                core.stubs.deinit(gpa);
                core.kinds.deinit(gpa);
                core.tables.deinit(gpa);
                core.objects.deinit(gpa);
                core.named.deinit(gpa);
                core.plans.deinit(gpa);
                core.requiring.deinit(gpa);
                core.made.deinit(gpa);
                core.parts.deinit(gpa);
                core.rooms.deinit();
                core.arena.deinit();
            }

            /// Starts a call, with the lock held. Its values are made on `on`.
            pub fn begin(core: *Core, on: On) error{OutOfMemory}!Call {
                const room = try core.rooms.take();
                return .{ .core = core, .on = on, .life = &core.life, .room = room, .scratch = room.arena.allocator() };
            }

            /// Ends `cx`, with the lock held. Frees stand-ins made for a call that never happened.
            pub fn end(core: *Core, cx: *Call) void {
                for (cx.made.items) |cb| core.discard(cb);
                if (!cx.is_room_taken) core.rooms.give(cx.room);
            }

            pub fn log(core: *Core, level: W.Level, text: []const u8) void {
                core.life.wraith.log().write(level, text);
            }

            /// A stand-in native code's done with, from any thread, the lock held or not.
            pub fn bury(core: *Core, cb: *Serve.Callback) void {
                core.dead_lock.lock();
                defer core.dead_lock.unlock();
                cb.holders_gone += 1;
                if (cb.holders_gone > 1) return;
                cb.next_dead = core.dead;
                core.dead = cb;
            }

            /// Frees everything that was `bury`d. Call with the lock held.
            pub fn reap(core: *Core) void {
                while (true) {
                    const cb, const gone = blk: {
                        core.dead_lock.lock();
                        defer core.dead_lock.unlock();
                        const cb = core.dead orelse return;
                        core.dead = cb.next_dead;
                        const gone = cb.holders_gone;
                        cb.holders_gone = 0;
                        break :blk .{ cb, gone };
                    };
                    cb.holders -= gone - 1;
                    core.discard(cb);
                }
            }

            /// Under the lock: one holder fewer, and gone with the last.
            fn discard(core: *Core, cb: *Serve.Callback) void {
                cb.holders -= 1;
                if (cb.holders > 0) return;
                if (cb.prev) |p| p.next = cb.next else core.callbacks = cb.next;
                if (cb.next) |n| n.prev = cb.prev;
                if (cb.identity) |id| _ = core.objects.remove(id);
                L.unhold(core, cb.held);
                cb.free(core.gpa);
            }

            /// `v` standing in as a `t`.
            pub fn standIn(core: *Core, cx: *Call, v: Val, t: Object.Type) Fail![2]usize {
                switch (t) {
                    .trait => |d| if (!L.isRecord(cx.on, v)) return cx.fail("expected {s} as a {s}, not {s}", .{ L.record_name, core.unit.decl(d).name, L.typeName(cx.on, v) }),
                    .function => if (!L.isCallable(cx.on, v)) return cx.fail("expected a function, not {s}", .{L.typeName(cx.on, v)}),
                }
                const kind = try core.kindOf(cx, t);
                // A trait's is always the same one, as most are never released
                const identity: ?Serve.Identity = switch (t) {
                    .trait => |d| .{ .value = L.identity(cx.on, v), .trait = d, .of = cx.ofTrait(d), .life = cx.life },
                    .function => null,
                };
                try cx.made.ensureUnusedCapacity(cx.room.arena.allocator(), 1);
                if (identity) |id| if (core.objects.get(id)) |cb| {
                    cb.holders += 1;
                    cx.made.appendAssumeCapacity(cb);
                    return .{ @intFromPtr(cb), kind.wrapper.tableAddress() };
                };
                const cb = try core.gpa.create(Serve.Callback);
                errdefer core.gpa.destroy(cb);
                if (identity) |id| try core.objects.put(core.gpa, id, cb);
                errdefer if (identity) |id| {
                    _ = core.objects.remove(id);
                };
                cb.* = .{ .held = try L.hold(cx.on, v), .kind = kind, .of = if (identity) |id| id.of else cx.of, .life = cx.life, .identity = identity, .answers = .init(core.gpa), .next = core.callbacks };
                if (core.callbacks) |head| head.prev = cb;
                core.callbacks = cb;
                cx.made.appendAssumeCapacity(cb);
                return .{ @intFromPtr(cb), kind.wrapper.tableAddress() };
            }

            /// The table for stand-ins of `t`, made once.
            fn kindOf(core: *Core, cx: *Call, t: Object.Type) Fail!*Serve.Kind {
                if (core.kinds.get(t)) |k| return k;
                const u = core.unit;
                const name = switch (t) {
                    .trait => |d| u.decl(d).name,
                    .function => "a function",
                };
                const k = try core.gpa.create(Serve.Kind);
                errdefer core.gpa.destroy(k);
                k.* = .{ .core = core, .type = t, .name = name, .wrapper = undefined };
                if (t == .trait) {
                    k.drop = dropSlot(u, t.trait);
                    const a = core.arena.allocator();
                    const methods = try a.alloc(?Method, u.decl(t.trait).kind.trait.slots);
                    @memset(methods, null);
                    for (try methodsOf(a, u, t.trait, core.variant)) |m| methods[m.slot] = m;
                    k.methods = methods;
                }
                k.wrapper = (switch (t) {
                    .trait => |d| dyn.Wrapper.sharedTrait(core.gpa, &core.stubs, u, core.variant, d, &Serve.handle, k),
                    .function => |f| dyn.Wrapper.sharedFn(core.gpa, &core.stubs, u, core.variant, u.resolved(f).function, &Serve.handle, k),
                }) catch |err| return if (err == error.OutOfMemory) error.OutOfMemory else cx.fail("can't make {s} in {s}", .{ name, L.name });
                errdefer k.wrapper.destroy(core.gpa, &core.stubs);
                try core.tables.put(core.gpa, k.wrapper.tableAddress(), k);
                errdefer _ = core.tables.remove(k.wrapper.tableAddress());
                try core.kinds.put(core.gpa, t, k);
                return k;
            }

            /// A host object on `on`, or nil. For one of our stand-ins, returns the script's original.
            pub fn object(core: *Core, on: On, o: Object) Val {
                const none = switch (o.type) {
                    .trait => |d| if (isNative(core.unit, d)) o.pair[0] == 0 else o.pair[1] == 0,
                    .function => o.pair[1] == 0,
                };
                if (none) return L.nil(on);
                if (core.tables.contains(o.pair[1])) {
                    const cb: *Serve.Callback = @ptrFromInt(o.pair[0]);
                    const v = L.fromHeld(on, cb.held);
                    // The script's object again, with nothing to free
                    if (o.owned) core.bury(cb);
                    return v;
                }
                const v = L.newObject(on, o);
                if (o.owned) if (L.objectAt(on, v)) |x| x.life.owned.append(&x.node);
                return v;
            }

            /// The `wraith` `life`'s code has.
            pub fn api(core: *Core, on: On, life: *Life) Val {
                return core.object(on, .{ .pair = .{ @intFromPtr(life.wraith.self), @intFromPtr(life.wraith.table) }, .type = .{ .trait = core.names.get("Wraith.Api").? }, .life = life });
            }

            /// After this, none of `life`'s code is called, nor the objects it was given.
            pub fn over(core: *Core, life: *Life) void {
                life.is_over = true;
                Hooks.disable(core, life);
            }

            /// Frees `life`'s native resources. Call when nothing made through its `wraith` is running.
            pub fn forget(core: *Core, life: *Life) void {
                core.over(life);
                Hooks.forget(core, life);
                while (life.owned.first) |n| collected(@alignCast(@fieldParentPtr("node", n)));
            }

            /// Frees a function value when it's garbage collected, under the lock.
            pub fn collected(o: *Object) void {
                if (!o.owned) return;
                given(o);
                const table: [*]const usize = @ptrFromInt(o.pair[1]);
                if (table[0] == 0) return;
                @as(*const fn (usize) callconv(.c) void, @ptrFromInt(table[0]))(o.pair[0]);
            }

            /// The script doesn't own it any more.
            fn given(o: *Object) void {
                o.owned = false;
                o.life.owned.remove(&o.node);
            }

            /// `o`'s type, by name.
            pub fn objectName(core: *const Core, o: *const Object) []const u8 {
                return switch (o.type) {
                    .trait => |d| core.unit.decl(d).name,
                    .function => "function",
                };
            }

            /// How `key` is called, worked out once.
            pub fn planOf(core: *Core, cx: *Call, name: []const u8, key: PlanKey, sig: Unit.Signature, dispatch: Unit.Trait.Dispatch) Fail!*const dyn.Plan {
                if (core.plans.get(key)) |p| return p;
                if (sig.variadic) return cx.fail("{s} takes any number of arguments, which {s} doesn't support yet", .{ name, L.name });
                const a = core.arena.allocator();
                const p = try a.create(dyn.Plan);
                p.* = (switch (key) {
                    .function, .hook => |d| dyn.Plan.function(a, core.unit, functionAs(core.unit, d, sig), core.variant),
                    .detour => |d| dyn.Plan.functionWithData(a, core.unit, functionAs(core.unit, d, sig), core.variant),
                    .value => dyn.Plan.withData(a, core.unit, sig, core.variant),
                    .method => |m| if (m.static)
                        dyn.Plan.make(a, core.unit, sig, core.variant, &.{})
                    else if (dispatch == .object)
                        dyn.Plan.withData(a, core.unit, sig, core.variant)
                    else
                        dyn.Plan.method(a, core.unit, sig, core.variant),
                }) catch |err| return if (err == error.OutOfMemory) error.OutOfMemory else cx.fail("can't call {s} from {s}", .{ name, L.name });
                try core.plans.put(core.gpa, key, p);
                return p;
            }

            pub fn valueAt(core: *const Core, t: TypeId, ptr: *anyopaque) Value {
                return .at(core.unit, core.variant, t, ptr);
            }

            pub fn sizeOf(core: *const Core, t: TypeId) usize {
                return @intCast(core.unit.mem(t, core.variant).size);
            }

            /// What `d` declares as `key`, or its nearest base's function that takes it as `this`.
            pub fn memberOf(core: *const Core, scratch: Allocator, d: DeclId, key: []const u8) error{OutOfMemory}!?DeclId {
                const u = core.unit;
                var at: ?DeclId = d;
                while (at) |t| : (at = u.baseOf(t)) {
                    const m = core.names.get(try std.fmt.allocPrint(scratch, "{s}.{s}", .{ u.decl(t).name, key })) orelse continue;
                    if (t == d or u.isMember(m)) return m;
                }
                return null;
            }

            /// Whether scripts have `d` itself, to ask for it or for what's in it: a struct, or a trait that isn't Skry's.
            pub fn isType(core: *const Core, d: DeclId) bool {
                const x = core.unit.decl(d);
                if (x.kind == .trait) return x.generics.len == 0 and x.instance == null and x.kind.trait.dispatch == .object and !core.unit.isSkry(d);
                return core.isViewed(d);
            }

            /// Whether a pointer to `d` is a view of it: it's laid out, or one of the game's opaque types.
            pub fn isViewed(core: *const Core, d: DeclId) bool {
                return core.isLaidOut(d) or (core.unit.decl(d).kind == .@"opaque" and !core.unit.isSkry(d));
            }

            /// Whether memory can be viewed as `d`: a struct or untagged union, laid out here.
            pub fn isLaidOut(core: *const Core, d: DeclId) bool {
                const x = core.unit.decl(d);
                // Read as the number it is
                if (core.unit.bigIn(d) != null) return false;
                switch (x.kind) {
                    .@"struct" => {},
                    .@"union" => |c| if (c.base != null) return false,
                    else => return false,
                }
                return core.variant < x.layout.len and x.layout[core.variant] != null;
            }
        };

        /// One call's state: where it's called from, where values go, scratch memory, and any error.
        pub const Call = struct {
            core: *Core,
            on: On,

            /// What owns the things it makes.
            life: *Life,

            room: *Room,

            /// Memory for copies during the call, and for results until they're taken.
            scratch: Allocator,

            /// Why it failed, raised once its scratch is gone.
            message: []const u8 = "",

            /// The error it failed with, if it's one of a set, which a language can raise as a value.
            raised: ?Raised = null,

            /// What the script threw was only that it was cancelled.
            was_cancelled: bool = false,

            /// Stand-ins made but not passed on yet.
            made: std.ArrayList(*Serve.Callback) = .empty,

            /// The script owns function values and blobs pushed from here on.
            owned: bool = false,

            /// Reading game memory, so pointers are checked first.
            in_game: bool = false,

            /// What `Skry.AnyValue`, or `Skry.Any` for a trait, is while a generic's functions are called.
            of: ?DeclId = null,

            /// The generic it's calling asks for a trait.
            asks_trait: bool = false,

            /// The `[Parks]` function's async version it's calling.
            async_version: ?*const Unit.Trait.Method = null,

            is_room_taken: bool = false,

            /// Its arguments' memory if the call's promise needs it until it settles, to give back to `rooms`.
            pub fn takeRoom(cx: *Call) ?*Room {
                if (cx.async_version == null) return null;
                cx.is_room_taken = true;
                return cx.room;
            }

            /// Where the call's promise continues: where it settled if it moves its caller, else as a task.
            pub fn continuesOn(cx: *const Call, tasks: W.Tasks) Skry.Queue {
                return if (cx.moves()) .none else tasks.queue();
            }

            pub fn moves(cx: *const Call) bool {
                return if (cx.async_version) |m| m.moves else false;
            }

            pub fn fail(cx: *Call, comptime fmt: []const u8, args: anytype) Fail {
                cx.message = std.fmt.allocPrint(cx.room.arena.allocator(), fmt, args) catch "out of memory";
                return error.Raise;
            }

            /// The called function owns its arguments from here.
            pub fn handOver(cx: *Call) void {
                cx.made.clearRetainingCapacity();
            }

            /// `t`, or the actual type if it stands in for `T`.
            pub fn actual(cx: *const Call, t: TypeId) TypeId {
                return if (cx.standsIn(t)) cx.core.unit.decl(cx.of.?).type orelse t else t;
            }

            /// Whether `t` is what the `T` asked for is in a table.
            fn standsIn(cx: *const Call, t: TypeId) bool {
                const u = cx.core.unit;
                return isNamed(u, t, if (u.decl(cx.of orelse return false).kind == .trait) "Skry.Any" else "Skry.AnyValue");
            }

            /// What `d`'s stand-ins for `T` are, null if it has none.
            fn ofTrait(cx: *const Call, d: DeclId) ?DeclId {
                const i = cx.core.unit.decl(d).instance orelse return null;
                for (i.args) |arg| if (arg == .type and cx.standsIn(arg.type)) return cx.of;
                return null;
            }

            /// The value at `ptr`, a pointer to a generic's `T` of type `t`, or null.
            pub fn lent(cx: *const Call, t: TypeId, ptr: *const anyopaque) ?Value {
                const at = @as(*const ?*anyopaque, @ptrCast(@alignCast(ptr))).* orelse return null;
                return cx.core.valueAt(cx.actual(lentOf(cx.core.unit, t)), at);
            }

            /// Why a value couldn't be read or written.
            pub fn refuse(cx: *Call, x: Value, err: dyn.copy.Error) Fail {
                return switch (err) {
                    error.OutOfMemory => error.OutOfMemory,
                    error.OutOfRange => cx.fail("it doesn't fit {s}", .{try typeText(cx, x.type)}),
                    else => cx.fail("can't use {s} in {s}", .{ try typeText(cx, x.type), L.name }),
                };
            }
        };

        /// `o.name(...)`, or with no method, `o(...)`.
        pub fn callObject(cx: *Call, o: *Object, m: ?Method, given: L.Args) Fail!L.Ret {
            const core = cx.core;
            const u = core.unit;
            const life = o.life;
            if (life.is_over) return isOver(cx, o);
            cx.life = life;
            cx.of = o.of;
            _ = life.calls.fetchAdd(1, .monotonic);
            defer {
                _ = life.calls.fetchSub(1, .release);
                if (life.is_over) core.tasks.futexWake(&life.calls.raw, 1);
            }
            switch (o.type) {
                .trait => |d| {
                    const named = m orelse return cx.fail("can't call a {s}", .{u.decl(d).name});
                    const x = if (L.canYield(cx)) asyncOf(u, named) else named;
                    const dispatch = u.decl(d).kind.trait.dispatch;
                    const table: [*]const usize = @ptrFromInt(if (dispatch == .object) o.pair[1] else @as(*const usize, @ptrFromInt(o.pair[0])).*);
                    // As the script calls it
                    const name = if (x.method.async_of) |of| u.decl(x.trait).kind.trait.functions[of].name else x.method.name;
                    const plan = try core.planOf(cx, name, .{ .method = x.method }, x.method.signature, dispatch);
                    cx.async_version = if (x.method.async_of != null) x.method else null;
                    defer cx.async_version = null;
                    cx.asks_trait = x.method.generics.len > 0 and x.method.generics[0].can_be == .trait;
                    defer cx.asks_trait = false;
                    const args = try marshal(cx, name, x.method.signature, if (x.method.static) null else o.pair[0], given);
                    // Dropped by the script, so not again when it's collected
                    if (o.owned and dispatch == .object and dropSlot(u, d) == x.slot) Core.given(o);
                    const gave = try call(cx, name, x.method.signature, plan, table[x.slot], args);
                    // Ends the script's loops, as waiting again would only end at once
                    if (x.method.async_version != null and core.tasks.checkCancel()) {
                        core.tasks.recancel();
                        return raise(cx, name, cancelled);
                    }
                    return gave;
                },
                .function => |t| {
                    const sig = u.resolved(t).function;
                    const plan = try core.planOf(cx, "function", .{ .value = t }, sig, .object);
                    const args = try marshal(cx, "function", sig, o.pair[0], given);
                    return call(cx, "function", sig, plan, @as([*]const usize, @ptrFromInt(o.pair[1]))[1], args);
                },
            }
        }

        /// Its async version if it has `[Parks]`, else itself.
        fn asyncOf(u: *const Unit, m: Method) Method {
            const version = &u.decl(m.trait).kind.trait.functions[m.method.async_version orelse return m];
            return .{ .method = version, .slot = m.slot + version.slot - m.method.slot, .trait = m.trait };
        }

        fn isOver(cx: *Call, o: *const Object) Fail {
            return cx.fail("this {s} is gone, its script has stopped", .{cx.core.objectName(o)});
        }

        /// Calls `at` without the lock, as it may wait on something that runs the script.
        pub fn call(cx: *Call, name: []const u8, sig: Unit.Signature, plan: *const dyn.Plan, at: usize, args: []const *const anyopaque) Fail!L.Ret {
            const result = try zeroed(cx.scratch, plan.ret_size);
            cx.handOver();
            const lock = L.letGo(cx.core);
            dyn.call(plan, at, args, result);
            L.takeBack(cx.core, lock);
            if (promised(cx.core.unit, sig.ret)) |inner| return L.awaited(cx, name, inner, result);
            cx.owned = true;
            defer cx.owned = false;
            const gave = try give(cx, name, cx.core.valueAt(sig.ret, result));
            const how = sig.result orelse return L.ret(cx.on, gave);
            if (how == .optional) {
                const is_there = L.truthy(cx.on, gave.?);
                L.discard(cx.on, gave.?);
                if (!is_there) return L.ret(cx.on, L.nil(cx.on));
            }
            return L.ret(cx.on, try push(cx, cx.lent(sig.params[sig.params.len - 1].type, args[args.len - 1]).?));
        }

        /// Writes each argument to memory as its parameter's type, after `self` if there is one.
        pub fn marshal(cx: *Call, name: []const u8, sig: Unit.Signature, self: ?usize, given: L.Args) Fail![]const *const anyopaque {
            const lead = @intFromBool(self != null);
            const args = try cx.scratch.alloc(*const anyopaque, sig.params.len + lead);
            if (self) |s| {
                const in = try cx.scratch.create(usize);
                in.* = s;
                args[0] = in;
            }
            for (sig.params, args[lead..], 0..) |p, *arg, i| {
                const x = try dyn.fill.make(cx.scratch, cx.core.unit, cx.core.variant, p.type);
                arg.* = x.ptr;
                if (sig.result != null and i + 1 == sig.params.len) {
                    const to = cx.actual(lentOf(cx.core.unit, p.type));
                    @as(*usize, @ptrCast(@alignCast(x.ptr))).* = @intFromPtr(try zeroed(cx.scratch, @max(cx.core.sizeOf(to), 1)));
                    continue;
                }
                const v = L.arg(cx.on, given, i);
                if (p.default) |value| if (L.isNil(cx.on, v)) {
                    dyn.fill.fill(cx.scratch, x, value) catch |err| return cx.refuse(x, err);
                    continue;
                };
                (if (p.lent) fetchLent(cx, v, x) else if (isNamed(cx.core.unit, p.type, "Skry.TypeId")) fetchType(cx, v, x) else fetch(cx, v, x)) catch |err|
                    return if (err == error.Raise) cx.fail("{s}'s {s}: {s}", .{ name, p.name, cx.message }) else err;
            }
            return args;
        }

        /// A generic's `T`, in memory for the call, `x` being the pointer to it.
        fn fetchLent(cx: *Call, v: Val, x: Value) Fail!void {
            if (x.kind() == .optional and L.isNil(cx.on, v)) return;
            const to = try dyn.fill.make(cx.scratch, cx.core.unit, cx.core.variant, cx.actual(lentOf(cx.core.unit, x.type)));
            try fetch(cx, v, to);
            @as(*usize, @ptrCast(@alignCast(x.ptr))).* = @intFromPtr(to.ptr);
        }

        /// Which type a generic function's asked for, and what its `T` is from here on.
        fn fetchType(cx: *Call, v: Val, x: Value) Fail!void {
            const what = if (cx.asks_trait) "a trait" else "a struct";
            const d = L.typeAt(cx.on, v) orelse return wanted(cx, what, v);
            const named = cx.core.unit.decl(d);
            if ((named.kind == .trait) != cx.asks_trait) return cx.fail("expected {s}, not {s}", .{ what, named.name });
            cx.of = d;
            @as(*Skry.TypeId, @ptrCast(@alignCast(x.ptr))).* = .{ .name = .from(named.name), .hash = named.hash };
        }

        /// What a call gave at `x`, null for nothing, or its error raised.
        pub fn give(cx: *Call, name: []const u8, x: Value) Fail!?Val {
            switch (x.kind()) {
                .void => return null,
                .error_union => {
                    const f = x.failure() catch |err| return cx.refuse(x, err);
                    if ((f.int() catch |err| return cx.refuse(x, err)) != 0) return raise(cx, name, (f.member() catch null) orelse "Failed");
                    return give(cx, name, x.payload() catch |err| return cx.refuse(x, err));
                },
                else => return try push(cx, x),
            }
        }

        /// The error called `err`, with its explanation.
        pub fn raise(cx: *Call, name: []const u8, err: []const u8) Fail {
            const said = cx.core.runtime.explanation(err);
            const a = cx.room.arena.allocator();
            cx.raised = .{ .in = a.dupe(u8, name) catch "", .err = err, .said = a.dupe(u8, said) catch "" };
            return if (said.len > 0) cx.fail("{s}: {s}: {s}", .{ name, err, said }) else cx.fail("{s}: {s}", .{ name, err });
        }

        /// A settled promise's value, or its error raised. `inner` is null for a `Done`.
        pub fn taken(cx: *Call, name: []const u8, inner: ?TypeId, promise: *const anyopaque) Fail!?Val {
            cx.owned = true;
            defer cx.owned = false;
            const t = inner orelse {
                const done: *const Skry.Done = @ptrCast(@alignCast(promise));
                done.take() catch |err| return raise(cx, name, failureName(err));
                return null;
            };
            const into = try zeroed(cx.scratch, cx.core.sizeOf(t));
            const p: *const AnyPromise = @ptrCast(@alignCast(promise));
            p.take(@ptrCast(into)) catch |err| return raise(cx, name, failureName(err));
            return give(cx, name, cx.core.valueAt(t, into));
        }

        /// `x` as a value of the script's language.
        pub fn push(cx: *Call, x: Value) Fail!Val {
            return pushed(cx, x) catch |err| switch (err) {
                error.OutOfMemory => error.OutOfMemory,
                error.Raise => error.Raise,
                else => |e| cx.refuse(x, e),
            };
        }

        const Walk = Fail || Value.Error;

        fn pushed(cx: *Call, x: Value) Walk!Val {
            const on = cx.on;
            const core = cx.core;
            const u = core.unit;
            switch (x.kind()) {
                .void => return L.nil(on),
                .bool => return L.boolean(on, try x.boolean()),
                .int => return number(cx, try x.int()),
                .float => return L.float(on, try x.float()),
                .string => {
                    try reach(cx, x.word(0), try x.len(), 1);
                    return L.text(on, try x.text() orelse "");
                },
                .cstring => {
                    const at: usize = @intCast(try x.address());
                    if (at == 0) return L.nil(on);
                    if (cx.in_game) return L.text(on, (core.memory.readText(at, 1 << 20) catch |err| return raise(cx, "its text", @errorName(err))));
                    return L.text(on, (try x.text()).?);
                },
                .osstring => {
                    const at: usize = @intCast(try x.address());
                    if (at == 0) return L.nil(on);
                    if (cx.in_game) return L.text(on, (core.memory.readText16(at, 1 << 20) catch |err| return raise(cx, "its text", @errorName(err))));
                    return L.text(on, try std.unicode.wtf16LeToWtf8Alloc(cx.scratch, (try x.text16()).?));
                },
                .pointer => {
                    const at: usize = @intCast(try x.address());
                    const child = u.resolved(cx.actual(u.resolved(x.type).pointer.child));
                    if (child == .decl) {
                        // A struct's is a view of it
                        if (core.isViewed(child.decl)) return if (at == 0) L.nil(on) else L.view(on, .{ .at = at, .type = child.decl });
                        if (isNative(u, child.decl)) return core.object(on, .{ .pair = .{ at, 0 }, .type = .{ .trait = child.decl }, .life = cx.life });
                    }
                    return number(cx, at);
                },
                .optional => return pushed(cx, try x.some() orelse return L.nil(on)),
                .slice => {
                    const child = cx.actual(u.resolved(x.type).slice.child);
                    const n: usize = @intCast(try x.len());
                    try reach(cx, x.word(0), n, core.sizeOf(child));
                    if (isByte(u, child)) return L.bytes(on, if (n == 0) "" else @as([*]const u8, @ptrFromInt(@as(usize, @intCast(x.word(0)))))[0..n]);
                    return pushList(cx, x, n);
                },
                .array => return pushList(cx, x, @intCast(try x.len())),
                .function => return core.object(on, .{ .pair = try pairOf(x), .type = .{ .function = x.type }, .of = cx.of, .owned = cx.owned, .life = cx.life }),
                .trait => {
                    const d = u.resolved(cx.actual(x.type)).decl;
                    if (isNative(u, d)) return error.WrongKind;
                    return core.object(on, .{ .pair = try pairOf(x), .type = .{ .trait = d }, .of = cx.ofTrait(d), .life = cx.life });
                },
                .@"enum", .error_set => return if (try x.member()) |m| L.text(on, m) else number(cx, try x.int()),
                .thin => return pushed(cx, try x.inner()),
                .bitfield => {
                    const fields = try x.fields();
                    const rec = L.record(on, fields.len);
                    errdefer L.discard(on, rec);
                    for (fields, 0..) |f, i| {
                        if (!f.only.contains(x.variant)) continue;
                        const n = try x.bits(@intCast(i));
                        const is_bool = f.type != null and u.resolved(f.type.?) == .bool;
                        L.recordPut(on, rec, try zeroEnded(cx, f.name), if (is_bool) L.boolean(on, n != 0) else try number(cx, n));
                    }
                    return rec;
                },
                .@"struct" => {
                    if (isBlob(u, x)) return pushBlob(cx, x);
                    const rec = L.record(on, (try x.fields()).len);
                    errdefer L.discard(on, rec);
                    try pushFields(cx, rec, x);
                    return rec;
                },
                .@"union" => {
                    // Only a tagged one says which it is
                    const tag = try x.base() orelse return error.WrongKind;
                    const name = try tag.member() orelse return error.WrongKind;
                    const i = try x.fieldIndex(name) orelse return L.text(on, name);
                    if ((try x.fields())[i].type == null) return L.text(on, name);
                    const rec = L.record(on, 1);
                    errdefer L.discard(on, rec);
                    L.recordPut(on, rec, try zeroEnded(cx, name), try pushed(cx, try x.field(i)));
                    return rec;
                },
                .error_union, .@"opaque" => return error.WrongKind,
            }
        }

        fn pushFields(cx: *Call, rec: Val, x: Value) Walk!void {
            if (try x.base()) |b| try pushFields(cx, rec, b);
            for (try x.fields(), 0..) |f, i| {
                if (!f.only.contains(x.variant) or f.type == null) continue;
                L.recordPut(cx.on, rec, try zeroEnded(cx, f.name), try pushed(cx, try x.field(@intCast(i))));
            }
        }

        fn pushList(cx: *Call, x: Value, n: usize) Walk!Val {
            const list = L.list(cx.on, n);
            errdefer L.discard(cx.on, list);
            for (0..n) |i| L.listPut(cx.on, list, i, try pushed(cx, try itemOf(cx, x, i)));
            return list;
        }

        /// Copies a blob's bytes, and frees it if the script owns it.
        fn pushBlob(cx: *Call, x: Value) Val {
            const blob: *const Skry.Blob = @ptrCast(@alignCast(x.ptr));
            const v = L.bytes(cx.on, blob.bytes.slice());
            if (cx.owned and blob.owner.table != null) blob.owner.drop();
            return v;
        }

        fn number(cx: *Call, n: i128) Fail!Val {
            if (std.math.cast(i64, n)) |v| return L.int(cx.on, v);
            if (std.math.cast(u64, n)) |v| return L.uint(cx.on, v);
            return cx.fail("{d} is too big for {s}", .{ n, L.name });
        }

        /// Whether `n` items of `size` at `at` can be read, when it's the game that says they're there.
        fn reach(cx: *Call, at: u64, n: u64, size: usize) Fail!void {
            if (!cx.in_game or n == 0) return;
            const len = std.math.cast(usize, std.math.mul(u64, n, size) catch std.math.maxInt(u64)) orelse std.math.maxInt(usize);
            if (!cx.core.memory.isReadable(@intCast(at), len)) return cx.fail("can't read 0x{x}", .{at});
        }

        /// `v` written to `x`, which is zeroed.
        pub fn fetch(cx: *Call, v: Val, x: Value) Fail!void {
            return fetchInto(cx, v, x, false);
        }

        /// Like `fetch`, but fields missing from a record stay unchanged.
        pub fn update(cx: *Call, v: Val, x: Value) Fail!void {
            return fetchInto(cx, v, x, true);
        }

        fn fetchInto(cx: *Call, v: Val, x: Value, partly: bool) Fail!void {
            return fetched(cx, v, x, partly) catch |err| switch (err) {
                error.OutOfMemory => error.OutOfMemory,
                error.Raise => error.Raise,
                else => |e| cx.refuse(x, e),
            };
        }

        fn fetched(cx: *Call, v: Val, x: Value, partly: bool) Walk!void {
            const on = cx.on;
            const core = cx.core;
            const u = core.unit;
            switch (x.kind()) {
                .void => {},
                .bool => {
                    if (!L.isBoolean(on, v)) return wanted(cx, "a boolean", v);
                    try x.setBool(L.truthy(on, v));
                },
                .int => {
                    const n = try integer(cx, v);
                    // A 64-bit one past a language's signed integers comes as a negative
                    x.setInt(n) catch |err| if (x.size() == 8 and n < 0) try x.setInt(@as(u64, @bitCast(n))) else return err;
                },
                .float => try x.setFloat(L.toFloat(on, v) orelse return wanted(cx, "a number", v)),
                .string, .cstring, .osstring => {
                    // Copied, as another task can drop it while this one calls
                    const s = try L.toText(on, v, cx.scratch) orelse return wanted(cx, "text", v);
                    try dyn.fill.text(cx.scratch, x, s);
                },
                .pointer => try x.setAddress(try pointerTo(cx, v, u.resolved(x.type).pointer.child)),
                .optional => {
                    if (L.isNil(on, v)) return x.setNone();
                    try fetched(cx, v, try x.setSome(), partly);
                },
                .slice => {
                    const child = cx.actual(u.resolved(x.type).slice.child);
                    if (isByte(u, child)) {
                        const s = try L.toBytes(on, v, cx.scratch) orelse return wanted(cx, "bytes", v);
                        return x.setSlice(@intFromPtr(s.ptr), s.len);
                    }
                    if (!L.isList(on, v)) return wanted(cx, L.list_name, v);
                    const n = L.listLen(on, v);
                    try x.setSlice(@intFromPtr(try dyn.fill.items(cx.scratch, x, child, n)), n);
                    try fetchItems(cx, v, x, n, false);
                },
                .array => {
                    if (!L.isList(on, v)) return wanted(cx, L.list_name, v);
                    const n = L.listLen(on, v);
                    if (n != try x.len()) return cx.fail("expected {d} items, not {d}", .{ try x.len(), n });
                    try fetchItems(cx, v, x, n, partly);
                },
                .function => {
                    if (L.objectAt(on, v)) |o| {
                        if (o.type != .function) return wanted(cx, "a function", v);
                        if (o.life.is_over) return isOver(cx, o);
                        if (!o.owned) return cx.fail("it's been given away, or doesn't belong to the script", .{});
                        // Whoever's handed it lets it go
                        Core.given(o);
                        return x.setPair(.{ .self = o.pair[0], .table = o.pair[1] });
                    }
                    const pair = try core.standIn(cx, v, .{ .function = x.type });
                    try x.setPair(.{ .self = pair[0], .table = pair[1] });
                },
                .trait => {
                    const d = u.resolved(cx.actual(x.type)).decl;
                    if (isNative(u, d)) return error.WrongKind;
                    const pair = if (L.objectAt(on, v)) |o| try asTrait(cx, o, d) else try core.standIn(cx, v, .{ .trait = d });
                    try x.setPair(.{ .self = pair[0], .table = pair[1] });
                },
                .@"enum", .error_set => {
                    if (!L.isString(on, v)) return x.setInt(try integer(cx, v));
                    const s = (try L.toText(on, v, cx.scratch)).?;
                    x.setMember(s) catch return cx.fail("{s} has no {s}", .{ u.decl(x.decl().?).name, s });
                },
                .thin => try fetched(cx, v, try x.inner(), partly),
                .bitfield => {
                    if (!L.isRecord(on, v)) return (try x.base()).?.setInt(try integer(cx, v));
                    for (try x.fields(), 0..) |f, i| {
                        if (!f.only.contains(x.variant)) continue;
                        const item = L.recordGet(on, v, try zeroEnded(cx, f.name));
                        defer L.drop(on, item);
                        if (L.isNil(on, item)) continue;
                        try x.setBits(@intCast(i), if (L.isBoolean(on, item)) @intFromBool(L.truthy(on, item)) else try integer(cx, item));
                    }
                },
                .@"struct" => {
                    if (isBlob(u, x)) return fetchBlob(cx, v, x);
                    if (L.viewAt(on, v)) |w| return copyView(cx, w, x);
                    // With every field left out, so may it be
                    if (!L.isNil(on, v) and !L.isRecord(on, v)) return cx.fail("expected {s} as a {s}, not {s}", .{ L.record_name, u.decl(x.decl().?).name, L.typeName(on, v) });
                    try fetchFields(cx, v, x, partly);
                },
                .@"union" => {
                    const tag = try x.base() orelse return error.WrongKind;
                    const named = u.decl(x.decl().?).name;
                    if (L.isString(on, v)) {
                        const s = (try L.toText(on, v, cx.scratch)).?;
                        tag.setMember(s) catch return cx.fail("{s} has no {s}", .{ named, s });
                        if (try x.fieldIndex(s)) |i| if ((try x.fields())[i].type != null) return cx.fail("{s}'s {s} needs a value", .{ named, s });
                        return;
                    }
                    if (!L.isRecord(on, v)) return wanted(cx, L.record_name, v);
                    for (try x.fields(), 0..) |f, i| {
                        if (f.type == null or !f.only.contains(x.variant)) continue;
                        const item = L.recordGet(on, v, try zeroEnded(cx, f.name));
                        defer L.drop(on, item);
                        if (L.isNil(on, item)) continue;
                        try tag.setMember(f.name);
                        return fetched(cx, item, try x.field(@intCast(i)), false);
                    }
                    return cx.fail("a {s} needs one of its members", .{named});
                },
                .error_union, .@"opaque" => return error.WrongKind,
            }
        }

        fn fetchItems(cx: *Call, v: Val, x: Value, n: usize, partly: bool) Walk!void {
            for (0..n) |i| {
                const item = L.listGet(cx.on, v, i);
                defer L.drop(cx.on, item);
                try fetched(cx, item, try itemOf(cx, x, i), partly);
            }
        }

        /// Item `i` of `x`, as its actual type.
        fn itemOf(cx: *Call, x: Value, i: usize) Value.Error!Value {
            const t = cx.core.unit.resolved(x.type);
            if (t != .slice or !cx.standsIn(t.slice.child)) return x.element(i);
            const to = cx.actual(t.slice.child);
            return cx.core.valueAt(to, @ptrFromInt(@as(usize, @intCast(x.word(0))) + i * cx.core.sizeOf(to)));
        }

        fn fetchFields(cx: *Call, v: Val, x: Value, partly: bool) Walk!void {
            const on = cx.on;
            const u = cx.core.unit;
            if (try x.base()) |b| try fetchFields(cx, v, b, partly);
            for (try x.fields(), 0..) |f, i| {
                if (!f.only.contains(x.variant) or f.type == null) continue;
                const to = try x.field(@intCast(i));
                if (!L.isNil(on, v)) {
                    const item = L.recordGet(on, v, try zeroEnded(cx, f.name));
                    defer L.drop(on, item);
                    if (!L.isNil(on, item)) {
                        fetchInto(cx, item, to, partly) catch |err| return if (err == error.Raise) cx.fail("{s}: {s}", .{ f.name, cx.message }) else err;
                        continue;
                    }
                }
                if (partly) continue;
                if (f.default) |d| {
                    dyn.fill.fill(cx.scratch, to, d) catch |err| return cx.refuse(to, err);
                } else if (u.resolved(f.type.?) != .optional) return cx.fail("a {s} needs its {s}", .{ u.decl(x.decl().?).name, f.name });
            }
        }

        /// What a view's of, read from the game's memory.
        fn copyView(cx: *Call, w: View, x: Value) Walk!void {
            const u = cx.core.unit;
            if (x.decl() != w.type) return cx.fail("expected a {s}, not a {s}", .{ u.decl(x.decl().?).name, u.decl(w.type).name });
            const mem = try Game.readMem(cx, w.at, @intCast(x.size()));
            @memcpy(x.ptr[0..mem.len], mem);
        }

        fn fetchBlob(cx: *Call, v: Val, x: Value) Walk!void {
            const s = try L.toBytes(cx.on, v, cx.scratch) orelse return wanted(cx, "bytes", v);
            const blob = cx.core.runtime.blob(s.len);
            if (blob.owner.table == null) return error.OutOfMemory;
            @memcpy(@constCast(blob.bytes.slice()), s);
            @as(*Skry.Blob, @ptrCast(@alignCast(x.ptr))).* = blob;
        }

        /// An address for a `*child`, from a view, object, integer, text or a copied record.
        fn pointerTo(cx: *Call, v: Val, to_any: TypeId) Walk!usize {
            const on = cx.on;
            const u = cx.core.unit;
            const child = cx.actual(to_any);
            if (L.viewAt(on, v)) |w| return w.at;
            if (L.objectAt(on, v)) |o| {
                if (o.type == .trait and isNative(u, o.type.trait)) return o.pair[0];
                return wanted(cx, "an address", v);
            }
            const to = u.resolved(child);
            if (to == .decl and cx.core.isLaidOut(to.decl) and L.isRecord(on, v)) {
                const x = try dyn.fill.make(cx.scratch, u, cx.core.variant, child);
                try fetched(cx, v, x, false);
                return @intFromPtr(x.ptr);
            }
            if (L.isString(on, v) and (isByte(u, child) or to == .utf8)) return @intFromPtr((try L.toText(on, v, cx.scratch)).?.ptr);
            return address(cx, v);
        }

        /// `o` as a `d`: itself, or a base of it.
        fn asTrait(cx: *Call, o: *const Object, d: DeclId) Fail![2]usize {
            const u = cx.core.unit;
            if (o.life.is_over) return isOver(cx, o);
            if (o.of != null and cx.ofTrait(d) != null and o.of != cx.of) return cx.fail("it belongs to a {s}, not a {s}", .{ u.decl(o.of.?).name, u.decl(cx.of.?).name });
            if (o.type == .trait and !isNative(u, o.type.trait)) if (baseSlot(u, o.type.trait, d, 0)) |at| return .{ o.pair[0], o.pair[1] + at * @sizeOf(usize) };
            return cx.fail("expected a {s}, not a {s}", .{ u.decl(d).name, cx.core.objectName(o) });
        }

        fn wanted(cx: *Call, what: []const u8, v: Val) Fail {
            if (L.isNil(cx.on, v)) return cx.fail("expected {s}", .{what});
            return cx.fail("expected {s}, not {s}", .{ what, L.typeName(cx.on, v) });
        }

        pub fn integer(cx: *Call, v: Val) Fail!i64 {
            return L.toInt(cx.on, v) orelse wanted(cx, "an integer", v);
        }

        /// An address: a view's, or an integer.
        pub fn address(cx: *Call, v: Val) Fail!usize {
            if (L.viewAt(cx.on, v)) |w| return w.at;
            const n: u64 = @bitCast(L.toInt(cx.on, v) orelse return wanted(cx, "an address", v));
            return std.math.cast(usize, n) orelse cx.fail("0x{x} isn't a valid address", .{n});
        }

        fn zeroEnded(cx: *Call, s: []const u8) error{OutOfMemory}![*:0]const u8 {
            return (try cx.room.arena.allocator().dupeSentinel(u8, s, 0)).ptr;
        }

        fn typeText(cx: *Call, t: TypeId) error{OutOfMemory}![]const u8 {
            const u = cx.core.unit;
            const a = cx.room.arena.allocator();
            return switch (u.typeOf(t)) {
                .int => |i| std.fmt.allocPrint(a, "{c}{d}", .{ @as(u8, if (i.signed) 'i' else 'u'), i.bits }),
                .float => |b| std.fmt.allocPrint(a, "f{d}", .{b}),
                .decl => |d| u.decl(d).name,
                .function => "a function",
                inline else => |_, tag| @tagName(tag),
            };
        }
    };
}

fn isNamed(u: *const Unit, t: TypeId, name: []const u8) bool {
    const to = u.resolved(t);
    return to == .decl and std.mem.eql(u8, u.decl(to.decl).name, name);
}

/// What `t` points at: a lent `T`, or where a result's to go.
fn lentOf(u: *const Unit, t: TypeId) TypeId {
    return switch (u.resolved(t)) {
        .optional => |child| u.resolved(child).pointer.child,
        .pointer => |p| p.child,
        else => unreachable,
    };
}

/// Without its namespace.
pub fn lastName(name: []const u8) []const u8 {
    return name[if (std.mem.findScalarLast(u8, name, '.')) |dot| dot + 1 else 0..];
}

/// A trait's function, its place in the table, and which trait declares it.
pub const Method = struct {
    method: *const Unit.Trait.Method,
    slot: u32,
    trait: DeclId,
};

/// Every method of `d`, then its bases'. Skry traits nest each base's table, while COM and Virtual ones continue it.
pub fn methodsOf(a: Allocator, u: *const Unit, d: DeclId, variant: usize) error{OutOfMemory}![]const Method {
    var out: std.ArrayList(Method) = .empty;
    try addMethods(a, u, d, variant, 0, &out);
    return out.items;
}

fn addMethods(a: Allocator, u: *const Unit, d: DeclId, variant: usize, at: u32, out: *std.ArrayList(Method)) error{OutOfMemory}!void {
    const t = u.decl(d).kind.trait;
    for (t.functions) |*m| {
        if (m.only.contains(variant)) try out.append(a, .{ .method = m, .slot = if (t.dispatch == .object) at + m.slot else m.slot, .trait = d });
    }
    var next = at;
    for (t.bases) |b| {
        const bd = u.resolved(b).decl;
        try addMethods(a, u, bd, variant, next, out);
        next += u.decl(bd).kind.trait.slots;
    }
}

/// `d`'s slot of `Skry.Owned.drop`, if it's owned.
fn dropSlot(u: *const Unit, d: DeclId) ?u32 {
    const owned = u.find("Skry.Owned") orelse return null;
    return (baseSlot(u, d, owned, 0) orelse return null) + u.decl(owned).kind.trait.functions[0].slot;
}

/// Where `base`'s table is in Skry trait `d`'s, if it's it or a base of it.
fn baseSlot(u: *const Unit, d: DeclId, base: DeclId, at: u32) ?u32 {
    if (d == base) return at;
    var next = at;
    for (u.decl(d).kind.trait.bases) |b| {
        const bd = u.resolved(b).decl;
        if (baseSlot(u, bd, base, next)) |s| return s;
        next += u.decl(bd).kind.trait.slots;
    }
    return null;
}

/// A promise's result type, null inside for `Done`. Null if `t` isn't a promise.
pub fn promised(u: *const Unit, t: TypeId) ??TypeId {
    const d = switch (u.resolved(t)) {
        .decl => |d| d,
        else => return null,
    };
    const x = u.decl(d);
    if (std.mem.eql(u8, x.name, "Skry.Done")) return @as(?TypeId, null);
    const i = x.instance orelse return null;
    if (!std.mem.eql(u8, u.decl(i.of).name, "Skry.Promise")) return null;
    return i.args[0].type;
}

/// Whether `d` is a COM or Virtual trait, whose objects are a single address.
pub fn isNative(u: *const Unit, d: DeclId) bool {
    return switch (u.decl(d).kind) {
        .trait => |t| t.dispatch != .object,
        else => false,
    };
}

fn isBlob(u: *const Unit, x: Value) bool {
    return std.mem.eql(u8, u.decl(x.decl().?).name, "Skry.Blob");
}

fn isByte(u: *const Unit, t: TypeId) bool {
    const c = u.resolved(t);
    return c == .int and c.int.bits == 8 and !c.int.signed;
}

fn pairOf(x: Value) Value.Error![2]usize {
    const p = try x.pair();
    return .{ @intCast(p.self), @intCast(p.table) };
}

/// `n` zeroed bytes, aligned for any value.
pub fn zeroed(a: Allocator, n: usize) error{OutOfMemory}!*anyopaque {
    const mem = try a.alignedAlloc(u8, .@"16", @max(n, 16));
    @memset(mem, 0);
    return mem.ptr;
}

/// The error a wait raises as its task, or what it waits for, is cancelled.
pub const cancelled = "Cancelled";

fn failureName(err: anyerror) []const u8 {
    return if (err == error.cancelled) cancelled else @errorName(err);
}

/// An error of a set, as a call raised it.
pub const Raised = struct {
    /// The call it came from.
    in: []const u8,

    err: []const u8,

    /// Its explanation, if it has one.
    said: []const u8,
};

/// `name` if it's in `set`, else `Failed` or the first, saying `name` too.
pub fn errorNamed(a: Allocator, u: *const Unit, set: TypeId, name: []const u8, said: []const u8) error{OutOfMemory}!Named {
    const members = u.decl(u.resolved(set).decl).kind.error_set.members;
    for (members) |m| if (std.mem.eql(u8, m.name, name)) return .{ .name = m.name, .said = said };
    const whole = if (said.len > 0) try std.fmt.allocPrint(a, "{s}: {s}", .{ name, said }) else name;
    for (members) |m| if (std.mem.eql(u8, m.name, "Failed")) return .{ .name = m.name, .said = whole };
    return .{ .name = members[0].name, .said = whole };
}

/// A member of an error set, and what's said about it.
pub const Named = struct { name: []const u8, said: []const u8 };

/// The error in `set` that `text` starts with, like `Name` or `Name: explanation`. Defaults to `Failed`, or the first.
pub fn errorOf(u: *const Unit, set: TypeId, text: []const u8) Named {
    const members = u.decl(u.resolved(set).decl).kind.error_set.members;
    for (members) |m| if (std.mem.startsWith(u8, text, m.name)) {
        const rest = text[m.name.len..];
        if (rest.len == 0) return .{ .name = m.name, .said = "" };
        if (std.mem.startsWith(u8, rest, ": ")) return .{ .name = m.name, .said = rest[2..] };
    };
    for (members) |m| if (std.mem.eql(u8, m.name, "Failed")) return .{ .name = m.name, .said = text };
    return .{ .name = members[0].name, .said = text };
}

/// `text` without a `file:line: ` before it.
pub fn withoutPosition(text: []const u8) []const u8 {
    const at = std.mem.indexOf(u8, text, ": ") orelse return text;
    const head = text[0..at];
    const colon = std.mem.lastIndexOfScalar(u8, head, ':') orelse return text;
    if (colon + 1 < head.len and std.ascii.isDigit(head[colon + 1])) return text[at + 2 ..];
    return text;
}

test {
    _ = params;
    _ = parts;
    _ = runner;
    _ = typed;
    _ = @import("names.zig");
    _ = @import("repl.zig");
}

test "an error names its set's, past a position" {
    try std.testing.expectEqualStrings("Missing: gone", withoutPosition("main.lua:3: Missing: gone"));
    try std.testing.expectEqualStrings("Missing: x:1", withoutPosition("Missing: x:1"));
}
