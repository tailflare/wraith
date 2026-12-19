//! A plugin's `Wraith.Types`.

const std = @import("std");
const wraith = @import("wraith");
const rt = @import("skry_rt_zig");
const Answers = @import("../game/Answers.zig");
const Things = @import("../Things.zig");
const Types = @import("Types.zig");
const Calls = @import("Calls.zig");
const Problem = @import("../game/Names.zig").Problem;
const W = wraith.Wraith;
const skry = wraith.skry;

const PluginTypes = @This();

types: *Types,
things: *Things,
runtime: rt.Runtime,

/// Its stubs', from `stub`.
entries: Calls.Entries = .{},

/// Once its things are gone.
pub fn deinit(p: *PluginTypes) void {
    p.entries.deinit();
}

pub fn sources(p: *PluginTypes) skry.ConstSlice(W.TypeSourceState) {
    const a = Answers.fresh() catch return .empty;
    return .from(p.types.all(a) catch return .empty);
}

pub fn changes(p: *PluginTypes) u32 {
    return p.types.changes.load(.acquire);
}

pub fn list(p: *PluginTypes, source: skry.String) skry.Result(W.TypeError, skry.ConstSlice(W.Declared)) {
    return .from(p.ask(Types.list, .{source.slice()}));
}

pub fn outline(p: *PluginTypes, source: skry.String, name: skry.String) skry.Result(W.TypeError, W.TypeOutline) {
    return .from(p.ask(Types.outline, .{ source.slice(), name.slice() }));
}

pub fn address(p: *PluginTypes, source: skry.String, name: skry.String) skry.Result(W.TypeError, usize) {
    return .from(p.ask(Types.address, .{ source.slice(), name.slice() }));
}

pub fn call(p: *PluginTypes, source: skry.String, name: skry.String, args: skry.ConstSlice(skry.String)) skry.Result(W.TypeError, skry.String) {
    return .from(p.ask(Types.call, .{ source.slice(), name.slice(), args }));
}

fn ask(p: *PluginTypes, comptime of: anytype, args: anytype) @typeInfo(@TypeOf(of)).@"fn".return_type.? {
    const a = Answers.fresh() catch return error.Failed;
    var why: Problem = .init(a);
    return @call(.auto, of, .{ p.types, a } ++ args ++ .{&why}) catch |err| if (why.message().len == 0) err else rt.explain(p.runtime, err, "{s}", .{why.message()});
}

pub fn stub(p: *PluginTypes, plugin: skry.String, decl: skry.String, to: Calls.To) skry.Result(W.TypeError, W.CallStub) {
    var why: Problem = .init(Answers.fresh() catch return .from(error.Failed));
    const s = Calls.Stub.create(p.things, &p.entries, plugin.slice(), decl.slice(), to, &why) catch |err| return .from(rt.explain(p.runtime, err, "{s}", .{why.message()}));
    return .from(W.CallStub.from(s));
}

pub fn caller(p: *PluginTypes, plugin: skry.String, params: skry.ConstSlice(skry.String), result: skry.String) skry.Result(W.TypeError, W.Caller) {
    var why: Problem = .init(Answers.fresh() catch return .from(error.Failed));
    const c = Calls.Caller.create(p.things, plugin.slice(), params.slice(), result, &why) catch |err| return .from(rt.explain(p.runtime, err, "{s}", .{why.message()}));
    return .from(W.Caller.from(c));
}

pub fn offer(p: *PluginTypes, source: W.TypeSource) W.TypeOffer {
    return .from(Offer.create(p, source) catch return .none);
}

/// A source it offers, its `Things`' to end.
const Offer = struct {
    thing: Things.Thing,
    types: *Types,
    source: *Types.Source,

    fn create(p: *PluginTypes, from: W.TypeSource) !*Offer {
        const info = from.info();
        const o = try p.types.a.create(Offer);
        errdefer p.types.a.destroy(o);
        const s = try p.types.add(info.id.slice(), info.title.slice(), info.origin, .{ .offered = from });
        errdefer p.types.remove(s);
        o.* = .{ .thing = .{ .things = p.things, .end = end, .destroy = destroy }, .types = p.types, .source = s };
        try p.things.add(&o.thing);
        return o;
    }

    pub fn changed(o: *Offer) void {
        o.types.changed(o.source);
    }

    pub fn drop(o: *Offer) void {
        o.thing.drop();
    }

    fn of(t: *Things.Thing) *Offer {
        return @alignCast(@fieldParentPtr("thing", t));
    }

    fn end(t: *Things.Thing) void {
        of(t).types.remove(of(t).source);
    }

    fn destroy(t: *Things.Thing) void {
        of(t).types.a.destroy(of(t));
    }
};
