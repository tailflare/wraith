//! What a member of a game's object is to a component, by its `Maps`, and how it's read and written.

const std = @import("std");
const os = @import("lib_os");
const mem = @import("host_mem");
const lang = @import("skry_lang");
const dyn = @import("skry_dyn");
const wraith = @import("wraith");
const rt = @import("skry_rt_zig");
const Locating = @import("../Locating.zig");
const Seen = @import("../PluginSkry.zig").Checked.Seen;
const W = wraith.Wraith;
const Unit = lang.Unit;
const Value = dyn.Value;
const Allocator = std.mem.Allocator;

const Mapping = @This();

/// In full, for messages.
name: []const u8,

/// The object's type.
of: Unit.DeclId,

/// The component, and its field, or empty for all of it.
to: Unit.DeclId,
path: []const u32,

get: ?Access = null,
set: ?Access = null,
read: ?*Call = null,
write: ?*Call = null,

/// Whether it counts.
when: ?Access = null,

/// Its type's, called once all that's written of the component is.
after: ?*Call = null,

/// How a member is reached, and its type.
const Access = struct {
    type: Unit.TypeId,
    how: union(enum) {
        offset: u64,

        /// An opaque's field, by its `FieldPlace`.
        place: *Symbol,

        /// One that's an opaque itself, so it's its address.
        inside: *Symbol,

        call: *Call,
    },
};

/// It outlives the plugin's code, which can have its slot.
const Symbol = struct { decl: Unit.DeclId, slot: usize = 0 };

const Call = struct {
    at: Symbol,
    signature: Unit.Signature,
    plan: dyn.Plan,
    args: []const Arg,
    is_given: bool,

    /// What each argument gets.
    const Arg = enum { object, entity, value };

    fn value(c: *const Call) ?Unit.TypeId {
        for (c.args, c.signature.params) |arg, p| if (arg == .value) return p.type;
        return null;
    }
};

/// One object of an entity's.
pub const On = struct {
    seen: Seen,
    locating: *Locating,
    runtime: rt.Runtime,

    /// For one call of `load` or `store`.
    a: Allocator,

    object: usize,
    entity: W.EntityId,

    /// Why it failed, in `a`.
    why: []const u8 = "",

    fn get(on: *On, from: Access) Error!?Value {
        const u = on.seen.unit;
        const place = switch (from.how) {
            .call => |c| return on.call(c, null),
            else => on.placeOf(from) orelse return null,
        };
        const out = try dyn.fill.make(on.a, u, on.seen.variant, from.type);
        if (from.how == .inside) {
            out.setAddress(place.offset) catch unreachable;
            return out;
        }
        if (!os.memory.readSafe(place.offset, out.ptr[0..@intCast(out.size())])) return null;
        if (place.mask != 0) out.ptr[0] = @intFromBool(out.ptr[0] & place.mask != 0);
        return out;
    }

    /// Changes only the bytes that differ, as the rest may be the game's to change.
    fn put(on: *On, to: Access, value: Value) Error!void {
        if (to.how == .call) {
            _ = try on.call(to.how.call, value);
            return;
        }
        const place = on.placeOf(to) orelse return on.fail("it isn't there", .{});
        const bytes = value.ptr[0..@intCast(value.size())];
        const now = try on.a.alloc(u8, bytes.len);
        if (!os.memory.readSafe(place.offset, now)) return on.fail("it's gone right now", .{});
        if (place.mask != 0) bytes[0] = if (bytes[0] != 0) now[0] | place.mask else now[0] & ~place.mask;
        const first = std.mem.findDiff(u8, now, bytes) orelse return;
        var end = bytes.len;
        while (now[end - 1] == bytes[end - 1]) end -= 1;
        if (!os.memory.writeSafe(place.offset + first, bytes[first..end])) return on.fail("it can't be written", .{});
    }

    /// What `c` gives, without its error. Null if it isn't there, or has nothing to call it with.
    fn call(on: *On, c: *Call, value: ?Value) Error!?Value {
        const u = on.seen.unit;
        const d = u.decl(c.at.decl);
        const at = switch (d.kind.function.found) {
            .slot => |s| mem.Address.at(on.object).vtable(s.on(d.*, on.seen.variant) orelse 0).unwrap() catch return on.fail("it's gone right now", .{}),
            else => on.locating.address(on.seen, c.at.decl, &c.at.slot) orelse 0,
        };
        if (at == 0) return on.fail("can't find {s}", .{d.name});
        const args = try on.a.alloc(*const anyopaque, c.args.len);
        for (c.args, c.signature.params, args) |arg, p, *to| to.* = switch (arg) {
            .object => &on.object,
            .entity => &on.entity,
            .value => blk: {
                const x = try dyn.fill.make(on.a, u, on.seen.variant, p.type);
                if (convert(x, value.?, null) != .done) return null;
                break :blk x.ptr;
            },
        };
        const out = try dyn.fill.make(on.a, u, on.seen.variant, c.signature.ret);
        on.locating.call(c.is_given, &c.plan, at, args, out.ptr);
        if (out.kind() != .error_union) return out;
        const failure = out.failure() catch unreachable;
        if ((failure.int() catch unreachable) == 0) return out.payload() catch unreachable;
        const name = (failure.member() catch null) orelse "Failed";
        const said = on.runtime.explanation(name);
        return on.fail("{s}", .{if (said.len > 0) said else name});
    }

    fn fail(on: *On, comptime fmt: []const u8, args: anytype) Error {
        on.why = std.fmt.allocPrint(on.a, fmt, args) catch |err| return err;
        return error.Failed;
    }

    const Place = struct { offset: usize, mask: u8 = 0 };

    /// Where a member in memory is, and its bit.
    fn placeOf(on: *On, x: Access) ?Place {
        const symbol = switch (x.how) {
            .offset => |n| return .{ .offset = on.object +% @as(usize, @intCast(n)) },
            .place, .inside => |s| s,
            .call => unreachable,
        };
        const at = on.locating.address(on.seen, symbol.decl, &symbol.slot) orelse 0;
        if (at == 0) return null;
        const place: *const wraith.Skry.FieldPlace = @ptrFromInt(at);
        return .{ .offset = on.object +% place.offset, .mask = place.mask };
    }
};

