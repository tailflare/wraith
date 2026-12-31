//! Finds code by bytes, text it uses or a C++ class's table: `Sig("48 8B ??", Rip)`, `Str("text", Function)` or `Class("ns::Name")`. The last two survive updates better.

const Sig = @This();

const std = @import("std");

const root = @import("root.zig");
const Module = root.Module;
const Address = root.Address;
const originals = @import("originals.zig");
const CodeSource = originals.CodeSource;
const Sources = originals.Sources;
const refs = @import("refs.zig");
const classes = @import("classes.zig");
const functions = @import("functions.zig");
const sys = @import("lib_os");
const usage = @import("lib_usage");

const log = std.log.scoped(.mem);
const addr_digits = std.fmt.comptimePrint("{d}", .{@sizeOf(usize) * 2});

/// Has to match exactly once, unless `first_match`, then `resolve` runs from the match.
pattern: []const u8 = "",

/// Instead of `pattern`: finds the instruction that points at this text, which must be a full string in the module.
refers: ?[]const u8 = null,

/// Instead of `pattern`: finds the table of the C++ class of this name, by MSVC's type information.
class: ?[]const u8 = null,

resolve: []const Step = &.{},

/// Null is the game's exe.
module: ?[]const u8 = null,

/// Empty is the whole image.
section: []const u8 = ".text",

/// Takes the first match even if there are more, `FirstMatch` in text.
first_match: bool = false,

/// Which copies it may be found in, `Sources(live, disk)` in text. Null leaves it to whoever looks.
sources: ?Sources = null,

/// Steps location text gathers on the stack before it needs the heap.
pub const usual_steps = 16;

/// In ZON it's `.rip`, `.follow`, `.rel32`, `.function`, `.abs` or `.{ .offset = n }`.
pub const Step = union(enum) {
    offset: isize,

    /// Where the instruction here points, see `host_mem.Address.rip`.
    rip,

    /// Through a jmp or call here, for thunks.
    follow,

    /// Where the 32-bit relative offset here points, see `host_mem.Address.rel32`.
    rel32,

    /// The start of the function this is in, see `host_mem.Address.function`.
    function,

    /// The address the instruction uses outright, see `host_mem.Address.abs`.
    abs,
};

/// `name` is what the scan gets logged as. Scans every time, so keep the result.
pub fn locate(self: Sig, name: []const u8) Address {
    return self.locateWith(name, .all);
}

/// Searches live memory first, then each allowed copy. Also fails on several matches, as the sig is too loose.
pub fn locateWith(self: Sig, name: []const u8, allowed: Sources) Address {
    if (self.class) |class| return logged(name, self.findClass(name, class));
    const use = self.sources orelse allowed;
    // The copy it was found in last time first, so a hooked sig doesn't rescan live memory every run
    if (self.cachedSource(use)) |source| {
        const match = self.findIn(name, source);
        if (match.unwrap()) |at| return logged(name, self.fromIn(name, at, source)) else |_| {}
    }
    var last: ?Address = null;
    for (originals.order) |source| {
        if (!use.has(source)) continue;
        const match = self.findIn(name, source);
        const at = match.unwrap() catch |err| switch (err) {
            error.PatternNotUnique => return match,
            // A missing copy matters less than a miss somewhere else
            error.NoOriginalCopy => {
                if (last == null) last = match;
                continue;
            },
            else => {
                last = match;
                continue;
            },
        };
        return logged(name, self.fromIn(name, at, source));
    }
    return last orelse .fail(error.PatternNotFound);
}

/// Where it leads, once its steps are done, like a `Rip` call's target rather than the call.
fn logged(name: []const u8, out: Address) Address {
    if (out.unwrap()) |at| log.debug("{s}: 0x{x:0>" ++ addr_digits ++ "}", .{ name, at }) else |_| {}
    return out;
}

