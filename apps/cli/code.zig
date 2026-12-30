//! `wraith code`: makes sigs and checks them, in a game's exe on disk. It asks nothing of the daemon.

const std = @import("std");
const mem = @import("host_mem");
const lang = @import("skry_lang");
const plugins = @import("shared_plugins");

const Allocator = std.mem.Allocator;
const Ast = lang.Ast;
const Exe = mem.Exe;

const Code = @This();

a: Allocator,
io: std.Io,
out: *std.Io.Writer,
wrong: *std.Io.Writer,

/// Whether all went well, or `error.Usage`.
pub fn run(c: Code, args: []const []const u8) !bool {
    if (args.len < 3) return error.Usage;
    const rest = args[1..];
    if (std.mem.eql(u8, args[0], "sig")) return c.sig(rest);
    if (std.mem.eql(u8, args[0], "str")) return c.str(rest);
    if (std.mem.eql(u8, args[0], "find")) return c.find(rest);
    if (std.mem.eql(u8, args[0], "check")) return c.check(rest);
    return error.Usage;
}

fn open(c: Code, path: []const u8) !?Exe {
    const file = std.Io.Dir.cwd().readFileAlloc(c.io, path, c.a, .unlimited) catch |err| {
        if (err == error.OutOfMemory) return error.OutOfMemory;
        try c.wrong.print("can't read {s}: {t}\n", .{ path, err });
        return null;
    };
    return Exe.read(c.a, std.fs.path.basename(path), file) catch |err| {
        if (err == error.OutOfMemory) return error.OutOfMemory;
        try c.wrong.print("can't read {s}: {t}\n", .{ path, err });
        return null;
    };
}

/// The address in `text`: hex like Ghidra's, or location text.
fn place(c: Code, e: *const Exe, text: []const u8) !?usize {
    const digits = std.mem.cutPrefix(u8, text, "0x") orelse text;
    if (std.fmt.parseInt(usize, digits, 16)) |at| return at else |_| {}
    const found = try c.locate(e, text);
    if (found.why) |why| try c.wrong.print("{s}\n", .{why});
    return if (found.why == null) found.at else null;
}

/// The DLLs in an exe's folder and those in it, read as locations name them.
const Dlls = struct {
    c: Code,
    folder: []const u8,

    /// Each one's path from there. Null till one's asked for.
    paths: ?[]const []const u8 = null,

    read: std.ArrayList(Exe) = .empty,

    fn of(c: Code, exe: []const u8) Dlls {
        return .{ .c = c, .folder = std.fs.path.dirname(exe) orelse "." };
    }

    /// The one called `name` with the exe's bitness.
    fn named(d: *Dlls, name: []const u8, mode: mem.insn.Mode) !?Exe {
        for (d.read.items) |e| if (std.ascii.eqlIgnoreCase(e.name, name) and e.mode == mode) return e;
        if (d.paths == null) d.paths = try d.list();
        for (d.paths.?) |path| if (std.ascii.eqlIgnoreCase(std.fs.path.basename(path), name)) {
            const e = try d.c.open(try std.fs.path.join(d.c.a, &.{ d.folder, path })) orelse continue;
            if (e.mode != mode) continue;
            try d.read.append(d.c.a, e);
            return e;
        };
        return null;
    }

    fn list(d: Dlls) ![]const []const u8 {
        const c = d.c;
        var all: std.ArrayList([]const u8) = .empty;
        d.gather(&all) catch |err| {
            if (err == error.OutOfMemory) return error.OutOfMemory;
            try c.wrong.print("can't look for DLLs in {s}: {t}\n", .{ d.folder, err });
        };
        return all.items;
    }

    fn gather(d: Dlls, all: *std.ArrayList([]const u8)) !void {
        const c = d.c;
        var dir = try std.Io.Dir.cwd().openDir(c.io, d.folder, .{ .iterate = true });
        defer dir.close(c.io);
        var walker = try dir.walk(c.a);
        defer walker.deinit(c.io);
        while (try walker.next(c.io)) |x| {
            if (x.kind == .file and std.ascii.endsWithIgnoreCase(x.basename, ".dll")) try all.append(c.a, try c.a.dupe(u8, x.path));
        }
    }
};

