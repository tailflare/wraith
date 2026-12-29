//! C# support. Finds the game's runtime once it starts, and loads .NET plugins. Doesn't run on fibers, as the runtime only scans real thread stacks for objects.

const std = @import("std");
const builtin = @import("shared_builtin");
const wraith = @import("wraith");
const rt = @import("skry_rt_zig");
const Mono = @import("Mono.zig");
const Il2Cpp = @import("Il2Cpp.zig");
const CoreClr = @import("CoreClr.zig");
const Dotnet = @import("Dotnet.zig");
const clr = @import("lib_clr");
const Runtime = @import("Runtime.zig").Runtime;
const Source = @import("Source.zig").Source;
const W = wraith.Wraith;
const Skry = wraith.Skry;
const skry = wraith.skry;

pub const std_options: std.Options = .{ .log_level = .info, .logFn = builtin.logFn };
pub const panic = builtin.panic;

/// How often it looks for a runtime to start.
const look_ms = 250;

/// How long after it starts before it's used, so the game's own setup isn't raced.
const settle_ms = 1000;

/// How often its assemblies are counted.
const count_ms = 2000;

/// How often to check things a runtime watches, and whether there are any.
const watch_ms = 10;
const unwatched_ms = 100;

const Heaps = builtin.Heaps(enum { main });

const Plugin = struct {
    api: W.Api = .none,
    heaps: Heaps = undefined,
    dotnet: Dotnet = undefined,
    watching: W.TaskGroup = .none,

    pub fn start(p: *Plugin, given: W.Api) Skry.Promise(W.StartError) {
        p.api = given;
        p.heaps = .init(given);
        builtin.log_a = p.heaps.get(.main);
        builtin.log = given.log();
        builtin.tasks = .{ .tasks = given.tasks(), .heap = given.heap() };
        p.dotnet = .{ .gpa = p.heaps.get(.main), .api = given };
        given.loadDotnet(.from(&p.dotnet));
        p.watching = given.tasks().group();
        const going = p.watching.table != null and p.watching.start(.init(p, watch));
        return .ready(given.runtime(), if (going) {} else @as(W.StartError.Error!void, error.Failed));
    }

    pub fn stop(p: *Plugin) Skry.Done {
        // Its offer ends with it
        p.watching.drop();
        p.watching = .none;
        return .ready(p.api.runtime());
    }

    fn watch(p: *Plugin) void {
        const all = Mono.modules ++ Il2Cpp.modules ++ CoreClr.modules;
        var names: [all.len]skry.String = undefined;
        for (&names, all) |*n, m| n.* = .from(m);
        var looking: []const skry.String = &names;
        while (true) {
            const found = p.api.memory().awaitModule(looking) orelse return;
            // A plugin's call to a function that C# hooked would take its fiber into the runtime, which has to see threads end
            p.api.tasks().disableFibers();
            const name = found.name.slice();
            inline for (.{ Mono, Il2Cpp, CoreClr }) |B| for (B.modules) |m| if (std.ascii.eqlIgnoreCase(m, name)) {
                if (B != CoreClr or !p.dotnet.isOurs()) return p.serve(B, m);
                // Wraith's .NET, which the game won't load another of
                looking = names[0 .. names.len - CoreClr.modules.len];
            };
        }
    }

    fn serve(p: *Plugin, comptime B: type, module: []const u8) void {
        if (B == CoreClr) {
            const b = p.joined() orelse return;
            return p.offer(B, b, b.label(), "");
        }
        var missing: []const u8 = "";
        const label = B.label(module);
        const b = B.load(p.api.memory(), module, &missing) catch return std.log.err("the game's {s} has no {s}, so its C# can't be read", .{ label, missing });
        while (!b.started()) if (!p.sleep(look_ms)) return;
        if (!p.sleep(settle_ms)) return;
        p.offer(B, b, label, module);
    }

    /// The game's .NET, once it's started. Null if the plugin is stopping, or if it failed, which is logged.
    fn joined(p: *Plugin) ?CoreClr {
        var why: clr.Why = .init(p.heaps.get(.main));
        defer why.deinit();
        const reflector = p.dotnet.game(&why) catch |err| {
            if (err != error.Stopped) std.log.warn("can't read the game's C#: {f}", .{Dotnet.Problem{ .err = err, .why = why }});
            return null;
        };
        return CoreClr.init(p.heaps.get(.main), p.api, reflector) catch null;
    }

    /// Offers the runtime, in `module`, until the plugin stops.
    fn offer(p: *Plugin, comptime B: type, b: B, label: []const u8, module: []const u8) void {
        var r: Runtime(B) = .init(b, p.heaps.get(.main), p.api, label);
        defer r.deinit();
        var counted = r.count() catch 0;
        const offered = p.api.managed().offer(.from(&r));
        if (offered.table == null) return;
        defer offered.drop();
        const ending = if (@hasDecl(B, "shutdown")) Ending(Runtime(B)).hook(p.api, &r, module) else W.Hook.none;
        defer ending.drop();
        var source: Source(Runtime(B)) = .{ .r = &r };
        const types = p.api.types().offer(.from(&source));
        defer types.drop();
        std.log.info("the game's C# runs on {s}", .{label});
        var since: i64 = 0;
        var watching = false;
        while (p.sleep(if (!@hasDecl(B, "watch")) count_ms else if (watching) watch_ms else unwatched_ms)) {
            if (@hasDecl(B, "watch")) {
                since += if (watching) watch_ms else unwatched_ms;
                watching = r.b.watch();
                if (since < count_ms) continue;
                since = 0;
            }
            const n = r.count() catch continue;
            if (n == counted) continue;
            counted = n;
            offered.changed();
            if (types.table != null) types.changed();
        }
    }

    /// False as it stops.
    fn sleep(p: *Plugin, ms: i64) bool {
        return p.api.tasks().sleep(ms * std.time.ns_per_ms);
    }
};

