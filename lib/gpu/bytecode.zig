//! What a shader reads, from its bytecode: D3D9's, DXBC, DXIL or SPIR-V.

const std = @import("std");

pub const Kind = enum { shader, unordered, constants, sampler };

/// Registers a shader declares, D3D9's samplers as `shader`, or a binding of the Vulkan set `space`.
pub const Binding = struct {
    kind: Kind,
    space: u32 = 0,
    first: u32,

    /// The last of them, or `open`.
    last: u32,

    /// How many descriptors a Vulkan binding has, or `open`.
    count: u32 = 1,

    /// It picks from as many as there are.
    pub const open = std.math.maxInt(u32);
};

/// Its parts, each of which starts with a name.
const Parts = struct {
    code: []const u8,
    count: usize,
    at: usize = 0,

    fn init(code: []const u8) ?Parts {
        const magic = "DXBC";
        if (code.len < 32 or !std.mem.eql(u8, code[0..4], magic)) return null;
        const count = word(code, 28).?;
        if (count > (code.len - 32) / 4) return null;
        return .{ .code = code, .count = count };
    }

    fn next(p: *Parts) ?struct { name: *const [4]u8, data: []const u8 } {
        while (p.at < p.count) {
            const from: usize = word(p.code, 32 + p.at * 4).?;
            p.at += 1;
            const size = word(p.code, from +| 4) orelse continue;
            if (size > p.code.len - from - 8) continue;
            return .{ .name = p.code[from..][0..4], .data = p.code[from + 8 ..][0..size] };
        }
        return null;
    }
};

fn word(bytes: []const u8, at: usize) ?u32 {
    if (at > bytes.len or bytes.len - at < 4) return null;
    return std.mem.readInt(u32, bytes[at..][0..4], .little);
}

/// Both kinds are in the same container, and can't be in one pipeline.
pub fn isDxil(code: []const u8) bool {
    var parts = Parts.init(code) orelse return false;
    while (parts.next()) |p| if (std.mem.eql(u8, p.name, "DXIL")) return true;
    return false;
}

/// Null if it doesn't say, as a library of several doesn't.
pub fn bindingsOf(a: std.mem.Allocator, code: []const u8) error{OutOfMemory}!?[]Binding {
    if (isSpirv(code)) return try Spirv.bindings(a, code);
    if (isOld(code)) return try sampled(a, code);
    var parts = Parts.init(code) orelse return null;
    while (parts.next()) |p| {
        if (std.mem.eql(u8, p.name, "PSV0")) return validated(a, p.data);
        if (std.mem.eql(u8, p.name, "SHEX") or std.mem.eql(u8, p.name, "SHDR")) return declared(a, p.data);
    }
    return null;
}

/// A bit for each target a DXBC, DXIL or SPIR-V shader writes color in. Null if it doesn't say.
pub fn outputsOf(code: []const u8) ?u8 {
    if (isSpirv(code)) return Spirv.outputs(code);
    var parts = Parts.init(code) orelse return null;
    while (parts.next()) |p| {
        // Each entry's size, and where its name is in that
        const size: usize, const name: usize = if (std.mem.eql(u8, p.name, "OSGN")) .{ 24, 0 } else if (std.mem.eql(u8, p.name, "OSG5")) .{ 28, 4 } else if (std.mem.eql(u8, p.name, "OSG1")) .{ 32, 4 } else continue;
        var out: u8 = 0;
        for (0..word(p.data, 0) orelse return null) |i| {
            const at = 8 + i * size + name;
            const from = word(p.data, at) orelse return null;
            const index = word(p.data, at + 4) orelse return null;
            if (from >= p.data.len) return null;
            if (index < 8 and std.ascii.eqlIgnoreCase(std.mem.sliceTo(p.data[from..], 0), "SV_Target")) out |= @as(u8, 1) << @intCast(index);
        }
        return out;
    }
    return null;
}

/// D3D8's or D3D9's.
pub fn isOld(code: []const u8) bool {
    const version = word(code, 0) orelse return false;
    return code.len % 4 == 0 and version >> 16 >= 0xFFFE;
}

