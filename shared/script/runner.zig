//! A plugin that runs a script language. Each script gets its own engine, in its plugin's heap.

const std = @import("std");
const lang = @import("skry_lang");
const dyn = @import("skry_dyn");
const rt = @import("skry_rt_zig");
const script = @import("root.zig");
const sync = @import("sync.zig");

const Allocator = std.mem.Allocator;
const W = script.W;
const Skry = script.Skry;
const skry = @import("wraith").skry;
const SkryRt = rt.api.SkryRt;

/// What an engine starts with.
pub const Options = struct {
    /// Its plugin's heap, good until it's closed.
    gpa: Allocator,

    wraith: W.Api,
    source: W.ScriptSource,

    /// Holds `unit`, and is the engine's, even if it can't start.
    arena: std.heap.ArenaAllocator,

    unit: *const lang.Unit,
    variant: usize,
};

/// The plugin that runs `Engine.language`. An `Engine` has:
/// - `open(e, Options) error{OutOfMemory}!void`, which runs nothing
/// - `run(e, a, file, text) error{OutOfMemory}!?[]const u8`, which returns any problem
/// - `main(e, file, text) error{OutOfMemory, Failed}!W.PluginMain`, a plugin's code, which logs any problem
/// - `prelude(e, a, file) error{OutOfMemory}!?[]const u8`, which runs one like a file it imports and returns any problem
/// - `stop(e)`, after which nothing else runs
/// - `Repl` and `Parts`, from its `core`
/// - `close(e)`, once nothing calls into it
pub fn Runner(comptime Engine: type) type {
    return struct {
        const Plugin = @This();

        heap: sync.Heap = undefined,
        runtime: rt.Runtime = .none,

        var plugin: Plugin = .{};

        comptime {
            W.entry.give(&plugin);
        }

        pub fn start(p: *Plugin, wraith: W.Api) Skry.Promise(W.StartError) {
            p.heap = .{ .heap = wraith.heap() };
            p.runtime = wraith.runtime();
            wraith.runScripts(Engine.language, .from(p));
            return .ready(p.runtime, {});
        }

        pub fn stop(p: *Plugin) Skry.Done {
            return .ready(p.runtime);
        }

        pub fn load(_: *Plugin, source: W.ScriptSource, wraith: W.Api) W.Script {
            const s = open(source, wraith) catch |err| {
                if (err == error.OutOfMemory) wraith.log().write(.err, "out of memory to start it");
                return .none;
            };
            return .from(s);
        }

        fn open(source: W.ScriptSource, wraith: W.Api) error{ OutOfMemory, Failed }!*Script {
            var heap: sync.Heap = .{ .heap = wraith.scope(Engine.language).heap() };
            const s = try heap.allocator().create(Script);
            errdefer heap.allocator().destroy(s);
            s.* = .{ .source = source, .runtime = wraith.runtime(), .heap = heap, .engine = undefined, .preparing = .{ .tasks = wraith.tasks() } };
            const gpa = s.heap.allocator();
            var arena: std.heap.ArenaAllocator = .init(gpa);
            const unit, const variant = unitOf(arena.allocator(), gpa, source, wraith.log()) catch |err| {
                arena.deinit();
                return err;
            };
            try s.engine.open(.{ .gpa = gpa, .wraith = wraith, .source = source, .arena = arena, .unit = unit, .variant = variant });
            return s;
        }

        /// A file's code, or a console's.
        const Script = struct {
            source: W.ScriptSource,
            runtime: rt.Runtime,
            heap: sync.Heap,
            engine: Engine,

            /// Held while its preludes run, which the first block to start does.
            preparing: sync.Lock,

            is_prepared: bool = false,

            fn prepare(s: *Script) error{ OutOfMemory, Failed }!void {
                s.preparing.lock();
                defer s.preparing.unlock();
                if (s.is_prepared) return;
                var arena: std.heap.ArenaAllocator = .init(s.heap.allocator());
                defer arena.deinit();
                for (s.source.preludes()) |file| if (try s.engine.prelude(arena.allocator(), file.slice())) |why| return rt.explain(s.runtime, error.Failed, "{s}", .{why});
                s.is_prepared = true;
            }

            pub fn block(s: *Script, part: u32, wraith: W.Api) W.ScriptBlock {
                const a = s.heap.allocator();
                const b = a.create(Block) catch return .none;
                b.* = .{ .script = s, .of = if (!s.source.isSkry()) null else Engine.Parts.Block.create(&s.engine.core, part, wraith) catch {
                    a.destroy(b);
                    return .none;
                } };
                return .from(b);
            }

            pub fn repl(s: *Script) W.ScriptRepl {
                return .from(Engine.Repl.create(&s.engine.core) catch return .none);
            }

            pub fn plugin(s: *Script, wraith: W.Api) W.PluginMain {
                var arena: std.heap.ArenaAllocator = .init(s.heap.allocator());
                defer arena.deinit();
                const a = arena.allocator();
                const file = s.source.file();
                const blob = s.source.read(file) catch |err| {
                    wraith.log().write(.err, whyOf(a, s.runtime, err) catch "out of memory to start it");
                    return .none;
                };
                defer blob.owner.drop();
                return s.engine.main(file, blob.bytes.slice()) catch |err| {
                    if (err == error.OutOfMemory) wraith.log().write(.err, "out of memory to start it");
                    return .none;
                };
            }

            pub fn drop(s: *Script) void {
                s.engine.close();
                // The engine contains it
                var heap = s.heap;
                heap.allocator().destroy(s);
            }
        };

        const Block = struct {
            script: *Script,

            /// Null for a file that isn't Skry, which is the whole engine's.
            of: ?*Engine.Parts.Block,

            const Promise = Skry.Promise(W.ScriptError);

            fn settled(b: *Block, result: W.ScriptError.Error!void) Promise {
                return .ready(b.script.runtime, result);
            }

            pub fn start(b: *Block) Promise {
                b.script.prepare() catch |err| return b.failed(err);
                if (b.of) |x| return x.start();
                return b.settled(b.runWhole() catch |err| return b.failed(err));
            }

            fn failed(b: *Block, err: error{ OutOfMemory, Failed }) Promise {
                return b.settled(if (err == error.OutOfMemory) rt.explain(b.script.runtime, error.Failed, "out of memory", .{}) else error.Failed);
            }

            fn runWhole(b: *Block) error{ OutOfMemory, Failed }!void {
                const s = b.script;
                var arena: std.heap.ArenaAllocator = .init(s.heap.allocator());
                defer arena.deinit();
                const a = arena.allocator();
                const file = s.source.file();
                const blob = s.source.read(file) catch |err| return rt.explain(s.runtime, error.Failed, "{s}", .{try whyOf(a, s.runtime, err)});
                defer blob.owner.drop();
                if (try s.engine.run(a, file, blob.bytes.slice())) |why| return rt.explain(s.runtime, error.Failed, "{s}", .{why});
            }

            pub fn stop(b: *Block) Promise {
                if (b.of) |x| return x.stop();
                b.script.engine.stop();
                return b.settled({});
            }

            pub fn changed(b: *Block) Promise {
                return if (b.of) |x| x.changed() else b.settled({});
            }

            pub fn made(b: *Block, name: []const u8) usize {
                const x = b.of orelse return 0;
                return Engine.Parts.Hooks.madeAt(x.core, x.core.names.get(name) orelse return 0) orelse 0;
            }

            pub fn drop(b: *Block) void {
                if (b.of) |x| x.drop();
                b.script.heap.allocator().destroy(b);
            }
        };
    };
}