const Located = struct {
    at: usize = 0,

    /// Why it isn't anywhere.
    why: ?[]const u8 = null,

    /// It's past a pointer the game sets as it runs, so `at` isn't where it'll be.
    pointer: bool = false,

    /// Data that only the running game has.
    unknown: ?[]const u8 = null,

    scans: []const Exe.Lookup.Seen,
};

fn locate(c: Code, e: *const Exe, text: []const u8) !Located {
    var l: Exe.Lookup = .{ .exe = e, .arena = c.a };
    var problem: mem.Location.Problem = .init(c.a);
    var pointer = false;
    const at = mem.Location.eval(text, .{ .symbols = l.symbols(), .memory = unset, .read = &pointer }, &problem) catch {
        for (l.scans.items) |x| if (x.result == .elsewhere) {
            l.unknown = x.result.elsewhere;
        };
        return .{ .why = problem.message(), .pointer = pointer, .unknown = l.unknown, .scans = l.scans.items };
    };
    return .{ .at = at, .pointer = pointer, .scans = l.scans.items };
}

/// Stands in for data only the running game has. Reads as zeros, so signatures after a pointer still get checked.
const unset: mem.Memory = .{ .vtable = &.{ .read = struct {
    fn read(_: ?*anyopaque, _: usize, bytes: []u8) mem.Memory.Error!void {
        @memset(bytes, 0);
    }
}.read } };

fn sig(c: Code, given: []const []const u8) !bool {
    var options: mem.sig_maker.Options = .{};
    var args = given;
    while (args.len > 2 and std.mem.startsWith(u8, args[0], "--")) : (args = args[2..]) {
        const which = if (std.mem.eql(u8, args[0], "--min")) &options.min_len else if (std.mem.eql(u8, args[0], "--max")) &options.max_len else if (std.mem.eql(u8, args[0], "--fixed")) &options.min_fixed else return error.Usage;
        which.* = std.fmt.parseInt(usize, args[1], 10) catch return error.Usage;
    }
    if (args.len < 2 or options.min_len == 0 or options.max_len < @max(options.min_len, options.min_fixed)) return error.Usage;
    const e = try c.open(args[0]) orelse return false;
    var good = true;
    for (args[1..]) |text| {
        const target = try c.place(&e, text) orelse {
            good = false;
            continue;
        };
        // A class's table is found by its name
        const classes = try e.image(c.a);
        if (try mem.classes.nameOf(c.a, classes, target)) |class| {
            try c.out.print("{x}  Class(\"{s}\")\n", .{ target, class });
            continue;
        }
        const slots = try mem.classes.slotsOf(c.a, classes, target);
        const made = try e.make(c.a, target, options) orelse {
            try c.out.print("{x}  no unique signature\n", .{target});
            try c.saySlots(slots);
            if (slots.len == 0) good = false;
            continue;
        };
        try c.out.print("{x}  {f}\n", .{ target, made.sig });
        if (made.found.at != target) try c.out.print("    from {x}, which points to it\n", .{made.found.at});
        try c.saySlots(slots);
    }
    return good;
}

fn saySlots(c: Code, slots: []const mem.classes.Slot) !void {
    for (slots) |s| try c.out.print("    slot {d} of Class(\"{s}\")\n", .{ s.index, s.class });
}

