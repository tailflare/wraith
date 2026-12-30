//! Images shown in place of every texture with one `TextureId`, as each is filled.

const std = @import("std");
const os = @import("lib_os");
const presents = @import("host_gpu").presents;
const gpu = @import("lib_gpu");
const host_gpu = @import("host_gpu");
const usage = @import("lib_usage");
const wraith = @import("wraith");
const rt = @import("skry_rt_zig");
const Graphics = @import("Graphics.zig");
const Images = @import("Images.zig");
const Reads = @import("Reads.zig");
const Fibers = @import("host_fibers").Fibers;
const Things = @import("../Things.zig");
const W = wraith.Wraith;
const Skry = wraith.Skry;

const Matches = @This();
const Textures = host_gpu.Textures;
const Replaced = host_gpu.Replaced;

const log = std.log.scoped(.graphics);
const gpa = usage.heap.named("images");

/// How long a frame reads textures for, though it always reads one.
const reading_ns = 4 * std.time.ns_per_ms;

/// For `wants`. Never held while an API's called.
lock: os.sync.Mutex = .{},

wants: std.ArrayList(*Want) = .empty,

/// `Textures.identified` as `wants` were last gone through.
looked: u32 = 0,

// Reused, render thread only
unread: std.ArrayList(Textures.Version) = .empty,
found: std.ArrayList(Textures.Version) = .empty,

/// Those on their way.
started: std.ArrayList(One) = .empty,

/// Those that are there, for `telling` while `is_telling`.
told: std.ArrayList(One) = .empty,
is_telling: os.atomic.Value(bool) = .init(false),
telling: Fibers.Group = .{},

pub fn deinit(m: *Matches) void {
    std.debug.assert(m.wants.items.len == 0);
    m.wants.deinit(gpa);
    m.unread.deinit(gpa);
    m.found.deinit(gpa);
    m.started.deinit(gpa);
    m.told.deinit(gpa);
}

/// Before the game's device goes.
pub fn letGo(m: *Matches, fibers: *Fibers) void {
    m.telling.wait(fibers);
    for (m.started.items) |x| x.reading.drop();
    m.started.clearRetainingCapacity();
}

/// Each frame, on the render thread.
pub fn step(m: *Matches, g: *Graphics, f: *const presents.Frame) void {
    if (!Textures.matching.load(.monotonic)) return;
    const seen = g.textures() orelse return;
    m.unread.clearRetainingCapacity();
    {
        m.lock.lock();
        defer m.lock.unlock();
        seen.listUnread(gpa, &m.unread, Wanted{ .wants = m.wants.items, .api = f.device.tag }, Wanted.has) catch {};
    }
    m.readNew(g, seen, os.time.nanos());
    m.lock.lock();
    defer m.lock.unlock();
    const identified = seen.identified.load(.acquire);
    for (m.wants.items) |w| {
        w.tidy(seen);
        if (w.is_new or identified != m.looked) w.look(seen, &m.found);
    }
    m.looked = identified;
}

/// How many are read at once at most.
const most_started = 64;

/// Has those that are done told, and starts some of `unread`.
fn readNew(m: *Matches, g: *Graphics, seen: *Textures, began: u64) void {
    if (!m.is_telling.load(.acquire)) {
        m.told.clearRetainingCapacity();
        m.told.ensureTotalCapacity(gpa, m.started.items.len) catch return;
        var i: usize = 0;
        while (i < m.started.items.len) {
            if (m.started.items[i].reading.isDone()) m.told.appendAssumeCapacity(m.started.swapRemove(i)) else i += 1;
        }
        if (m.told.items.len != 0) {
            m.is_telling.store(true, .monotonic);
            m.telling.start(g.fibers, Telling{ .m = m, .g = g }, Telling.run) catch Telling.run(.{ .m = m, .g = g });
        }
    }
    for (m.unread.items) |at| {
        if (m.started.items.len == most_started or os.time.nanos() - began > reading_ns) return;
        if (isAmong(m.started.items, at) or isAmong(m.told.items, at)) continue;
        m.started.ensureUnusedCapacity(gpa, 1) catch return;
        var why: Reads.Unsupported = .not_2d;
        m.started.appendAssumeCapacity(start(g, at.handle, &why) catch |err| {
            seen.identify(at, null);
            switch (err) {
                error.Unsupported => log.debug("can't tell which texture 0x{x} is, as {f}", .{ at.handle, why }),
                else => log.debug("can't tell which texture 0x{x} is: {t}", .{ at.handle, err }),
            }
            continue;
        });
    }
}

fn isAmong(all: []const One, at: Textures.Version) bool {
    return for (all) |x| {
        if (x.at.number == at.number and x.at.writes == at.writes) break true;
    } else false;
}

/// Tells which `told` are, off the render thread.
const Telling = struct {
    m: *Matches,
    g: *Graphics,

    fn run(t: Telling) void {
        for (t.m.told.items) |one| _ = one.finish(t.g) catch |err| log.debug("can't tell which texture 0x{x} is: {t}", .{ one.at.handle, err });
        t.m.is_telling.store(false, .release);
    }
};

/// One that's being read to tell which it is.
pub const One = struct {
    seen: *Textures,
    at: Textures.Version,
    reading: Reads.Reading,

    /// Waits for it off the render thread, and drops it.
    pub fn finish(x: One, g: *Graphics) Reads.Error!W.TextureId {
        const given = Reads.finish(g, x.reading, gpa) catch |err| {
            x.seen.identify(x.at, null);
            return err;
        };
        defer gpa.free(given.pixels);
        const id = idFrom(given);
        x.seen.identify(x.at, id);
        return id;
    }
};