/// A copy past live that the scan cache says it was found in, if `use` allows it.
fn cachedSource(self: Sig, use: Sources) ?CodeSource {
    var stack: [1024]u8 = undefined;
    var first: std.heap.BufferFirstAllocator = .init(&stack, usage.heap.named("memory"));
    const gpa = first.allocator();
    const k = self.key(gpa) catch return null;
    defer gpa.free(k);
    if (self.section.len > 0) return cachedIn(self.range() catch return null, k, self.first_match, use);
    // Copies scan each section that runs for whole-image sigs
    var it = (self.moduleOf() catch return null).sections() catch return null;
    while (it.next()) |s| if (s.executable) if (cachedIn(.{ .start = s.start, .len = s.len }, k, self.first_match, use)) |source| return source;
    return null;
}

fn cachedIn(r: root.Range, k: []const u8, first_match: bool, use: Sources) ?CodeSource {
    const hit = root.scans.cached(r.start, r.len, k, first_match) orelse return null;
    return if (hit.source != .live and use.has(hit.source)) hit.source else null;
}

/// Its key in scans and the cache: the formatted pattern, or its text in quotes.
pub fn key(self: Sig, gpa: std.mem.Allocator) ![]u8 {
    if (self.refers) |text| return std.fmt.allocPrint(gpa, "\"{s}\"", .{text});
    const p = try root.pattern.parseAlloc(gpa, self.pattern);
    defer gpa.free(p);
    return root.scans.formatAlloc(gpa, p);
}

/// A string anchor's text, from its `key`. Null for a pattern.
pub fn textOfKey(k: []const u8) ?[]const u8 {
    if (k.len < 2 or k[0] != '"' or k[k.len - 1] != '"') return null;
    return k[1 .. k.len - 1];
}

/// The pattern in a sig's location text, or null if it's a `Str`.
pub fn patternIn(text: []const u8) ?[]const u8 {
    if (!std.mem.startsWith(u8, text, "Sig")) return null;
    const start = std.mem.indexOfAny(u8, text, "\"'") orelse return null;
    const end = std.mem.indexOfScalarPos(u8, text, start + 1, text[start]) orelse return null;
    return text[start + 1 .. end];
}

/// Just the match, before `resolve`, in live memory.
pub fn find(self: Sig, name: []const u8) Address {
    return self.findIn(name, .live);
}

/// The match before `resolve`, in one copy.
pub fn findIn(self: Sig, name: []const u8, source: CodeSource) Address {
    // Copies only have code, and only code uses text
    if (self.section.len == 0 and (source != .live or self.refers != null)) return self.findInCode(name, source, self.moduleOf() catch |err| return failed(name, err));
    return self.findInRange(name, source, self.range() catch |err| return failed(name, err));
}

/// In every section that runs, as packers can split the code.
fn findInCode(self: Sig, name: []const u8, source: CodeSource, module: Module) Address {
    var it = module.sections() catch |err| return failed(name, err);
    var found: ?Address = null;
    var missed: ?Address = null;
    while (it.next()) |s| {
        if (!s.executable or s.len == 0) continue;
        const one = self.findInRange(name, source, .{ .start = s.start, .len = s.len });
        _ = one.unwrap() catch |err| switch (err) {
            error.PatternNotUnique => return one,
            // A missing copy matters less than a miss somewhere else
            error.NoOriginalCopy => {
                if (missed == null) missed = one;
                continue;
            },
            else => {
                missed = one;
                continue;
            },
        };
        if (self.first_match) return one;
        if (found != null) return failed(name, error.PatternNotUnique);
        found = one;
    }
    return found orelse missed orelse failed(name, error.NoCode);
}

fn findInRange(self: Sig, name: []const u8, source: CodeSource, r: root.Range) Address {
    if (self.refers) |text| return self.findRef(name, text, source, r);
    var stack: [1024]u8 = undefined;
    var first: std.heap.BufferFirstAllocator = .init(&stack, usage.heap.named("memory"));
    const gpa = first.allocator();
    const p = root.pattern.parseAlloc(gpa, self.pattern) catch |err| return failed(name, err);
    defer gpa.free(p);
    // Only logged as debug, as another copy may have it and callers report failures
    const copy = r.from(source);
    return if (self.first_match) copy.scanPatternFirst(name, p) else copy.scanPattern(name, p);
}

