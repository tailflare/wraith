//! Pointer chasing where each step carries the first error.

const std = @import("std");

const log = std.log.scoped(.mem);
const addr_digits = std.fmt.comptimePrint("{d}", .{@sizeOf(usize) * 2});

const insn = @import("host_asm").insn;
const Memory = @import("Memory.zig");
const originals = @import("originals.zig");
const functions = @import("functions.zig");
const CodeSource = originals.CodeSource;

pub const State = union(enum) {
    ok: usize,
    err: anyerror,
};

const Self = @This();

state: State,
memory: Memory = .local,

/// Copy of the code it came from. `rip`, `follow` and `rel32` read it, since live code may be hooked.
source: CodeSource = .live,

pub fn at(addr: usize) Self {
    return .{ .state = .{ .ok = addr } };
}

pub fn fail(err: anyerror) Self {
    return .{ .state = .{ .err = err } };
}

/// Like `from`, but the chain reads `memory`.
pub fn fromMemory(memory: Memory, value: anytype) Self {
    var self = from(value);
    self.memory = memory;
    return self;
}

/// Takes an int, pointer, slice, function, optional, error union or an `Address`.
pub fn from(value: anytype) Self {
    const T = @TypeOf(value);
    if (T == Self) return value;
    return switch (@typeInfo(T)) {
        .int, .comptime_int => if (std.math.cast(usize, value)) |a| at(a) else fail(error.InvalidAddress),
        .pointer => |p| if (p.size == .slice) at(@intFromPtr(value.ptr)) else at(@intFromPtr(value)),
        .optional => if (value) |v| from(v) else fail(error.NullAddress),
        .null => fail(error.NullAddress),
        .error_union => if (value) |v| from(v) else |err| fail(err),
        .@"fn" => at(@intFromPtr(&value)),
        else => @compileError("can't make an Address from " ++ @typeName(T)),
    };
}

fn moved(self: Self, addr: usize) Self {
    return .{ .state = .{ .ok = addr }, .memory = self.memory, .source = self.source };
}

fn failed(self: Self, err: anyerror) Self {
    return .{ .state = .{ .err = err }, .memory = self.memory, .source = self.source };
}

/// The same, worked out from another copy of the code.
pub fn withSource(self: Self, source: CodeSource) Self {
    var copy = self;
    copy.source = source;
    return copy;
}

/// Reads code at `a`, from the copy it was found in if possible.
fn readCode(self: Self, a: usize, out: []u8) Memory.Error!void {
    if (self.source != .live and self.memory.isLocal()) {
        if (originals.find(self.source, a, out.len)) |copy| {
            @memcpy(out, copy);
            return;
        }
    }
    return self.memory.read(a, out);
}

pub fn offset(self: Self, delta: isize) Self {
    const a = self.unwrap() catch return self;
    return self.moved(a +% @as(usize, @bitCast(delta)));
}

/// Null gives `error.NullPointer`.
pub fn deref(self: Self) Self {
    const value = self.load(usize) catch |err| return self.failed(err);
    return if (value == 0) self.failed(error.NullPointer) else self.moved(value);
}

pub fn vtable(self: Self, index: usize) Self {
    return self.vtableSlot(index).deref();
}

/// For slot hooks.
pub fn vtableSlot(self: Self, index: usize) Self {
    return self.deref().offset(@intCast(index * @sizeOf(usize)));
}

/// Branch target or memory operand, like `mov rax, [rip + x]`.
pub fn rip(self: Self) Self {
    const a = self.unwrap() catch return self;
    var code: [insn.max_len]u8 = undefined;
    self.readCode(a, &code) catch return self.failed(error.InvalidPointer);
    const target = insn.toStaticAddressOf(&code, a) catch |err| return self.failed(err);
    return if (target) |t| self.moved(t) else self.failed(error.NoAddressOperand);
}

/// The address the instruction here uses outright, like the vtable in `mov dword ptr [esi], imm32`.
pub fn abs(self: Self) Self {
    const a = self.unwrap() catch return self;
    var code: [insn.max_len]u8 = undefined;
    self.readCode(a, &code) catch return self.failed(error.InvalidPointer);
    const target = insn.absoluteOf(&code, a, .native) catch |err| return self.failed(err);
    return if (target) |t| self.moved(t) else self.failed(error.NoAddressOperand);
}

