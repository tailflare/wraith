//! `Wraith.Code`: reads, assembles and patches the game's code, through `host_asm`, `host_mem` and `host_hook`.

const std = @import("std");
const os = @import("lib_os");
const usage = @import("lib_usage");
const asm_ = @import("host_asm");
const mem = @import("host_mem");
const hook = @import("host_hook");
const wraith = @import("wraith");
const rt = @import("skry_rt_zig");
const Answers = @import("Answers.zig");
const Calls = @import("Calls.zig");
const Game = @import("Game.zig");
const Reservation = @import("Reservation.zig");
const Problem = @import("Names.zig").Problem;
const available = @import("Memory.zig").available;
const W = wraith.Wraith;
const Skry = wraith.Skry;
const skry = wraith.skry;
const intel = asm_.intel;
const Error = W.CodeError.Error;

const gpa = usage.heap.named("code");

/// Asm being assembled, with the names it can use.
const Asm = struct {
    source: []const u8 = "",
    names: []const W.AddressName = &.{},
    game: *Game,

    /// `place`'s data and its address. Empty while it's being placed.
    data: []const W.PlaceData = &.{},
    placed: []const mem.Placement = &.{},
    site: ?hook.Hook.InjectSite = null,

    /// It uses `original` where that doesn't exist, so it has to go elsewhere.
    no_original: bool = false,

    /// It uses data out of reach of where it's built.
    far: bool = false,

    diagnostic: intel.Diagnostic,

    /// What was wrong with its `expect`.
    problem: hook.Patch.ExpectProblem,

    fn deinit(a: *Asm) void {
        a.diagnostic.deinit();
        a.problem.deinit();
    }

    fn resolver(a: *Asm) intel.Resolver {
        return .{ .context = a, .resolve = resolve };
    }

    fn resolve(context: ?*anyopaque, name: []const u8) ?usize {
        const a: *Asm = @ptrCast(@alignCast(context.?));
        if (a.site) |s| {
            if (std.mem.eql(u8, name, "original")) {
                if (s.original == null) a.no_original = true;
                return s.original;
            }
            if (std.mem.eql(u8, name, "resume")) return s.resume_at;
        }
        for (a.data, 0..) |d, i| for (d.names.slice()) |n| if (std.mem.eql(u8, n.name.slice(), name)) {
            if (i < a.placed.len and a.placed[i].data.len > 0) return a.seen(@intFromPtr(a.placed[i].data.ptr) + n.offset);
            // A trial build before placing it, which assumes it goes near the code
            return (a.site orelse return null).code + n.offset;
        };
        for (a.names) |n| if (std.mem.eql(u8, n.name.slice(), name)) return a.seen(n.address);
        return a.seen(a.game.names.resolve(&a.game.owner, name) orelse return null);
    }

    fn seen(a: *Asm, at: usize) usize {
        if (a.site) |s| a.far = a.far or @max(at, s.code) - @min(at, s.code) >= asm_.near_range;
        return at;
    }

    fn build(context: ?*anyopaque, site: hook.Hook.InjectSite, out: []u8) anyerror!usize {
        const a: *Asm = @ptrCast(@alignCast(context.?));
        a.site = site;
        a.no_original = false;
        a.far = false;
        return intel.assembleInto(gpa, a.source, out, .{ .address = site.code, .resolver = a.resolver() }, &a.diagnostic) catch |err|
            if ((err == error.UnknownName and a.no_original) or (err == error.CannotEncode and a.far and site.original == null)) error.NeedsCave else err;
    }

    fn builder(a: *Asm) hook.Hook.InjectBuild {
        return .{ .context = a, .build = build };
    }

    /// How it replaces code.
    fn replacing(a: *Asm, o: W.PatchOptions) hook.Patch.ReplaceOptions {
        return .{ .size = o.size, .expect = o.expect.slice(), .problem = &a.problem, .resolver = a.resolver() };
    }

    /// The memory that `address` refers to, which must stay in reach. Nothing on errors, which the build reports.
    fn reach(a: *Asm, arena: std.mem.Allocator, address: usize) error{OutOfMemory}![]const usize {
        var block: intel.Block = .init(arena);
        block.parse(a.source, null) catch |err| return if (err == error.OutOfMemory) error.OutOfMemory else &.{};
        var list: std.ArrayList(usize) = .empty;
        for (block.items.items) |item| {
            if (item.kind != .instruction) continue;
            const insn = &item.kind.instruction;
            for (insn.operands[0..insn.operand_count]) |op| {
                if (op != .mem) continue;
                const at = resolve(a, op.mem.disp.name orelse continue) orelse continue;
                // Data we placed far away is in reach once the code's beside it
                if (@max(at, address) - @min(at, address) < asm_.near_range or mem.Placement.holds(at)) try list.append(arena, at);
            }
        }
        return list.items;
    }
};