/// The class's table, then its steps. It's data, so only live memory has it.
fn findClass(self: Sig, name: []const u8, class: []const u8) Address {
    const module = self.moduleOf() catch |err| return failed(name, err);
    const code = module.code() catch |err| return failed(name, err);
    const started = sys.time.nanos();
    var arena: std.heap.ArenaAllocator = .init(usage.heap.named("memory"));
    defer arena.deinit();
    const a = arena.allocator();
    const data = refs.dataOf(a, code.start) catch |err| return failed(name, err);
    const all = classes.find(a, .{ .data = data, .base = module.base, .mode = .native }, class) catch |err| return failed(name, err);
    const outcome: root.scans.Outcome = if (all.len == 0) .not_found else if (all.len == 1 or self.first_match) .found else .not_unique;
    root.scans.report(&.{
        .name = name,
        .pattern = class,
        .start = module.base,
        .len = module.size() catch 0,
        .first_match = self.first_match,
        .outcome = outcome,
        .address = if (all.len > 0) all[0] else 0,
        .ns = sys.time.nanos() -| started,
    });
    return switch (outcome) {
        .found => self.from(name, all[0]),
        .not_found => failed(name, error.PatternNotFound),
        .not_unique => failed(name, error.PatternNotUnique),
    };
}

/// The instruction pointing at `text`, checked where it was last time first. Reported like a scan.
fn findRef(self: Sig, name: []const u8, text: []const u8, source: CodeSource, r: root.Range) Address {
    const started = sys.time.nanos();
    var arena: std.heap.ArenaAllocator = .init(usage.heap.named("memory"));
    defer arena.deinit();
    const a = arena.allocator();
    const k = self.key(a) catch |err| return failed(name, err);
    const code = refs.codeOf(r.start, r.len, source) orelse return failed(name, if (source == .live) error.Unreadable else error.NoOriginalCopy);
    const data = refs.dataOf(a, r.start) catch |err| return failed(name, err);
    var outcome: root.scans.Outcome = .not_found;
    var found: usize = 0;
    var matches: usize = 0;
    cached: {
        const hit = root.scans.cached(r.start, r.len, k, self.first_match) orelse break :cached;
        if (hit.source != source) break :cached;
        const wanted = refs.Text.of(a, text) catch |err| return failed(name, err);
        if (refs.pointsAtText(code, r.start, hit.at, data, wanted)) {
            outcome = .found;
            found = hit.at;
            matches = 1;
        } else root.scans.remember(r.start, r.len, k, self.first_match, null);
    }
    if (outcome != .found) {
        const all = refs.find(a, code, r.start, data, text, max_refs) catch |err| return failed(name, err);
        matches = all.len;
        if (all.len > 0) {
            found = all[0];
            outcome = if (all.len == 1 or self.first_match or self.oneFunction(all)) .found else .not_unique;
        }
        if (outcome == .found) root.scans.remember(r.start, r.len, k, self.first_match, .{ .at = found, .source = source });
    }
    root.scans.report(&.{
        .name = name,
        .pattern = k,
        .start = r.start,
        .len = r.len,
        .source = source,
        .first_match = self.first_match,
        .outcome = outcome,
        .address = found,
        .ns = sys.time.nanos() -| started,
    });
    return switch (outcome) {
        .found => Address.at(found).withSource(source),
        .not_found => failed(name, error.PatternNotFound),
        .not_unique => failed(name, error.PatternNotUnique),
    };
}

/// Whether every match is in the same function, as one can use its text more than once.
fn oneFunction(self: Sig, all: []const usize) bool {
    if (self.resolve.len == 0 or self.resolve[0] != .function) return false;
    const base = sys.module.containingBase(all[0]) orelse return false;
    const first = functions.startOf(.local, base, all[0]) catch return false;
    for (all[1..]) |at| {
        if ((functions.startOf(.local, base, at) catch return false) != first) return false;
    }
    return true;
}

/// References looked for before giving up on one being the only one.
const max_refs = 64;

/// Where it's scanned.
pub fn range(self: Sig) !root.Range {
    const module = try self.moduleOf();
    return if (self.section.len == 0) module.range() else module.section(self.section);
}

fn moduleOf(self: Sig) !Module {
    return if (self.module) |m| Module.find(m) else Module.main();
}

/// Runs `resolve` from a match in live memory.
pub fn from(self: Sig, name: []const u8, match: usize) Address {
    return self.fromIn(name, match, .live);
}

