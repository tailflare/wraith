//! Tells when one of the game's Direct3D objects is freed, by private data on it that's released with it.

const std = @import("std");
const os = @import("lib_os");

const com = os.com;
const sys = os.sys;
const HRESULT = sys.Win32.Foundation.HRESULT;
const IUnknown = sys.Win32.System.Com.IUnknown;
const Memory = sys.Win32.System.Memory;
const Guid = @TypeOf(IUnknown.IID);

const log = std.log.scoped(.render);

/// In milliseconds.
const patience = 2000;

const key: Guid = .{ .data1 = 0x2f9d4e18, .data2 = 0x7b63, .data3 = 0x4ac1, .data4 = .{ 0x8e, 0x57, 0x0d, 0xb2, 0x94, 0x6f, 0x31, 0xca } };

/// How many threads are in a tag's `Release`.
var telling: os.atomic.Value(u32) = .init(0);

/// Part of what's known of an object. Its `gone` is told as the object's freed, or by `takeOff`.
pub const Notice = struct {
    /// One is its maker's, till `drop`, and one the tag's.
    references: os.atomic.Value(u32) = .init(1),

    /// What it's on.
    handle: usize,

    /// Told once nothing has it, and frees it.
    gone: *const fn (n: *Notice) void,

    tag: os.atomic.Value(?*Tag) = .init(null),

    is_off: os.atomic.Value(bool) = .init(false),

    pub fn drop(n: *Notice) void {
        if (n.references.fetchSub(1, .acq_rel) == 1) n.gone(n);
    }

    /// False if it can't be. `object` has to stay alive meanwhile.
    pub fn put(n: *Notice, object: anytype) bool {
        const t = Tag.create(n) orelse return false;
        _ = n.references.fetchAdd(1, .monotonic);
        var guid = key;
        // D3D9's flag for data that has references
        const hr = if (comptime isOld(@TypeOf(object))) object.SetPrivateData(&guid, &t.base, @sizeOf(*IUnknown), 1) else object.SetPrivateDataInterface(&guid, &t.base);
        // The object has its own by now
        _ = t.Release();
        if (!com.ok(hr)) return false;
        n.tag.store(t, .seq_cst);
        // Taken off meanwhile
        if (n.is_off.load(.seq_cst)) n.letGo();
        return true;
    }

    /// Without touching the object, which can be half freed on another thread. Call under the lock `gone` takes.
    pub fn takeOff(n: *Notice) void {
        n.is_off.store(true, .seq_cst);
        n.letGo();
    }

    fn letGo(n: *Notice) void {
        const t = n.tag.swap(null, .seq_cst) orelse return;
        // One that's being told is on its way here itself
        if (t.leave()) n.drop();
    }
};

/// What the object holds. It outlives Wraith if the object does, so Windows frees it then.
const Tag = extern struct {
    /// First, as D3D is given this.
    base: IUnknown = .{ .vtbl = &IUnknown.Impl(Tag).vtable },

    references: os.atomic.Value(u32) = .init(1),

    is_over: os.atomic.Value(bool) = .init(false),

    notice: *Notice,

    /// With nothing of ours in it.
    after: IUnknown.VTable,

    /// In the process's heap, freed by its last `Release`.
    fn create(n: *Notice) ?*Tag {
        const free = os.module.lazy("kernel32.dll", "LocalFree", *const anyopaque) orelse return null;
        const size = os.module.lazy("kernel32.dll", "LocalSize", *const anyopaque) orelse return null;
        const memory: usize = @bitCast(@backingInt(Memory.LocalAlloc(.{}, @sizeOf(Tag))));
        if (memory == 0) return null;
        const t: *Tag = @ptrFromInt(memory);
        // Only `Release` is called on it by then
        t.* = .{ .notice = n, .after = .{ .QueryInterface = @ptrCast(size), .AddRef = @ptrCast(size), .Release = @ptrCast(free) } };
        return t;
    }

    /// True if it's no longer its notice's. The object frees it, so it's not to be used after.
    fn leave(t: *Tag) bool {
        if (t.is_over.swap(true, .acq_rel)) return false;
        @atomicStore(*const IUnknown.VTable, &t.base.vtbl, &t.after, .release);
        return true;
    }

    pub fn QueryInterface(t: *Tag, iid: *Guid, out: **anyopaque) HRESULT {
        if (!std.meta.eql(iid.*, IUnknown.IID)) return sys.Win32.Foundation.E_NOINTERFACE;
        _ = t.AddRef();
        out.* = t;
        return sys.Win32.Foundation.S_OK;
    }

    pub fn AddRef(t: *Tag) u32 {
        return t.references.fetchAdd(1, .monotonic) + 1;
    }

    pub fn Release(t: *Tag) u32 {
        _ = telling.fetchAdd(1, .acq_rel);
        defer _ = telling.fetchSub(1, .acq_rel);
        const left = t.references.fetchSub(1, .acq_rel) - 1;
        if (left != 0) return left;
        if (!t.is_over.swap(true, .acq_rel)) {
            t.notice.drop();
        } else while (@atomicLoad(*const IUnknown.VTable, &t.base.vtbl, .acquire) != &t.after) os.atomic.spinLoopHint();
        _ = sys.Win32.Foundation.LocalFree(@fromBackingInt(@bitCast(@intFromPtr(t))));
        return 0;
    }
};

/// D3D9's objects have other functions for it.
pub fn isOld(comptime T: type) bool {
    return @hasDecl(@typeInfo(T).pointer.child, "FreePrivateData");
}

/// Takes one off `object`, which has to stay alive meanwhile.
pub fn clear(object: anytype) void {
    var guid = key;
    _ = object.SetPrivateDataInterface(&guid, null);
}

/// Takes notices off, under the lock their `gone` takes, so nothing listed is freed yet.
pub const Clearing = struct {
    thread: os.atomic.Value(u32) = .init(0),

    pub fn begin(c: *Clearing) void {
        c.thread.store(os.thread.currentId(), .monotonic);
    }

    pub fn end(c: *Clearing) void {
        c.thread.store(0, .monotonic);
    }

    /// Whether `gone` is told by `takeOff`, which holds its lock and empties its list.
    pub fn isHere(c: *const Clearing) bool {
        return c.thread.load(.monotonic) == os.thread.currentId();
    }
};

/// Waits for those being told on other threads. False if some are left, logged as `what`.
pub fn waitFor(count: *const os.atomic.Value(u32), what: []const u8) bool {
    for (0..patience) |_| {
        if (count.load(.acquire) == 0 and telling.load(.acquire) == 0) return true;
        os.thread.sleepMs(1);
    }
    log.warn("{d} of the game's {s} still have Wraith's notice", .{ count.load(.acquire), what });
    return false;
}