/// A plugin's `Game`, as its code.
pub const Code = opaque {
    pub fn assemble(c: *Code, source: []const u8, address: usize) W.CodeError.Error![]const u8 {
        return c.assembled(source, address);
    }

    pub fn patch(c: *Code, at: ?*u8, code: W.PatchCode, options: W.PatchOptions) W.CodeError.Error!W.Patch {
        return c.patched(&.{.{ .at = at, .code = code, .options = options }});
    }

    pub fn patchAll(c: *Code, places: []const W.PatchPlace) W.CodeError.Error!W.Patch {
        return c.patched(places);
    }

    pub fn patchAsm(c: *Code, at: ?*u8, source: []const u8, options: W.PatchOptions) W.CodeError.Error!W.Patch {
        return c.patch(at, .of(.{ .assembly = .from(source) }), options);
    }

    pub fn patchBytes(c: *Code, at: ?*u8, bytes: []const u8, options: W.PatchOptions) W.CodeError.Error!W.Patch {
        return c.patch(at, .of(.{ .bytes = .from(bytes) }), options);
    }

    pub fn inject(c: *Code, at: ?*u8, source: []const u8, names: []const W.AddressName) W.CodeError.Error!W.Patch {
        return c.injected(c.addressOf(at) catch |err| return err, source, names);
    }

    pub fn place(c: *Code, data: []const W.PlaceData, code: []const W.PlaceCode) W.CodeError.Error!W.Placed {
        return c.placed(data, code);
    }

    pub fn alloc(c: *Code, size: u32, near: usize) skry.Result(W.CodeError, usize) {
        return .from(c.allocated(size, near));
    }

    pub fn allocAt(c: *Code, address: usize, size: u32) skry.Result(W.CodeError, usize) {
        const got = Game.Held.makeAt(c.game().by().who().plugin, size, address) catch |err| return .from(switch (err) {
            error.InUse => c.fail(error.Failed, "0x{x} is in use", .{address}),
            else => c.fail(error.Failed, "can't allocate {d} bytes at 0x{x}: {t}", .{ size, address, err }),
        });
        return .from(c.held(got));
    }

    pub fn reserve(c: *Code, places: []const W.ReservedPlace, buffers: []const W.ReservedBuffer) W.CodeError.Error!W.Reservation {
        for (places) |p| if (p.size == 0) return c.fail(error.Failed, "can't reserve 0 bytes at 0x{x}", .{p.address});
        for (buffers) |b| if (b.size == 0) return c.fail(error.Failed, "can't allocate 0 bytes", .{});
        var failure: Reservation.Failure = .{};
        return .from(Reservation.create(c.game(), places, buffers, &failure) catch |err| return switch (err) {
            error.OutOfMemory => c.outOfMemory(),
            error.Claimed => c.fail(error.AlreadyPatched, "0x{x} is already used{s}", .{ places[failure.index].address, c.game().blocker(.reserved, places[failure.index].address, places[failure.index].size) }),
            else => c.fail(error.Failed, "can't allocate {d} bytes: {t}", .{ buffers[failure.index].size, err }),
        });
    }

    pub fn free(c: *Code, address: usize) void {
        if (c.game().letGo(address)) |h| h.free();
    }

    pub fn disassemble(c: *Code, address: usize, count: u32, source: W.CodeSource) skry.Result(W.CodeError, skry.ConstSlice(W.Instruction)) {
        return .from(c.disassembled(address, count, source));
    }

    pub fn decode(c: *Code, bytes: []const u8, address: usize) W.CodeError.Error![]const W.Instruction {
        return c.decoded(bytes, address);
    }

    pub fn accesses(c: *Code, address: usize, cpu: *const W.Cpu) skry.Result(W.CodeError, skry.ConstSlice(W.MemoryAccess)) {
        return .from(c.accessed(address, cpu));
    }

    pub fn functionStart(c: *Code, address: usize) skry.Result(W.CodeError, usize) {
        const module = mem.Module.containing(address) catch return .from(c.fail(error.Failed, "0x{x} isn't in a module", .{address}));
        return .from(mem.functions.startOf(mem.Memory.local, module.base, address) catch |err| switch (err) {
            error.Unreadable => c.fail(error.Unreadable, "can't read the module of 0x{x}", .{address}),
            error.NoFunction => c.fail(error.Failed, "0x{x} isn't in a function", .{address}),
        });
    }

    pub fn references(c: *Code, address: usize, most: u32) Skry.Promise(skry.Result(W.CodeError, skry.ConstSlice(usize))) {
        return Scan(skry.Result(W.CodeError, skry.ConstSlice(usize))).start(c.game(), .{ .address = address, .most = most }, Finding.references);
    }

    pub fn signature(c: *Code, address: usize) Skry.Promise(skry.Result(W.CodeError, skry.Opt(W.Signature))) {
        return Scan(skry.Result(W.CodeError, skry.Opt(W.Signature))).start(c.game(), .{ .address = address }, Finding.signature);
    }

    pub fn findAccess(c: *Code, start: usize, search: W.AccessSearch) Skry.Promise(skry.Result(W.CodeError, skry.Opt(W.FoundAccess))) {
        return Scan(skry.Result(W.CodeError, skry.Opt(W.FoundAccess))).start(c.game(), .{ .address = start, .search = search }, Finding.access);
    }

    pub fn caller(c: *Code, taken: W.CallSignature) Error!W.Caller {
        var why: Problem = .init(Answers.fresh() catch return c.outOfMemory());
        return c.game().calls.?.caller(taken, &why) catch |err| c.fail(err, "{s}", .{why.message()});
    }

    fn game(c: *Code) *Game {
        return @ptrCast(@alignCast(c));
    }

    fn addressOf(c: *Code, at: ?*u8) Error!usize {
        return @intFromPtr(at orelse return c.fail(error.NotFound, "the code to change wasn't found", .{}));
    }

    fn fail(c: *Code, err: anytype, comptime fmt: []const u8, args: anytype) @TypeOf(err) {
        return rt.explain(c.game().runtime, err, fmt, args);
    }

    fn outOfMemory(c: *Code) error{Failed} {
        return c.fail(error.Failed, "out of memory", .{});
    }

    fn answers(c: *Code) Error!std.mem.Allocator {
        return Answers.fresh() catch c.outOfMemory();
    }

    fn assembled(c: *Code, source: []const u8, address: usize) Error![]const u8 {
        var a: Asm = .{ .source = source, .game = c.game(), .diagnostic = .init(gpa), .problem = .init(gpa) };
        defer a.deinit();
        const made = intel.assemble(gpa, source, .{ .address = address, .resolver = a.resolver() }, &a.diagnostic) catch |err| return c.explained(err, address, &a);
        var code = made;
        defer code.deinit(gpa);
        return (try c.answers()).dupe(u8, code.bytes) catch return c.outOfMemory();
    }

    /// One change of all of `places`, each checked before any is written.
    fn patched(c: *Code, places: []const W.PatchPlace) Error!W.Patch {
        if (places.len == 0) return c.fail(error.Failed, "there's nothing to patch", .{});
        const g = c.game();
        for (places) |p| {
            const address = try c.addressOf(p.at);
            const expect = p.options.expect.slice();
            if (expect.len == 0) continue;
            var a: Asm = .{ .names = p.options.names.slice(), .game = g, .diagnostic = .init(gpa), .problem = .init(gpa) };
            defer a.deinit();
            _ = hook.Patch.expected(address, expect, .{ .problem = &a.problem, .resolver = a.resolver() }) catch |err| return c.explained(err, address, &a);
        }
        var arena: std.heap.ArenaAllocator = .init(gpa);
        defer arena.deinit();
        const change = g.newChange() catch return c.outOfMemory();
        const also = g.a.alloc(hook.Patch.Replacement, places.len - 1) catch {
            g.a.destroy(change);
            return c.outOfMemory();
        };
        var first: hook.Patch.Replacement = undefined;
        for (places, 0..) |p, i| {
            const one = c.patchedOne(arena.allocator(), p) catch |err| {
                // Undone newest first
                var j = i;
                while (j > 1) {
                    j -= 1;
                    _ = also[j - 1].destroy();
                }
                if (i > 0) _ = first.destroy();
                g.a.free(also);
                g.a.destroy(change);
                return err;
            };
            if (i == 0) first = one else also[i - 1] = one;
        }
        return c.tracked(change, first, also);
    }

    /// Writes one of `patched`'s places.
    fn patchedOne(c: *Code, arena: std.mem.Allocator, p: W.PatchPlace) Error!hook.Patch.Replacement {
        const g = c.game();
        const address = @intFromPtr(p.at.?);
        const o = p.options;
        const code = p.code.get() orelse return c.fail(error.Failed, "unknown code kind for 0x{x}", .{address});
        var a: Asm = .{ .names = o.names.slice(), .game = g, .diagnostic = .init(gpa), .problem = .init(gpa) };
        defer a.deinit();
        const bytes = switch (code) {
            .assembly => |source| {
                a.source = source.slice();
                var options = a.replacing(o);
                options.reach = a.reach(arena, address) catch return c.outOfMemory();
                return hook.Patch.replace(address, a.builder(), options, g.by()) catch |err| return c.explained(err, address, &a);
            },
            .hex => |hex| try c.hexBytes(arena, hex.slice()),
            .bytes => |given| given.slice(),
        };
        if (o.size != 0 and o.size < bytes.len) return c.fail(error.TooLong, "{d} bytes is more than the size, {d}", .{ bytes.len, o.size });
        const padded = arena.alloc(u8, @max(o.size, bytes.len)) catch return c.outOfMemory();
        @memcpy(padded[0..bytes.len], bytes);
        @memset(padded[bytes.len..], 0x90);
        const one = hook.Patch.create(address, padded, .{ .expect = o.expect.slice(), .resolver = a.resolver() }, g.by()) catch |err| return c.explained(err, address, &a);
        return .{ .patch = one };
    }

    /// Hex like `EB 02` or `EB02` as bytes.
    fn hexBytes(c: *Code, arena: std.mem.Allocator, text: []const u8) Error![]const u8 {
        var out: std.ArrayList(u8) = .empty;
        var tokens = std.mem.tokenizeAny(u8, text, " \t\r\n");
        while (tokens.next()) |t| {
            if (t.len % 2 != 0) return c.fail(error.InvalidHex, "`{s}` isn't whole bytes", .{t});
            var i: usize = 0;
            while (i < t.len) : (i += 2) {
                const pair = t[i..][0..2];
                if (!std.ascii.isHex(pair[0]) or !std.ascii.isHex(pair[1])) return c.fail(error.InvalidHex, "`{s}` isn't a hex byte", .{pair});
                out.append(arena, std.fmt.parseInt(u8, pair, 16) catch unreachable) catch return c.outOfMemory();
            }
        }
        return out.items;
    }

    fn injected(c: *Code, address: usize, source: []const u8, names: []const W.AddressName) Error!W.Patch {
        const g = c.game();
        var a: Asm = .{ .source = source, .names = names, .game = g, .diagnostic = .init(gpa), .problem = .init(gpa) };
        defer a.deinit();
        var arena: std.heap.ArenaAllocator = .init(gpa);
        defer arena.deinit();
        const reach = a.reach(arena.allocator(), address) catch return c.outOfMemory();
        const change = g.newChange() catch return c.outOfMemory();
        const made = hook.Hook.createInject(address, a.builder(), .{ .reach = reach }, g.by()) catch |err| {
            g.a.destroy(change);
            return c.explained(err, address, &a);
        };
        return c.tracked(change, .{ .hook = made }, &.{});
    }

    fn tracked(c: *Code, change: *Game.Change, made: hook.Patch.Replacement, also: []hook.Patch.Replacement) Error!W.Patch {
        const g = c.game();
        change.* = .{ .game = g, .what = made, .also = also };
        g.track(change) catch return c.fail(error.Failed, "the plugin's unloading", .{});
        return .from(change);
    }

    fn placed(c: *Code, data: []const W.PlaceData, code: []const W.PlaceCode) Error!W.Placed {
        var arena: std.heap.ArenaAllocator = .init(gpa);
        defer arena.deinit();
        return c.placedIn(arena.allocator(), data, code) catch |err| switch (err) {
            error.OutOfMemory => c.outOfMemory(),
            else => |e| e,
        };
    }

    fn placedIn(c: *Code, a: std.mem.Allocator, data: []const W.PlaceData, code: []const W.PlaceCode) (Error || error{OutOfMemory})!W.Placed {
        const g = c.game();
        const spots = try a.alloc(mem.Placement, data.len);
        for (spots) |*s| s.* = .{ .tier = .anywhere };
        const wanted = try a.alloc(hook.Patch.Data, data.len);
        for (wanted, data) |*w, d| {
            if (d.size == 0) return c.fail(error.Failed, "can't place 0 bytes", .{});
            if (!std.math.isPowerOfTwo(d.alignment) or d.alignment > os.memory.page_size) return c.fail(error.Failed, "invalid alignment {d}", .{d.alignment});
            w.* = .{ .len = d.size, .alignment = d.alignment };
        }
        const asms = try a.alloc(Asm, code.len);
        const changed = try a.alloc(hook.Patch.Code, code.len);
        for (asms, changed, code) |*x, *to, from| {
            x.* = .{ .source = from.source.slice(), .names = from.options.names.slice(), .game = g, .data = data, .placed = spots, .diagnostic = .init(a), .problem = .init(a) };
            to.* = .{ .address = from.address, .build = x.builder(), .replace = if (from.before) null else x.replacing(from.options) };
        }
        // Everything that can run out first, so nothing's left half in
        const answer = try c.answers();
        const addresses = try answer.alloc(usize, data.len);
        const patches = try answer.alloc(W.Patch, code.len);
        const made = try a.alloc(hook.Patch.Replacement, code.len);
        const changes = try a.alloc(*Game.Change, code.len);
        var ready: usize = 0;
        errdefer for (changes[0..ready]) |x| g.a.destroy(x);
        for (changes) |*x| {
            x.* = try g.newChange();
            ready += 1;
        }
        try g.room(@intCast(data.len));

        var failure: hook.Patch.Failure = .{};
        hook.Patch.replaceAll(wanted, changed, .{}, g.by(), spots, made, &failure) catch |err| {
            g.unroom(@intCast(data.len));
            if (failure.index) |i| return c.explained(err, code[i].address, &asms[i]);
            if (err == error.OutOfReach) return c.fail(error.OutOfReach, "no room for {d} bytes together", .{failure.bytes});
            return c.fail(error.Failed, "can't place it: {t}", .{err});
        };
        // After its code is undone, the data stays until it unloads
        for (spots, addresses) |s, *at| {
            at.* = @intFromPtr(s.data.ptr);
            g.holdIn(.{ .data = s });
        }
        ready = 0;
        var closing: ?Error = null;
        for (changes, made, patches) |x, m, *p| {
            p.* = c.tracked(x, m, &.{}) catch |err| no: {
                closing = err;
                break :no .none;
            };
        }
        if (closing) |err| return err;
        return .{ .data = .from(addresses), .patches = .from(patches) };
    }

    fn allocated(c: *Code, size: u32, near: usize) Error!usize {
        if (size == 0) return c.fail(error.Failed, "can't allocate 0 bytes", .{});
        return c.held(Game.Held.make(c.game().by().who().plugin, size, near) catch |err| return c.fail(error.Failed, "can't allocate {d} bytes: {t}", .{ size, err }));
    }

    fn held(c: *Code, got: Game.Held) Error!usize {
        c.game().hold(got) catch {
            got.free();
            return c.outOfMemory();
        };
        return got.start();
    }

    fn disassembled(c: *Code, address: usize, count: u32, source: W.CodeSource) Error!skry.ConstSlice(W.Instruction) {
        const a = try c.answers();
        var out: std.ArrayList(W.Instruction) = .empty;
        var at = address;
        while (out.items.len < @max(count, 1)) {
            var buf: [intel.max_len]u8 = undefined;
            const there = buf[0..available(source, at, &buf)];
            if (there.len == 0 and at == address) return c.fail(error.Unreadable, "can't read 0x{x}", .{address});
            const insn = (instructionOf(a, there, at) catch return c.outOfMemory()) orelse break;
            out.append(a, insn) catch return c.outOfMemory();
            at += insn.bytes.len;
        }
        if (out.items.len == 0) return c.fail(error.InvalidInstruction, "no instruction at 0x{x}", .{address});
        return .from(out.items);
    }

    fn decoded(c: *Code, bytes: []const u8, address: usize) Error![]const W.Instruction {
        const a = try c.answers();
        var out: std.ArrayList(W.Instruction) = .empty;
        var at: usize = 0;
        while (at < bytes.len) {
            const insn = (instructionOf(a, bytes[at..], address +% at) catch return c.outOfMemory()) orelse
                return c.fail(error.InvalidInstruction, "no instruction at byte {d}", .{at});
            out.append(a, insn) catch return c.outOfMemory();
            at += insn.bytes.len;
        }
        return out.items;
    }

    fn accessed(c: *Code, address: usize, cpu: *const W.Cpu) Error!skry.ConstSlice(W.MemoryAccess) {
        var buf: [intel.max_len]u8 = undefined;
        const there = buf[0..available(.live, address, &buf)];
        if (there.len == 0) return c.fail(error.Unreadable, "can't read 0x{x}", .{address});
        var found: [asm_.insn.max_accesses]W.MemoryAccess = undefined;
        const got = asm_.insn.accessesOf(there, address, cpu, &found) catch return c.fail(error.InvalidInstruction, "no instruction at 0x{x}", .{address});
        return .from((try c.answers()).dupe(W.MemoryAccess, got) catch return c.outOfMemory());
    }

    fn explained(c: *Code, err: anyerror, address: usize, a: *const Asm) Error {
        return switch (err) {
            error.InvalidSyntax, error.UnknownMnemonic, error.UnknownName, error.DuplicateLabel, error.CannotEncode, error.ValueOutOfRange, error.LayoutDidNotSettle, error.Unsupported => c.fail(error.InvalidAsm, "line {d}: {s}", .{ a.diagnostic.line, a.diagnostic.message() }),
            error.TooLong => c.fail(error.TooLong, "too long for 0x{x}", .{address}),
            error.Empty => c.fail(error.Failed, "nothing to write", .{}),
            error.Unreadable, error.InvalidAddress => c.fail(error.Unreadable, "can't read 0x{x}", .{address}),
            error.UnexpectedBytes => {
                const m = &a.problem.mismatch;
                if (m.expected().len == 0) return c.fail(error.UnexpectedBytes, "the code at 0x{x} isn't what was expected", .{address});
                return c.fail(error.UnexpectedBytes, "instruction {d} at 0x{x} is '{s}', not '{s}'", .{ m.index, address, m.found(), m.expected() });
            },
            error.InvalidPattern => c.fail(error.InvalidPattern, "can't parse the expected bytes", .{}),
            error.InvalidExpect => c.fail(error.InvalidPattern, "expected asm, line {d}: {s}", .{ a.problem.diagnostic.line, a.problem.diagnostic.message() }),
            error.AlreadyHooked => c.fail(error.AlreadyPatched, "0x{x} is already hooked, patched or reserved{s}", .{ address, Game.holder(address) }),
            error.TargetModified => c.fail(error.Changed, "0x{x} changed while it was being checked", .{address}),
            error.SplitsInstruction => c.fail(error.SplitsInstruction, "the size ends inside an instruction at 0x{x}", .{address}),
            error.OutOfReach => c.fail(error.OutOfReach, "no room near 0x{x}", .{address}),
            error.DisassemblyFailed, error.UnsupportedInstruction, error.FunctionTooSmall => c.fail(error.InvalidInstruction, "can't move the code at 0x{x}: {t}", .{ address, err }),
            error.OutOfMemory => c.outOfMemory(),
            else => c.fail(error.Failed, "0x{x}: {t}", .{ address, err }),
        };
    }
};