/// Runs `resolve` from a match, reading code from the copy it was found in.
pub fn fromIn(self: Sig, name: []const u8, match: usize, source: CodeSource) Address {
    var a: Address = Address.at(match).withSource(source);
    for (self.resolve) |step| a = switch (step) {
        .offset => |n| a.offset(n),
        .rip => a.rip(),
        .follow => a.follow(),
        .rel32 => a.rel32(),
        .function => a.function(),
        .abs => a.abs(),
    };
    _ = a.unwrap() catch |err| return failed(name, err);
    return a;
}

fn failed(name: []const u8, err: anyerror) Address {
    log.debug("{s}: {t}", .{ name, err });
    return .fail(err);
}

/// As `host_mem.Location` text, like `Sig("48 8B 05 ??", FirstMatch, Rip, Section(".text"))`.
pub fn format(self: Sig, w: *std.Io.Writer) std.Io.Writer.Error!void {
    if (self.class) |class| try w.print("Class(\"{s}\"", .{class}) else if (self.refers) |text| try w.print("Str(\"{s}\"", .{text}) else try w.print("Sig(\"{s}\"", .{self.pattern});
    if (self.first_match) try w.writeAll(", FirstMatch");
    for (self.resolve) |step| switch (step) {
        .offset => |n| try w.print(", Add({d})", .{n}),
        .rip => try w.writeAll(", Rip"),
        .follow => try w.writeAll(", Follow"),
        .rel32 => try w.writeAll(", Rel32"),
        .function => try w.writeAll(", Function"),
        .abs => try w.writeAll(", Abs"),
    };
    if (self.sources) |s| try w.print(", {f}", .{s});
    if (self.module) |m| try w.print(", Module(\"{s}\")", .{m});
    if (self.section.len > 0) try w.print(", Section(\"{s}\")", .{self.section});
    try w.writeByte(')');
}