fn str(c: Code, args: []const []const u8) !bool {
    const e = try c.open(args[0]) orelse return false;
    var good = true;
    for (args[1..]) |text| {
        const all = try e.uses(c.a, text);
        try c.out.print("\"{s}\"\n", .{text});
        for (all) |at| {
            try c.out.print("    {x}", .{at});
            if (e.functionOf(at)) |f| try c.out.print("  in {x}\n", .{f}) else |_| try c.out.writeAll("\n");
        }
        if (all.len == 1) {
            try c.out.print("    Str(\"{s}\") works on its own\n", .{text});
        } else if (all.len > 1 and e.inOneFunction(all)) {
            try c.out.print("    Str(\"{s}\", Function) works on its own\n", .{text});
        } else {
            try c.out.writeAll(if (all.len == 0) "    not used by any code, or part of another string\n" else "    used by several functions, needs FirstMatch or other text\n");
            good = false;
        }
    }
    return good;
}

fn find(c: Code, args: []const []const u8) !bool {
    const e = try c.open(args[0]) orelse return false;
    var dlls: Dlls = .of(c, args[0]);
    var good = true;
    for (args[1..]) |text| if (try c.say(&e, &dlls, text, text, false) != .ok) {
        good = false;
    };
    return good;
}

const Verdict = enum { ok, wrong, unknown };

/// Says where `text` is, as `name`'s. In one of `dlls` if it names that.
fn say(c: Code, e: *const Exe, dlls: ?*Dlls, name: []const u8, text: []const u8, shorter: bool) !Verdict {
    const found = try c.locate(e, text);
    if (found.unknown) |what| {
        if (dlls) |d| if (try d.named(what, e.mode)) |dll| return c.say(&dll, null, name, text, shorter);
        try c.out.print("unknown  {s}: {s} is only in the running game\n", .{ name, what });
        return .unknown;
    }
    if (found.why) |why| {
        // It says a location alone already
        if (std.mem.startsWith(u8, why, name)) try c.out.print("wrong    {s}\n", .{why}) else try c.out.print("wrong    {s}: {s}\n", .{ name, why });
        for (found.scans) |s| if (s.result.scanned.count > 1) try c.out.print("    {d} times: {s}\n", .{ s.result.scanned.count, s.text });
        return .wrong;
    }
    if (found.pointer) {
        // What the pointer's read from
        try c.out.print("ok       {s}  past a pointer", .{name});
        for (found.scans) |s| if (s.result.scanned.at.orNull()) |at| try c.out.print("  {x}", .{at});
        try c.out.writeAll("\n");
    } else try c.out.print("ok       {s}  {x}  {s}+0x{x}\n", .{ name, found.at, e.name, found.at -% e.base });
    if (shorter) for (found.scans) |s| {
        const pattern = mem.Sig.patternIn(s.text) orelse continue;
        const at = s.result.scanned.at.orNull() orelse continue;
        const made = try e.make(c.a, at, .{}) orelse continue;
        if (made.found.pattern.len < (try mem.pattern.parseAlloc(c.a, pattern)).len) try c.out.print("    shorter: {f}\n", .{made.sig});
    };
    return .ok;
}

/// Checks every location in the `.skry` and `.wrs` files under a path against each exe. Files are only parsed, so missing dependencies are fine.
fn check(c: Code, given: []const []const u8) !bool {
    const shorter = std.mem.eql(u8, given[0], "--shorter");
    const args = if (shorter) given[1..] else given;
    if (args.len < 2) return error.Usage;
    var found: Locations = .{ .c = c };
    found.gather(args[0]) catch |err| {
        if (err == error.OutOfMemory) return error.OutOfMemory;
        try c.wrong.print("can't read {s}: {t}\n", .{ args[0], err });
        return false;
    };
    var good = !found.is_wrong;
    for (args[1..]) |path| {
        const e = try c.open(path) orelse {
            good = false;
            continue;
        };
        var dlls: Dlls = .of(c, path);
        const game: Game = .{ .sets = found.sets.items, .exe = e.name, .mode = e.mode };
        try c.out.print("{s}, {t}", .{ e.name, e.mode });
        for (game.sets) |set| if (game.tagOf(set)) |i| try c.out.print(", {s}", .{set.tags[i].name});
        try c.out.writeAll("\n");
        var counts: std.EnumArray(Verdict, usize) = .initFill(0);
        for (found.list.items) |l| {
            if (!l.isIn(game)) continue;
            counts.getPtr(try c.say(&e, &dlls, l.name, l.text, shorter)).* += 1;
            try c.out.flush();
        }
        try c.out.print("{d} ok, {d} wrong, {d} unknown\n", .{ counts.get(.ok), counts.get(.wrong), counts.get(.unknown) });
        if (counts.get(.wrong) > 0) good = false;
    }
    return good;
}