/// The game's code before anything changed it, else as it is now, for `walk`.
const Earliest = struct {
    pub fn read(_: Earliest, at: usize, buf: []u8) []const u8 {
        // Halved at a section's end
        var len = buf.len;
        while (len >= 16) : (len /= 2) if (mem.originals.earliest(at, len)) |copy| {
            @memcpy(buf[0..len], copy);
            return buf[0..len];
        };
        return buf[0..available(.live, at, buf)];
    }
};

/// The first instruction in `bytes`, with its details in `a`. Null if it isn't valid.
fn instructionOf(a: std.mem.Allocator, bytes: []const u8, at: usize) error{OutOfMemory}!?W.Instruction {
    const d = intel.disasm.decode(bytes, at) orelse return null;
    const code = bytes[0..d.len];
    const layout = asm_.insn.layoutOf(code) catch return null;
    // One on x86, where x64's are RIP-relative
    const static = if (d.branch_target == null) asm_.insn.toStaticAddressOf(code, at) catch null else null;
    return .{
        .address = at,
        .bytes = .from(try a.dupe(u8, code)),
        .text = .from(try a.dupe(u8, d.text())),
        .flow = layout.flow,
        .branch = .from(d.branch_target),
        .reference = .from(d.ip_relative orelse static),
        .reads = d.reads_memory,
        .writes = d.writes_memory,
        .values = .from(try a.dupe(W.InstructionField, layout.values())),
    };
}