const tests = struct {
    test "as location text" {
        const s: Sig = .{ .pattern = "48 8B ??", .resolve = &.{ .rip, .{ .offset = -8 }, .abs }, .module = "kai.exe" };
        var buf: [128]u8 = undefined;
        try std.testing.expectEqualStrings("Sig(\"48 8B ??\", Rip, Add(-8), Abs, Module(\"kai.exe\"), Section(\".text\"))", try std.fmt.bufPrint(&buf, "{f}", .{s}));
        const more: Sig = .{ .pattern = "90", .first_match = true, .sources = .{ .snapshot = false }, .section = "" };
        try std.testing.expectEqualStrings("Sig(\"90\", FirstMatch, Sources(live, disk))", try std.fmt.bufPrint(&buf, "{f}", .{more}));
        const text: Sig = .{ .refers = "fdk::Camera::update", .resolve = &.{.function}, .section = "" };
        try std.testing.expectEqualStrings("Str(\"fdk::Camera::update\", Function)", try std.fmt.bufPrint(&buf, "{f}", .{text}));
    }

    test "falls through the copies" {
        const text = try Module.main().code();
        // A pattern from live code, put in a fake disk copy somewhere else in .text
        const Copies = struct {
            var buf: []u8 = &.{};
            var start: usize = 0;
            fn provide(s: usize, len: usize) ?[*]const u8 {
                if (s < start or s + len > start + buf.len) return null;
                return buf[s - start ..].ptr;
            }
        };
        const copy = try std.testing.allocator.dupe(u8, @as([*]const u8, @ptrFromInt(text.start))[0..text.len]);
        defer std.testing.allocator.free(copy);
        Copies.buf = copy;
        Copies.start = text.start;
        const marker = [_]u8{ 0xF1, 0xE2, 0xD3, 0xC4, 0xB5, 0xA6, 0x97, 0x88, 0x79, 0x6A, 0x5B, 0x4C, 0x3D };
        const at = copy.len / 3;
        @memcpy(copy[at..][0..marker.len], &marker);
        const previous = originals.setProvider(.disk, Copies.provide);
        defer _ = originals.setProvider(.disk, previous);

        const sig: Sig = .{ .pattern = "F1 E2 D3 C4 B5 A6 97 88 79 6A 5B 4C 3D" };
        const found = sig.locate("marker");
        try std.testing.expectEqual(text.start + at, try found.unwrap());
        try std.testing.expectEqual(.disk, found.source);
        try std.testing.expectError(error.PatternNotFound, sig.locateWith("marker", .live_only).unwrap());
        // The sig's own say wins
        const live_only: Sig = .{ .pattern = sig.pattern, .sources = .live_only };
        try std.testing.expectError(error.PatternNotFound, live_only.locate("marker").unwrap());

        // More than once stops there, unless it takes the first
        @memcpy(copy[at + 64 ..][0..marker.len], &marker);
        try std.testing.expectError(error.PatternNotUnique, sig.locate("marker").unwrap());
        const first: Sig = .{ .pattern = sig.pattern, .first_match = true };
        try std.testing.expectEqual(text.start + at, try first.locate("marker").unwrap());
    }

    test "found in the copy of any section that runs" {
        var image: [0x400]u8 align(8) = @splat(0);
        const base = @intFromPtr(&image);
        sys.module.tests.fake(&image, &.{ .{ .name = ".rdata", .at = 0x200, .len = 0x100, .flags = 0x6000_0080 }, .{ .name = ".data", .at = 0x300, .len = 0x80, .flags = 0x4000_0040 }, .{ .name = ".xdata", .at = 0x380, .len = 0x80, .flags = 0x6000_0060 } });
        const Copy = struct {
            var bytes: [0x400]u8 = @splat(0);
            var start: usize = 0;
            fn provide(s: usize, len: usize) ?[*]const u8 {
                if (s < start or s + len > start + bytes.len) return null;
                return bytes[s - start ..].ptr;
            }
        };
        Copy.start = base;
        const marker = [_]u8{ 0x48, 0x83, 0xEC, 0x38, 0x8B, 0x0D };
        @memcpy(Copy.bytes[0x390..][0..marker.len], &marker);
        @memcpy(Copy.bytes[0x310..][0..marker.len], &marker);
        const previous = originals.setProvider(.snapshot, Copy.provide);
        defer _ = originals.setProvider(.snapshot, previous);
        const sig: Sig = .{ .pattern = "48 83 EC 38 8B 0D", .section = "" };
        const module: Module = .{ .base = base };
        try std.testing.expectEqual(base + 0x390, try sig.findInCode("marker", .snapshot, module).unwrap());
        // One in each is as loose as two in one
        @memcpy(Copy.bytes[0x210..][0..marker.len], &marker);
        try std.testing.expectError(error.PatternNotUnique, sig.findInCode("marker", .snapshot, module).unwrap());
    }

    /// Points at a string no other code has, for finding it by.
    noinline fn anchored() usize {
        const text: [*:0]const u8 = "tuft str anchor 7f3a";
        std.mem.doNotOptimizeAway(text);
        return 1;
    }

    test "found by the text its code uses, then back to where the function starts" {
        if (@import("builtin").os.tag != .windows) return error.SkipZigTest;
        std.mem.doNotOptimizeAway(anchored());
        const module = Module.containing(@intFromPtr(&anchored)) catch return error.SkipZigTest;
        const name = (try module.name(std.testing.allocator)).?;
        defer std.testing.allocator.free(name);
        // Made here, since the literal itself would be a second reference to it
        var text = "a3f7 rohcna rts tfut".*;
        std.mem.reverse(u8, &text);
        const s: Sig = .{ .refers = &text, .module = name, .section = "", .resolve = &.{.function} };
        if (@sizeOf(usize) == 8) {
            try std.testing.expectEqual(@intFromPtr(&anchored), try s.locate("anchored").unwrap());
        } else {
            // x86 has no unwind table, so going back to the start is only a guess. The use itself is exact
            const use: Sig = .{ .refers = &text, .module = s.module, .section = "", .first_match = true };
            const at = try use.locate("anchored").unwrap();
            try std.testing.expect(at > @intFromPtr(&anchored) and at - @intFromPtr(&anchored) < 256);
        }
        // Only full strings count
        const tail: Sig = .{ .refers = text[5..], .module = s.module, .section = "" };
        try std.testing.expectError(error.PatternNotFound, tail.locate("tail").unwrap());
    }
};

test {
    _ = tests;
}
