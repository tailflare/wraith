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
        const made = try e.make(c.a, target, options) orelse {
            try c.out.print("{x}  no unique signature\n", .{target});
            good = false;
            continue;
        };
        try c.out.print("{x}  {f}\n", .{ target, made.sig });
        if (made.found.at != target) try c.out.print("    from {x}, which points to it\n", .{made.found.at});
    }
    return good;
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
    var good = true;
    for (args[1..]) |text| if (try c.say(&e, text, text, false) != .ok) {
        good = false;
    };
    return good;
}

const Verdict = enum { ok, wrong, unknown };

/// Says where `text` is, as `name`'s.
fn say(c: Code, e: *const Exe, name: []const u8, text: []const u8, shorter: bool) !Verdict {
    const found = try c.locate(e, text);
    if (found.unknown) |what| {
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
        try c.out.print("{s}, {t}\n", .{ e.name, e.mode });
        var counts: std.EnumArray(Verdict, usize) = .initFill(0);
        for (found.list.items) |l| {
            if (l.mode) |m| if (m != e.mode) continue;
            counts.getPtr(try c.say(&e, l.name, l.text, shorter)).* += 1;
            try c.out.flush();
        }
        try c.out.print("{d} ok, {d} wrong, {d} unknown\n", .{ counts.get(.ok), counts.get(.wrong), counts.get(.unknown) });
        if (counts.get(.wrong) > 0) good = false;
    }
    return good;
}

/// What files say is somewhere in the game.
const Locations = struct {
    c: Code,
    list: std.ArrayList(Location) = .empty,

    /// A file didn't parse.
    is_wrong: bool = false,

    const Location = struct {
        /// The name of the module or function there, and its line.
        name: []const u8,
        text: []const u8,

        /// The bitness it's for, if it says.
        mode: ?mem.insn.Mode,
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
                .directory => if (x.name[0] != '.' and !std.mem.startsWith(u8, x.name, "zig-")) try l.gather(inner),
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
        try l.items(.{ .path = path, .source = source }, "", ast.items);
    }

    fn items(l: *Locations, file: File, round: []const u8, all: []const Ast.Item) error{OutOfMemory}!void {
        for (all) |item| {
            const name = switch (item.kind) {
                .namespace => |n| try std.mem.join(l.c.a, ".", n.name),
                .container => |n| try std.mem.join(l.c.a, ".", n.name),
                .function => |f| try std.mem.join(l.c.a, ".", f.name),
                .static => |s| s.name,
                else => round,
            };
            for (item.attributes) |x| try l.attribute(file, name, x);
            switch (item.kind) {
                .namespace => |n| if (n.items) |inside| try l.items(file, name, inside),
                .container => |n| try l.items(file, name, n.members),
                else => {},
            }
        }
    }

    fn attribute(l: *Locations, file: File, name: []const u8, x: Ast.Attribute) !void {
        const a = l.c.a;
        for ([_][]const u8{ "At", "Patch", "Inject" }) |known| {
            if (std.mem.eql(u8, x.name[x.name.len - 1], known)) break;
        } else return;
        for (x.args orelse return, 0..) |arg, i| {
            var mode: ?mem.insn.Mode = null;
            var key: []const u8 = "";
            if (arg.key) |picks| {
                key = picks[0].name;
                // A patch's other fields
                if (std.mem.eql(u8, key, "size") or std.mem.eql(u8, key, "expect")) continue;
                mode = std.meta.stringToEnum(mem.insn.Mode, key);
            } else if (i > 0) continue;
            var text: std.Io.Writer.Allocating = .init(a);
            write(&text.writer, arg.value, true) catch return error.OutOfMemory;
            try l.list.append(a, .{
                .name = try std.fmt.allocPrint(a, "{s}{s}{s} ({s}:{d})", .{ name, if (key.len > 0) " " else "", key, file.path, lang.location(file.source, arg.at).line }),
                .text = text.written(),
                .mode = mode,
            });
        }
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

test "what files say is somewhere" {
    var arena: std.heap.ArenaAllocator = .init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    var l: Locations = .{ .c = .{ .a = a, .io = std.testing.io, .out = undefined, .wrong = undefined } };
    const source =
        \\namespace Example;
        \\[At(x86: game.exe + 0x10, x64: [Sig("48 8B ?? ??", Rip)] + 8)] static one: i32;
        \\[At("example.exe+0x20")] fn two() void;
        \\[At(Missing.Type)] struct Three { x: NotThere }
        \\namespace Four { [Patch(Sig("90"), expect: "90")] code asm { nop }
        \\}
    ;
    try l.items(.{ .path = "a.wrs", .source = source }, "", (try lang.parse(a, source, null)).items);
    const wanted = [_]struct { []const u8, []const u8, ?mem.insn.Mode }{
        .{ "one x86 (a.wrs:2)", "(game.exe + 0x10)", .x86 },
        .{ "one x64 (a.wrs:2)", "([Sig(\"48 8B ?? ??\", Rip)] + 8)", .x64 },
        .{ "two (a.wrs:3)", "example.exe+0x20", null },
        .{ "Three (a.wrs:4)", "Missing.Type", null },
        .{ "Four (a.wrs:5)", "Sig(\"90\")", null },
    };
    try std.testing.expectEqual(wanted.len, l.list.items.len);
    for (wanted, l.list.items) |want, got| {
        try std.testing.expectEqualStrings(want[0], got.name);
        try std.testing.expectEqualStrings(want[1], got.text);
        try std.testing.expectEqual(want[2], got.mode);
    }
}