/// What a scan looks for.
const Finding = struct {
    address: usize,
    most: u32 = 0,
    search: W.AccessSearch = .{ .offset = 0 },

    fn access(f: Finding, _: std.mem.Allocator, _: mem.sig_maker.Cancel) anyerror!skry.Opt(W.FoundAccess) {
        return .from(try asm_.walk.findAccess(gpa, Earliest{}, f.address, f.search, .native));
    }

    fn references(f: Finding, a: std.mem.Allocator, cancel: mem.sig_maker.Cancel) anyerror!skry.ConstSlice(usize) {
        const m = try mem.Module.containing(f.address);
        var out: std.ArrayList(usize) = .empty;
        var sections = try m.sections();
        while (sections.next()) |s| {
            if (!s.executable or s.len == 0) continue;
            const code = mem.originals.earliest(s.start, s.len) orelse mem.Memory.local.direct(s.start, s.len) orelse return error.Unreadable;
            const left = f.most - @as(u32, @intCast(out.items.len));
            if (left == 0) break;
            try out.appendSlice(a, try mem.sig_maker.references(a, code, s.start, f.address, .{ .max_refs = left, .immediates = true, .cancel = cancel }));
        }
        return .from(out.items);
    }

    fn signature(f: Finding, a: std.mem.Allocator, cancel: mem.sig_maker.Cancel) anyerror!skry.Opt(W.Signature) {
        const made = try mem.sig_maker.forAddress(a, f.address, .{ .cancel = cancel }) orelse return .from(null);
        return .from(W.Signature{
            .location = .from(try std.fmt.allocPrint(a, "{f}", .{made.sig})),
            .pattern = .from(made.sig.pattern),
            .at = made.found.at,
        });
    }
};

