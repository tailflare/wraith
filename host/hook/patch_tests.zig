//! Code written over the game's, in place or out beside it.

const std = @import("std");
const asm_ = @import("host_asm");
const os = @import("lib_os");
const mem = @import("host_mem");
const Hook = @import("Hook.zig");
const Patch = @import("Patch.zig");
const registry = @import("registry.zig");
const tests = @import("tests.zig");
const testing = std.testing;
const finish = tests.finish;
const gone = tests.gone;
const subTarget = tests.subTarget;

/// `mov eax, 1` and `ret` in a page of its own, so the bytes are known.
fn returnsOne() !os.memory.PageSlice {
    const page = try os.memory.allocAny(64);
    @memset(page, 0xCC);
    page[0..6].* = .{ 0xB8, 0x01, 0x00, 0x00, 0x00, 0xC3 };
    return page;
}

const NoArgs = fn () callconv(.c) u32;

fn setsSeven(_: *anyopaque, cpu: *asm_.Cpu) void {
    @field(cpu, if (asm_.bits == 64) "rax" else "eax") = 7;
}

const quiet: Hook.Mid = .{ .ctx = undefined, .call = struct {
    fn call(_: *anyopaque, _: *asm_.Cpu) void {}
}.call };

test "replacing hooks carry on past what they replace" {
    defer finish();
    const page = try returnsOne();
    defer os.memory.free(page);
    const f: *const NoArgs = @ptrCast(page.ptr);
    try testing.expectEqual(1, f());

    const mid = try Hook.createMid(@intFromPtr(page.ptr), .{ .ctx = undefined, .call = setsSeven }, 5, .{});
    try testing.expectEqual(7, f());
    gone(mid);
    try testing.expectEqual(1, f());

    const inject = try Hook.createInject(@intFromPtr(page.ptr), .{
        .build = struct {
            fn build(_: ?*anyopaque, _: Hook.InjectSite, out: []u8) anyerror!usize {
                // mov eax, 9
                out[0..5].* = .{ 0xB8, 0x09, 0x00, 0x00, 0x00 };
                return 5;
            }
        }.build,
    }, .{ .replace = 5 }, .{});
    try testing.expectEqual(9, f());
    gone(inject);
    try testing.expectEqual(1, f());
}

fn returnNinetyNine(_: ?*anyopaque, _: Hook.InjectSite, out: []u8) anyerror!usize {
    // mov eax, 99, then ret
    const code = [_]u8{ 0xB8, 0x63, 0x00, 0x00, 0x00, 0xC3 };
    @memcpy(out[0..code.len], &code);
    return code.len;
}

fn runOriginal(_: ?*anyopaque, site: Hook.InjectSite, out: []u8) anyerror!usize {
    const jmp = asm_.encodeJmp(site.code, site.original.?);
    @memcpy(out[0..jmp.len], jmp.slice());
    return jmp.len;
}

test "an inject goes first, newer hooks go on top, and it can run the original" {
    defer finish();
    const early = try Hook.createInject(@intFromPtr(&subTarget), .{ .build = returnNinetyNine }, .{}, .{});
    try testing.expectEqual(.inject, early.kind);
    try testing.expectEqual(99, subTarget(10, 3));
    const on_top = try tests.Plus100.on(@intFromPtr(&subTarget));
    try testing.expectEqual(199, subTarget(10, 3));
    // Nothing can go under it
    try testing.expectError(error.AlreadyHooked, Hook.createInject(@intFromPtr(&subTarget), .{ .build = runOriginal }, .{}, .{}));
    gone(early);
    try testing.expectEqual(107, subTarget(10, 3));
    gone(on_top);
    try testing.expectEqual(7, subTarget(10, 3));

    const lasting = try Hook.createInject(@intFromPtr(&subTarget), .{ .build = runOriginal }, .{}, .{});
    try testing.expectEqual(7, subTarget(10, 3));
    gone(lasting);
}