/// Null from what's asked isn't one.
pub const Error = error{ OutOfMemory, Failed };

/// Every one in `seen`, in `a`. Those that can't work are left out, with why in `problems`.
pub fn all(a: Allocator, seen: Seen, problems: *std.ArrayList([]const u8)) error{OutOfMemory}![]const Mapping {
    var f: Finding = .{ .a = a, .seen = seen, .problems = problems };
    const u = seen.unit;
    for (u.decls, 0..) |d, i| {
        const id: Unit.DeclId = @fromBackingInt(@intCast(i));
        switch (d.kind) {
            .@"struct" => |c| {
                const like = try f.like(d, c);
                if (like == null) try f.add(.{ .name = d.name, .of = id, .attributes = d.attributes });
                const layout = (if (seen.variant < d.layout.len) d.layout[seen.variant] else null) orelse continue;
                for (layout.fields) |p| {
                    const field = &c.fields[p.field];
                    const named: ?Unit.Named = if (u.attribute(field.attributes, "Wraith.Maps") != null) null else if (like) |l| try l.of(a, field.name) orelse continue else continue;
                    try f.add(.{ .name = try std.fmt.allocPrint(a, "{s}.{s}", .{ d.name, field.name }), .of = id, .attributes = field.attributes, .named = named, .is = .{ .type = field.type orelse continue, .how = .{ .offset = p.offset } } });
                }
            },
            .@"opaque" => if (!f.isOnlyAfter(d)) try f.add(.{ .name = d.name, .of = id, .attributes = d.attributes }),
            .function => |x| {
                if (u.attribute(d.attributes, "Wraith.Maps") == null) continue;
                const of = f.ownerOf(d.name) orelse {
                    try f.say(d.name, "isn't in the type of an object", .{});
                    continue;
                };
                const access, const sets = try f.function(id, x, of) orelse continue;
                try f.add(.{ .name = d.name, .of = of, .attributes = d.attributes, .is = access, .sets = sets });
            },
            else => {},
        }
    }
    const declared = f.out.items.len;
    if (declared > 0) for (0..u.decls.len) |i| try f.inherit(@fromBackingInt(@intCast(i)), declared);
    try f.addAfters();
    return f.out.items;
}

