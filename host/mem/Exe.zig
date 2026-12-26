//! An exe or DLL from its file, laid out at its preferred base like in Ghidra. For signatures without the game running.

const Exe = @This();

const std = @import("std");
const coff = std.coff;
const insn = @import("host_asm").insn;

const Address = @import("Address.zig");
const Memory = @import("Memory.zig");
const Sig = @import("Sig.zig");
const Symbols = @import("Symbols.zig");
const functions = @import("functions.zig");
const pattern = @import("pattern.zig");
const refs = @import("refs.zig");
const classes = @import("classes.zig");
const scans = @import("scans.zig");
const sig_maker = @import("sig_maker.zig");

/// Its file's, like `game.exe`.
name: []const u8,

/// All of it, from its headers on, with zeros where nothing's in the file.
bytes: []const u8,

base: usize,
sections: []const coff.SectionHeader,
mode: insn.Mode,

/// `file` is all of it. What this holds is in `arena`.
pub fn read(arena: std.mem.Allocator, name: []const u8, file: []const u8) !Exe {
    if (file.len < 0x40 or !std.mem.startsWith(u8, file, "MZ")) return error.NotAnExe;
    var c = try coff.Coff.init(file, false);
    const mode: insn.Mode = switch (c.getHeader().machine) {
        .I386 => .x86,
        .AMD64 => .x64,
        else => return error.UnknownMachine,
    };
    const sections = try c.getSectionHeadersAlloc(arena);
    if (sections.len == 0) return error.NoSections;
    var size: usize = 0;
    for (sections) |s| size = @max(size, @as(usize, s.virtual_address) + @max(s.virtual_size, s.size_of_raw_data));
    const bytes = try arena.alloc(u8, size);
    @memset(bytes, 0);
    // Its headers too, as they say where the unwind table is
    const headers = @min(file.len, sections[0].pointer_to_raw_data, sections[0].virtual_address);
    @memcpy(bytes[0..headers], file[0..headers]);
    for (sections) |s| {
        const len = @min(s.size_of_raw_data, s.virtual_size, file.len -| s.pointer_to_raw_data);
        if (len > 0) @memcpy(bytes[s.virtual_address..][0..len], file[s.pointer_to_raw_data..][0..len]);
    }
    return .{
        .name = name,
        .bytes = bytes,
        .base = std.math.cast(usize, c.getImageBase()) orelse return error.UnknownMachine,
        .sections = sections,
        .mode = mode,
    };
}

pub fn section(e: *const Exe, name: []const u8) ?refs.Data {
    for (e.sections) |*s| if (std.mem.eql(u8, s.getName() orelse "", name)) return e.part(s);
    return null;
}

/// As `lib_os.module.code` has it.
fn codeSection(e: *const Exe) ?*const coff.SectionHeader {
    var first: ?*const coff.SectionHeader = null;
    for (e.sections) |*s| if (s.flags.MEM_EXECUTE) {
        if (std.mem.eql(u8, s.getName() orelse "", ".text")) return s;
        if (first == null) first = s;
    };
    return first;
}

fn part(e: *const Exe, s: *const coff.SectionHeader) refs.Data {
    return .{ .bytes = e.bytes[s.virtual_address..][0..s.virtual_size], .base = e.base + s.virtual_address };
}

/// The shortest unique sig for `target`, or for code pointing at it. Null if nothing's unique.
pub fn make(e: *const Exe, arena: std.mem.Allocator, target: usize, options: sig_maker.Options) !?sig_maker.Made {
    const where = e.codeSection() orelse return error.NoCode;
    const code = e.part(where);
    var o = options;
    o.mode = e.mode;
    const found = try sig_maker.make(arena, code.bytes, code.base, target, o) orelse return null;
    var sig: Sig = .{ .pattern = try scans.formatAlloc(arena, found.pattern), .resolve = found.resolve, .section = "" };
    // It's unique in the code, but data can have the same bytes
    if ((try e.scan(arena, sig)).count != 1) sig.section = where.getName() orelse return null;
    return .{ .sig = sig, .found = found };
}

pub const Scanned = struct {
    count: usize,

    /// Where its steps lead from the first.
    at: Address,
};

