//! A `.wrs`'s code in one language. Each namespace is a scope inside its parent's, and lines keep their numbers for errors. Functions hook what they're found at.

const std = @import("std");
const lang = @import("skry_lang");
const rt = @import("skry_rt_zig");
const script = @import("root.zig");

const Allocator = std.mem.Allocator;
const Unit = lang.Unit;
const DeclId = Unit.DeclId;
const W = script.W;
const Skry = script.Skry;
const skry = @import("wraith").skry;
const Fail = script.Fail;

/// A function of a part's, for how a language writes it.
pub const Function = struct {
    decl: DeclId,

    /// In its namespace.
    name: []const u8,
    signature: Unit.Signature,

    /// It's found, rather than its own.
    is_hook: bool,
    code: []const u8,
};

/// Something of a part's in the language.
const Item = struct {
    code: Unit.Code,

    /// The function it belongs to.
    function: ?DeclId = null,

    fn inOrder(_: void, x: Item, y: Item) bool {
        return x.code.source.at < y.code.source.at;
    }
};

/// Whether `part` has any code in `language` on `variant`.
pub fn has(unit: *const Unit, variant: usize, part: u32, language: []const u8) bool {
    var it: Iterator = .{ .unit = unit, .variant = variant, .language = language, .in = &unit.namespaces[part] };
    return it.next() != null;
}

const Iterator = struct {
    unit: *const Unit,
    variant: usize,
    language: []const u8,
    in: *const Unit.Namespace,
    block: usize = 0,
    decl: usize = 0,

    fn next(it: *Iterator) ?Item {
        while (it.block < it.in.code.len) {
            const code = it.in.code[it.block];
            it.block += 1;
            if (it.fits(code)) return .{ .code = code };
        }
        while (it.decl < it.in.decls.len) {
            const d = it.in.decls[it.decl];
            it.decl += 1;
            const x = it.unit.decl(d);
            if (x.kind != .function or !x.only.contains(it.variant)) continue;
            const code = x.kind.function.code orelse continue;
            if (it.fits(code)) return .{ .code = code, .function = d };
        }
        return null;
    }

    fn fits(it: *const Iterator, code: Unit.Code) bool {
        return std.mem.eql(u8, code.language, it.language) and code.only.contains(it.variant);
    }
};

/// Writes `part`'s code in `language` as one piece. `how` writes what goes around it, on the same lines, so it can't end in a line comment.
pub fn written(a: Allocator, unit: *const Unit, variant: usize, part: u32, language: []const u8, file: []const u8, how: anytype) error{OutOfMemory}![]const u8 {
    var items: std.ArrayList(Item) = .empty;
    var it: Iterator = .{ .unit = unit, .variant = variant, .language = language, .in = &unit.namespaces[part] };
    while (it.next()) |item| try items.append(a, item);
    std.mem.sort(Item, items.items, {}, Item.inOrder);
    var out: std.Io.Writer.Allocating = .init(a);
    write(&out.writer, unit, items.items, file, how) catch return error.OutOfMemory;
    return out.written();
}

fn write(w: *std.Io.Writer, unit: *const Unit, items: []const Item, file: []const u8, how: anytype) std.Io.Writer.Error!void {
    try how.head(w);
    var line: usize = 1;
    for (items) |item| {
        const starts = lang.location(file, item.code.source.at).line;
        while (line < starts) : (line += 1) try w.writeByte('\n');
        const function: ?Function = if (item.function) |d| blk: {
            const x = unit.decl(d);
            break :blk .{ .decl = d, .name = script.lastName(x.name), .signature = x.kind.function.signature, .is_hook = x.kind.function.found != .made, .code = item.code.text };
        } else null;
        if (function) |f| try how.open(w, f);
        try w.writeAll(item.code.text);
        line += std.mem.countScalar(u8, item.code.text, '\n');
        // One on its own line could end in a comment
        if (std.mem.findScalar(u8, item.code.text, '\n') == null) {
            try w.writeByte('\n');
            line += 1;
        }
        if (function) |f| try how.close(w, f) else try w.writeAll(@TypeOf(how).after_block);
    }
    try w.writeAll(@TypeOf(how).tail);
}