/// The game an exe is, for keys and `Only`.
const Game = struct {
    sets: []const plugins.games.Set,
    exe: []const u8,
    mode: mem.insn.Mode,

    /// Which of the set's tags is for it, if one is.
    fn tagOf(g: Game, set: plugins.games.Set) ?usize {
        for (set.tags, 0..) |t, i| if (t.is(.{ .exe = g.exe })) return i;
        return null;
    }

    /// Whether any of them is it. Null if that can't be told, like for a set none of whose tags has the exe.
    fn isAny(g: Game, picks: []const Ast.Pick) ?bool {
        var known = true;
        for (picks) |p| {
            const is = g.isIt(p) orelse {
                known = false;
                continue;
            };
            if (is != p.negated) return true;
        }
        return if (known) false else null;
    }

    /// How many bases down from tag `at` the first in the range is. Null if there's none.
    fn stepsTo(set: plugins.games.Set, tag: usize, i: usize, range: @FieldType(Ast.Pick, "range")) ?u32 {
        var at = tag;
        var steps: u32 = 0;
        while (switch (range) {
            .one => at != i,
            .onward => at < i,
            .through => at > i,
        }) : (steps += 1) at = set.tags[at].base orelse return null;
        return steps;
    }

    /// The fewest steps from the game to a tag they name.
    fn nearness(g: Game, picks: []const Ast.Pick) ?u32 {
        var least: ?u32 = null;
        for (picks) |p| if (!p.negated) for (g.sets) |set| for (set.tags, 0..) |t, i| if (std.mem.eql(u8, t.name, p.name)) {
            const steps = stepsTo(set, g.tagOf(set) orelse continue, i, p.range) orelse continue;
            least = @min(least orelse steps, steps);
        };
        return least;
    }

    fn isIt(g: Game, p: Ast.Pick) ?bool {
        for (g.sets) |set| for (set.tags, 0..) |t, i| if (std.mem.eql(u8, t.name, p.name)) {
            return stepsTo(set, g.tagOf(set) orelse return null, i, p.range) != null;
        };
        const platforms = lang.platformsNamed(p.name) orelse return null;
        return platforms.contains(switch (g.mode) {
            .x86 => .windows_x86,
            .x64 => .windows_x64,
        });
    }
};

