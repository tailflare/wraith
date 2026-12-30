//! Runs typed code in a script's engine and lists what its results contain.

const std = @import("std");
const rt = @import("skry_rt_zig");
const wraith = @import("wraith");
const script = @import("root.zig");

const Allocator = std.mem.Allocator;
const W = script.W;
const Skry = script.Skry;
const skry = wraith.skry;
const Fail = script.Fail;
const Error = W.ScriptError.Error;

/// The result of running code, valid until the call ends.
pub fn Outcome(comptime Value: type) type {
    return union(enum) {
        raised: []const u8,

        /// The caller must free it.
        gave: []const Value,
    };
}

pub fn Repl(comptime S: type, comptime L: type) type {
    return struct {
        core: *S.Core,

        /// What it gave, the first by `first`, each by the number after the one before.
        held: std.ArrayList(L.Held) = .empty,
        first: u64 = 1,
        node: std.DoublyLinkedList.Node = .{},

        const Self = @This();
        const N = S.Names;
        const Call = S.Call;

        /// It doesn't wait for what runs.
        pub fn create(core: *S.Core) error{OutOfMemory}!*Self {
            const r = try core.gpa.create(Self);
            r.* = .{ .core = core };
            core.repls_lock.lock();
            defer core.repls_lock.unlock();
            core.repls.append(&r.node);
            return r;
        }

        /// Ends any left, as its engine closes.
        pub fn closeAll(core: *S.Core) void {
            while (core.repls.popFirst()) |n| @as(*Self, @alignCast(@fieldParentPtr("node", n))).free();
        }

        pub fn drop(r: *Self) void {
            const core = r.core;
            L.enter(core);
            defer L.leave(core);
            {
                core.repls_lock.lock();
                defer core.repls_lock.unlock();
                core.repls.remove(&r.node);
            }
            r.free();
        }

        fn free(r: *Self) void {
            r.empty();
            r.held.deinit(r.core.gpa);
            r.core.gpa.destroy(r);
        }

        pub fn forget(r: *Self) void {
            L.enter(r.core);
            defer L.leave(r.core);
            r.empty();
        }

        fn empty(r: *Self) void {
            for (r.held.items) |h| L.unhold(r.core, h);
            r.first += r.held.items.len;
            r.held.clearRetainingCapacity();
        }

        pub fn isComplete(r: *Self, code: []const u8) bool {
            return L.isComplete(r.core, code);
        }

        pub fn run(r: *Self, code: []const u8) Skry.Promise(skry.Result(W.ScriptError, W.ScriptRan)) {
            return r.answer(W.ScriptRan, ran, code);
        }

        pub fn expand(r: *Self, id: u64) Skry.Promise(skry.Result(W.ScriptError, skry.Slice(W.ScriptValue))) {
            return r.answer(skry.Slice(W.ScriptValue), expanded, id);
        }

        pub fn suggest(r: *Self, word: []const u8) Skry.Promise(skry.Result(W.ScriptError, skry.Slice(skry.String))) {
            return r.answer(skry.Slice(skry.String), suggested, word);
        }

        /// What `function` gives, already there.
        fn answer(r: *Self, comptime T: type, comptime function: anytype, arg: anytype) Skry.Promise(skry.Result(W.ScriptError, T)) {
            const P = Skry.Promise(skry.Result(W.ScriptError, T));
            const pair = rt.make(r.core.runtime, P) catch return .none;
            rt.resolve(pair.resolver, rt.Value(P).from(r.ask(T, rt.holding(&pair.resolver), function, arg)));
            return pair.promise;
        }

        fn ask(r: *Self, comptime T: type, a: Allocator, comptime function: anytype, arg: anytype) Error!T {
            const core = r.core;
            L.enter(core);
            defer L.leave(core);
            if (L.closed(core)) return rt.explain(core.runtime, error.Stopped, "it's stopped", .{});
            const on = L.serveOn(core);
            defer L.serveOff(core, on);
            var cx = core.begin(on) catch return rt.explain(core.runtime, error.Failed, "out of memory", .{});
            defer core.end(&cx);
            return @as(Looked!T, function(r, &cx, a, arg)) catch |err| switch (err) {
                error.OutOfMemory => rt.explain(core.runtime, error.Failed, "out of memory", .{}),
                error.Raise => rt.explain(core.runtime, error.Failed, "{s}", .{cx.message}),
                error.Forgotten => rt.explain(core.runtime, error.Forgotten, "the result is gone", .{}),
            };
        }

        const Looked = Fail || error{Forgotten};

        fn ran(r: *Self, cx: *Call, a: Allocator, code: []const u8) Fail!W.ScriptRan {
            switch (try L.evaluate(cx, code)) {
                .raised => |why| return .{ .raised = .from(try a.dupe(u8, why)) },
                .gave => |values| {
                    var to: Values = .{ .repl = r, .cx = cx, .a = a };
                    for (values) |v| try to.add("", v);
                    // The last first, as they may be on a stack
                    var i = values.len;
                    while (i > 0) {
                        i -= 1;
                        L.drop(cx.on, values[i]);
                    }
                    return .{ .raised = .from(null), .values = .from(to.out.items) };
                },
            }
        }

        fn expanded(r: *Self, cx: *Call, a: Allocator, id: u64) Looked!skry.Slice(W.ScriptValue) {
            if (id < r.first or id - r.first >= r.held.items.len) return error.Forgotten;
            const v = L.fromHeld(cx.on, r.held.items[@intCast(id - r.first)]);
            defer L.drop(cx.on, v);
            var to: Values = .{ .repl = r, .cx = cx, .a = a };
            const known = L.knownOf(cx.on, v) orelse {
                try L.eachIn(cx, v, &to);
                if (L.unordered) std.mem.sort(W.ScriptValue, to.out.items, {}, numbersFirst);
                return .from(to.out.items);
            };
            for (try N.all(cx, known)) |n| switch (n.kind) {
                .field => {
                    const read = S.Game.inView(cx, L.viewAt(cx.on, v).?, n.name) catch |err| {
                        if (err != error.Raise) return err;
                        try to.say(n.name, try std.fmt.allocPrint(cx.scratch, "<{s}>", .{cx.message}), "field");
                        continue;
                    };
                    const got = read orelse continue;
                    defer L.drop(cx.on, got);
                    try to.add(n.name, got);
                },
                // A static's only named, as reading one can run the game's code
                .function, .static => try to.say(n.name, "", @tagName(n.kind)),
                .constant, .@"struct", .trait, .namespace => {
                    const part = try S.Game.inSpace(cx, switch (known) {
                        .space => |space| space,
                        .type => |d| cx.core.unit.decl(d).name,
                        .trait, .view => unreachable,
                    }, n.name) orelse continue;
                    const got = L.partOf(cx.on, part);
                    defer L.drop(cx.on, got);
                    try to.add(n.name, got);
                },
            };
            return .from(to.out.items);
        }

        /// The contents, as shown.
        const Values = struct {
            repl: *Self,
            cx: *Call,

            /// Its taker's.
            a: Allocator,

            out: std.ArrayList(W.ScriptValue) = .empty,

            /// Adds `v`, and holds on to it if it can be expanded.
            pub fn add(to: *Values, name: []const u8, v: L.Value) Fail!void {
                const cx = to.cx;
                const known = L.knownOf(cx.on, v);
                const u = cx.core.unit;
                const kind = if (known) |k| switch (k) {
                    .trait, .view => |d| u.decl(d).name,
                    .space => "namespace",
                    .type => |d| if (u.decl(d).kind == .trait) "trait" else "struct",
                } else L.typeName(cx.on, v);
                try to.say(name, if (known != null and known.? == .trait) "" else try L.described(cx, v), kind);
                if (known == null and !L.hasMore(cx.on, v)) return;
                const r = to.repl;
                try r.held.ensureUnusedCapacity(cx.core.gpa, 1);
                r.held.appendAssumeCapacity(try L.hold(cx.on, v));
                to.out.items[to.out.items.len - 1].id = r.first + r.held.items.len - 1;
            }

            fn say(to: *Values, name: []const u8, text: []const u8, kind: []const u8) error{OutOfMemory}!void {
                const a = to.a;
                try to.out.append(a, .{ .name = .from(try a.dupe(u8, name)), .text = .from(try a.dupe(u8, text)), .kind = .from(try a.dupe(u8, kind)) });
            }
        };

        fn suggested(_: *Self, cx: *Call, a: Allocator, word: []const u8) Fail!skry.Slice(skry.String) {
            const split = std.mem.lastIndexOfAny(u8, word, L.separators);
            const base = if (split) |i| word[0..i] else "";
            const part = if (split) |i| word[i + 1 ..] else word;
            var separator: []const u8 = if (split) |i| word[i..][0..1] else "";
            var names: std.ArrayList([]const u8) = .empty;
            if (split == null) {
                const all = L.global(cx.on);
                defer L.drop(cx.on, all);
                try L.namesIn(cx, all, false, &names);
                try names.appendSlice(cx.scratch, L.keywords);
            } else switch (try reach(cx, base) orelse return .empty) {
                .known => |k| {
                    const is_method = std.mem.eql(u8, separator, L.method_separator);
                    if (k == .trait) separator = L.method_separator else if (is_method and L.method_separator[0] != '.') return .empty;
                    for (try N.all(cx, k)) |n| try names.append(cx.scratch, n.name);
                },
                .value => |v| {
                    defer L.drop(cx.on, v);
                    try L.namesIn(cx, v, separator[0] != '.', &names);
                },
            }
            std.mem.sort([]const u8, names.items, {}, inOrder);
            var out: std.ArrayList(skry.String) = .empty;
            for (names.items, 0..) |n, i| {
                if (!std.mem.startsWith(u8, n, part)) continue;
                if (i > 0 and std.mem.eql(u8, names.items[i - 1], n)) continue;
                try out.append(a, .from(try std.mem.concat(a, u8, &.{ base, separator, n })));
            }
            return .from(out.items);
        }

        /// The value at `path`, through live values, then by type. Null if unknown.
        fn reach(cx: *Call, path: []const u8) Fail!?union(enum) { value: L.Value, known: N.Known } {
            var at = L.global(cx.on);
            var known: ?N.Known = null;
            var parts = std.mem.splitAny(u8, path, L.separators);
            while (parts.next()) |key| {
                if (known) |k| {
                    known = try N.into(cx, k, key) orelse return null;
                    continue;
                }
                const next = try L.rawIn(cx, at, key);
                // One's the other's place on a stack
                at = L.replaced(cx.on, at, next orelse {
                    L.drop(cx.on, at);
                    return null;
                });
                known = L.knownOf(cx.on, at) orelse continue;
                L.drop(cx.on, at);
            }
            return if (known) |k| .{ .known = k } else .{ .value = at };
        }

        fn inOrder(_: void, x: []const u8, y: []const u8) bool {
            return std.mem.lessThan(u8, x, y);
        }
    };
}