/// How many times `sig` matches.
pub fn scan(e: *const Exe, arena: std.mem.Allocator, sig: Sig) !Scanned {
    var count: usize = 0;
    var first: usize = 0;
    if (sig.class) |class| {
        const all = try classes.find(arena, try e.image(arena), class);
        count = all.len;
        if (count > 0) first = all[0];
    } else if (sig.refers) |text| {
        const all = try e.uses(arena, text);
        count = all.len;
        if (count > 0) first = all[0];
        // One function can use its text more than once
        if (count > 1 and sig.resolve.len > 0 and sig.resolve[0] == .function and e.inOneFunction(all)) count = 1;
    } else {
        const where: refs.Data = if (sig.section.len == 0) .{ .bytes = e.bytes, .base = e.base } else e.section(sig.section) orelse return .{ .count = 0, .at = .fail(error.SectionNotFound) };
        const p = try pattern.parseAlloc(arena, sig.pattern);
        var from: usize = 0;
        while (pattern.find(where.bytes, p, from)) |i| : (from = i + 1) {
            if (count == 0) first = where.base + i;
            count += 1;
        }
    }
    if (count == 0) return .{ .count = 0, .at = .fail(error.PatternNotFound) };
    return .{ .count = count, .at = if (e.steps(first, sig.resolve)) |at| .at(at) else |err| .fail(err) };
}

/// The code that uses `text`, a full string, in order.
pub fn uses(e: *const Exe, arena: std.mem.Allocator, text: []const u8) ![]const usize {
    const code = e.part(e.codeSection() orelse return error.NoCode);
    return refs.findIn(arena, code.bytes, code.base, try e.data(arena), text, std.math.maxInt(usize), e.mode);
}

/// Its sections but the code.
fn data(e: *const Exe, arena: std.mem.Allocator) ![]const refs.Data {
    var out: std.ArrayList(refs.Data) = .empty;
    const code = e.codeSection();
    for (e.sections) |*s| if (s != code) try out.append(arena, e.part(s));
    return out.items;
}

/// For finding its C++ classes.
pub fn image(e: *const Exe, arena: std.mem.Allocator) !classes.Image {
    return .{ .data = try e.data(arena), .base = e.base, .mode = e.mode };
}

pub fn inOneFunction(e: *const Exe, all: []const usize) bool {
    const first = e.functionOf(all[0]) catch return false;
    for (all[1..]) |at| if ((e.functionOf(at) catch return false) != first) return false;
    return true;
}

/// Where the function that has `at` starts.
pub fn functionOf(e: *const Exe, at: usize) !usize {
    return functions.startOf(.{ .context = @constCast(e), .vtable = &.{ .read = readMemory } }, e.base, at);
}

fn bytesFrom(e: *const Exe, address: usize) ![]const u8 {
    if (address < e.base or address - e.base >= e.bytes.len) return error.OutsideExe;
    return e.bytes[address - e.base ..];
}

fn readMemory(context: ?*anyopaque, address: usize, out: []u8) Memory.Error!void {
    const e: *const Exe = @ptrCast(@alignCast(context.?));
    const from = e.bytesFrom(address) catch return error.Unreadable;
    if (from.len < out.len) return error.Unreadable;
    @memcpy(out, from[0..out.len]);
}

/// As `Address` takes them in the game, at either bitness.
fn steps(e: *const Exe, start: usize, all: []const Sig.Step) !usize {
    var at = start;
    for (all) |step| {
        if (step == .offset) {
            at +%= @bitCast(step.offset);
            continue;
        }
        const rest = try e.bytesFrom(at);
        const code = rest[0..@min(rest.len, insn.max_len)];
        at = switch (step) {
            .offset => unreachable,
            .rip => try insn.toStaticAddressIn(code, at, e.mode) orelse return error.NoAddressOperand,
            .follow => insn.resolveControlFlowTargetIn(code, at, e.mode),
            .rel32 => if (code.len < 4) return error.OutsideExe else at +% 4 +% @as(usize, @bitCast(@as(isize, std.mem.readInt(i32, code[0..4], .little)))),
            .function => try e.functionOf(at),
            .abs => try insn.absoluteOf(code, at, e.mode) orelse return error.NoAddressOperand,
        };
    }
    return at;
}