test "a replacing mid hook can't go under others" {
    defer finish();
    _ = try tests.Plus100.on(@intFromPtr(&subTarget));
    try testing.expectError(error.AlreadyHooked, Hook.createMid(@intFromPtr(&subTarget), quiet, 5, .{}));
}

/// `mov eax, 1`, `add eax, 100`, `add eax, 1` three times, `ret`: returns 104, from 5, 3, 3, 3 and 3 byte instructions.
/// Near the exe if possible, for caves.
fn sums() !os.memory.PageSlice {
    const page = try os.memory.allocNear(@intFromPtr(&subTarget), 64) orelse try os.memory.allocAny(64);
    @memset(page, 0xCC);
    const code = [_]u8{ 0xB8, 0x01, 0x00, 0x00, 0x00, 0x83, 0xC0, 0x64, 0x83, 0xC0, 0x01, 0x83, 0xC0, 0x01, 0x83, 0xC0, 0x01, 0xC3 };
    @memcpy(page[0..code.len], &code);
    return page;
}

const Code = struct {
    bytes: []const u8,

    /// Asks for a cave when built in place.
    cave: bool = false,

    fn build(context: ?*anyopaque, site: Hook.InjectSite, out: []u8) anyerror!usize {
        const self: *const Code = @ptrCast(@alignCast(context.?));
        if (self.cave and site.original == null) return error.NeedsCave;
        if (self.bytes.len > out.len) return error.TooLong;
        @memcpy(out[0..self.bytes.len], self.bytes);
        return self.bytes.len;
    }

    fn of(self: *Code) Hook.InjectBuild {
        return .{ .context = self, .build = build };
    }
};

fn expectReplaced(r: Patch.Replacement, kind: std.meta.Tag(Patch.Replacement), want: u32, f: *const NoArgs) !void {
    defer _ = r.destroy();
    try testing.expectEqual(kind, std.meta.activeTag(r));
    try testing.expectEqual(want, f());
}

test "a patch is live till it's destroyed, and the bytes go back" {
    defer finish();
    const page = try sums();
    defer os.memory.free(page);
    const f: *const NoArgs = @ptrCast(page.ptr);
    const before = page[0..16].*;
    // mov eax, 42
    const p = try Patch.create(@intFromPtr(page.ptr), &.{ 0xB8, 0x2A, 0x00, 0x00, 0x00 }, .{}, .{});
    try testing.expectEqual(145, f());
    p.destroy();
    try testing.expectEqual(104, f());
    try testing.expectEqualSlices(u8, &before, page[0..16]);
}

test "a patch pads to an instruction, and checks what it expects" {
    defer finish();
    const page = try sums();
    defer os.memory.free(page);
    const at = @intFromPtr(page.ptr);
    try testing.expectError(error.UnexpectedBytes, Patch.create(at, &.{0x90}, .{ .expect = "C3 C3" }, .{}));
    const p = try Patch.create(at, &.{ 0x31, 0xC0 }, .{ .pad = true, .expect = "B8 ?? 00" }, .{});
    defer p.destroy();
    try testing.expectEqualSlices(u8, &.{ 0x31, 0xC0, 0x90, 0x90, 0x90 }, p.bytes);
    try testing.expectEqual(103, @as(*const NoArgs, @ptrCast(page.ptr))());
}

test "patches and hooks can't overlap" {
    defer finish();
    const page = try sums();
    defer os.memory.free(page);
    const at = @intFromPtr(page.ptr);
    const p = try Patch.create(at + 5, &.{ 0x83, 0xC0, 0x05 }, .{}, .{});
    try testing.expectError(error.AlreadyHooked, Patch.create(at + 6, &.{0x90}, .{}, .{}));
    try testing.expectError(error.AlreadyHooked, Hook.createMid(at + 7, quiet, 0, .{}));
    p.destroy();
    const h = try Hook.createMid(at, quiet, 0, .{});
    defer gone(h);
    try testing.expectError(error.AlreadyHooked, Patch.create(at + 1, &.{0x90}, .{}, .{}));
}