const Finding = struct {
    a: Allocator,
    seen: Seen,
    problems: *std.ArrayList([]const u8),
    out: std.ArrayList(Mapping) = .empty,

    const Member = struct {
        name: []const u8,
        of: Unit.DeclId,
        attributes: []const Unit.Attribute,

        /// What it's named like, if it has no `Maps`.
        named: ?Unit.Named = null,

        /// Null for the whole object.
        is: ?Access = null,

        /// It's a function that sets it.
        sets: bool = false,
    };

    fn say(f: *Finding, name: []const u8, comptime fmt: []const u8, args: anytype) error{OutOfMemory}!void {
        try f.problems.append(f.a, try std.fmt.allocPrint(f.a, "{s} can't be mapped: it " ++ fmt, .{name} ++ args));
    }

    /// The type a function called `name` is in.
    fn ownerOf(f: *const Finding, name: []const u8) ?Unit.DeclId {
        const u = f.seen.unit;
        const d = u.find(name[0 .. std.mem.lastIndexOfScalar(u8, name, '.') orelse return null]) orelse return null;
        return switch (u.decl(d).kind) {
            .@"opaque", .@"struct" => d,
            else => null,
        };
    }

    /// What a struct with `Maps` and no functions is like.
    const Like = struct {
        named: Unit.Named,
        fields: []const Unit.Field,

        /// Its fields that say what they map to.
        said: []const Unit.Named,

        /// The one a field called `name` maps to, unless another says it does.
        fn of(l: Like, a: Allocator, name: []const u8) error{OutOfMemory}!?Unit.Named {
            const field = for (l.fields) |x| {
                if (isNamedLike(x.name, name)) break x.name;
            } else return null;
            const path = try std.mem.concat(a, []const u8, &.{ l.named.fields, &.{field} });
            for (l.said) |x| if (x.decl == l.named.decl and x.fields.len == path.len) {
                if (for (x.fields, path) |p, q| {
                    if (!std.mem.eql(u8, p, q)) break false;
                } else true) return null;
            };
            return .{ .decl = l.named.decl, .fields = path };
        }
    };

    /// Null if it isn't mapped by its fields' names. What's wrong with what it names is for `add` to say.
    fn like(f: *Finding, d: Unit.Decl, c: Unit.Container) error{OutOfMemory}!?Like {
        const u = f.seen.unit;
        const x = u.attribute(d.attributes, "Wraith.Maps") orelse return null;
        for (1..4) |i| if (x.arg(@intCast(i), f.seen.variant)) |arg| if (arg == .name) return null;
        const named = (x.arg(0, f.seen.variant) orelse return null).name;
        if (u.attribute(u.decl(named.decl).attributes, "Wraith.Component") == null) return null;
        var fields = f.fieldsOf(u.decl(named.decl).type orelse return null) orelse return null;
        for (named.fields) |name| fields = for (fields) |field| {
            if (std.mem.eql(u8, field.name, name)) break f.fieldsOf(field.type orelse return null) orelse return null;
        } else return null;
        var said: std.ArrayList(Unit.Named) = .empty;
        for (c.fields) |field| {
            const its = u.attribute(field.attributes, "Wraith.Maps") orelse continue;
            if (its.arg(0, f.seen.variant)) |arg| try said.append(f.a, arg.name);
        }
        const out: Like = .{ .named = named, .fields = fields, .said = said.items };
        for (c.fields) |field| if (try out.of(f.a, field.name) != null) return out;
        if (said.items.len == 0) try f.say(d.name, "has no field named like one of {s}'s", .{u.decl(named.decl).name});
        return out;
    }

    fn fieldsOf(f: *const Finding, t: Unit.TypeId) ?[]const Unit.Field {
        const u = f.seen.unit;
        const to = u.resolved(t);
        return if (to == .decl and u.decl(to.decl).kind == .@"struct") u.decl(to.decl).kind.@"struct".fields else null;
    }

    /// Whether all `d`'s own `Maps` says is what's called after, as its members have the rest.
    fn isOnlyAfter(f: *const Finding, d: Unit.Decl) bool {
        const x = f.seen.unit.attribute(d.attributes, "Wraith.Maps") orelse return false;
        return f.functionIn(x, 4) != null and f.functionIn(x, 1) == null and f.functionIn(x, 2) == null;
    }

    /// Gives what each type maps to a component what's called after, its own or its nearest base's.
    fn addAfters(f: *Finding) error{OutOfMemory}!void {
        const u = f.seen.unit;
        for (u.decls, 0..) |d, i| {
            const id: Unit.DeclId = @fromBackingInt(@intCast(i));
            const x = u.attribute(d.attributes, "Wraith.Maps") orelse continue;
            const after = f.functionIn(x, 4) orelse continue;
            // A function's was said as it was added
            if (d.kind != .@"struct" and d.kind != .@"opaque") continue;
            const c = try f.call(after, id) orelse continue;
            if (c.value() != null) {
                try f.say(d.name, "has an `after` that takes a value", .{});
                continue;
            }
            const to = (x.arg(0, f.seen.variant) orelse continue).name.decl;
            var any = false;
            for (f.out.items) |*m| if (m.to == to and f.sayingAfter(m.of, to) == id) {
                m.after = c;
                any = true;
            };
            if (!any) try f.say(d.name, "has an `after`, but nothing in it maps to {s}", .{u.decl(to).name});
        }
    }

    /// The type whose `after` for component `to` counts for `of`.
    fn sayingAfter(f: *const Finding, of: Unit.DeclId, to: Unit.DeclId) ?Unit.DeclId {
        const u = f.seen.unit;
        var at: ?Unit.DeclId = of;
        while (at) |t| : (at = u.baseOf(t)) {
            const x = u.attribute(u.decl(t).attributes, "Wraith.Maps") orelse continue;
            if (f.functionIn(x, 4) != null) if (x.arg(0, f.seen.variant)) |arg| if (arg.name.decl == to) return t;
        }
        return null;
    }

    fn add(f: *Finding, m: Member) error{OutOfMemory}!void {
        const u = f.seen.unit;
        const written = u.attribute(m.attributes, "Wraith.Maps");
        if (written == null and m.named == null) return;
        const named = m.named orelse (written.?.arg(0, f.seen.variant) orelse return).name;
        const component = u.decl(named.decl);
        if (component.kind != .@"struct" or u.attribute(component.attributes, "Wraith.Component") == null) return f.say(m.name, "names {s}, which isn't a component", .{component.name});
        var to: Unit.TypeId = component.type.?;
        const path = try f.a.alloc(u32, named.fields.len);
        for (named.fields, path) |name, *index| {
            const t = u.resolved(to);
            if (t != .decl or u.decl(t.decl).kind != .@"struct") return f.say(m.name, "names part of what isn't a struct", .{});
            const c = u.decl(t.decl).kind.@"struct";
            index.* = for (c.fields, 0..) |field, i| {
                if (std.mem.eql(u8, field.name, name)) break @intCast(i);
            } else return f.say(m.name, "names a field of a base, which isn't supported", .{});
            to = c.fields[index.*].type.?;
        }
        var made: Mapping = .{ .name = m.name, .of = m.of, .to = named.decl, .path = path };
        if (m.is) |is| {
            if (m.sets) made.set = is else {
                made.get = is;
                if (is.how == .offset or is.how == .place) made.set = is;
            }
        }
        if (written) |x| {
            if (m.is != null and f.functionIn(x, 4) != null) try f.say(m.name, "has an `after`, which only a type can", .{});
            made.read = if (f.functionIn(x, 1)) |d| try f.call(d, m.of) orelse return else null;
            made.write = if (f.functionIn(x, 2)) |d| try f.call(d, m.of) orelse return else null;
            if (x.arg(3, f.seen.variant)) |arg| if (arg == .name) {
                made.when = try f.flag(arg.name, m.of) orelse return f.say(m.name, "has a `when` that isn't a bool of the same object", .{});
            };
        }
        if (try f.problemWith(&made, to)) |why| return f.say(m.name, "{s}", .{why});
        try f.out.append(f.a, made);
    }

    /// Why `m`, to a `to`, can't work, tried on zeros.
    fn problemWith(f: *Finding, m: *Mapping, to: Unit.TypeId) error{OutOfMemory}!?[]const u8 {
        const is_like = "isn't like what it maps to, so it needs a `read` and a `write`";
        if (m.get) |get| {
            if (m.read) |r| {
                const takes = r.value() orelse return "has a `read` that doesn't take it";
                if (!try f.goes(takes, get.type) or !try f.goes(to, r.signature.ret)) return "has a `read` for other types";
            } else if (!try f.goes(to, get.type)) return is_like;
        } else if (m.read) |r| {
            if (r.value() != null or !try f.goes(to, r.signature.ret)) return "has a `read` for other types";
        }
        if (m.set) |set| {
            if (m.write) |w| {
                const takes = w.value() orelse return "has a `write` that takes no value";
                if (!try f.goes(takes, to) or !try f.goes(set.type, w.signature.ret)) return "has a `write` for other types";
            } else if (m.read != null) {
                // Only read
                m.set = null;
            } else if (!try f.goes(set.type, to)) return is_like;
        } else if (m.write) |w| {
            const takes = w.value() orelse return "has a `write` that takes no value";
            if (!try f.goes(takes, to)) return "has a `write` for other types";
        }
        return if (m.get == null and m.set == null and m.read == null and m.write == null) "is a whole object, so it needs a `read`" else null;
    }

    fn goes(f: *Finding, to: Unit.TypeId, from: Unit.TypeId) error{OutOfMemory}!bool {
        const u = f.seen.unit;
        const v = f.seen.variant;
        return convert(try dyn.fill.make(f.a, u, v, to), try dyn.fill.make(f.a, u, v, from), null) != .cant;
    }

    /// The function the attribute's argument `i` names.
    fn functionIn(f: *const Finding, x: *const Unit.Attribute, i: u32) ?Unit.DeclId {
        const arg = x.arg(i, f.seen.variant) orelse return null;
        return if (arg == .name) arg.name.decl else null;
    }

    fn flag(f: *Finding, named: Unit.Named, of: Unit.DeclId) error{OutOfMemory}!?Access {
        const u = f.seen.unit;
        const d = u.decl(named.decl);
        const access: Access = switch (d.kind) {
            .function => |x| blk: {
                if (!f.comesFrom(of, f.ownerOf(d.name) orelse return null)) return null;
                const access, const sets = try f.function(named.decl, x, of) orelse return null;
                if (sets) return null;
                break :blk access;
            },
            .@"struct" => |c| blk: {
                if (!f.comesFrom(of, named.decl) or named.fields.len != 1) return null;
                for ((d.layout[f.seen.variant] orelse return null).fields) |p| if (std.mem.eql(u8, c.fields[p.field].name, named.fields[0])) break :blk .{ .type = c.fields[p.field].type orelse return null, .how = .{ .offset = p.offset } };
                return null;
            },
            else => return null,
        };
        return if (u.resolved(access.type) == .bool) access else null;
    }

    /// How function `id` reaches what it gets, or sets if true.
    fn function(f: *Finding, id: Unit.DeclId, x: Unit.Function, of: Unit.DeclId) error{OutOfMemory}!?struct { Access, bool } {
        switch (x.found) {
            .field => |field| {
                const symbol = try f.a.create(Symbol);
                symbol.* = .{ .decl = field.place };
                return .{ .{ .type = x.signature.ret, .how = if (field.does == .points) .{ .inside = symbol } else .{ .place = symbol } }, false };
            },
            else => {},
        }
        const c = try f.call(id, of) orelse return null;
        return if (c.value()) |t| .{ .{ .type = t, .how = .{ .call = c } }, true } else .{ .{ .type = x.signature.ret, .how = .{ .call = c } }, false };
    }

    /// Null, and says why, if `id` can't be called with one of `of`'s.
    fn call(f: *Finding, id: Unit.DeclId, of: Unit.DeclId) error{OutOfMemory}!?*Call {
        const u = f.seen.unit;
        const d = u.decl(id);
        if (d.kind != .function) {
            try f.say(d.name, "isn't a function", .{});
            return null;
        }
        const x = d.kind.function;
        switch (x.found) {
            .given, .located => {},
            .slot => |s| if (s.on(d.*, f.seen.variant) == null) return null,
            else => {
                try f.say(d.name, "has to be located, in its object's table, or given by the plugin's code", .{});
                return null;
            },
        }
        const args = try f.a.alloc(Call.Arg, x.signature.params.len);
        var values: u32 = 0;
        for (x.signature.params, args) |p, *arg| {
            arg.* = if (f.isObject(p.type, of)) .object else if (f.isEntity(p.type)) .entity else .value;
            if (arg.* == .value) values += 1;
        }
        const plan = dyn.Plan.function(f.a, u, x, f.seen.variant) catch |err| {
            if (err == error.OutOfMemory) return error.OutOfMemory;
            try f.say(d.name, "can't be called: {t}", .{err});
            return null;
        };
        if (values > 1 or x.signature.result != null) {
            try f.say(d.name, "takes more than the object, its entity and a value", .{});
            return null;
        }
        const made = try f.a.create(Call);
        made.* = .{ .at = .{ .decl = id }, .signature = x.signature, .plan = plan, .args = args, .is_given = x.found == .given };
        return made;
    }

    /// Whether `t` points at `of` or a base of it.
    fn isObject(f: *const Finding, t: Unit.TypeId, of: Unit.DeclId) bool {
        const u = f.seen.unit;
        const p = switch (u.resolved(t)) {
            .pointer => |p| u.resolved(p.child),
            else => return false,
        };
        return p == .decl and f.comesFrom(of, p.decl);
    }

    /// Whether `d` is `of` or a base of it.
    fn comesFrom(f: *const Finding, of: Unit.DeclId, d: Unit.DeclId) bool {
        var at: ?Unit.DeclId = of;
        while (at) |t| : (at = f.seen.unit.baseOf(t)) if (t == d) return true;
        return false;
    }

    /// What `d`'s bases map, unless it maps the same itself.
    fn inherit(f: *Finding, d: Unit.DeclId, declared: usize) error{OutOfMemory}!void {
        const u = f.seen.unit;
        const from = f.out.items.len;
        var at = u.baseOf(d);
        while (at) |base| : (at = u.baseOf(base)) for (0..declared) |i| {
            var m = f.out.items[i];
            if (m.of != base) continue;
            const had = for ([_][]const Mapping{ f.out.items[0..declared], f.out.items[from..] }) |some| {
                if (for (some) |x| {
                    if (x.of == d and x.to == m.to and std.mem.eql(u32, x.path, m.path) and (x.get == null) == (m.get == null)) break true;
                } else false) break true;
            } else false;
            if (had) continue;
            m.of = d;
            try f.out.append(f.a, m);
        };
    }

    fn isEntity(f: *const Finding, t: Unit.TypeId) bool {
        return @import("../settings/Field.zig").isEntity(f.seen.unit, t);
    }
};