/// What files say is somewhere in the game.
const Locations = struct {
    c: Code,
    list: std.ArrayList(Location) = .empty,

    /// Every file's targets.
    sets: std.ArrayList(plugins.games.Set) = .empty,

    /// A file didn't parse.
    is_wrong: bool = false,

    const Location = struct {
        /// The name of the module or function there, and its line.
        name: []const u8,

        text: []const u8,

        /// What the game has to be: its key, and each `Only` on it and around it.
        only: []const []const Ast.Pick,

        /// The other keys, for one without a key.
        others: []const []const Ast.Pick = &.{},

        /// Its key and all of them, for one with a key. The one naming the nearest tag holds.
        key: ?[]const Ast.Pick = null,
        keys: []const []const Ast.Pick = &.{},

        fn isIn(l: Location, game: Game) bool {
            for (l.only) |x| if (game.isAny(x) == false) return false;
            for (l.others) |x| if (game.isAny(x) == true) return false;
            if (l.key) |key| if (game.nearness(key)) |steps| for (l.keys) |x| {
                if ((game.nearness(x) orelse continue) < steps) return false;
            };
            return true;
        }
    };

    const File = struct { path: []const u8, source: []const u8 };

    fn gather(l: *Locations, path: []const u8) !void {
        const c = l.c;
        if (plugins.isSkry(path)) return l.read(path);
        var dir = try std.Io.Dir.cwd().openDir(c.io, path, .{ .iterate = true });
        defer dir.close(c.io);
        var it = dir.iterate();
        while (try it.next(c.io)) |x| {
            const inner = try std.fs.path.join(c.a, &.{ path, x.name });
            switch (x.kind) {
                .file => if (plugins.isSkry(x.name)) try l.read(inner),
                .directory => {
                    // What's built or fetched
                    const is_ours = for ([_][]const u8{ "dist", "node_modules", "zig-out", "zig-pkg" }) |other| {
                        if (std.mem.eql(u8, x.name, other)) break false;
                    } else x.name[0] != '.';
                    if (is_ours) try l.gather(inner);
                },
                else => {},
            }
        }
    }

    fn read(l: *Locations, path: []const u8) !void {
        const c = l.c;
        const source = try std.Io.Dir.cwd().readFileAlloc(c.io, path, c.a, .unlimited);
        var wrong: lang.Diagnostic = undefined;
        const ast = lang.parse(c.a, source, &wrong) catch |err| {
            if (err == error.OutOfMemory) return error.OutOfMemory;
            const at = lang.location(source, wrong.at);
            try c.wrong.print("{s}:{d}:{d}: {s}\n", .{ path, at.line, at.column, wrong.message });
            l.is_wrong = true;
            return;
        };
        try l.sets.appendSlice(c.a, try plugins.games.in(c.a, c.a, source));
        try l.items(.{ .path = path, .source = source }, "", &.{}, ast.items);
    }

    fn items(l: *Locations, file: File, round: []const u8, only: []const []const Ast.Pick, all: []const Ast.Item) error{OutOfMemory}!void {
        for (all) |item| {
            const name = switch (item.kind) {
                .namespace => |n| try std.mem.join(l.c.a, ".", n.name),
                .container => |n| try std.mem.join(l.c.a, ".", n.name),
                .function => |f| try std.mem.join(l.c.a, ".", f.name),
                .opaque_ => |n| try std.mem.join(l.c.a, ".", n.name),
                .static => |s| s.name,
                else => round,
            };
            var here: std.ArrayList([]const Ast.Pick) = .empty;
            try here.appendSlice(l.c.a, only);
            for (item.attributes) |x| if (std.mem.eql(u8, x.name[x.name.len - 1], "Only")) for (x.args orelse &.{}) |arg| {
                if (try picksOf(l.c.a, arg)) |picks| try here.append(l.c.a, picks);
            };
            for (item.attributes) |x| try l.attribute(file, name, here.items, x);
            switch (item.kind) {
                .namespace => |n| if (n.items) |inside| try l.items(file, name, here.items, inside),
                .container => |n| try l.items(file, name, here.items, n.members),
                .opaque_ => |n| try l.items(file, name, here.items, n.members),
                else => {},
            }
        }
    }

    fn attribute(l: *Locations, file: File, name: []const u8, only: []const []const Ast.Pick, x: Ast.Attribute) !void {
        const a = l.c.a;
        for ([_][]const u8{ "At", "Patch", "Inject" }) |known| {
            if (std.mem.eql(u8, x.name[x.name.len - 1], known)) break;
        } else return;
        var keys: std.ArrayList([]const Ast.Pick) = .empty;
        for (x.args orelse return) |arg| if (arg.key) |picks| try keys.append(a, picks);
        for (x.args.?, 0..) |arg, i| {
            var needs: std.ArrayList([]const Ast.Pick) = .empty;
            try needs.appendSlice(a, only);
            var others: std.ArrayList([]const Ast.Pick) = .empty;
            var key: []const u8 = "";
            if (arg.key) |picks| {
                key = picks[0].name;
                // A patch's other fields
                if (std.mem.eql(u8, key, "size") or std.mem.eql(u8, key, "expect")) continue;
                for (picks[1..]) |p| key = try std.fmt.allocPrint(a, "{s} | {s}", .{ key, p.name });
                try needs.append(a, picks);
            } else {
                if (i > 0) continue;
                others = keys;
            }
            var text: std.Io.Writer.Allocating = .init(a);
            write(&text.writer, arg.value, true) catch return error.OutOfMemory;
            try l.list.append(a, .{
                .name = try std.fmt.allocPrint(a, "{s}{s}{s} ({s}:{d})", .{ name, if (key.len > 0) " " else "", key, file.path, lang.location(file.source, arg.at).line }),
                .text = text.written(),
                .only = needs.items,
                .others = others.items,
                .key = arg.key,
                .keys = keys.items,
            });
        }
    }

    /// What an `Only`'s argument names.
    fn picksOf(a: Allocator, arg: Ast.Arg) !?[]const Ast.Pick {
        return switch (arg.value.kind) {
            .picks => |picks| picks,
            .path => |path| if (path.len == 1) try a.dupe(Ast.Pick, &.{.{ .name = path[0] }}) else null,
            else => null,
        };
    }

    /// Written as location text, with quoted text as is.
    fn write(w: *std.Io.Writer, e: *const Ast.Expr, is_whole: bool) std.Io.Writer.Error!void {
        switch (e.kind) {
            .number => |n| try w.writeAll(n),
            .string => |s| if (is_whole) try w.writeAll(s) else try w.print("\"{s}\"", .{s}),
            .path => |path| try writePath(w, path),
            .call => |x| {
                try writePath(w, x.callee);
                try w.writeByte('(');
                for (x.args, 0..) |arg, i| {
                    if (i > 0) try w.writeAll(", ");
                    try write(w, arg.value, false);
                }
                try w.writeByte(')');
            },
            .negate => |x| {
                try w.writeByte('-');
                try write(w, x, false);
            },
            .bracket => |x| {
                try w.writeByte('[');
                try write(w, x, false);
                try w.writeByte(']');
            },
            .binary => |b| {
                try w.writeByte('(');
                try write(w, b.lhs, false);
                try w.writeAll(switch (b.op) {
                    .add => " + ",
                    .sub => " - ",
                    .mul => " * ",
                    .div => " / ",
                    .mod => " % ",
                });
                try write(w, b.rhs, false);
                try w.writeByte(')');
            },
            .picks, .literal => try w.writeByte('?'),
        }
    }

    fn writePath(w: *std.Io.Writer, path: Ast.Path) !void {
        for (path, 0..) |part, i| {
            if (i > 0) try w.writeByte('.');
            try w.writeAll(part);
        }
    }
};