/// Through a relative jmp or call here, else stays put.
pub fn follow(self: Self) Self {
    const a = self.unwrap() catch return self;
    var code: [insn.max_len]u8 = undefined;
    self.readCode(a, &code) catch return self.failed(error.InvalidPointer);
    return self.moved(insn.resolveControlFlowTargetOf(&code, a));
}

/// Where the rel32 here points, from just past it. For instructions starting before the match.
pub fn rel32(self: Self) Self {
    const a = self.unwrap() catch return self;
    var bytes: [4]u8 = undefined;
    self.readCode(a, &bytes) catch return self.failed(error.InvalidPointer);
    const rel = std.mem.readInt(i32, &bytes, .little);
    return self.moved(a +% 4 +% @as(usize, @bitCast(@as(isize, rel))));
}

/// The start of the function this is in. Local memory only.
pub fn function(self: Self) Self {
    const a = self.unwrap() catch return self;
    if (!self.memory.isLocal()) return self.failed(error.NotLocal);
    const base = @import("lib_os").module.containingBase(a) orelse return self.failed(error.NotInModule);
    return self.moved(functions.startOf(self.memory, base, a) catch |err| return self.failed(err));
}

pub fn unwrap(self: Self) !usize {
    return switch (self.state) {
        .ok => |a| a,
        .err => |err| err,
    };
}

pub fn orNull(self: Self) ?usize {
    return self.unwrap() catch null;
}

/// Local memory only.
pub fn ptr(self: Self, comptime P: type) !P {
    if (@typeInfo(P) != .pointer) @compileError("Address.ptr expects a pointer type, found " ++ @typeName(P));
    if (!self.memory.isLocal()) return error.NotLocalMemory;
    return @ptrFromInt(try self.unwrap());
}

pub fn load(self: Self, comptime T: type) !T {
    const a = try self.unwrap();
    return self.memory.load(T, a) catch error.InvalidPointer;
}

pub fn store(self: Self, comptime T: type, value: T) !void {
    const a = try self.unwrap();
    return self.memory.store(T, a, value) catch error.InvalidPointer;
}

pub fn logAs(self: Self, name: []const u8) Self {
    switch (self.state) {
        .ok => |a| log.debug("{s}: 0x{x:0>" ++ addr_digits ++ "}", .{ name, a }),
        .err => |err| log.warn("{s}: {t}", .{ name, err }),
    }
    return self;
}