/// The statics in a part's `data`: its own, then its parents'.
pub const Statics = struct {
    unit: *const Unit,
    variant: usize,
    part: ?u32,
    at: usize = 0,

    pub fn next(it: *Statics) ?DeclId {
        while (it.part) |p| {
            const n = &it.unit.namespaces[p];
            while (it.at < n.decls.len) {
                const d = n.decls[it.at];
                it.at += 1;
                const x = it.unit.decl(d);
                if (x.kind == .static and x.only.contains(it.variant)) return d;
            }
            it.part = n.parent;
            it.at = 0;
        }
        return null;
    }
};

/// The functions `part`'s code can call by name, except its own in the same language.
pub const Callable = struct {
    unit: *const Unit,
    variant: usize,
    language: []const u8,
    part: u32,
    at: usize = 0,

    pub fn next(it: *Callable) ?DeclId {
        const decls = it.unit.namespaces[it.part].decls;
        while (it.at < decls.len) {
            const d = decls[it.at];
            it.at += 1;
            const x = it.unit.decl(d);
            if (x.kind != .function or !x.only.contains(it.variant)) continue;
            const f = x.kind.function;
            if (f.found != .made or !std.mem.eql(u8, f.code.?.language, it.language)) return d;
        }
        return null;
    }
};

/// The nearest part round `part` with any code in `language`.
pub fn parentWith(unit: *const Unit, variant: usize, part: u32, language: []const u8) ?u32 {
    var at = unit.namespaces[part].parent;
    while (at) |p| : (at = unit.namespaces[p].parent) if (has(unit, variant, p, language)) return p;
    return null;
}

/// A default as both languages write it. False for one neither has, like a struct's.
pub fn literal(w: *std.Io.Writer, unit: *const Unit, t: Unit.TypeId, v: Unit.Value) std.Io.Writer.Error!bool {
    switch (v) {
        .int => |x| try w.print("{d}", .{x}),
        .float => |x| try w.print("{d}", .{x}),
        .bool => |x| try w.writeAll(if (x) "true" else "false"),
        .string => |x| try quoted(w, x),
        .member => |i| switch (unit.resolved(t)) {
            .decl => |d| switch (unit.decl(d).kind) {
                .@"enum" => |e| try quoted(w, e.members[i].name),
                else => return false,
            },
            else => return false,
        },
        else => return false,
    }
    return true;
}

/// Escapes anything that can't be in a string as `\x` and two digits, which both languages support.
fn quoted(w: *std.Io.Writer, text: []const u8) std.Io.Writer.Error!void {
    try w.writeByte('"');
    for (text) |ch| switch (ch) {
        '"', '\\' => try w.print("\\{c}", .{ch}),
        0...31, 127 => try w.print("\\x{x:0>2}", .{ch}),
        else => try w.writeByte(ch),
    };
    try w.writeByte('"');
}

