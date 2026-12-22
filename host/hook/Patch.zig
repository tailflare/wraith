//! Bytes written over code until `destroy` restores them. Can't overlap hooks or other patches.

const Patch = @This();

const std = @import("std");
const asm_ = @import("host_asm");
const os = @import("lib_os");
const mem = @import("host_mem");
const intel = asm_.intel;
const registry = @import("registry.zig");
const Hook = @import("Hook.zig");

const log = std.log.scoped(.hook);

id: u64 = 0,
address: usize,
bytes: []u8,
/// What was there, to put back.
original: []u8,
by: Hook.By = .{},
/// As a hook's.
library: ?os.Library = null,
claimed: ?*mem.claims.Claim = null,

pub const Options = struct {
    /// A byte pattern or asm the code there has to be, see `expected`.
    expect: ?[]const u8 = null,
    /// NOPs out the rest of an instruction the bytes end inside of.
    pad: bool = false,
    /// Names `expect`'s asm can use.
    resolver: ?intel.Resolver = null,
};

/// Writes `given` at `address`.
pub fn create(address: usize, given: []const u8, options: Options, by: Hook.By) !*Patch {
    if (given.len == 0) return error.Empty;
    const len = if (options.pad) try instructionEnd(address, given.len) else given.len;
    if (!mem.isReadable(address, len)) return error.Unreadable;
    try checkExpect(address, options.expect, options.resolver);
    if (len == given.len) return registry.addPatch(address, given, by);
    const gpa = registry.gpa;
    const buf = try gpa.alloc(u8, len);
    defer gpa.free(buf);
    @memcpy(buf[0..given.len], given);
    @memset(buf[given.len..], 0x90);
    return registry.addPatch(address, buf, by);
}

/// Puts the old bytes back, unless something else wrote over ours.
pub fn destroy(self: *Patch) void {
    registry.removePatch(self);
}

pub fn range(self: *const Patch) os.freeze.CodeRange {
    return .{ .start = self.address, .len = self.bytes.len };
}

/// Writes it in once no thread is in the bytes. Registry use, under its lock.
pub fn apply(self: *Patch) !void {
    const unlocked = try os.memory.unlockCode(self.address, self.bytes.len);
    defer unlocked.lock();
    var guard = try self.freeze();
    defer if (guard) |*g| g.deinit();
    @memcpy(self.original, self.current());
    unlocked.write(self.address, self.bytes);
}

/// False if something else wrote over it, so its bytes stay. Registry use, under its lock.
pub fn restore(self: *Patch) bool {
    const unlocked = os.memory.unlockCode(self.address, self.bytes.len) catch return false;
    defer unlocked.lock();
    var guard = self.freeze() catch return false;
    defer if (guard) |*g| g.deinit();
    if (!std.mem.eql(u8, self.current(), self.bytes)) return false;
    unlocked.write(self.address, self.original);
    return true;
}

fn current(self: *const Patch) []const u8 {
    const p: [*]const u8 = @ptrFromInt(self.address);
    return p[0..self.bytes.len];
}

/// Null for one byte, which no thread sees half of, so the debugger can while it holds the game.
fn freeze(self: *const Patch) !?os.freeze.Frozen {
    if (self.bytes.len == 1) return null;
    return try os.freeze.threads(std.heap.page_allocator, .{ .executing = &.{self.range()} });
}

/// Where the instruction at or after `address + len` starts.
pub fn instructionEnd(address: usize, len: usize) !usize {
    var at: usize = 0;
    while (at < len) {
        const d = asm_.insn.decode(address + at) catch return error.DisassemblyFailed;
        at += d.len;
    }
    return at;
}

/// `error.UnexpectedBytes` if the code at `address` isn't `expect`, see `expected`.
pub fn checkExpect(address: usize, expect: ?[]const u8, resolver: ?intel.Resolver) !void {
    const text = expect orelse return;
    if (text.len == 0) return;
    _ = try expected(address, text, .{ .resolver = resolver });
}

/// What went wrong with an `expect`, for people.
pub const ExpectProblem = struct {
    /// Its asm didn't match.
    mismatch: intel.Mismatch,
    /// Its asm didn't make sense.
    diagnostic: intel.Diagnostic,

    pub fn init(a: std.mem.Allocator) ExpectProblem {
        return .{ .mismatch = .init(a), .diagnostic = .init(a) };
    }

    pub fn deinit(p: *ExpectProblem) void {
        p.mismatch.deinit();
        p.diagnostic.deinit();
    }
};

pub const ExpectOptions = struct {
    problem: ?*ExpectProblem = null,
    /// Names its asm can use. Modules without it.
    resolver: ?intel.Resolver = null,
};