/// A module scan in a task. Stops if its waiter does.
fn Scan(comptime R: type) type {
    return struct {
        game: *Game,
        resolver: rt.Resolver,
        finding: Finding,
        find: *const fn (Finding, std.mem.Allocator, mem.sig_maker.Cancel) anyerror!@FieldType(R, "value"),

        const P = Skry.Promise(R);

        fn start(g: *Game, finding: Finding, find: @FieldType(@This(), "find")) P {
            const pair = rt.make(g.runtime, P) catch return .none;
            pair.resolver.carry_on(g.tasks.queue());
            if (!g.tasks.serve(@This(){ .game = g, .resolver = pair.resolver, .finding = finding, .find = find }, run)) pair.resolver.fail(.gone);
            return pair.promise;
        }

        fn run(s: @This()) void {
            s.game.tasks.fibers.runBlocking(&s, look);
        }

        fn look(s: *const @This()) void {
            defer @import("../Tasks.zig").letGo();
            const r = s.game.runtime;
            const found = s.find(s.finding, rt.holding(&s.resolver), .{ .ctx = s, .cancelled = cancelled }) catch |err| return switch (err) {
                error.Canceled => s.resolver.fail(.cancelled),
                error.OutOfMemory => s.settle(rt.explain(r, error.Failed, "out of memory", .{})),
                error.Unreadable => s.settle(rt.explain(r, error.Unreadable, "can't read the module of 0x{x}", .{s.finding.address})),
                error.ModuleNotFound, error.NoModule => s.settle(rt.explain(r, error.Failed, "0x{x} isn't in a module", .{s.finding.address})),
                else => s.settle(rt.explain(r, error.Failed, "0x{x}: {t}", .{ s.finding.address, err })),
            };
            s.settle(found);
        }

        fn settle(s: *const @This(), x: anytype) void {
            rt.resolve(s.resolver, R.from(x));
        }

        fn cancelled(ctx: *const anyopaque) bool {
            const s: *const @This() = @ptrCast(@alignCast(ctx));
            return s.resolver.cancelled() or s.game.tasks.closing.load(.acquire);
        }
    };
}