/// Whether two names are the same but for case and underscores, like `tint_strength` and `tintStrength`.
fn isNamedLike(x: []const u8, y: []const u8) bool {
    var i: usize = 0;
    var j: usize = 0;
    while (true) {
        while (i < x.len and x[i] == '_') i += 1;
        while (j < y.len and y[j] == '_') j += 1;
        if (i == x.len or j == y.len) return i == x.len and j == y.len;
        if (std.ascii.toLower(x[i]) != std.ascii.toLower(y[j])) return false;
        i += 1;
        j += 1;
    }
}

/// Whether it's read at all.
pub fn isRead(m: *const Mapping) bool {
    return m.get != null or (m.set == null and m.read != null);
}

pub fn isWritten(m: *const Mapping) bool {
    return m.set != null or (m.get == null and m.write != null);
}

/// Whether it gives leaf `path` of its component.
pub fn covers(m: *const Mapping, path: []const u32) bool {
    return std.mem.startsWith(u32, path, m.path);
}

fn partOf(m: *const Mapping, component: Value) ?Value {
    var at = component;
    for (m.path) |i| at = at.field(i) catch return null;
    return at;
}

/// Reads it into its part of `component`. False if there's nothing to.
pub fn load(m: *const Mapping, on: *On, component: Value) Error!bool {
    const to = m.partOf(component) orelse return false;
    if (m.when) |w| {
        const counts = try on.get(w) orelse return false;
        if (!(counts.boolean() catch false)) return false;
    }
    const raw = if (m.get) |g| try on.get(g) orelse return false else null;
    const value = if (m.read) |r| try on.call(r, raw) orelse return false else raw.?;
    return convert(to, value, null) == .done;
}