/// What an old one samples, which it declares from 2.0. Before then pixel shaders name each as they do.
fn sampled(a: std.mem.Allocator, code: []const u8) error{OutOfMemory}![]Binding {
    const version = word(code, 0).?;
    const is_pixel = version >> 16 == 0xFFFF;
    const declares = (version >> 8) & 0xFF >= 2;
    var found: u32 = 0;
    var at: usize = 4;
    while (word(code, at)) |token| {
        const op = token & 0xFFFF;
        if (op == 0xFFFF) break;
        const first = word(code, at + 4) orelse 0;
        at += 4;
        if (op == 0xFFFE) {
            at += ((token >> 16) & 0x7FFF) * 4;
        } else if (declares) {
            const register = word(code, at + 4) orelse 0;
            // Its kind is in two places
            const kind = ((register >> 28) & 7) | ((register >> 8) & 0x18);
            if (op == 0x1F and kind == 10) found |= @as(u32, 1) << @intCast(register & 0x1F);
            at += ((token >> 24) & 0xF) * 4;
        } else {
            if (is_pixel) switch (op) {
                0x42...0x46, 0x48, 0x4A, 0x4C, 0x4D, 0x52, 0x53 => found |= @as(u32, 1) << @intCast(first & 0x1F),
                else => {},
            };
            // Only what an instruction is with has its top bit, but a constant's values can be anything
            if (op == 0x51) at += 5 * 4 else while ((word(code, at) orelse 0) >> 31 != 0) at += 4;
        }
    }
    const out = try a.alloc(Binding, @popCount(found));
    for (out) |*to| {
        const register = @ctz(found);
        to.* = .{ .kind = .shader, .first = register, .last = register };
        found &= found - 1;
    }
    return out;
}

/// DXIL's list for checking pipelines: a sized header, then sized entries.
fn validated(a: std.mem.Allocator, data: []const u8) error{OutOfMemory}!?[]Binding {
    const header = word(data, 0) orelse return null;
    const at = @as(usize, header) +| 4;
    const count = word(data, at) orelse return null;
    if (count == 0) return try a.alloc(Binding, 0);
    const size = word(data, at +| 4) orelse return null;
    if (size < 16 or count > (data.len - at - 8) / size) return null;
    var out: std.ArrayList(Binding) = .empty;
    errdefer out.deinit(a);
    for (0..count) |i| {
        const one = data[at + 8 + i * size ..][0..16];
        const kind: Kind = switch (word(one, 0).?) {
            1 => .sampler,
            2 => .constants,
            3, 4, 5 => .shader,
            6, 7, 8, 9 => .unordered,
            else => continue,
        };
        try out.append(a, .{ .kind = kind, .space = word(one, 4).?, .first = word(one, 8).?, .last = word(one, 12).? });
    }
    return try out.toOwnedSlice(a);
}

/// DXBC's declarations, which come before what runs.
fn declared(a: std.mem.Allocator, data: []const u8) error{OutOfMemory}!?[]Binding {
    const words = data.len / 4;
    var out: std.ArrayList(Binding) = .empty;
    errdefer out.deinit(a);
    // Its version and length are first
    var at: usize = 2;
    while (at < words) {
        const op = word(data, at * 4).?;
        const custom = 53;
        const kind = op & 0x7FF;
        const length: usize = if (kind == custom) word(data, at * 4 + 4) orelse break else (op >> 24) & 0x7F;
        if (length == 0 or length > words - at) break;
        defer at += length;
        const what: Kind = switch (kind) {
            88, 161, 162 => .shader,
            156, 157, 158 => .unordered,
            89 => .constants,
            90 => .sampler,
            else => continue,
        };
        if (declaration(data[at * 4 ..][0 .. length * 4], what)) |b| try out.append(a, b);
    }
    return try out.toOwnedSlice(a);
}

fn declaration(code: []const u8, kind: Kind) ?Binding {
    var at: usize = 4;
    // Each of these has more words while its top bit's set
    var before = word(code, 0).?;
    while (before >> 31 != 0) : (at += 4) before = word(code, at) orelse return null;
    const operand = word(code, at) orelse return null;
    at += 4;
    before = operand;
    while (before >> 31 != 0) : (at += 4) before = word(code, at) orelse return null;
    const first = word(code, at) orelse return null;
    // Shader model 5.1 gives an id, then its range, and its space last
    if ((operand >> 20) & 3 != 3) return .{ .kind = kind, .first = first, .last = first };
    return .{ .kind = kind, .space = word(code, code.len - 4).?, .first = word(code, at + 4) orelse return null, .last = word(code, at + 8) orelse return null };
}

pub fn isSpirv(code: []const u8) bool {
    return code.len >= Spirv.start * 4 and code.len % 4 == 0 and word(code, 0) == 0x07230203;
}