test "a patch can't go over a relay" {
    defer finish();
    const at = @intFromPtr(&subTarget);
    var p = mem.Placement.placeRelay(at, at, "") catch return error.SkipZigTest;
    const relay = p.relay;
    try testing.expectError(error.AlreadyHooked, Patch.create(relay + 2, &.{0x90}, .{}, .{}));
    p.free();
    (try Patch.create(relay + 2, &.{0x90}, .{}, .{})).destroy();
}

test "replace goes in place, or as an inject, and only over whole instructions" {
    defer finish();
    const page = try sums();
    defer os.memory.free(page);
    const at = @intFromPtr(page.ptr);
    const f: *const NoArgs = @ptrCast(page.ptr);

    // mov eax, 2 fits over mov eax, 1
    var fits: Code = .{ .bytes = &.{ 0xB8, 0x02, 0x00, 0x00, 0x00 } };
    try expectReplaced(try Patch.replace(at, fits.of(), .{}, .{}), .patch, 105, f);
    // Plus add eax, 2 doesn't, so the add 100 after still runs
    var longer: Code = .{ .bytes = &.{ 0xB8, 0x02, 0x00, 0x00, 0x00, 0x83, 0xC0, 0x02 } };
    try expectReplaced(try Patch.replace(at, longer.of(), .{ .expect = "B8 01 00 00 00" }, .{}), .hook, 107, f);
    // xor eax, eax over the first two, by size
    var both: Code = .{ .bytes = &.{ 0x31, 0xC0 } };
    try expectReplaced(try Patch.replace(at, both.of(), .{ .size = 8 }, .{}), .patch, 3, f);
    var cave: Code = .{ .bytes = &.{ 0x31, 0xC0 }, .cave = true };
    try expectReplaced(try Patch.replace(at, cave.of(), .{ .size = 8 }, .{}), .hook, 3, f);
    try testing.expectEqual(104, f());

    try testing.expectError(error.SplitsInstruction, Patch.replace(at, fits.of(), .{ .size = 3 }, .{}));
    try testing.expectError(error.SplitsInstruction, Patch.replace(at, fits.of(), .{ .expect = "B8 01 00" }, .{}));
    try testing.expectError(error.UnexpectedBytes, Patch.replace(at, fits.of(), .{ .expect = "90 90" }, .{}));
}

test "expect takes asm, and covers what it matched" {
    defer finish();
    const page = try sums();
    defer os.memory.free(page);
    const at = @intFromPtr(page.ptr);
    const f: *const NoArgs = @ptrCast(page.ptr);

    var zero: Code = .{ .bytes = &.{ 0x31, 0xC0 } };
    try expectReplaced(try Patch.replace(at, zero.of(), .{ .expect = "mov eax, 1\nadd eax, 100" }, .{}), .patch, 3, f);

    var problem: Patch.ExpectProblem = .init(testing.allocator);
    defer problem.deinit();
    try testing.expectError(error.UnexpectedBytes, Patch.replace(at, zero.of(), .{ .expect = "mov eax, 1\nsub eax, 100", .problem = &problem }, .{}));
    try testing.expectEqual(1, problem.mismatch.index);
    try testing.expect(std.mem.indexOf(u8, problem.mismatch.found(), "add") != null);
    try testing.expectError(error.InvalidExpect, Patch.replace(at, zero.of(), .{ .expect = "mov eax,", .problem = &problem }, .{}));
    try testing.expect(problem.diagnostic.message().len > 0);
}

