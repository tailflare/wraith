//! Shader code by its hash, for as long as a pipeline uses it.

const std = @import("std");
const os = @import("lib_os");
const bytecode = @import("lib_gpu").bytecode;
const W = @import("wraith").Wraith;

const Shaders = @This();

a: std.mem.Allocator,

/// Guards `all` and each `Code.has`.
lock: os.sync.Mutex = .{},

all: std.hash_map.Auto(u64, *Code) = .empty,

pub const Code = struct {
    of: *Shaders,
    has: usize = 1,

    /// The same each time the game runs.
    hash: u64,

    bytes: []const u8,
    format: W.ShaderTarget,

    bindings: ?[]const bytecode.Binding,

    /// A bit for each target it writes color to. Null if the code doesn't say.
    outputs: ?u8,

    /// Adds a reference. `drop` it after.
    pub fn hold(c: *Code) *Code {
        c.of.lock.lock();
        defer c.of.lock.unlock();
        c.has += 1;
        return c;
    }

    pub fn drop(c: *Code) void {
        const s = c.of;
        {
            s.lock.lock();
            defer s.lock.unlock();
            c.has -= 1;
            if (c.has != 0) return;
            _ = s.all.remove(c.hash);
        }
        if (c.bindings) |b| s.a.free(b);
        s.a.free(c.bytes);
        s.a.destroy(c);
    }
};

/// Every `Code` has to be dropped first.
pub fn deinit(s: *Shaders) void {
    std.debug.assert(s.all.count() == 0);
    s.all.deinit(s.a);
}

/// Copies `bytes` if they're new. The caller drops it.
pub fn take(s: *Shaders, bytes: []const u8) error{OutOfMemory}!*Code {
    const hash = std.hash.XxHash3.hash(0, bytes);
    if (s.find(hash)) |c| return c;
    const bindings = try bytecode.bindingsOf(s.a, bytes);
    errdefer if (bindings) |b| s.a.free(b);
    const copy = try s.a.dupe(u8, bytes);
    errdefer s.a.free(copy);
    const c = try s.a.create(Code);
    errdefer s.a.destroy(c);
    c.* = .{ .of = s, .hash = hash, .bytes = copy, .format = formatOf(bytes), .bindings = bindings, .outputs = bytecode.outputsOf(bytes) };
    {
        s.lock.lock();
        defer s.lock.unlock();
        const entry = try s.all.getOrPut(s.a, hash);
        if (!entry.found_existing) {
            entry.value_ptr.* = c;
            return c;
        }
        entry.value_ptr.*.has += 1;
        defer {
            if (bindings) |b| s.a.free(b);
            s.a.free(copy);
            s.a.destroy(c);
        }
        return entry.value_ptr.*;
    }
}

fn formatOf(code: []const u8) W.ShaderTarget {
    if (bytecode.isSpirv(code)) return .spirv;
    if (bytecode.isOld(code)) return .d3d9;
    if (bytecode.isDxil(code)) return .dxil;
    return if (std.mem.startsWith(u8, code, "DXBC")) .dxbc else .glsl;
}

/// The caller drops it.
pub fn find(s: *Shaders, hash: u64) ?*Code {
    s.lock.lock();
    defer s.lock.unlock();
    const c = s.all.get(hash) orelse return null;
    c.has += 1;
    return c;
}

const tests = struct {
    const testing = std.testing;

    test "what code is, by how it starts" {
        const shaders = @import("lib_gpu").shaders;
        try testing.expectEqual(.dxbc, formatOf(shaders.dxbc.psFlat));
        try testing.expectEqual(.dxil, formatOf(shaders.dxil.psFlat));
        try testing.expectEqual(.spirv, formatOf(shaders.spirv.psFlat));
        try testing.expectEqual(.d3d9, formatOf("\x01\x01\xFF\xFF\xFF\xFF\x00\x00"));
        try testing.expectEqual(.glsl, formatOf("#version 450\nvoid main() {}"));
    }

    test "code's there once, until nothing has it" {
        var s: Shaders = .{ .a = testing.allocator };
        defer s.deinit();
        const one = try s.take("one");
        try testing.expectEqual(one, try s.take("one"));
        const two = try s.take("two");
        defer two.drop();
        try testing.expect(one != two);
        one.drop();
        const found = s.find(one.hash).?;
        try testing.expectEqualStrings("one", found.bytes);
        const hash = one.hash;
        found.drop();
        one.drop();
        try testing.expectEqual(null, s.find(hash));
    }
};

test {
    _ = tests;
}