/// `text` as a language writes it, in `a`.
pub fn quoted(a: Allocator, text: []const u8) error{OutOfMemory}![]const u8 {
    var out: std.Io.Writer.Allocating = .init(a);
    std.json.Stringify.encodeJsonString(text, .{}, &out.writer) catch return error.OutOfMemory;
    return out.written();
}

fn numbersFirst(_: void, x: W.ScriptValue, y: W.ScriptValue) bool {
    const nx = numberIn(x.name.slice());
    const ny = numberIn(y.name.slice());
    if (nx != null and ny != null) return nx.? < ny.?;
    if (nx != null or ny != null) return nx != null;
    return std.mem.lessThan(u8, x.name.slice(), y.name.slice());
}

/// `3` from `[3]`.
fn numberIn(name: []const u8) ?f64 {
    if (name.len < 3 or name[0] != '[') return null;
    return std.fmt.parseFloat(f64, name[1 .. name.len - 1]) catch null;
}

const tests = struct {
    test "numbers come before names, in order" {
        var all = [_]W.ScriptValue{ .{ .name = .from("b"), .kind = .from("") }, .{ .name = .from("[10]"), .kind = .from("") }, .{ .name = .from("a"), .kind = .from("") }, .{ .name = .from("[9]"), .kind = .from("") } };
        std.mem.sort(W.ScriptValue, &all, {}, numbersFirst);
        for (all, [_][]const u8{ "[9]", "[10]", "a", "b" }) |v, name| try std.testing.expectEqualStrings(name, v.name.slice());
    }

    test "text is quoted whole" {
        var arena: std.heap.ArenaAllocator = .init(std.testing.allocator);
        defer arena.deinit();
        const a = arena.allocator();
        const long: [5000]u8 = @splat('x');
        try std.testing.expectEqualStrings("\"" ++ long ++ "\"", try quoted(a, &long));
        try std.testing.expectEqualStrings("\"a\\n\\\"b\"", try quoted(a, "a\n\"b"));
    }
};

test {
    _ = tests;
}