pub fn Parts(comptime S: type, comptime L: type) type {
    return struct {
        const Call = S.Call;
        const Core = S.Core;
        pub const Hooks = S.Hooks;
        const Promise = Skry.Promise(W.ScriptError);

        /// One that has, as the language holds it.
        pub const Started = struct { held: L.Held, life: *script.Life };

        /// A part's code, from before it starts until everything it made is gone.
        pub const Block = struct {
            core: *Core,
            part: u32,

            /// In the core's arena, as the objects it was given can outlive it.
            life: *script.Life,

            pub fn create(core: *Core, part: u32, wraith: W.Api) error{OutOfMemory}!*Block {
                L.enter(core);
                defer L.leave(core);
                const b = try core.gpa.create(Block);
                errdefer core.gpa.destroy(b);
                b.* = .{ .core = core, .part = part, .life = try core.arena.allocator().create(script.Life) };
                b.life.* = .init(wraith);
                return b;
            }

            pub fn start(b: *Block) Promise {
                return answer(b.core, L.enter, begin, b);
            }

            pub fn stop(b: *Block) Promise {
                return answer(b.core, L.enterOver, end, b);
            }

            /// Runs its function `name`, its own, which takes nothing.
            pub fn act(b: *Block, name: []const u8) Promise {
                return answer(b.core, L.enter, calling, .{ b, name });
            }

            /// Call when nothing made through its `wraith` is running.
            pub fn drop(b: *Block) void {
                const core = b.core;
                // Its code can be in a call that another task continued
                while (true) {
                    const n = b.life.calls.load(.acquire);
                    if (n == 0) break;
                    _ = core.tasks.futexWait(&b.life.calls.raw, n, -1, false);
                }
                L.enter(core);
                defer L.leave(core);
                core.forget(b.life);
                core.gpa.destroy(b);
            }
        };

        fn calling(cx: *Call, what: struct { *Block, []const u8 }) Fail!void {
            const b, const name = what;
            if (b.life.is_over) return cx.fail("it has stopped", .{});
            cx.life = b.life;
            const hk = cx.core.made.get(try functionOf(cx, b.part, name)) orelse return cx.fail("can't find {s}", .{name});
            return S.Hooks.act(cx, hk);
        }

        /// Already exists, as the lock is released while it waits
        fn answer(core: *Core, comptime enter: fn (*Core) void, comptime function: anytype, with: anytype) Promise {
            return rt.settled(core.runtime, Promise, .from(inLock(core, enter, function, with))) catch .none;
        }

        fn inLock(core: *Core, comptime enter: fn (*Core) void, comptime function: anytype, with: anytype) W.ScriptError.Error!void {
            enter(core);
            defer L.leave(core);
            if (L.closed(core)) return rt.explain(core.runtime, error.Stopped, "it's stopped", .{});
            const on = L.serveOn(core);
            defer L.serveOff(core, on);
            var cx = core.begin(on) catch return rt.explain(core.runtime, error.Failed, "out of memory", .{});
            defer core.end(&cx);
            function(&cx, with) catch |err| return rt.explain(core.runtime, error.Failed, "{s}", .{if (err == error.Raise) cx.message else "out of memory"});
        }

        fn begin(cx: *Call, b: *Block) Fail!void {
            const core = cx.core;
            const part = b.part;
            cx.life = b.life;
            const u = core.unit;
            if (part >= u.namespaces.len) return cx.fail("no part {d}", .{part});
            if (core.parts.contains(part)) return cx.fail("{s} has already started", .{u.namespaces[part].name});
            const sources = core.source.sources().slice();
            const functions = try callable(cx, part);
            const names = try cx.scratch.alloc([]const u8, functions.len);
            for (names, functions) |*n, d| n.* = script.lastName(u.decl(d).name);
            const text = try written(cx.scratch, u, core.variant, part, L.language, sources[u.namespaces[part].source.file].text.slice(), L.PartWriter{ .unit = u, .names = names });
            try core.parts.ensureUnusedCapacity(core.gpa, 1);
            const held = try L.newPart(cx, part);
            core.parts.putAssumeCapacity(part, .{ .held = held, .life = b.life });
            L.runPart(cx, held, parentOf(core, part), core.source.file().slice(), text) catch |err| {
                // What it says is in what stopping uses too
                const message = cx.message;
                end(cx, b) catch |other| if (other == error.Raise) core.log(.err, cx.message);
                cx.message = message;
                return err;
            };
        }

        /// Its `stop()` runs while it's all there still.
        fn end(cx: *Call, b: *Block) Fail!void {
            const core = cx.core;
            const held = (core.parts.get(b.part) orelse return).held;
            cx.life = b.life;
            defer {
                core.over(b.life);
                _ = core.parts.remove(b.part);
                L.unhold(core, held);
            }
            try L.endPart(cx, held, parentOf(core, b.part));
        }

        /// The result of the closest part around it with code in this language.
        pub fn parentOf(core: *const Core, part: u32) ?L.Held {
            var at = core.unit.namespaces[part].parent;
            while (at) |p| : (at = core.unit.namespaces[p].parent) if (core.parts.get(p)) |x| return x.held;
            return null;
        }

        /// `part`'s function called `name`.
        pub fn functionOf(cx: *Call, part: u32, name: []const u8) Fail!DeclId {
            const u = cx.core.unit;
            for (u.namespaces[part].decls) |d| {
                const x = u.decl(d);
                if (x.kind == .function and x.only.contains(cx.core.variant) and std.mem.eql(u8, script.lastName(x.name), name)) return d;
            }
            return cx.fail("no function {s} here", .{name});
        }

        /// What `Callable` has that a name can be.
        pub fn callable(cx: *Call, part: u32) error{OutOfMemory}![]const DeclId {
            const u = cx.core.unit;
            var out: std.ArrayList(DeclId) = .empty;
            var it: Callable = .{ .unit = u, .variant = cx.core.variant, .language = L.language, .part = part };
            while (it.next()) |d| {
                const is_word = for (L.keywords) |k| {
                    if (std.mem.eql(u8, k, script.lastName(u.decl(d).name))) break true;
                } else false;
                if (!is_word) try out.append(cx.scratch, d);
            }
            return out.items;
        }

        /// `data.key` in `part`: its own static, or a parent's.
        pub fn data(cx: *Call, part: u32, key: []const u8) Fail!?S.Game.Part {
            return S.Game.partOf(cx, staticOf(cx.core, part, key) orelse return null);
        }

        pub fn setData(cx: *Call, part: u32, key: []const u8, v: L.Value) Fail!void {
            return S.Game.setStatic(cx, staticOf(cx.core, part, key) orelse return cx.fail("no data {s}", .{key}), v);
        }

        fn staticOf(core: *const Core, part: u32, key: []const u8) ?DeclId {
            var it: Statics = .{ .unit = core.unit, .variant = core.variant, .part = part };
            while (it.next()) |d| if (std.mem.eql(u8, script.lastName(core.unit.decl(d).name), key)) return d;
            return null;
        }
    };
}