const Spirv = struct {
    code: []const u8,

    /// Where each id is made, in words, or 0.
    made: []u32,

    /// Its header's length, in words.
    const start = 5;

    const Op = enum(u16) {
        entry_point = 15,
        type_image = 25,
        type_sampler = 26,
        type_sampled_image = 27,
        type_array = 28,
        type_runtime_array = 29,
        type_pointer = 32,
        constant = 43,
        spec_constant = 50,
        function = 54,
        variable = 59,
        decorate = 71,
        _,
    };

    /// What's said of a variable.
    const Said = struct { set: u32 = 0, binding: ?u32 = null, is_read_only: bool = false };

    const Each = struct {
        code: []const u8,
        at: usize = start,

        fn next(e: *Each) ?struct { op: Op, at: usize, words: usize } {
            const first = word(e.code, e.at * 4) orelse return null;
            const words = first >> 16;
            const at = e.at;
            if (words == 0 or words > e.code.len / 4 - at) return null;
            e.at += words;
            return .{ .op = @fromBackingInt(@intCast(first & 0xFFFF)), .at = at, .words = words };
        }
    };

    /// Every variable's, though in a module of several shaders one may never read some.
    fn bindings(a: std.mem.Allocator, code: []const u8) error{OutOfMemory}![]Binding {
        const made = try a.alloc(u32, @min(word(code, 12).?, code.len / 4));
        defer a.free(made);
        @memset(made, 0);
        const s: Spirv = .{ .code = code, .made = made };
        var said: std.hash_map.Auto(u32, Said) = .empty;
        defer said.deinit(a);
        var out: std.ArrayList(Binding) = .empty;
        errdefer out.deinit(a);
        var each: Each = .{ .code = code };
        while (each.next()) |i| switch (i.op) {
            // What's said comes before all that's made, and types before variables
            .decorate => if (i.words >= 3) {
                const entry = try said.getOrPut(a, s.get(i.at + 1));
                if (!entry.found_existing) entry.value_ptr.* = .{};
                const value = if (i.words >= 4) s.get(i.at + 3) else 0;
                switch (s.get(i.at + 2)) {
                    24 => entry.value_ptr.is_read_only = true,
                    33 => entry.value_ptr.binding = value,
                    34 => entry.value_ptr.set = value,
                    else => {},
                }
            },
            .type_image, .type_sampler, .type_sampled_image, .type_array, .type_runtime_array, .type_pointer => if (i.words >= 2) s.know(s.get(i.at + 1), i.at),
            .constant, .spec_constant => if (i.words >= 4) s.know(s.get(i.at + 2), i.at),
            .variable => if (i.words >= 4) {
                const it = said.get(s.get(i.at + 2)) orelse continue;
                const binding = it.binding orelse continue;
                const kind, const count = s.typeOf(s.get(i.at + 1), it.is_read_only) orelse continue;
                try out.append(a, .{ .kind = kind, .space = it.set, .first = binding, .last = binding, .count = count });
            },
            else => {},
        };
        return out.toOwnedSlice(a);
    }

    /// Null for one with no pixel shader. An array's by its first.
    fn outputs(code: []const u8) ?u8 {
        const s: Spirv = .{ .code = code, .made = &.{} };
        var out: u8 = 0;
        var each: Each = .{ .code = code };
        const pixel = while (each.next()) |i| {
            if (i.op == .entry_point and s.get(i.at + 1) == 4) break i;
        } else return null;
        while (each.next()) |i| switch (i.op) {
            .decorate => {
                const place = s.get(i.at + 3);
                if (i.words < 4 or s.get(i.at + 2) != 30 or place >= 8) continue;
                const id = s.get(i.at + 1);
                // Its name's among these, but no id is likely in one
                const is_its = for (3..pixel.words) |n| {
                    if (s.get(pixel.at + n) == id) break true;
                } else false;
                if (is_its and s.isOutput(each, id)) out |= @as(u8, 1) << @intCast(place);
            },
            .function => break,
            else => {},
        };
        return out;
    }

    /// Whether variable `id`, somewhere after `from`, is one.
    fn isOutput(s: *const Spirv, from: Each, id: u32) bool {
        var each = from;
        while (each.next()) |i| switch (i.op) {
            .variable => if (s.get(i.at + 2) == id) return s.get(i.at + 3) == 3,
            .function => return false,
            else => {},
        };
        return false;
    }

    /// 0 past its end.
    fn get(s: *const Spirv, i: usize) u32 {
        return word(s.code, i * 4) orelse 0;
    }

    fn know(s: *const Spirv, id: u32, where: usize) void {
        if (id < s.made.len) s.made[id] = @intCast(where);
    }

    fn madeAt(s: *const Spirv, id: u32) struct { Op, usize } {
        const where = if (id < s.made.len) s.made[id] else 0;
        return .{ if (where == 0) @fromBackingInt(0) else @fromBackingInt(@intCast(s.get(where) & 0xFFFF)), where };
    }

    /// What a variable of type `pointer` is, and how many. Null for a buffer.
    fn typeOf(s: *const Spirv, pointer: u32, is_read_only: bool) ?struct { Kind, u32 } {
        var op, var where = s.madeAt(pointer);
        if (op != .type_pointer) return null;
        var count: u32 = 1;
        var id = s.get(where + 3);
        // An id's always made of older ones, so it ends
        while (true) {
            const last = where;
            op, where = s.madeAt(id);
            if (where >= last) return null;
            switch (op) {
                .type_array => {
                    const size, const size_at = s.madeAt(s.get(where + 3));
                    count *|= if (size == .constant or size == .spec_constant) s.get(size_at + 3) else 1;
                },
                .type_runtime_array => count = Binding.open,
                .type_sampled_image => {},
                .type_sampler => return .{ .sampler, count },
                .type_image => {
                    // A buffer's texels
                    if (s.get(where + 3) == 5) return null;
                    const is_written = s.get(where + 7) == 2 and s.get(where + 3) != 6 and !is_read_only;
                    return .{ if (is_written) .unordered else .shader, count };
                },
                else => return null,
            }
            id = s.get(where + 2);
        }
    }
};