/// Bytes covered by a pattern like `89 83 ?? ??`, or asm like `cmp ecx, eax` matched in any encoding.
pub fn expected(address: usize, text: []const u8, options: ExpectOptions) !usize {
    if (isPattern(text)) {
        const gpa = registry.gpa;
        const buf = try gpa.alloc(?u8, text.len);
        defer gpa.free(buf);
        const pattern = mem.pattern.parseInto(text, buf) catch return error.InvalidPattern;
        if (!mem.isReadable(address, pattern.len)) return error.Unreadable;
        const there: [*]const u8 = @ptrFromInt(address);
        if (!mem.pattern.matches(there[0..pattern.len], pattern)) return error.UnexpectedBytes;
        return pattern.len;
    }
    var scratch: ExpectProblem = .init(registry.gpa);
    defer scratch.deinit();
    const problem = options.problem orelse &scratch;
    // Enough for a few instructions, without reading too far
    var len: usize = 64;
    while (len > 0 and !mem.isReadable(address, len)) len /= 2;
    if (len == 0) return error.Unreadable;
    const there: [*]const u8 = @ptrFromInt(address);
    const symbols: intel.Resolver = options.resolver orelse .{ .resolve = struct {
        fn resolve(_: ?*anyopaque, name: []const u8) ?usize {
            return mem.Symbols.local.resolve(name);
        }
    }.resolve };
    const matched = intel.expectAt(registry.gpa, text, there[0..len], address, symbols, &problem.diagnostic, &problem.mismatch) catch |err| switch (err) {
        error.OutOfMemory => return error.OutOfMemory,
        else => return error.InvalidExpect,
    };
    return matched orelse error.UnexpectedBytes;
}

/// Only two-digit hex bytes and `?` or `??`.
fn isPattern(text: []const u8) bool {
    var any = false;
    var tokens = std.mem.tokenizeAny(u8, text, " \t");
    while (tokens.next()) |t| {
        any = true;
        if (std.mem.eql(u8, t, "?") or std.mem.eql(u8, t, "??")) continue;
        if (t.len != 2 or !std.ascii.isHex(t[0]) or !std.ascii.isHex(t[1])) return false;
    }
    return any;
}

pub const ReplaceOptions = struct {
    /// Bytes to replace, ending between instructions. 0 means what `expect` covers, or one instruction.
    size: usize = 0,
    /// A byte pattern or asm the code there has to be, see `expected`.
    expect: ?[]const u8 = null,
    problem: ?*ExpectProblem = null,
    /// Names `expect`'s asm can use.
    resolver: ?intel.Resolver = null,
    /// Data the code reads. If it doesn't fit in place, it's placed near that.
    reach: []const usize = &.{},
};

pub const Replacement = union(enum) {
    /// The code fit in place.
    patch: *Patch,
    /// It didn't, so it's an inject.
    hook: *Hook,

    /// False if something may still be in its code, as `Hook.destroy`.
    pub fn destroy(self: Replacement) bool {
        switch (self) {
            .patch => |p| p.destroy(),
            .hook => |h| return h.destroy(),
        }
        return true;
    }
};

/// Replaces code with what `code` builds, in place or as an inject. Tried in place first, where it can return `error.NeedsCave` or `error.TooLong`.
pub fn replace(address: usize, code: Hook.InjectBuild, options: ReplaceOptions, by: Hook.By) !Replacement {
    const size = try replaceSize(address, options);
    const gpa = registry.gpa;
    const buf = try gpa.alloc(u8, size);
    defer gpa.free(buf);
    if (try buildInPlace(address, code, size, buf)) return .{ .patch = try create(address, buf, .{}, by) };
    if (size > asm_.relocate.max_stolen_bytes) return error.TooLong;
    return .{ .hook = try Hook.createInject(address, code, .{ .replace = @intCast(size), .reach = options.reach }, by) };
}

/// Builds it in place into `buf`, padded with NOPs. False if it doesn't fit there.
fn buildInPlace(address: usize, code: Hook.InjectBuild, size: usize, buf: []u8) !bool {
    if (size > buf.len) return false;
    const site: Hook.InjectSite = .{ .code = address, .original = null, .resume_at = address + size };
    const len = code.build(code.context, site, buf[0..size]) catch |err| switch (err) {
        error.NeedsCave, error.TooLong => return false,
        else => return err,
    };
    @memset(buf[len..size], 0x90);
    return true;
}

/// Data for `replaceAll` to place.
pub const Data = struct {
    len: usize,
    alignment: usize = 16,
};

/// Code for `replaceAll`.
pub const Code = struct {
    address: usize,
    build: Hook.InjectBuild,
    /// Replaces code like `replace`. Null injects before it, like `Hook.createInject`.
    replace: ?ReplaceOptions = null,
};

pub const AllOptions = struct {
    /// What the data should be near, if no code uses it. See `Placement.Group.near`.
    near: usize = 0,
    /// Data placed before that the code reads.
    reach: []const usize = &.{},
};