/// `mov eax, [rip+data]`, if it reaches from there.
const ReadData = struct {
    data: usize,

    fn build(context: ?*anyopaque, site: Hook.InjectSite, out: []u8) anyerror!usize {
        const self: *const ReadData = @ptrCast(@alignCast(context.?));
        const rel = std.math.cast(i32, @as(isize, @bitCast(self.data -% (site.code + 6)))) orelse
            return if (site.original == null) error.NeedsCave else error.OutOfReach;
        if (out.len < 6) return error.TooLong;
        out[0..2].* = .{ 0x8B, 0x05 };
        std.mem.writeInt(i32, out[2..6], rel, .little);
        return 6;
    }

    fn of(self: *ReadData) Hook.InjectBuild {
        return .{ .context = self, .build = build };
    }
};

fn placeData(at: usize, value: u32) !mem.Placement {
    var data = try mem.Placement.place(.{ .target = at, .data = 4 });
    std.mem.writeInt(u32, data.data[0..4], value, .little);
    return data;
}

test "an inject reads data placed first, in every tier" {
    if (asm_.bits != 64) return error.SkipZigTest;
    defer finish();
    defer mem.Placement.tiers = .full;
    const page = try sums();
    defer os.memory.free(page);
    const at = @intFromPtr(page.ptr);
    for (std.enums.values(mem.Placement.Tier)) |tier| {
        mem.Placement.tiers = .initOne(tier);
        // The test exe might have no padding to spare
        var data = placeData(at, 40) catch |err| if (tier == .cave and err == error.OutOfReach) continue else return err;
        defer data.free();
        var read: ReadData = .{ .data = @intFromPtr(data.data.ptr) };
        const h = Hook.createInject(at, read.of(), .{ .replace = 5, .reach = &.{read.data} }, .{}) catch |err|
            if (tier == .cave and err == error.OutOfReach) continue else return err;
        defer gone(h);
        try testing.expectEqual(tier, h.place.tier);
        // 40, then the add 100 and three add 1s
        try testing.expectEqual(143, @as(*const NoArgs, @ptrCast(page.ptr))());
    }
}

test "a replacement goes in place, or out beside data it can't reach" {
    if (asm_.bits != 64) return error.SkipZigTest;
    defer finish();
    defer mem.Placement.tiers = .full;
    const page = try sums();
    defer os.memory.free(page);
    const at = @intFromPtr(page.ptr);
    const f: *const NoArgs = @ptrCast(page.ptr);

    mem.Placement.tiers = .initOne(.near);
    {
        var data = try placeData(at, 40);
        defer data.free();
        var read: ReadData = .{ .data = @intFromPtr(data.data.ptr) };
        try expectReplaced(try Patch.replace(at, read.of(), .{ .size = 8, .reach = &.{read.data} }, .{}), .patch, 43, f);
    }

    mem.Placement.tiers = .initMany(&.{ .far, .anywhere });
    var data = try placeData(at, 40);
    defer data.free();
    var read: ReadData = .{ .data = @intFromPtr(data.data.ptr) };
    if (std.math.cast(i32, @as(isize, @bitCast(read.data -% at))) != null) return error.SkipZigTest;
    try expectReplaced(try Patch.replace(at, read.of(), .{ .size = 8, .reach = &.{read.data} }, .{}), .hook, 43, f);
}

/// `mov eax, [rip+data]` reading the first of `data` plus `offset`.
const GroupRead = struct {
    data: []const mem.Placement,
    offset: usize = 0,

    /// NOPs after it, to make it too big for a cave.
    pad: usize = 0,

    broken: bool = false,

    fn build(context: ?*anyopaque, site: Hook.InjectSite, out: []u8) anyerror!usize {
        const self: *const GroupRead = @ptrCast(@alignCast(context.?));
        if (self.broken) return error.InvalidAsm;
        const base = if (self.data[0].data.len > 0) @intFromPtr(self.data[0].data.ptr) else site.code;
        const rel = std.math.cast(i32, @as(isize, @bitCast(base + self.offset -% (site.code + 6)))) orelse
            return if (site.original == null) error.NeedsCave else error.OutOfReach;
        const len = 6 + self.pad;
        if (out.len < len) return error.TooLong;
        out[0..2].* = .{ 0x8B, 0x05 };
        std.mem.writeInt(i32, out[2..6], rel, .little);
        @memset(out[6..len], 0x90);
        return len;
    }

    fn of(self: *GroupRead) Hook.InjectBuild {
        return .{ .context = self, .build = build };
    }
};

