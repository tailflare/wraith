//! Game code for script languages: finding names, reading and writing statics and fields, and calling functions. The language wraps the results in its own objects.

const std = @import("std");
const lang = @import("skry_lang");
const dyn = @import("skry_dyn");
const wraith = @import("wraith");
const script = @import("root.zig");
const sdk = @import("sdk.zig");

const Unit = lang.Unit;
const DeclId = Unit.DeclId;
const Fail = script.Fail;
const View = script.View;

pub fn Game(comptime S: type, comptime L: type) type {
    return struct {
        const Call = S.Call;

        /// What a name is: a value just read, or one to wrap. Names are good as long as the script.
        pub const Part = union(enum) {
            value: L.Value,
            function: DeclId,

            /// A struct or trait itself.
            type: DeclId,

            space: []const u8,

            /// `addresses` in a namespace.
            addresses: []const u8,

            /// A struct's `at`, which views memory as it.
            at: DeclId,
        };

        /// The top namespaces with anything a script can use. Each is a global.
        pub fn tops(core: *S.Core, a: std.mem.Allocator) error{OutOfMemory}![]const []const u8 {
            var out: std.ArrayList([]const u8) = .empty;
            var it = core.spaces.keyIterator();
            while (it.next()) |n| if (std.mem.indexOfScalar(u8, n.*, '.') == null) try out.append(a, n.*);
            return out.items;
        }

        /// `space.key`.
        pub fn inSpace(cx: *Call, space: []const u8, key: []const u8) Fail!?Part {
            const core = cx.core;
            const full = try std.fmt.allocPrint(cx.scratch, "{s}.{s}", .{ space, key });
            if (core.names.get(full)) |d| if (try partOf(cx, d)) |p| return p;
            if (core.spaces.getKey(full)) |same| return .{ .space = same };
            if (std.mem.eql(u8, key, "addresses")) return .{ .addresses = core.spaces.getKey(space) orelse return null };
            return null;
        }

        pub fn partOf(cx: *Call, d: DeclId) Fail!?Part {
            const core = cx.core;
            const u = core.unit;
            // A view has it, by its field's name
            if (sdk.isOfField(u, d)) return null;
            return switch (u.decl(d).kind) {
                .constant => |k| .{ .value = blk: {
                    const x = try dyn.fill.make(cx.scratch, u, core.variant, k.type);
                    dyn.fill.fill(cx.scratch, x, k.value) catch |err| return cx.refuse(x, err);
                    break :blk try S.push(cx, x);
                } },
                .function => .{ .function = d },
                .static => .{ .value = try readStatic(cx, d) },
                .alias => |t| switch (u.resolved(t)) {
                    .decl => |to| if (core.isType(to)) .{ .type = to } else null,
                    else => null,
                },
                else => if (core.isType(d)) .{ .type = d } else null,
            };
        }

        /// `space.key = v`, for a static.
        pub fn setInSpace(cx: *Call, space: []const u8, key: []const u8, v: L.Value) Fail!void {
            const core = cx.core;
            const full = try std.fmt.allocPrint(cx.scratch, "{s}.{s}", .{ space, key });
            const d = core.names.get(full) orelse return cx.fail("can't find {s}", .{full});
            if (core.unit.decl(d).kind != .static) return cx.fail("{s} isn't a static", .{full});
            try setStatic(cx, d, v);
        }

        pub fn setStatic(cx: *Call, d: DeclId, v: L.Value) Fail!void {
            const x = cx.core.unit.decl(d);
            const t = x.kind.static.type;
            if (cx.core.unit.resolved(t) == .void) return cx.fail("{s} has no type, so it can't be set", .{x.name});
            try write(cx, t, try addressOf(cx, d), v);
        }

        /// `T.key`: what every struct or trait has, then what it declares.
        pub fn inType(cx: *Call, d: DeclId, key: []const u8) Fail!?Part {
            const x = cx.core.unit.decl(d);
            const is_struct = x.kind != .trait;
            if (is_struct and std.mem.eql(u8, key, "at")) return .{ .at = d };
            if (cx.core.isLaidOut(d) and std.mem.eql(u8, key, "size")) return .{ .value = L.uint(cx.on, x.layout[cx.core.variant].?.size) };
            if (std.mem.eql(u8, key, "name")) return .{ .value = L.text(cx.on, x.name) };
            if (try inSpace(cx, x.name, key)) |p| return p;
            if (std.mem.eql(u8, key, "addresses")) return .{ .addresses = x.name };
            return partOf(cx, try cx.core.memberOf(cx.scratch, d, key) orelse return null);
        }

        /// `T.at(v)`: where a view of `T` is, from a view or an address. Null for nil or 0.
        pub fn viewOf(cx: *Call, v: L.Value) Fail!?usize {
            if (L.isNil(cx.on, v)) return null;
            const at = try S.address(cx, v);
            return if (at == 0) null else at;
        }

        /// `view.key`: a field's value, or a view of a nested struct.
        pub fn inView(cx: *Call, view: View, key: []const u8) Fail!?L.Value {
            const f = try fieldOf(cx, view, key) orelse return null;
            return if (f.mask != 0) L.boolean(cx.on, (try readMem(cx, f.at, 1))[0] & f.mask != 0) else if (f.is_inside) L.view(cx.on, .{ .at = f.at, .type = cx.core.unit.resolved(cx.core.unit.resolved(f.type).pointer.child).decl }) else try read(cx, f.type, f.at, f.count);
        }

        /// `view.key` when it's not a field: the type's function `key` taking `this`.
        pub fn methodOf(cx: *Call, view: View, key: []const u8) Fail!?DeclId {
            const u = cx.core.unit;
            const d = try cx.core.memberOf(cx.scratch, view.type, key) orelse return null;
            const sig = switch (u.decl(d).kind) {
                .function => |f| f.signature,
                else => return null,
            };
            return if (sig.params.len > 0 and std.mem.eql(u8, sig.params[0].name, "this")) d else null;
        }

        /// `view.key = v`. Fields missing from a record stay unchanged.
        pub fn setInView(cx: *Call, view: View, key: []const u8, v: L.Value) Fail!void {
            const f = try fieldOf(cx, view, key) orelse return cx.fail("{s} has no field {s}", .{ cx.core.unit.decl(view.type).name, key });
            if (f.count != null or f.is_inside) return cx.fail("can't set all of {s} at once", .{key});
            if (f.mask != 0) {
                var to = [1]u8{0};
                try S.update(cx, v, cx.core.valueAt(f.type, &to));
                const now = try readMem(cx, f.at, 1);
                now[0] = if (to[0] != 0) now[0] | f.mask else now[0] & ~f.mask;
                return writeMem(cx, f.at, now);
            }
            try write(cx, f.type, f.at, v);
        }

        /// `f(args)`.
        pub fn callFunction(cx: *Call, d: DeclId, args: L.Args) Fail!L.Ret {
            const x = cx.core.unit.decl(d);
            const f = x.kind.function;
            const plan = try cx.core.planOf(cx, x.name, .{ .function = d }, f.signature, .object);
            const found = if (f.found == .slot) null else try addressOf(cx, d);
            const given = try S.marshal(cx, x.name, f.signature, null, args);
            const at = found orelse try inTable(cx, x, @as(*const usize, @ptrCast(@alignCast(given[0]))).*);
            return callGiven(cx, x.name, f.signature, plan, at, given);
        }

        /// The game's function at `at`.
        pub fn callAt(cx: *Call, name: []const u8, sig: Unit.Signature, plan: *const dyn.Plan, at: usize, args: L.Args) Fail!L.Ret {
            return callGiven(cx, name, sig, plan, at, try S.marshal(cx, name, sig, null, args));
        }

        fn callGiven(cx: *Call, name: []const u8, sig: Unit.Signature, plan: *const dyn.Plan, at: usize, given: []const *const anyopaque) Fail!L.Ret {
            // What it gives is the game's word
            cx.in_game = true;
            defer cx.in_game = false;
            return S.call(cx, name, sig, plan, at, given);
        }

        /// Where `object`'s own table has function `x`.
        fn inTable(cx: *Call, x: *const Unit.Decl, object: usize) Fail!usize {
            const n = x.kind.function.found.slot.on(x.*, cx.core.variant) orelse return cx.fail("{s} isn't on this platform", .{x.name});
            const table = try readWord(cx, object);
            return readWord(cx, table +% n * @sizeOf(usize));
        }

        fn readWord(cx: *Call, at: usize) Fail!usize {
            return std.mem.bytesToValue(usize, (try readMem(cx, at, @sizeOf(usize)))[0..@sizeOf(usize)]);
        }

        /// Function `d` as a hook on it is.
        pub fn signatureOf(core: *const S.Core, d: DeclId) Unit.Signature {
            return script.hookedSignature(core.unit, d);
        }

        /// `space.addresses.key`, if it can be found.
        pub fn located(cx: *Call, space: []const u8, key: []const u8) Fail!?DeclId {
            const core = cx.core;
            const found = if (core.names.get(space)) |t| try core.memberOf(cx.scratch, t, key) else core.names.get(try std.fmt.allocPrint(cx.scratch, "{s}.{s}", .{ space, key }));
            const d = found orelse return null;
            return switch (core.unit.decl(d).kind) {
                .function, .static => d,
                else => null,
            };
        }

        /// Where function or static `d` is.
        pub fn addressOf(cx: *Call, d: DeclId) Fail!usize {
            const core = cx.core;
            const x = core.unit.decl(d);
            switch (switch (x.kind) {
                .function => |f| f.found,
                .static => |s| s.found,
                else => unreachable,
            }) {
                .@"export" => |e| {
                    const n = exportOf(e, core.variant) orelse return cx.fail("{s} isn't on this platform", .{x.name});
                    return core.memory.exported(n.library, n.symbol) catch |err| S.raise(cx, x.name, @errorName(err));
                },
                .located => |i| {
                    const at = x.attributes[i];
                    const scheme = core.unit.decl(at.decl).name;
                    if (!std.mem.eql(u8, scheme, "Wraith.At")) return find(cx, x.name);
                    if (!core.named.contains(d)) {
                        const text = (at.arg(0, core.variant) orelse return cx.fail("{s} isn't on this platform", .{x.name})).string;
                        try core.named.put(core.gpa, d, {});
                        core.addresses.add(x.name, text);
                    }
                    return core.addresses.get(x.name) catch |err| S.raise(cx, x.name, @errorName(err));
                },
                .table => return cx.fail("{s} needs its namespace's loader, which {s} can't use yet", .{ x.name, L.name }),
                .entry => return cx.fail("{s} is what a binary exports, not something to call", .{x.name}),
                .slot => return cx.fail("{s} is in each object's table, so it has no address of its own", .{x.name}),
                .field => unreachable,
                .given => return find(cx, x.name),
                .made => {
                    if (S.Hooks.madeAt(core, d)) |at| return at;
                    return find(cx, x.name);
                },
            }
        }

        /// The address of `name`, with the lock released, as it may have to run another file.
        fn find(cx: *Call, name: []const u8) Fail!usize {
            const core = cx.core;
            const lent = L.letGo(core);
            const there = core.source.located(name) catch |err| blk: {
                const said = core.runtime.explanation(@errorName(err));
                break :blk cx.fail("{s}", .{if (said.len > 0) said else @errorName(err)});
            };
            L.takeBack(core, lent);
            return there;
        }

        /// A view as text, in `a`: its struct's name and where it is.
        pub fn viewText(core: *const S.Core, a: std.mem.Allocator, view: View) error{OutOfMemory}![]u8 {
            return std.fmt.allocPrint(a, "{s} 0x{x}", .{ core.unit.decl(view.type).name, view.at });
        }

        /// `len` bytes of the game's, copied.
        pub fn readMem(cx: *Call, at: usize, len: usize) Fail![]u8 {
            const mem: []u8 = @as([*]u8, @ptrCast(try script.zeroed(cx.scratch, len)))[0..len];
            cx.core.memory.read(at, mem) catch |err| return S.raise(cx, "can't read it", @errorName(err));
            return mem;
        }

        fn writeMem(cx: *Call, at: usize, bytes: []const u8) Fail!void {
            cx.core.memory.write(at, bytes) catch |err| return S.raise(cx, "can't write it", @errorName(err));
        }

        const FieldAt = struct {
            at: usize,
            type: Unit.TypeId,

            /// A counted array's length.
            count: ?u64 = null,

            /// Its bit, for a bool that's only one.
            mask: u8 = 0,

            /// It's an opaque, only pointed at.
            is_inside: bool = false,
        };

        /// Field `name` of an opaque.
        fn fieldIn(cx: *Call, view: View, name: []const u8) Fail!?FieldAt {
            const u = cx.core.unit;
            const get = u.decl(try cx.core.memberOf(cx.scratch, view.type, name) orelse return null);
            if (get.kind != .function or get.kind.function.found != .field) return null;
            const field = get.kind.function.found.field;
            if (field.does == .sets) return null;
            const at = try addressOf(cx, field.place);
            if (at == 0) return cx.fail("can't find {s}", .{get.name});
            const place: *const wraith.Skry.FieldPlace = @ptrFromInt(at);
            return .{ .at = view.at +% place.offset, .type = get.kind.function.signature.ret, .mask = place.mask, .is_inside = field.does == .points };
        }

        /// Field `name` of what `view`'s of, or of a base, which is first.
        fn fieldOf(cx: *Call, view: View, name: []const u8) Fail!?FieldAt {
            const u = cx.core.unit;
            const v = cx.core.variant;
            var d = view.type;
            while (true) {
                const x = u.decl(d);
                const c = switch (x.kind) {
                    .@"struct", .@"union" => |c| c,
                    .@"opaque" => return fieldIn(cx, view, name),
                    else => return null,
                };
                for (x.layout[v].?.fields) |p| {
                    const f = c.fields[p.field];
                    if (!f.only.contains(v) or !std.mem.eql(u8, f.name, name)) continue;
                    const counted: ?[]const u8 = switch (u.resolved(f.type.?)) {
                        .array => |arr| arr.count,
                        else => null,
                    };
                    var out: FieldAt = .{ .at = view.at +% @as(usize, @intCast(p.offset)), .type = f.type.?, .count = null };
                    if (counted) |sibling| {
                        const n = (try fieldOf(cx, .{ .at = view.at, .type = d }, sibling)).?;
                        const mem = try readMem(cx, n.at, cx.core.sizeOf(n.type));
                        out.count = std.math.cast(u64, cx.core.valueAt(n.type, mem.ptr).int() catch 0) orelse 0;
                    }
                    return out;
                }
                if (x.kind != .@"struct") return null;
                d = u.resolved(c.base orelse return null).decl;
            }
        }

        /// The value at `at`: a view for a struct, or read for anything else.
        fn read(cx: *Call, t: Unit.TypeId, at: usize, count: ?u64) Fail!L.Value {
            const core = cx.core;
            switch (core.unit.resolved(t)) {
                .decl => |d| if (core.isLaidOut(d)) return L.view(cx.on, .{ .at = at, .type = d }),
                .array => |arr| if (count) |n| {
                    const size = std.math.cast(usize, std.math.mul(u64, n, core.sizeOf(arr.child)) catch std.math.maxInt(u64)) orelse return cx.fail("it's too big to read", .{});
                    var x = core.valueAt(t, (try readMem(cx, at, size)).ptr);
                    x.count = n;
                    return pushGame(cx, x);
                },
                else => {},
            }
            return pushGame(cx, core.valueAt(t, (try readMem(cx, at, core.sizeOf(t))).ptr));
        }

        fn pushGame(cx: *Call, x: script.Value) Fail!L.Value {
            cx.in_game = true;
            defer cx.in_game = false;
            return S.push(cx, x);
        }

        fn write(cx: *Call, t: Unit.TypeId, at: usize, v: L.Value) Fail!void {
            const mem = try readMem(cx, at, cx.core.sizeOf(t));
            try S.update(cx, v, cx.core.valueAt(t, mem.ptr));
            try writeMem(cx, at, mem);
            cx.handOver();
        }

        fn readStatic(cx: *Call, d: DeclId) Fail!L.Value {
            const s = cx.core.unit.decl(d).kind.static;
            const at = try addressOf(cx, d);
            // Only a place, so it's where it is
            if (cx.core.unit.resolved(s.type) == .void) return L.uint(cx.on, at);
            // The game hasn't made it yet
            if (s.instance and at == 0) return L.nil(cx.on);
            return read(cx, s.type, at, null);
        }
    };
}

/// `e` on `variant`: the one that says, else the one for the rest.
fn exportOf(e: Unit.Export, variant: usize) ?Unit.Export.Name {
    var rest: ?Unit.Export.Name = null;
    for (e.names) |n| if (n.when) |w| {
        if (w.contains(variant)) return n;
    } else {
        rest = n;
    };
    return rest;
}