const tests = struct {
    fn testGathered(a: Allocator, source: []const u8) !Locations {
        var l: Locations = .{ .c = .{ .a = a, .io = std.testing.io, .out = undefined, .wrong = undefined } };
        try l.sets.appendSlice(a, try plugins.games.in(a, a, source));
        try l.items(.{ .path = "a.wrs", .source = source }, "", &.{}, (try lang.parse(a, source, null)).items);
        return l;
    }

    test "what files say is somewhere" {
        var arena: std.heap.ArenaAllocator = .init(std.testing.allocator);
        defer arena.deinit();
        const l = try testGathered(arena.allocator(),
            \\namespace Example;
            \\[At(x86: game.exe + 0x10, x64: [Sig("48 8B ?? ??", Rip)] + 8)] static one: i32;
            \\[At("example.exe+0x20")] fn two() void;
            \\[At(Missing.Type)] struct Three { x: NotThere }
            \\namespace Four { [Patch(Sig("90"), expect: "90")] code asm { nop }
            \\}
            \\opaque Five { [At(Sig("91"))] fn go() void; }
        );
        const wanted = [_]struct { []const u8, []const u8 }{
            .{ "one x86 (a.wrs:2)", "(game.exe + 0x10)" },
            .{ "one x64 (a.wrs:2)", "([Sig(\"48 8B ?? ??\", Rip)] + 8)" },
            .{ "two (a.wrs:3)", "example.exe+0x20" },
            .{ "Three (a.wrs:4)", "Missing.Type" },
            .{ "Four (a.wrs:5)", "Sig(\"90\")" },
            .{ "go (a.wrs:7)", "Sig(\"91\")" },
        };
        try std.testing.expectEqual(wanted.len, l.list.items.len);
        for (wanted, l.list.items) |want, got| {
            try std.testing.expectEqualStrings(want[0], got.name);
            try std.testing.expectEqualStrings(want[1], got.text);
        }
    }

    test "a location in a DLL is looked for in the exe's folder" {
        const testing = std.testing;
        var arena: std.heap.ArenaAllocator = .init(testing.allocator);
        defer arena.deinit();
        const a = arena.allocator();
        var tmp = testing.tmpDir(.{});
        defer tmp.cleanup();
        const program = try std.Io.Dir.cwd().readFileAlloc(testing.io, (try mem.Module.main().path(a)).?, a, .unlimited);
        try tmp.dir.createDirPath(testing.io, "data/x64");
        for ([_][]const u8{ "game.exe", "data/x64/Engine.dll" }) |path| try tmp.dir.writeFile(testing.io, .{ .sub_path = path, .data = program });
        var out: std.Io.Writer.Allocating = .init(a);
        const c: Code = .{ .a = a, .io = testing.io, .out = &out.writer, .wrong = &out.writer };
        const exe = try tmp.dir.realPathFileAlloc(testing.io, "game.exe", a);
        try testing.expect(try c.find(&.{ exe, "\"engine.dll\" + 0x10" }));
        try testing.expect(std.mem.find(u8, out.written(), "Engine.dll+0x10") != null);
        out.clearRetainingCapacity();
        try testing.expect(!try c.find(&.{ exe, "\"other.dll\" + 0x10" }));
        try testing.expect(std.mem.startsWith(u8, out.written(), "unknown"));
    }

    test "an exe is checked for what its tag has" {
        var arena: std.heap.ArenaAllocator = .init(std.testing.allocator);
        defer arena.deinit();
        const l = try testGathered(arena.allocator(),
            \\targets Example { [Exes("first.exe")] First: x64, [Exes("second.exe")] Second: x64, [Exes("third.exe")] Third: x86 }
            \\[At(First: 1, Second | Third: 2)] static keyed: i32;
            \\[At(3, Third: 4)] static usual: i32;
            \\[Only(Second..)] struct Later { [Only(x64), At(5)] fn go() void; [Only(!Second), At(6)] fn stay() void; }
            \\[At(x86: 7, x64: 8)] static sized: i32;
        );
        for ([_]struct { []const u8, mem.insn.Mode, []const u8 }{
            .{ "First.exe", .x64, "138" },
            .{ "second.exe", .x64, "2358" },
            .{ "third.exe", .x86, "2467" },
            // No tag has it, so only its bitness is known
            .{ "other.exe", .x64, "1234568" },
        }) |case| {
            const game: Game = .{ .sets = l.sets.items, .exe = case[0], .mode = case[1] };
            var got: std.ArrayList(u8) = .empty;
            for (l.list.items) |x| if (x.isIn(game)) try got.appendSlice(arena.allocator(), x.text);
            try std.testing.expectEqualStrings(case[2], got.items);
        }
    }
};

test {
    _ = tests;
}
