//! Hooks CoreCLR methods through the stubs `clr/Doors.cs` makes. .NET recompiles methods that run often, so each hooked one is watched and its new code patched too.

const std = @import("std");
const builtin = @import("builtin");
const os = @import("lib_os");
const wraith = @import("wraith");
const H = @import("wraith_managed_clr").Wraith.Managed.Clr;
const W = wraith.Wraith;

const Doors = @This();

gpa: std.mem.Allocator,
memory: W.Memory,
code: W.Code,
reflector: H.Reflector,

/// For the rest.
lock: os.sync.Mutex = .{},
all: std.array_hash_map.Auto(usize, *Door) = .empty,

const Door = struct {
    made: H.Door,

    /// What leads to its compiled code, whichever that is.
    stub: usize,
    bodies: std.ArrayList(Body) = .empty,
};

/// One compiling of it.
const Body = struct {
    at: usize,

    /// Null if it couldn't be changed.
    change: ?Change,

    const Change = struct {
        patch: W.Patch,

        /// Where its calls go instead, or 0 to continue as normal.
        go: *os.atomic.Value(usize),
    };
};

/// Goes where `go` says, else on.
const source = if (builtin.cpu.arch == .x86)
    \\cmp dword ptr [go], 0
    \\je through
    \\jmp dword ptr [go]
    \\through: jmp original
else
    \\cmp qword ptr [go], 0
    \\je through
    \\jmp qword ptr [go]
    \\through: jmp original
;

/// Every method's calls go straight on from here.
pub fn deinit(d: *Doors) void {
    for (d.all.values()) |x| {
        for (x.bodies.items) |b| if (b.change) |c| c.go.store(0, .release);
        // Any calls still inside run the original method
        if (x.bodies.items.len > 0) @atomicStore(usize, x.made.original, x.bodies.getLast().at, .release);
        for (x.bodies.items) |b| if (b.change) |c| c.patch.drop();
        x.bodies.deinit(d.gpa);
        d.gpa.destroy(x);
    }
    d.all.deinit(d.gpa);
}

/// The C function that `method`'s calls go through, made on first use. Null with `why`, which lasts until this thread's next helper call.
pub fn entry(d: *Doors, method: usize, why: *[]const u8) ?usize {
    d.lock.lock();
    defer d.lock.unlock();
    if (d.all.get(method)) |x| return x.made.entry;
    var said: wraith.skry.String = .empty;
    const made = d.reflector.door(method, &said).get() orelse {
        why.* = said.slice();
        return null;
    };
    const stub = d.reflector.code(method);
    why.* = "it has no code";
    if (stub == 0) return null;
    why.* = "out of memory";
    const x = d.gpa.create(Door) catch return null;
    x.* = .{ .made = made, .stub = stub };
    d.all.put(d.gpa, method, x) catch {
        d.gpa.destroy(x);
        return null;
    };
    d.change(x, d.follow(stub)) catch |err| {
        _ = d.all.swapRemove(method);
        x.bodies.deinit(d.gpa);
        d.gpa.destroy(x);
        why.* = switch (err) {
            error.TooLong, error.InvalidInstruction => "its code can't be moved",
            error.AlreadyPatched => "its code has been changed already",
            else => @errorName(err),
        };
        return null;
    };
    return made.entry;
}

/// Updates methods that were compiled again. True while there are any to watch.
pub fn watch(d: *Doors) bool {
    d.lock.lock();
    defer d.lock.unlock();
    for (d.all.values()) |x| {
        const at = d.follow(x.stub);
        for (x.bodies.items) |b| {
            if (b.at == at) break;
        } else d.change(x, at) catch |err| {
            std.log.warn("a hooked C# method was recompiled at 0x{x}, so its hooks are lost: {t}", .{ at, err });
            x.bodies.append(d.gpa, .{ .at = at, .change = null }) catch {};
        };
    }
    return d.all.count() > 0;
}

/// Sends calls of the code at `at` to `x`.
fn change(d: *Doors, x: *Door, at: usize) (W.CodeError.Error || error{OutOfMemory})!void {
    const word = @sizeOf(usize);
    try x.bodies.ensureUnusedCapacity(d.gpa, 1);
    const names = [_]W.PlaceName{.{ .name = .from("go"), .offset = 0 }};
    const placed = try d.code.place(
        .from(&[_]W.PlaceData{.{ .size = word, .alignment = word, .names = .from(&names) }}),
        .from(&[_]W.PlaceCode{.{ .address = at, .source = .from(source), .before = false, .options = .{ .size = 0, .expect = .empty, .names = .empty } }}),
    ).get();
    const go: *os.atomic.Value(usize) = @ptrFromInt(placed.data.slice()[0]);
    const patch = placed.patches.slice()[0];
    errdefer patch.drop();
    // It's too long to go in place, so it has one
    const original = patch.original().get() orelse return error.Failed;
    x.bodies.appendAssumeCapacity(.{ .at = at, .change = .{ .patch = patch, .go = go } });
    @atomicStore(usize, x.made.original, original, .release);
    go.store(x.made.bridge, .release);
}

/// Where the stub at `at` ends up.
pub fn follow(d: *Doors, at: usize) usize {
    var here = at;
    for (0..8) |_| {
        var bytes: [14]u8 = undefined;
        d.memory.read(here, .from(&bytes)).check() catch return here;
        // One that counts calls: `mov rax, [left]`, `dec word ptr [rax]`, `je`, then on
        const mov: usize = if (std.mem.startsWith(u8, &bytes, &.{ 0x48, 0x8b, 0x05 })) 7 else if (bytes[0] == 0xa1) 5 else 0;
        if (mov != 0 and std.mem.startsWith(u8, bytes[mov..], &.{ 0x66, 0xff, 0x08, 0x74 })) {
            here += mov + 5;
            continue;
        }
        if (!std.mem.startsWith(u8, &bytes, &.{ 0xff, 0x25 })) return here;
        const rel = std.mem.bytesToValue(u32, bytes[2..6]);
        const cell: usize = if (builtin.cpu.arch == .x86) rel else here +% 6 +% @as(usize, @bitCast(@as(isize, @as(i32, @bitCast(rel)))));
        here = d.memory.readPointer(cell).get() catch return here;
    }
    return here;
}