/// The explanation for `err`, in `a`.
pub fn whyOf(a: Allocator, runtime: rt.Runtime, err: anyerror) error{OutOfMemory}![]const u8 {
    const why = rt.explanation(runtime, err);
    return a.dupe(u8, if (why.len > 0) why else @errorName(err));
}

/// A script's unit and this platform's variant of it, in `a`, an arena. `temp` is for reading.
pub fn unitOf(a: Allocator, temp: Allocator, source: W.ScriptSource, log: W.Log) error{ OutOfMemory, Failed }!struct { *const lang.Unit, usize } {
    const sources = source.sources();
    const inputs = try a.alloc(lang.CheckInput, sources.len);
    for (sources, inputs) |s, *in| in.* = .{ .path = s.path.slice(), .source = s.text.slice(), .private = s.is_private, .outside = s.is_outside };
    const given = source.libraries();
    const skbs = try a.alloc(lang.skb.Library, given.len);
    for (given, skbs) |l, *to| to.* = .{ .name = l.name.slice(), .text = l.skb.slice() };
    var why: []const u8 = "";
    const read = lang.skb.readAll(a, temp, skbs, &why) catch |err| {
        if (err == error.OutOfMemory) return error.OutOfMemory;
        log.write(.err, try std.fmt.allocPrint(a, "can't read what it uses: {s}", .{if (why.len > 0) why else @errorName(err)}));
        return error.Failed;
    };
    const libraries = try a.alloc(lang.CheckLibrary, skbs.len);
    for (skbs, read, libraries) |l, u, *to| to.* = .{ .name = l.name, .unit = u };
    var problems: std.ArrayList(lang.CheckDiagnostic) = .empty;
    const unit = try a.create(lang.Unit);
    unit.* = lang.check(a, inputs, .{ .libraries = libraries }, &problems) catch |err| {
        if (err == error.OutOfMemory) return error.OutOfMemory;
        for (problems.items) |p| {
            const text = if (p.file >= inputs.len) p.message else blk: {
                const at = lang.location(inputs[p.file].source, p.at);
                break :blk try std.fmt.allocPrint(a, "{s}:{d}:{d}: {s}", .{ inputs[p.file].path, at.line, at.column, p.message });
            };
            log.write(.err, text);
        }
        return error.Failed;
    };
    const tags = try a.alloc([]const u8, unit.targets.len);
    for (unit.targets, tags) |set, *tag| tag.* = source.target(set.name) orelse {
        log.write(.err, try std.fmt.allocPrint(a, "can't tell which of {s}'s games this is. Pick it in the workbench's title bar", .{set.name}));
        return error.Failed;
    };
    const variant = unit.variant(dyn.platform.?, tags) orelse {
        log.write(.err, "its .skry has nothing for this platform");
        return error.Failed;
    };
    return .{ unit, variant };
}