fn destroyAll(made: []const Patch.Replacement, data: []mem.Placement) void {
    for (made) |m| _ = m.destroy();
    for (data) |*d| d.free();
}

test "replaceAll puts data and several bodies together in reach, in every tier" {
    if (asm_.bits != 64) return error.SkipZigTest;
    defer finish();
    defer mem.Placement.tiers = .full;
    const page_a = try sums();
    defer os.memory.free(page_a);
    const page_b = try sums();
    defer os.memory.free(page_b);
    const fa: *const NoArgs = @ptrCast(page_a.ptr);
    const fb: *const NoArgs = @ptrCast(page_b.ptr);
    for (std.enums.values(mem.Placement.Tier)) |tier| {
        mem.Placement.tiers = .initOne(tier);
        var data: [1]mem.Placement = undefined;
        var first: GroupRead = .{ .data = &data };
        var second: GroupRead = .{ .data = &data, .offset = 4 };
        // Over mov eax, 1, where 6 bytes don't fit
        const code = [_]Patch.Code{
            .{ .address = @intFromPtr(page_a.ptr), .build = first.of(), .replace = .{ .size = 5 } },
            .{ .address = @intFromPtr(page_b.ptr), .build = second.of(), .replace = .{ .size = 5 } },
        };
        var made: [2]Patch.Replacement = undefined;
        var failure: Patch.Failure = .{};
        Patch.replaceAll(&.{.{ .len = 8 }}, &code, .{}, .{}, &data, &made, &failure) catch |err| {
            // The test exe might have no padding to spare
            if (tier == .cave and err == error.OutOfReach) continue;
            return err;
        };
        defer destroyAll(&made, &data);
        std.mem.writeInt(u32, data[0].data[0..4], 40, .little);
        std.mem.writeInt(u32, data[0].data[4..8], 50, .little);
        for (made) |m| {
            try testing.expectEqual(tier, m.hook.place.tier);
            try testing.expectEqual(data[0].held[0], m.hook.place.held[0]);
        }
        try testing.expect(mem.Placement.holds(@intFromPtr(data[0].data.ptr)));
        // 40 and 50, then the add 100 and three add 1s
        try testing.expectEqual(143, fa());
        try testing.expectEqual(153, fb());
    }
    try testing.expectEqual(104, fa());
}

test "replaceAll too big for a cave and with nothing near goes far, all together" {
    if (asm_.bits != 64) return error.SkipZigTest;
    defer finish();
    defer mem.Placement.tiers = .full;
    mem.Placement.tiers = .initMany(&.{ .cave, .far, .anywhere });
    const page = try sums();
    defer os.memory.free(page);
    var data: [1]mem.Placement = undefined;
    var read: GroupRead = .{ .data = &data, .pad = 600 };
    const code = [_]Patch.Code{.{ .address = @intFromPtr(page.ptr), .build = read.of(), .replace = .{ .size = 5 } }};
    var made: [1]Patch.Replacement = undefined;
    var failure: Patch.Failure = .{};
    try Patch.replaceAll(&.{.{ .len = 600 }}, &code, .{}, .{}, &data, &made, &failure);
    defer destroyAll(&made, &data);
    try testing.expectEqual(.far, made[0].hook.place.tier);
    try testing.expect(failure.bytes > 1200);
    std.mem.writeInt(u32, data[0].data[0..4], 40, .little);
    try testing.expectEqual(143, @as(*const NoArgs, @ptrCast(page.ptr))());
}

