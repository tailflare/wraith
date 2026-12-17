//! A `.wrs` file's asm and bytes. A namespace's patches go in together or not at all, and come out with its lifetime.

const std = @import("std");
const lang = @import("skry_lang");
const rt = @import("skry_rt_zig");
const wraith = @import("wraith");
const Lifetime = @import("Lifetime.zig");
const Checked = @import("PluginSkry.zig").Checked;

const Allocator = std.mem.Allocator;
const Unit = lang.Unit;
const W = wraith.Wraith;
const skry = wraith.skry;

const Patches = @This();

lifetime: *Lifetime,
checked: *const Checked,
unit: *const Unit,
variant: usize,

/// One of the unit's namespaces.
part: u32,

/// Addresses of the file's own statics, by name.
statics: *const std.hash_map.String(usize),

const Fail = error{ OutOfMemory, Failed };

/// Whether code in `language` is this.
pub fn runs(language: []const u8) bool {
    return std.mem.eql(u8, language, "asm") or std.mem.eql(u8, language, "bytes");
}

/// Applies the patches in `language`. On failure, `why` has the reason, and what's applied stays until the lifetime ends.
pub fn putIn(p: *const Patches, a: Allocator, language: []const u8, why: *[]const u8) Fail!void {
    const n = &p.unit.namespaces[p.part];
    const names = try p.namesIn(a);
    const file = p.checked.inputs[n.source.file];
    for (n.code) |code| {
        if (!code.only.contains(p.variant) or !std.mem.eql(u8, code.language, language)) continue;
        var line: usize = lang.location(file.source, code.source.at).line;
        p.put(a, code, names, &line, why) catch |err| {
            if (err == error.Failed) why.* = try std.fmt.allocPrint(a, "{s}:{d}: {s}", .{ file.path, line, why.* });
            return err;
        };
    }
}

const Names = struct {
    list: []const W.AddressName,

    /// Why each of the rest isn't anywhere.
    gone: []const struct { name: []const u8, why: []const u8 },
};

fn put(p: *const Patches, a: Allocator, code: Unit.Code, names: Names, line: *usize, why: *[]const u8) Fail!void {
    const patch = p.unit.attribute(code.attributes, "Wraith.Patch");
    const said = patch orelse p.unit.attribute(code.attributes, "Wraith.Inject") orelse return failed(a, why, "it needs an address, as with Patch", .{});
    const text = p.textOf(said, 0) orelse return failed(a, why, "no address for this platform", .{});
    const list: skry.ConstSlice(W.AddressName) = .from(names.list);
    const at = p.lifetime.game.addresses().find(.from(text), list).get() catch |err| return p.explained(a, err, names, why);
    const c = p.lifetime.game.code();
    if (patch == null) {
        _ = c.inject(at, .from(code.text), list).get() catch |err| return p.wrongAt(a, err, names, line, why);
        return;
    }
    const expect: skry.String = .from(p.textOf(said, 2) orelse "");
    const size: u32 = if (said.arg(1, p.variant)) |v| @intCast(@min(v.int, std.math.maxInt(u32))) else 0;
    if (std.mem.eql(u8, code.language, "asm")) {
        _ = c.patch(at, .from(code.text), .{ .size = size, .expect = expect, .names = list }).get() catch |err| return p.wrongAt(a, err, names, line, why);
        return;
    }
    if (size != 0) return failed(a, why, "bytes replace as many as there are, so leave out the size", .{});
    const bytes = try read(a, code.text, line, why);
    _ = c.patchBytes(at, .from(bytes), expect).get() catch |err| return p.explained(a, err, names, why);
}

fn textOf(p: *const Patches, x: *const Unit.Attribute, field: u32) ?[]const u8 {
    return switch (x.arg(field, p.variant) orelse return null) {
        .string => |s| s,
        else => null,
    };
}

fn failed(a: Allocator, why: *[]const u8, comptime fmt: []const u8, args: anytype) Fail {
    why.* = try std.fmt.allocPrint(a, fmt, args);
    return error.Failed;
}

fn whyOf(p: *const Patches, a: Allocator, err: anyerror) error{OutOfMemory}![]const u8 {
    const said = rt.explanation(p.lifetime.plugin.runtime, err);
    return a.dupe(u8, if (said.len > 0) said else @errorName(err));
}

/// Why Wraith says it can't, and why any name it wants isn't anywhere.
fn explained(p: *const Patches, a: Allocator, err: anyerror, names: Names, why: *[]const u8) Fail {
    const said = try p.whyOf(a, err);
    for (names.gone) |g| if (mentions(said, g.name)) return failed(a, why, "{s}, as {s}", .{ said, g.why });
    why.* = said;
    return error.Failed;
}