const tests = struct {
    const testing = std.testing;

    /// A container of one part.
    fn container(comptime name: *const [4]u8, comptime data: []const u32) [44 + data.len * 4]u8 {
        var out: [44 + data.len * 4]u8 = @splat(0);
        out[0..4].* = "DXBC".*;
        out[28] = 1;
        out[32] = 36;
        out[36..40].* = name.*;
        std.mem.writeInt(u32, out[40..44], data.len * 4, .little);
        for (data, 0..) |x, i| std.mem.writeInt(u32, out[44 + i * 4 ..][0..4], x, .little);
        return out;
    }

    fn expectBindings(want: ?[]const Binding, code: []const u8) !void {
        const got = try bindingsOf(testing.allocator, code);
        defer if (got) |x| testing.allocator.free(x);
        if (want == null) return testing.expectEqual(null, got);
        try testing.expectEqualSlices(Binding, want.?, got orelse return error.NotTold);
    }

    test "what a shader reads, from DXBC of 5.0 and 5.1, and DXIL" {
        try expectBindings(&.{
            .{ .kind = .constants, .first = 1, .last = 1 },
            .{ .kind = .sampler, .first = 2, .last = 2 },
            .{ .kind = .shader, .first = 7, .last = 7 },
        }, &container("SHEX", &.{
            0x50,       15,
            // cb1[4], s2, then t7 as a 2D texture of floats
            0x04000059, 0x00208E46,
            1,          4,
            0x0300005A, 0x00106000,
            2,          0x04001858,
            0x00107000, 7,
            0x5555,     0x0100003E,
        }));
        try expectBindings(&.{
            .{ .kind = .shader, .space = 3, .first = 5, .last = Binding.open },
        }, &container("SHEX", &.{
            0x51,       11,
            0x07001858, 0x00307E46,
            0,          5,
            0xFFFFFFFF, 0x5555,
            3,          0x0100003E,
            0,
        }));
        try expectBindings(&.{
            .{ .kind = .shader, .space = 2, .first = 4, .last = 6 },
            .{ .kind = .unordered, .first = 0, .last = 0 },
        }, &container("PSV0", &.{ 4, 0, 2, 24, 3, 2, 4, 6, 0, 0, 7, 0, 0, 0, 0, 0 }));
        try expectBindings(&.{}, &container("PSV0", &.{ 4, 0, 0 }));
        try expectBindings(null, &container("DXIL", &.{0}));
        try expectBindings(null, "short");
        // Cut off anywhere, it's never read past
        const whole = container("PSV0", &.{ 4, 0, 2, 24, 3, 2, 4, 6, 0, 0, 7, 0, 0, 0, 0, 0 });
        for (0..whole.len) |n| if (try bindingsOf(testing.allocator, whole[0..n])) |x| testing.allocator.free(x);
    }

    test "what a shader reads, from D3D9's" {
        // ps_2_0 with a comment, t0, s0 and s3
        try expectBindings(&.{ .{ .kind = .shader, .first = 0, .last = 0 }, .{ .kind = .shader, .first = 3, .last = 3 } }, std.mem.sliceAsBytes(&[_]u32{
            0xFFFF0200, 0x0002FFFE, 0x0200001F, 0xA00F0801, 0x0200001F, 0x80000000, 0xB0030000, 0x0200001F, 0x90000000, 0xA00F0800,
            0x0200001F, 0x90000000, 0xA00F0803, 0x02000001, 0x800F0800, 0x80E40000, 0x0000FFFF,
        }));
        // ps_1_1: def c0, tex t0, tex t2, then mul r0, t0, t2
        try expectBindings(&.{ .{ .kind = .shader, .first = 0, .last = 0 }, .{ .kind = .shader, .first = 2, .last = 2 } }, std.mem.sliceAsBytes(&[_]u32{
            0xFFFF0101, 0x00000051, 0xA00F0000, 0x42,       0xBF800000, 0x42, 0x42, 0x00000042, 0xB00F0000, 0x00000042, 0xB00F0002,
            0x00000005, 0x800F0000, 0xB0E40000, 0xB0E40002, 0x0000FFFF,
        }));
        // vs_3_0 with s1, and vs_1_1
        try expectBindings(&.{.{ .kind = .shader, .first = 1, .last = 1 }}, std.mem.sliceAsBytes(&[_]u32{ 0xFFFE0300, 0x0200001F, 0x90000000, 0xA00F0801, 0x0000FFFF }));
        try expectBindings(&.{}, std.mem.sliceAsBytes(&[_]u32{ 0xFFFE0101, 0x00000001, 0xC00F0000, 0x90E40000, 0x0000FFFF }));
    }

    test "what a shader reads, from SPIR-V" {
        const bytes = std.mem.sliceAsBytes(&[_]u32{
            0x07230203, 0x00010300, 0,          32,         0,
            // Set 1's binding 4, and what's only read in 5
            0x00040047, 20,         34,         1,          0x00040047,
            20,         33,         4,          0x00040047, 21,
            33,         5,          0x00030047, 21,         24,
            0x00040047, 22,         33,         6,          0x00040047,
            23,         33,         7,
            // Float, then an image that's read and one that's written
                     0x00030016, 2,
            32,         0x00090019, 3,          2,          1,
            0,          0,          0,          1,          0,
            0x00090019, 4,          2,          1,          0,
            0,          0,          2,          4,          0x0003001B,
            5,          3,
            // 3 of the first with samplers, and any number of samplers
                     0x00040015, 6,          32,
            0,          0x0004002B, 6,          7,          3,
            0x0004001C, 8,          5,          7,          0x0002001A,
            9,          0x0003001D, 10,         9,          0x00040020,
            11,         0,          8,          0x00040020, 12,
            0,          4,          0x00040020, 13,         0,
            10,
            // The last has nothing said of it
                    0x0004003B, 11,         20,         0,
            0x0004003B, 12,         21,         0,          0x0004003B,
            12,         22,         0,          0x0004003B, 13,
            23,         0,          0x0004003B, 12,         24,
            0,
        });
        try testing.expect(isSpirv(bytes) and !isDxil(bytes));
        try expectBindings(&.{
            .{ .kind = .shader, .space = 1, .first = 4, .last = 4, .count = 3 },
            .{ .kind = .shader, .first = 5, .last = 5 },
            .{ .kind = .unordered, .first = 6, .last = 6 },
            .{ .kind = .sampler, .first = 7, .last = 7, .count = Binding.open },
        }, bytes);
        var n: usize = 0;
        while (n < bytes.len) : (n += 4) if (try bindingsOf(testing.allocator, bytes[0..n])) |x| testing.allocator.free(x);
    }

    test "which targets a SPIR-V shader writes" {
        const shaders = @import("root.zig").shaders.spirv;
        try testing.expectEqual(1, outputsOf(shaders.psFlat));
        try testing.expectEqual(null, outputsOf(shaders.vsWhole));
        try testing.expectEqual(null, outputsOf(shaders.csSpots));
    }

    test isDxil {
        try testing.expect(isDxil(&container("DXIL", &.{0})));
        try testing.expect(!isDxil(&container("SHEX", &.{0})));
        try testing.expect(!isDxil("short"));
    }
};

test {
    _ = tests;
}