/// Ends `R` as the game shuts its runtime down, before the game does, as a thread attaching after that is thrown at.
fn Ending(comptime R: type) type {
    const shutdown = R.Backend.shutdown;
    return struct {
        /// There before the detour's first call.
        var runtime: *R = undefined;
        var no_args: W.Detour(fn () callconv(.c) void) = undefined;
        var an_arg: W.Detour(fn (usize) callconv(.c) void) = undefined;

        fn hook(api: W.Api, r: *R, module: []const u8) W.Hook {
            runtime = r;
            const at = api.memory().exported(module, shutdown.name) catch return .none;
            const made = switch (shutdown.args) {
                0 => add(api, at, none, &no_args),
                1 => add(api, at, one, &an_arg),
                else => unreachable,
            };
            return made catch |err| {
                std.log.warn("can't hook {s}, so calls as the game exits can crash it: {s}", .{ shutdown.name, rt.explanation(api.runtime(), err) });
                return .none;
            };
        }

        fn add(api: W.Api, at: usize, comptime detour: anytype, into: anytype) W.HookError.Error!W.Hook {
            try api.hooks().add(@TypeOf(detour), @ptrFromInt(at), .from(detour), into, .{ .direct = true });
            return into.hook;
        }

        fn none() callconv(.c) void {
            ended();
            no_args.original();
        }

        fn one(x: usize) callconv(.c) void {
            ended();
            an_arg.original(x);
        }

        fn ended() void {
            std.log.info("the game's shutting its C# down", .{});
            runtime.end();
        }
    };
}

var plugin: Plugin = .{};

comptime {
    W.entry.give(&plugin);
}

test {
    _ = @import("lookups.zig");
    _ = @import("values.zig");
    _ = @import("said.zig");
    _ = @import("Source.zig");
    _ = Runtime(Mono);
    _ = Runtime(Il2Cpp);
    _ = Runtime(CoreClr);
}