/// Writes its part of `component` if it isn't as in `was`. False if there's nothing to write.
pub fn store(m: *const Mapping, on: *On, component: Value, was: Value) Error!bool {
    const from = m.partOf(component) orelse return false;
    const before = m.partOf(was) orelse return false;
    if (dyn.equal(from, before) catch false) return false;
    const set = m.set orelse {
        _ = try on.call(m.write orelse return on.fail("{s} is read only", .{m.name}), from);
        return true;
    };
    const u = on.seen.unit;
    // As it is, so only what differs changes
    const now = if (set.how == .call) null else try on.get(set) orelse return on.fail("{s} isn't there", .{m.name});
    const raw = now orelse try dyn.fill.make(on.a, u, on.seen.variant, set.type);
    if (m.write) |w| {
        const value = try on.call(w, from) orelse return on.fail("{s} gave nothing", .{u.decl(w.at.decl).name});
        if (convert(raw, value, null) != .done) return on.fail("{s} doesn't fit it", .{m.name});
    } else if (convert(raw, from, if (now != null) before else null) != .done) return on.fail("{s} doesn't fit it", .{m.name});
    try on.put(set, raw);
    if (m.when) |w| if (w.how != .call) {
        const counts = try dyn.fill.make(on.a, u, on.seen.variant, w.type);
        counts.setBool(true) catch unreachable;
        try on.put(w, counts);
    };
    return true;
}