/// Starts telling which texture `handle` is, in a draw phase.
pub fn start(g: *Graphics, handle: u64, why: *Reads.Unsupported) (Reads.Error || error{Freed})!One {
    const seen = g.textures() orelse return error.NoFrames;
    _, const at = seen.describe(handle) orelse return error.Freed;
    return .{ .seen = seen, .at = at, .reading = try Reads.start(g, handle, .{ .is_one = true }, null, why) };
}

fn idFrom(x: gpu.Read) W.TextureId {
    return .{ .hash = std.hash.XxHash3.hash(0, x.pixels), .size = .{ .width = x.width, .height = x.height }, .format = gpu.withSrgb(x.format, false) };
}

/// Which textures could be one of `wants`, so are worth reading.
const Wanted = struct {
    wants: []const *Want,
    api: W.GraphicsApi,

    fn has(x: Wanted, t: *const W.SeenTexture) bool {
        for (x.wants) |w| if (std.meta.eql(w.id.size, t.size) and x.canBe(w.id.format, t.formatNumber)) return true;
        return false;
    }

    /// Whether one in the API's own `number` could be read as `format`.
    fn canBe(x: Wanted, format: gpu.Format, number: u32) bool {
        const its = gpu.withSrgb(formatOf(x.api, number) orelse return x.api == .opengl, false);
        // D3D9 draws what only the graphics card has to read it
        return its == format or (x.api == .d3d9 and format == .b8g8r8a8_unorm and gpu.isCompressed(its));
    }
};

/// What one in the API's own `number` is read as. Null if it can't be, or that takes asking.
fn formatOf(api: W.GraphicsApi, number: u32) ?gpu.Format {
    return switch (api) {
        .d3d8, .d3d9 => (gpu.d3d9.format.Form.of(@fromBackingInt(@bitCast(number))) orelse return null).format,
        .d3d10, .d3d11, .d3d12 => gpu.fromDxgi(@fromBackingInt(@bitCast(number))),
        .opengl => gpu.opengl.format.compressedOf(number),
        .vulkan => .fromVulkan(number),
        else => null,
    };
}

pub const Want = struct {
    thing: Things.Thing,
    matches: *Matches,
    seen: *Textures,
    id: W.TextureId,
    source: *Replaced.Source,

    // Under `lock`
    shown: std.ArrayList(Shown) = .empty,
    is_new: bool = true,

    const Shown = struct { at: Textures.Version, one: *Replaced.One };

    /// Takes its own reference to `source`.
    pub fn create(things: *Things, seen: *Textures, id: W.TextureId, source: *Replaced.Source) error{ OutOfMemory, Closing }!Skry.Owned {
        const m = &things.display.graphics.matches;
        const w = try gpa.create(Want);
        errdefer gpa.destroy(w);
        w.* = .{ .thing = .{ .things = things, .end = end, .destroy = destroy }, .matches = m, .seen = seen, .id = id, .source = source };
        w.id.format = gpu.withSrgb(id.format, false);
        m.lock.lock();
        defer m.lock.unlock();
        try m.wants.ensureUnusedCapacity(gpa, 1);
        try things.add(&w.thing);
        _ = source.refs.fetchAdd(1, .monotonic);
        m.wants.appendAssumeCapacity(w);
        Textures.matching.store(true, .monotonic);
        return .from(w);
    }

    /// Lets go of those that are freed or have been written since.
    fn tidy(w: *Want, seen: *Textures) void {
        var i: usize = 0;
        while (i < w.shown.items.len) {
            if (seen.hasId(w.shown.items[i].at, w.id)) i += 1 else seen.replaced.remove(w.shown.swapRemove(i).one);
        }
    }

    /// Shows it in place of those found since.
    fn look(w: *Want, seen: *Textures, found: *std.ArrayList(Textures.Version)) void {
        found.clearRetainingCapacity();
        // Else again next frame
        w.is_new = true;
        seen.listWith(gpa, found, w.id) catch return;
        for (found.items) |at| {
            if (w.has(at)) continue;
            w.shown.ensureUnusedCapacity(gpa, 1) catch return;
            const one = seen.replaced.add(at.handle, w.source) catch return;
            // It can have been freed meanwhile
            if (seen.hasId(at, w.id)) w.shown.appendAssumeCapacity(.{ .at = at, .one = one }) else seen.replaced.remove(one);
        }
        w.is_new = false;
    }

    fn has(w: *const Want, at: Textures.Version) bool {
        for (w.shown.items) |x| if (x.at.number == at.number) return true;
        return false;
    }

    fn end(t: *Things.Thing) void {
        const w = t.as(Want);
        const m = w.matches;
        m.lock.lock();
        defer m.lock.unlock();
        _ = m.wants.orderedRemove(std.mem.findScalar(*Want, m.wants.items, w).?);
        Textures.matching.store(m.wants.items.len != 0, .monotonic);
        for (w.shown.items) |x| w.seen.replaced.remove(x.one);
        w.shown.clearAndFree(gpa);
    }

    fn destroy(t: *Things.Thing) void {
        const w = t.as(Want);
        w.source.release();
        gpa.destroy(w);
    }

    // `Skry.Owned`

    pub fn drop(w: *Want) void {
        w.thing.drop();
    }
};

const tests = struct {
    test formatOf {
        const testing = std.testing;
        try testing.expectEqual(.bc3_unorm, formatOf(.d3d9, 0x35545844));
        try testing.expectEqual(.bc1_rgba_unorm, formatOf(.d3d11, 70));
        try testing.expectEqual(.r8g8b8a8_unorm, formatOf(.vulkan, 37));
        try testing.expectEqual(.bc7_unorm, formatOf(.opengl, 0x8E8C));
        try testing.expectEqual(null, formatOf(.opengl, 0x84EE));
    }
};

test {
    _ = tests;
}