test "replaceAll moves code out of place to data that can only go far" {
    if (asm_.bits != 64) return error.SkipZigTest;
    defer finish();
    defer mem.Placement.tiers = .full;
    const page = try sums();
    defer os.memory.free(page);
    const at = @intFromPtr(page.ptr);
    for ([_]bool{ true, false }) |near| {
        mem.Placement.tiers = if (near) .initOne(.near) else .initMany(&.{ .far, .anywhere });
        var data: [1]mem.Placement = undefined;
        var read: GroupRead = .{ .data = &data };
        // 8 bytes, room for it in place
        const code = [_]Patch.Code{.{ .address = at, .build = read.of(), .replace = .{ .size = 8 } }};
        var made: [1]Patch.Replacement = undefined;
        var failure: Patch.Failure = .{};
        try Patch.replaceAll(&.{.{ .len = 4 }}, &code, .{}, .{}, &data, &made, &failure);
        defer destroyAll(&made, &data);
        const where = @intFromPtr(data[0].data.ptr);
        if (!near and std.math.cast(i32, @as(isize, @bitCast(where -% at))) != null) return error.SkipZigTest;
        try testing.expectEqual(near, made[0] == .patch);
        if (!near) try testing.expectEqual(made[0].hook.place.held[0], data[0].held[0]);
        std.mem.writeInt(u32, data[0].data[0..4], 40, .little);
        // 40, then the three add 1s after the replaced part
        try testing.expectEqual(43, @as(*const NoArgs, @ptrCast(page.ptr))());
    }
}

test "replaceAll leaves nothing when one fails" {
    if (asm_.bits != 64) return error.SkipZigTest;
    defer finish();
    const page_a = try sums();
    defer os.memory.free(page_a);
    const page_b = try sums();
    defer os.memory.free(page_b);
    var data: [1]mem.Placement = undefined;
    var good: GroupRead = .{ .data = &data };
    var bad: GroupRead = .{ .data = &data, .broken = true };
    const code = [_]Patch.Code{
        .{ .address = @intFromPtr(page_a.ptr), .build = good.of(), .replace = .{ .size = 5 } },
        .{ .address = @intFromPtr(page_b.ptr), .build = bad.of() },
    };
    var made: [2]Patch.Replacement = undefined;
    var failure: Patch.Failure = .{};
    try testing.expectError(error.InvalidAsm, Patch.replaceAll(&.{.{ .len = 8 }}, &code, .{}, .{}, &data, &made, &failure));
    try testing.expectEqual(1, failure.index);
    try testing.expectEqual(0, (try registry.found(testing.allocator, 0, std.math.maxInt(usize))).len);
    try testing.expectEqual(104, @as(*const NoArgs, @ptrCast(page_a.ptr))());
    // Its inject is gone, so the code there is free again
    var again: [1]Patch.Replacement = undefined;
    try Patch.replaceAll(&.{.{ .len = 8 }}, code[0..1], .{}, .{}, &data, &again, &failure);
    destroyAll(&again, &data);
}

test "an inject frees the spot it was given when it can't go in" {
    defer finish();
    const page = try sums();
    defer os.memory.free(page);
    const target = @intFromPtr(page.ptr);
    // A patch takes the address and places nothing, so the spot has its arena to itself
    const p = try Patch.create(target, &.{ 0xB8, 0x2A, 0x00, 0x00, 0x00 }, .{}, .{});
    defer p.destroy();
    const spot = try mem.Placement.place(.{ .target = target, .code = 64, .jump = false });
    const at = @intFromPtr(spot.code.ptr);
    try testing.expect(mem.Placement.holds(at));
    try testing.expectError(error.AlreadyHooked, Hook.createInject(target, .{ .build = returnNinetyNine }, .{ .place = spot }, .{}));
    try testing.expect(!mem.Placement.holds(at));
}