/// What `Location.eval` needs to resolve text in an exe, and what it found on the way.
pub const Lookup = struct {
    exe: *const Exe,
    arena: std.mem.Allocator,

    /// Each sig's, in order.
    scans: std.ArrayList(Seen) = .empty,

    /// A name it doesn't know, which only the game running would.
    unknown: ?[]const u8 = null,

    pub const Seen = struct {
        /// As written.
        text: []const u8,

        result: union(enum) {
            scanned: Scanned,

            /// It's in this module, not the exe.
            elsewhere: []const u8,
        },
    };

    pub fn symbols(l: *Lookup) Symbols {
        return .{ .context = l, .vtable = &.{ .resolve = resolve, .scan = look, .why = why } };
    }

    fn resolve(context: ?*anyopaque, name: []const u8) ?usize {
        const l: *Lookup = @ptrCast(@alignCast(context.?));
        return if (std.ascii.eqlIgnoreCase(name, l.exe.name)) l.exe.base else null;
    }

    fn why(context: ?*anyopaque, name: []const u8) ?Symbols.Miss {
        const l: *Lookup = @ptrCast(@alignCast(context.?));
        l.unknown = name;
        return .{ .err = error.NotFound, .message = "only the running game has that" };
    }

    fn look(context: ?*anyopaque, sig: Sig, text: []const u8) Address {
        const l: *Lookup = @ptrCast(@alignCast(context.?));
        return l.seen(sig, text) catch |err| .fail(err);
    }

    fn seen(l: *Lookup, sig: Sig, text: []const u8) !Address {
        if (sig.module) |m| if (!std.ascii.eqlIgnoreCase(m, l.exe.name)) {
            try l.scans.append(l.arena, .{ .text = text, .result = .{ .elsewhere = try l.arena.dupe(u8, m) } });
            return .fail(error.ModuleNotFound);
        };
        const s = try l.exe.scan(l.arena, sig);
        try l.scans.append(l.arena, .{ .text = text, .result = .{ .scanned = s } });
        return if (s.count > 1 and !sig.first_match) .fail(error.PatternNotUnique) else s.at;
    }
};

const tests = struct {
    const testing = std.testing;
    const Location = @import("Location.zig");
    const Module = @import("root.zig").Module;

    /// This test's own.
    fn this(a: std.mem.Allocator) !Exe {
        const path = (try Module.main().path(a)).?;
        return read(a, std.fs.path.basename(path), try std.Io.Dir.cwd().readFileAlloc(testing.io, path, a, .unlimited));
    }

    noinline fn marked(x: u32) u32 {
        const text: [*:0]const u8 = "wraith exe file 51c2";
        std.mem.doNotOptimizeAway(text);
        return x *% 0x2B5A_1177;
    }

    test "a sig made from the file gets back to what it's for" {
        std.mem.doNotOptimizeAway(marked(3));
        var arena: std.heap.ArenaAllocator = .init(testing.allocator);
        defer arena.deinit();
        const a = arena.allocator();
        const e = try this(a);
        const target = @intFromPtr(&marked) - Module.main().base + e.base;
        const made = (try e.make(a, target, .{})).?;
        var l: Lookup = .{ .exe = &e, .arena = a };
        const text = try std.fmt.allocPrint(a, "{f}", .{made.sig});
        try testing.expectEqual(target, try Location.eval(text, .{ .symbols = l.symbols() }, null));
        try testing.expectEqual(1, l.scans.items[0].result.scanned.count);
        try testing.expectEqual(e.base + 0x10, try Location.eval(try std.fmt.allocPrint(a, "\"{s}\" + 0x10", .{e.name}), .{ .symbols = l.symbols() }, null));

        // x86 has no unwind table, so where a function starts is a guess there
        if (@sizeOf(usize) == 8) {
            // Not written whole, else this is a use of it too
            const found = try Location.eval("Str(\"wraith exe" ++ " file 51c2\", Function)", .{ .symbols = l.symbols() }, null);
            try testing.expectEqual(target, found);
        }
    }

    test "what isn't there, or is too often, or is elsewhere" {
        var arena: std.heap.ArenaAllocator = .init(testing.allocator);
        defer arena.deinit();
        const a = arena.allocator();
        const e = try this(a);
        var l: Lookup = .{ .exe = &e, .arena = a };
        try testing.expectError(error.NotFound, Location.eval("Sig(\"F1 E2 D3 C4 B5 A6 97 88 01 02 03\", Section(\".nothing\"))", .{ .symbols = l.symbols() }, null));
        try testing.expectError(error.NotFound, Location.eval("Sig(\"CC CC\")", .{ .symbols = l.symbols() }, null));
        try testing.expectError(error.NotFound, Location.eval("Sig(\"CC CC\", Module(\"example.dll\"))", .{ .symbols = l.symbols() }, null));
        try testing.expectEqual(0, l.scans.items[0].result.scanned.count);
        try testing.expect(l.scans.items[1].result.scanned.count > 1);
        try testing.expectEqualStrings("example.dll", l.scans.items[2].result.elsewhere);
        try testing.expectError(error.NotFound, Location.eval("example.dll + 4", .{ .symbols = l.symbols() }, null));
        try testing.expectEqualStrings("example.dll", l.unknown.?);
        try testing.expectError(error.NotAnExe, read(a, "x.exe", &@as([512]u8, @splat(0))));
    }
};

test {
    _ = tests;
}