/// Calls what's `after`, once what's written is.
pub fn finish(m: *const Mapping, on: *On) Error!void {
    if (m.after) |c| _ = try on.call(c, null);
}

const Did = enum { done, none, cant };

/// Sets `to` from `from`, which is like it, but for what's the same in `was`, a `from` too. `none` if it's an error or null.
fn convert(to: Value, from: Value, was: ?Value) Did {
    return converted(to, from, was) catch .cant;
}

fn converted(to: Value, from: Value, was: ?Value) Value.Error!Did {
    if (was) |w| if (try dyn.equal(from, w)) return .done;
    const kind = from.kind();
    const into = to.kind();
    if (kind == .error_union) return if (try (try from.failure()).int() == 0) converted(to, try from.payload(), null) else .none;
    if (into == .optional) {
        const x = if (kind == .optional) try from.some() orelse {
            try to.setNone();
            return .done;
        } else from;
        return converted(try to.setSome(), x, null);
    }
    if (kind == .optional) return converted(to, try from.some() orelse return .none, null);
    if (kind == .thin) return converted(to, try from.inner(), null);
    if (into == .thin) return converted(try to.inner(), from, null);
    const u = to.unit;
    switch (into) {
        .bool => try to.setBool(try from.boolean()),
        .float => try to.setFloat(if (kind == .float) try from.float() else @floatFromInt(try from.int())),
        .@"enum" => if (kind == .@"enum" and from.decl() != to.decl()) return .cant else try to.setInt(try from.int()),
        .int => try to.setInt(try from.int()),
        .string => if (kind != .string) return .cant else copy(to, from),
        .pointer => if (kind != .pointer) return .cant else copy(to, from),
        .array => {
            const n = try to.len();
            if (kind != .array or n != try from.len()) return .cant;
            for (0..@intCast(n)) |i| {
                const did = try converted(try to.element(i), try from.element(i), if (was) |w| try w.element(i) else null);
                if (did != .done) return did;
            }
        },
        .@"struct" => {
            if (kind != .@"struct") return .cant;
            const mine = try to.fields();
            const theirs = try from.fields();
            if (mine.len != theirs.len or try to.base() != null or try from.base() != null) return if (from.decl() == to.decl()) whole(to, from) else .cant;
            for (mine, theirs, 0..) |x, y, i| {
                if (!std.ascii.eqlIgnoreCase(x.name, y.name)) return .cant;
                const at: u32 = @intCast(i);
                const did = try converted(try to.field(at), try from.field(at), if (was) |w| try w.field(at) else null);
                if (did != .done) return did;
            }
        },
        else => return if (u.typeOf(to.type) == .decl and from.decl() == to.decl()) whole(to, from) else if (to.type == from.type) whole(to, from) else .cant,
    }
    return .done;
}

fn whole(to: Value, from: Value) Did {
    copy(to, from);
    return .done;
}

fn copy(to: Value, from: Value) void {
    const n: usize = @intCast(to.size());
    @memcpy(to.ptr[0..n], from.ptr[0..n]);
}

test {
    _ = @import("tests_mapping.zig");
}