/// The same for asm, converting its line to the file's.
fn wrongAt(p: *const Patches, a: Allocator, err: anyerror, names: Names, line: *usize, why: *[]const u8) Fail {
    const result = p.explained(a, err, names, why);
    if (result != error.Failed) return result;
    const said = why.*;
    if (!std.mem.startsWith(u8, said, "line ")) return result;
    const end = std.mem.findScalar(u8, said, ':') orelse return result;
    line.* += (std.fmt.parseInt(usize, said[5..end], 10) catch return result) -| 1;
    why.* = std.mem.trimStart(u8, said[end + 1 ..], " ");
    return result;
}

/// Whether `name` is a whole word of `text`.
fn mentions(text: []const u8, name: []const u8) bool {
    var from: usize = 0;
    while (std.mem.findPos(u8, text, from, name)) |at| : (from = at + 1) {
        const end = at + name.len;
        if ((at == 0 or !isWord(text[at - 1])) and (end == text.len or !isWord(text[end]))) return true;
    }
    return false;
}

fn isWord(c: u8) bool {
    return std.ascii.isAlphanumeric(c) or c == '_';
}

/// The statics that asm can name: the namespace's and those around it, by short and full name.
fn namesIn(p: *const Patches, a: Allocator) error{OutOfMemory}!Names {
    var list: std.ArrayList(W.AddressName) = .empty;
    var gone: std.ArrayList(std.meta.Child(@FieldType(Names, "gone"))) = .empty;
    var all: std.ArrayList(Unit.DeclId) = .empty;
    var part: ?u32 = p.part;
    while (part) |at| : (part = p.unit.namespaces[at].parent) for (p.unit.namespaces[at].decls) |d| {
        const x = p.unit.decl(d);
        if (x.kind == .static and x.only.contains(p.variant)) try all.append(a, d);
    };
    for ([_]bool{ true, false }) |is_made| for (all.items) |d| {
        const x = p.unit.decl(d);
        if ((x.kind.static.found == .made) != is_made) continue;
        const name = if (std.mem.findScalarLast(u8, x.name, '.')) |i| x.name[i + 1 ..] else x.name;
        const taken = for (list.items) |n| {
            if (std.mem.eql(u8, n.name.slice(), name)) break true;
        } else false;
        const at = if (is_made) p.statics.get(x.name) orelse continue else try p.find(a, x, list.items, &gone, name) orelse continue;
        if (!taken) try list.append(a, .{ .name = .from(name), .address = at });
        if (name.len != x.name.len) try list.append(a, .{ .name = .from(x.name), .address = at });
    };
    return .{ .list = list.items, .gone = gone.items };
}

fn find(p: *const Patches, a: Allocator, x: *const Unit.Decl, names: []const W.AddressName, gone: anytype, name: []const u8) error{OutOfMemory}!?usize {
    if (x.kind.static.found != .located) return null;
    const said = &x.attributes[x.kind.static.found.located];
    if (!std.mem.eql(u8, p.unit.decl(said.decl).name, "Wraith.At")) return null;
    const text = p.textOf(said, 0) orelse return null;
    return p.lifetime.game.addresses().find(.from(text), .from(names)).get() catch |err| {
        try gone.append(a, .{ .name = name, .why = try p.whyOf(a, err) });
        return null;
    };
}

/// `90 0F 1F`, over as many lines as it likes, with `//` comments.
fn read(a: Allocator, text: []const u8, line: *usize, why: *[]const u8) Fail![]const u8 {
    const first = line.*;
    var out: std.ArrayList(u8) = .empty;
    var lines = std.mem.splitScalar(u8, text, '\n');
    var n: usize = 0;
    while (lines.next()) |whole| : (n += 1) {
        const code = whole[0 .. std.mem.find(u8, whole, "//") orelse whole.len];
        var each = std.mem.tokenizeAny(u8, code, " \t\r,");
        while (each.next()) |x| {
            const b = if (x.len == 2) std.fmt.parseInt(u8, x, 16) catch null else null;
            try out.append(a, b orelse {
                line.* = first + n;
                return failed(a, why, "{s} isn't a byte, like 0F", .{x});
            });
        }
    }
    if (out.items.len == 0) return failed(a, why, "no bytes given", .{});
    return out.items;
}

const testing = std.testing;

test read {
    var arena: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena.deinit();
    var line: usize = 4;
    var why: []const u8 = "";
    try testing.expectEqualSlices(u8, &.{ 0x90, 0x0f, 0xab }, try read(arena.allocator(), "\n 90 0F // two\n\tab\n", &line, &why));
    try testing.expectError(error.Failed, read(arena.allocator(), "\n90\n9 1", &line, &why));
    try testing.expectEqual(6, line);
    try testing.expectEqualStrings("9 isn't a byte, like 0F", why);
    try testing.expectError(error.Failed, read(arena.allocator(), " // none", &line, &why));
}

test mentions {
    try testing.expect(mentions("there's no hit", "hit") and !mentions("there's no hits", "hit") and !mentions("white", "hit"));
}