const tests = struct {
    const Address = @import("Address.zig");

    test "from converts or rejects" {
        var value: u32 = 0;
        const slice: []const u32 = (&value)[0..1];
        const some: ?*u32 = &value;
        const none: ?*u32 = null;
        const upstream: anyerror!usize = error.Upstream;

        try std.testing.expectEqual(0x1400, try Address.from(0x1400).unwrap());
        try std.testing.expectEqual(@intFromPtr(&value), try Address.from(&value).unwrap());
        try std.testing.expectEqual(@intFromPtr(&value), try Address.from(slice).unwrap());
        try std.testing.expectEqual(@intFromPtr(&value), try Address.from(some).unwrap());
        try std.testing.expectError(error.NullAddress, Address.from(none).unwrap());
        try std.testing.expectError(error.NullAddress, Address.from(null).unwrap());
        try std.testing.expectError(error.InvalidAddress, Address.from(@as(isize, -1)).unwrap());
        try std.testing.expectError(error.Upstream, Address.from(upstream).unwrap());
    }

    test "pointer chasing" {
        var target: u64 = 0x1122_3344;
        var ptr_to_target: usize = @intFromPtr(&target);
        var zero: usize = 0;
        const methods = [_]usize{ 0xA0, 0xB0, 0xC0 };
        var object: usize = @intFromPtr(&methods);

        try std.testing.expectEqual(@intFromPtr(&target), try Address.from(&ptr_to_target).deref().unwrap());
        try std.testing.expectEqual(0x1122_3344, try Address.from(&ptr_to_target).deref().load(u64));
        try std.testing.expectEqual(@intFromPtr(&target) - 8, try Address.from(&ptr_to_target).deref().offset(-8).unwrap());
        try std.testing.expectEqual(0xC0, try Address.from(&object).vtable(2).unwrap());
        try std.testing.expectEqual(@intFromPtr(&methods[2]), try Address.from(&object).vtableSlot(2).unwrap());

        try std.testing.expectError(error.NullPointer, Address.from(&zero).deref().unwrap());
        // The first failure sticks through later steps
        try std.testing.expectError(error.InvalidPointer, Address.at(0x10).deref().offset(8).deref().unwrap());
        try std.testing.expectEqual(null, Address.at(0x10).deref().orNull());
    }

    test "rip and follow" {
        var code: [32]u8 = @splat(0xCC);
        const base = @intFromPtr(&code);
        // A 7-byte instruction whose operand is base + 0x17
        if (@sizeOf(usize) == 8) {
            code[0..7].* = .{ 0x48, 0x8B, 0x05, 0x10, 0x00, 0x00, 0x00 }; // mov rax, [rip + 0x10]
        } else {
            code[0..2].* = .{ 0x8B, 0x05 }; // mov eax, [base + 0x17]
            std.mem.writeInt(u32, code[2..6], @intCast(base + 0x17), .little);
            code[6] = 0x90; // nop
        }
        code[7..12].* = .{ 0xE8, 0x05, 0x00, 0x00, 0x00 }; // call +5
        code[12..14].* = .{ 0x89, 0xC8 }; // mov eax, ecx

        try std.testing.expectEqual(base + 0x17, try Address.at(base).rip().unwrap());
        try std.testing.expectEqual(base + 12 + 5, try Address.at(base + 7).rip().unwrap());
        try std.testing.expectEqual(base + 12 + 5, try Address.at(base + 7).follow().unwrap());
        // The call's own rel32, from just past it
        try std.testing.expectEqual(base + 12 + 5, try Address.at(base + 8).rel32().unwrap());
        try std.testing.expectEqual(base + 12, try Address.at(base + 12).follow().unwrap());
        try std.testing.expectError(error.NoAddressOperand, Address.at(base + 12).rip().unwrap());
    }

    test "chains read through another memory" {
        const Fake = struct {
            // Pointer at 0x100 to 0x200, with 1.5 at +8
            fn read(_: ?*anyopaque, where: usize, out: []u8) Memory.Error!void {
                @memset(out, 0);
                if (where == 0x100 and out.len == @sizeOf(usize)) {
                    std.mem.writeInt(usize, out[0..@sizeOf(usize)], 0x200, .little);
                } else if (where == 0x208 and out.len == 4) {
                    out[0..4].* = @bitCast(@as(f32, 1.5));
                } else return error.Unreadable;
            }
        };
        const memory: Memory = .{ .vtable = &.{ .read = Fake.read } };
        const chain = Address.fromMemory(memory, 0x100).deref().offset(8);
        try std.testing.expectEqual(0x208, try chain.unwrap());
        try std.testing.expectEqual(1.5, try chain.load(f32));
        try std.testing.expectError(error.InvalidPointer, chain.store(f32, 2));
        try std.testing.expectError(error.InvalidPointer, chain.offset(4).deref().unwrap());
        try std.testing.expectError(error.NotLocalMemory, chain.ptr(*f32));
    }

    test "abs reads the address an instruction uses" {
        // mov dword ptr [esi], 0x00401234, then nop padding
        const code = [_]u8{ 0xC7, 0x06, 0x34, 0x12, 0x40, 0x00 } ++ @as([16]u8, @splat(0x90));
        try std.testing.expectEqual(0x401234, try Address.from(&code).abs().unwrap());
        const none: [16]u8 = @splat(0x90);
        try std.testing.expectError(error.NoAddressOperand, Address.from(&none).abs().unwrap());
    }

    test "logAs passes through" {
        const saved = std.testing.log_level;
        std.testing.log_level = .err;
        defer std.testing.log_level = saved;

        try std.testing.expectEqual(0x1234, try Address.at(0x1234).logAs("ok").unwrap());
        try std.testing.expectError(error.Nope, Address.fail(error.Nope).logAs("err").unwrap());
    }
};

test {
    _ = tests;
}