const testing = std.testing;

const Plain = struct {
    unit: *const Unit,

    const tail = "\n>";
    const after_block = ";";

    fn head(_: Plain, w: *std.Io.Writer) std.Io.Writer.Error!void {
        try w.writeByte('<');
    }

    fn open(how: Plain, w: *std.Io.Writer, f: Function) std.Io.Writer.Error!void {
        try w.print("{s} {s}(", .{ if (f.is_hook) "hook" else "made", f.name });
        for (f.signature.params, 0..) |p, i| {
            try w.print("{s}{s}", .{ if (i > 0) "," else "", p.name });
            if (p.default) |v| {
                try w.writeByte('=');
                _ = try literal(w, how.unit, p.type, v);
            }
        }
        try w.writeAll("){");
    }

    fn close(_: Plain, w: *std.Io.Writer, _: Function) std.Io.Writer.Error!void {
        try w.writeByte('}');
    }
};

test "a part's code is where it is in its file" {
    var arena: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const file =
        \\namespace X;
        \\code js { one() // first }
        \\code lua { other() }
        \\namespace Inner {
        \\    code js { inner() }
        \\}
        \\fn f(n: i32 = 2, s: string = "a\"b") void js {
        \\    two();
        \\}
        \\[Export("a.dll")] fn g() void js { three() }
        \\code js {
        \\    four();
        \\}
    ;
    var problems: std.ArrayList(lang.CheckDiagnostic) = .empty;
    const unit = lang.check(a, &.{.{ .path = "x.wrs", .source = file }}, .{}, &problems) catch |err| {
        std.debug.print("{s}\n", .{problems.items[0].message});
        return err;
    };
    try testing.expectEqual(2, unit.namespaces.len);
    try testing.expect(has(&unit, 0, 0, "lua") and !has(&unit, 0, 1, "lua") and has(&unit, 0, 1, "js"));
    const text = try written(a, &unit, 0, 0, "js", file, Plain{ .unit = &unit });
    var lines = std.mem.splitScalar(u8, text, '\n');
    var n: usize = 0;
    while (lines.next()) |l| {
        n += 1;
        for ([_]struct { []const u8, usize }{ .{ "one()", 2 }, .{ "two()", 8 }, .{ "three()", 10 }, .{ "four()", 12 } }) |want| {
            if (std.mem.find(u8, l, want[0]) != null) try testing.expectEqual(want[1], n);
        }
    }
    try testing.expect(std.mem.find(u8, text, "made f(n=2,s=\"a\\\"b\"){\n") != null);
    try testing.expect(std.mem.find(u8, text, "hook g(){ three() \n}") != null);
    try testing.expect(std.mem.find(u8, text, "inner") == null and std.mem.find(u8, text, "other") == null);
}