/// What went wrong in `replaceAll`, if something did.
pub const Failure = struct {
    /// The code that failed. Null if there was no room for it all.
    index: ?usize = null,
    /// Bytes it all needed in one spot.
    bytes: usize = 0,
};

/// Places `data` and the code that reads it within reach of each other. All or nothing. Trial builds get an empty `data_out`, so assume it's near.
pub fn replaceAll(data: []const Data, code: []const Code, options: AllOptions, by: Hook.By, data_out: []mem.Placement, code_out: []Replacement, failure: *Failure) !void {
    std.debug.assert(data_out.len == data.len and code_out.len == code.len);
    const gpa = registry.gpa;
    const sizes = try gpa.alloc(usize, code.len);
    defer gpa.free(sizes);
    const outside = try gpa.alloc(bool, code.len);
    defer gpa.free(outside);
    const parts = try gpa.alloc(mem.Placement.Part, data.len + code.len);
    defer gpa.free(parts);
    const placed = try gpa.alloc(mem.Placement, data.len + code.len);
    defer gpa.free(placed);
    var readers: std.ArrayList(usize) = .empty;
    defer readers.deinit(gpa);

    for (data_out) |*d| d.* = .{ .tier = .anywhere };
    for (code, 0..) |c, i| {
        failure.index = i;
        sizes[i] = 0;
        const r = c.replace orelse continue;
        sizes[i] = try replaceSize(c.address, r);
    }
    // Room for the biggest built in place
    var biggest: usize = 1;
    for (sizes) |n| biggest = @max(biggest, n);
    const buf = try gpa.alloc(u8, biggest);
    defer gpa.free(buf);
    for (code, 0..) |c, i| {
        failure.index = i;
        outside[i] = true;
        if (c.replace == null) continue;
        outside[i] = !try buildInPlace(c.address, c.build, sizes[i], buf);
        if (outside[i] and sizes[i] > asm_.relocate.max_stolen_bytes) return error.TooLong;
    }

    // Code in place may not reach data placed far away, so it moves out and it's all placed again
    var count: usize = 0;
    while (true) {
        count = data.len;
        readers.clearRetainingCapacity();
        for (data, 0..) |d, i| parts[i] = .{ .len = d.len, .alignment = d.alignment };
        for (code, 0..) |c, i| {
            failure.index = i;
            if (!outside[i]) {
                try readers.append(gpa, c.address);
                continue;
            }
            parts[count] = .{ .target = c.address, .len = Hook.injectRoom(c.address, c.build, .{ .replace = @intCast(sizes[i]), .reach = options.reach }) };
            count += 1;
        }
        failure.index = null;
        failure.bytes = mem.Placement.groupSize(parts[0..count]);
        try mem.Placement.placeGroup(.{ .parts = parts[0..count], .near = options.near, .reach = options.reach, .readers = readers.items, .owner = by.who().plugin }, placed[0..count]);
        @memcpy(data_out, placed[0..data.len]);

        var moved = false;
        for (code, 0..) |c, i| {
            if (outside[i]) continue;
            const still = buildInPlace(c.address, c.build, sizes[i], buf) catch |err| {
                failure.index = i;
                freeAll(placed[0..count], data_out);
                return err;
            };
            if (still) continue;
            outside[i] = true;
            moved = true;
        }
        if (!moved) break;
        freeAll(placed[0..count], data_out);
    }

    // Placements from `next` on aren't anyone's yet
    var next = data.len;
    var made: usize = 0;
    errdefer {
        for (placed[next..count]) |*p| p.free();
        var i = made;
        while (i > 0) {
            i -= 1;
            _ = code_out[i].destroy();
        }
        for (data_out) |*d| d.free();
    }
    for (code, 0..) |c, i| {
        failure.index = i;
        if (outside[i]) {
            const spot = placed[next];
            next += 1;
            code_out[i] = .{ .hook = try Hook.createInject(c.address, c.build, .{ .replace = @intCast(sizes[i]), .place = spot }, by) };
        } else {
            _ = try buildInPlace(c.address, c.build, sizes[i], buf);
            code_out[i] = .{ .patch = try create(c.address, buf[0..sizes[i]], .{}, by) };
        }
        made += 1;
    }
    failure.index = null;
}

fn freeAll(placed: []mem.Placement, data_out: []mem.Placement) void {
    for (placed) |*p| p.free();
    for (data_out) |*d| d.* = .{ .tier = .anywhere };
}

/// What `options` says to replace, after checking `expect`, and that it ends between instructions.
pub fn replaceSize(address: usize, options: ReplaceOptions) !usize {
    var size = options.size;
    if (options.expect) |text| if (text.len > 0) {
        const covered = try expected(address, text, .{ .problem = options.problem, .resolver = options.resolver });
        if (size == 0) size = covered;
    };
    if (size == 0) size = (asm_.insn.decode(address) catch return error.DisassemblyFailed).len;
    if (try instructionEnd(address, size) != size) return error.SplitsInstruction;
    return size;
}