const tests = struct {
    const testing = std.testing;

    /// `mov eax, 1` and `ret`, with room after.
    const Page = struct {
        bytes: os.memory.PageSlice,

        fn init() !Page {
            const bytes = try os.memory.allocAny(64);
            @memset(bytes, 0xCC);
            bytes[0..6].* = .{ 0xB8, 0x01, 0x00, 0x00, 0x00, 0xC3 };
            return .{ .bytes = bytes };
        }

        fn at(p: Page) usize {
            return @intFromPtr(p.bytes.ptr);
        }

        fn code(p: Page) *u8 {
            return @ptrCast(p.bytes.ptr);
        }

        fn run(p: Page) u32 {
            return @as(*const fn () callconv(.c) u32, @ptrCast(p.bytes.ptr))();
        }
    };

    test "patches go in, run what they replaced, say what's wrong, and are put back" {
        var h: Game.Harness = undefined;
        try h.init();
        defer h.deinit();
        const c = h.game.code();
        const p: Page = try .init();
        defer os.memory.free(p.bytes);

        const bytes = try h.get(c.patch(@ptrFromInt(p.at() + 1), .of(.{ .hex = .from("07") }), .{ .expect = .from("01 00") }));
        try testing.expectEqual(7, p.run());
        try testing.expectError(error.AlreadyPatched, c.patchAsm(p.code(), "mov eax, 2", .{}));
        var buf: [128]u8 = undefined;
        try testing.expectEqualStrings(try std.fmt.bufPrint(&buf, "0x{x} is already hooked, patched or reserved, by example.game", .{p.at()}), rt.explanation(h.runtime, error.AlreadyPatched));
        try testing.expectEqual(null, bytes.original());
        bytes.drop();
        try testing.expectEqual(1, p.run());

        const twice = try h.get(c.patchAsm(p.code(), "call original\nadd eax, eax\nret", .{}));
        try testing.expectEqual(2, p.run());
        const original: *const fn () callconv(.c) i32 = @ptrFromInt(twice.original().?);
        try testing.expectEqual(1, original());
        twice.drop();
        const over = try h.get(c.patchAsm(p.code(), "jmp original", .{ .expect = .from("mov eax, 1") }));
        try testing.expectEqual(1, p.run());
        over.drop();
        const named = try h.get(c.patchAsm(p.code(), "mov eax, [it]", .{ .names = .from(&[_]W.AddressName{.{ .name = .from("it"), .address = p.at() + 32 }}) }));
        @as(*align(1) u32, @ptrFromInt(p.at() + 32)).* = 9;
        try testing.expectEqual(9, p.run());
        named.drop();
        var ran: u32 = 0;
        const before = try h.get(c.inject(p.code(), if (@sizeOf(usize) == 8) "mov rcx, ran\ninc dword ptr [rcx]" else "inc dword ptr [ran]", &[_]W.AddressName{.{ .name = .from("ran"), .address = @intFromPtr(&ran) }}));
        try testing.expectEqual(1, p.run());
        try testing.expectEqual(1, ran);
        before.drop();

        try testing.expectError(error.InvalidAsm, c.patchAsm(p.code(), "nop\nbogus", .{}));
        try testing.expect(std.mem.startsWith(u8, rt.explanation(h.runtime, error.InvalidAsm), "line 2: "));
        try testing.expectError(error.UnexpectedBytes, c.patchAsm(p.code(), "nop", .{ .expect = .from("mov eax, 2") }));
        try testing.expectError(error.UnexpectedBytes, c.patchBytes(p.code(), &[_]u8{1}, .{ .expect = .from("90") }));
        try testing.expectError(error.NotFound, c.patchBytes(null, &[_]u8{1}, .{}));
        try testing.expectError(error.InvalidHex, c.patch(p.code(), .of(.{ .hex = .from("0") }), .{}));
        try testing.expectError(error.TooLong, c.patch(p.code(), .of(.{ .hex = .from("90 90") }), .{ .size = 1 }));
        try testing.expectEqual(1, p.run());
    }

    test "places are patched as one, or none of them are" {
        var h: Game.Harness = undefined;
        try h.init();
        defer h.deinit();
        const c = h.game.code();
        const p: Page = try .init();
        defer os.memory.free(p.bytes);

        // `mov eax, 1` gives 0x203, and the asm adds one
        const all = try h.get(c.patchAll(&[_]W.PatchPlace{
            .{ .at = @ptrFromInt(p.at() + 1), .code = .of(.{ .bytes = .from(&[_]u8{3}) }), .options = .{ .expect = .from("01") } },
            .{ .at = @ptrFromInt(p.at() + 2), .code = .of(.{ .hex = .from("02") }) },
            .{ .at = @ptrFromInt(p.at() + 5), .code = .of(.{ .assembly = .from("inc eax\nret") }), .options = .{ .size = 3 } },
        }));
        try testing.expectEqual(0x204, p.run());
        all.drop();
        try testing.expectEqual(1, p.run());
        // One that doesn't match, or is already patched, and the rest aren't written
        try testing.expectError(error.UnexpectedBytes, c.patchAll(&[_]W.PatchPlace{
            .{ .at = @ptrFromInt(p.at() + 1), .code = .of(.{ .hex = .from("03") }) },
            .{ .at = @ptrFromInt(p.at() + 2), .code = .of(.{ .hex = .from("02") }), .options = .{ .expect = .from("90") } },
        }));
        try testing.expectEqual(1, p.run());
        try testing.expectError(error.AlreadyPatched, c.patchAll(&[_]W.PatchPlace{
            .{ .at = @ptrFromInt(p.at() + 1), .code = .of(.{ .hex = .from("03") }) },
            .{ .at = @ptrFromInt(p.at() + 1), .code = .of(.{ .hex = .from("02") }) },
        }));
        try testing.expectEqual(1, p.run());
        try testing.expectError(error.NotFound, c.patchAll(&[_]W.PatchPlace{.{ .at = null, .code = .of(.{ .hex = .from("03") }) }}));
    }

    test "asm that moves out still reaches the memory it names" {
        if (@sizeOf(usize) != 8) return error.SkipZigTest;
        var h: Game.Harness = undefined;
        try h.init();
        defer h.deinit();
        const c = h.game.code();
        const p: Page = try .init();
        defer os.memory.free(p.bytes);
        // Almost at the limit from `p`, so most places near `p` are too far from it
        const range = asm_.near_range;
        const width = 0x1000_0000;
        for ([_]usize{ p.at() +| (range - 2 * width), p.at() -| (range - width) }) |lowest| {
            const far = (try os.memory.allocNearSpan(lowest +| width -| range, lowest +| range, 4)) orelse continue;
            defer os.memory.free(far);
            const ran: *u32 = @ptrCast(far.ptr);
            ran.* = 0;
            const names: skry.ConstSlice(W.AddressName) = .from(&[_]W.AddressName{.{ .name = .from("ran"), .address = @intFromPtr(ran) }});
            const in = try h.get(c.inject(p.code(), "inc dword ptr [ran]", names.slice()));
            try testing.expectEqual(1, p.run());
            try testing.expectEqual(1, ran.*);
            in.drop();
            const over = try h.get(c.patchAsm(p.code(), "inc dword ptr [ran]\nmov eax, dword ptr [ran]", .{ .names = names }));
            try testing.expectEqual(2, p.run());
            over.drop();
        }
    }

    test "memory and placed code are the plugin's till they're freed or it unloads" {
        var h: Game.Harness = undefined;
        try h.init();
        const c = h.game.code();
        const p: Page = try .init();
        defer os.memory.free(p.bytes);

        const tracked = try h.get(c.alloc(64, 0));
        const freed = try h.get(c.alloc(64, p.at()));
        @as(*u8, @ptrFromInt(tracked + 63)).* = 1;
        @as(*u32, @ptrFromInt(tracked)).* = 0x12345678;
        @as(*u32, @ptrFromInt(freed)).* = 0x12345678;
        c.free(freed);
        // Something else may be there by now
        try testing.expect(mem.probe.load(u32, freed) != 0x12345678);

        const names = [_]W.PlaceName{.{ .name = .from("v"), .offset = 4 }};
        const data = [_]W.PlaceData{.{ .size = 8, .names = .from(&names) }};
        const placed = try h.get(c.place(&data, &[_]W.PlaceCode{.{ .address = p.at(), .source = .from("mov eax, dword ptr [v]") }}));
        const at = placed.data.slice()[0];
        @as(*u32, @ptrFromInt(at + 4)).* = 8;
        try testing.expectEqual(8, p.run());
        // None go in if one can't
        const other: Page = try .init();
        defer os.memory.free(other.bytes);
        try testing.expectError(error.InvalidAsm, c.place(&data, &[_]W.PlaceCode{
            .{ .address = other.at(), .source = .from("mov eax, dword ptr [v]") },
            .{ .address = other.at() + 5, .source = .from("bogus") },
        }));
        try testing.expectEqual(1, other.run());
        h.deinit();
        try testing.expectEqual(1, p.run());
        try testing.expect(mem.probe.load(u32, tracked) != 0x12345678);
        try testing.expect(!mem.Placement.holds(at));
    }

    test "memory for code goes far with none near" {
        if (@sizeOf(usize) != 8) return error.SkipZigTest;
        var h: Game.Harness = undefined;
        try h.init();
        defer h.deinit();
        defer mem.Placement.tiers = .full;
        const c = h.game.code();
        const from = @intFromPtr(&Game.Harness.init);
        mem.Placement.tiers = .initMany(&.{ .far, .cave });
        // More than any cave has
        const at = try h.get(c.alloc(4096, from));
        const beside = try h.get(c.alloc(4096, from));
        try testing.expect(@max(at, beside) - @min(at, beside) < asm_.near_range);
    }

    test "instructions say what they are" {
        var h: Game.Harness = undefined;
        try h.init();
        defer h.deinit();
        const c = h.game.code();
        // call +0x10, then mov eax, 1
        const code = [_]u8{ 0xE8, 0x10, 0x00, 0x00, 0x00, 0xB8, 0x01, 0x00, 0x00, 0x00 };
        const got = (try c.decode(&code, 0x1000));
        try testing.expectEqual(2, got.len);
        try testing.expectEqual(.call, got[0].flow);
        try testing.expectEqual(0x1015, got[0].branch.get().?);
        try testing.expectEqual(null, got[0].reference.get());
        try testing.expectEqualSlices(W.InstructionField, &.{.{ .offset = 1, .size = 4 }}, got[0].values.slice());
        try testing.expectEqual(0x1005, got[1].address);
        try testing.expectEqual(.next, got[1].flow);
        try testing.expectEqualStrings("mov eax, 0x1", got[1].text.slice());
        try testing.expectError(error.InvalidInstruction, c.decode(&[_]u8{0x0F}, 0));

        const p: Page = try .init();
        defer os.memory.free(p.bytes);
        const two = (try c.disassemble(p.at(), 2, .live));
        try testing.expectEqual(2, two.len);
        try testing.expectEqual(.ret, two[1].flow);
        try testing.expectError(error.Unreadable, c.disassemble(0x10, 1, .live));

        // What it assembles is good to hand it
        const bytes = try h.get(c.assemble("call kernel32.dll!Sleep", os.module.findBase("kernel32.dll").?));
        try testing.expectEqual(.call, (try c.decode(bytes, p.at()))[0].flow);
        var cpu = std.mem.zeroes(W.Cpu);
        if (@sizeOf(usize) == 8) cpu.rax = 0x1000 else cpu.eax = 0x1000;
        // mov dword ptr [eax + 8], 1
        const store = [_]u8{ 0xC7, 0x40, 0x08, 0x01, 0x00, 0x00, 0x00 };
        @memcpy(p.bytes[0..store.len], &store);
        const accesses = (try c.accesses(p.at(), &cpu));
        try testing.expectEqualSlices(W.MemoryAccess, &.{.{ .address = 0x1008, .size = 4, .reads = false, .writes = true }}, accesses);
    }

    noinline fn lone(x: u32) callconv(.c) u32 {
        return @as(*const volatile u32, &x).* *% 0x1234567;
    }

    test "code's found again by its signature and what points at it" {
        var h: Game.Harness = undefined;
        try h.init();
        defer h.deinit();
        const c = h.game.code();
        std.mem.doNotOptimizeAway(lone(1));
        const at = @intFromPtr(&lone);
        // On x86 it's only a guess
        if (@sizeOf(usize) == 8) try testing.expectEqual(at, try c.functionStart(at + 4));
        const found = (try h.get(rt.await(testing.io, c.signature(at)))).?;
        const sig = try mem.Location.eval(found.location.slice(), .{ .symbols = .local }, null);
        try testing.expectEqual(at, sig);
        _ = try rt.await(testing.io, c.references(at, 10));
        try testing.expectError(error.Failed, rt.await(testing.io, c.signature(0x10)));
        // Given up on as it unloads
        h.tasks.cancel();
        try testing.expectError(error.gone, rt.await(testing.io, c.signature(at)));
    }
};

test {
    _ = tests;
}