/// The file `name` is to code in the file `from`, like `./util` beside it, in the same plugin. Null if `name` isn't a relative path.
pub fn fileBeside(a: Allocator, from: []const u8, name: []const u8, extension: []const u8) error{OutOfMemory}!?[:0]const u8 {
    if (!std.mem.startsWith(u8, name, "./") and !std.mem.startsWith(u8, name, "../")) return null;
    const file = if (std.mem.endsWith(u8, name, extension)) name else try std.mem.concat(a, u8, &.{ name, extension });
    // A prelude's has its plugin first
    const plugin = if (std.mem.findScalar(u8, from, ':')) |at| at + 1 else 0;
    const path = try std.fs.path.resolvePosix(a, &.{ std.fs.path.dirnamePosix(from[plugin..]) orelse ".", file });
    return try std.mem.concatWithSentinel(a, u8, &.{ from[0..plugin], path }, 0);
}

const tests = struct {
    test fileBeside {
        var arena: std.heap.ArenaAllocator = .init(std.testing.allocator);
        defer arena.deinit();
        const a = arena.allocator();
        try std.testing.expectEqualStrings("util.lua", (try fileBeside(a, "main.lua", "./util", ".lua")).?);
        try std.testing.expectEqualStrings("more/inner.lua", (try fileBeside(a, "main.lua", "./more/inner.lua", ".lua")).?);
        try std.testing.expectEqualStrings("util.lua", (try fileBeside(a, "more/inner.lua", "../util", ".lua")).?);
        try std.testing.expectEqualStrings("example.tools:util.lua", (try fileBeside(a, "example.tools:init.lua", "./util", ".lua")).?);
        try std.testing.expectEqualStrings("example.tools:util.lua", (try fileBeside(a, "example.tools:lua/init.lua", "../util", ".lua")).?);
        try std.testing.expectEqual(null, try fileBeside(a, "main.lua", "example.lib", ".lua"));
    }
};

test {
    _ = tests;
}
