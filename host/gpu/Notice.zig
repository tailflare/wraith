//! Tells when a game's Direct3D object is freed, through private data released with it.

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

/// Calls `gone` when the object is freed, or by `takeOff`.
pub const Notice = struct {
    /// One for its maker until `drop`, and one for the tag.
    references: os.atomic.Value(u32) = .init(1),

    handle: usize,

    /// Called when the last reference is dropped. Must free the notice.
    gone: *const fn (n: *Notice) void,

    tag: os.atomic.Value(?*Tag) = .init(null),

    is_off: os.atomic.Value(bool) = .init(false),

    pub fn drop(n: *Notice) void {
        if (n.references.fetchSub(1, .acq_rel) == 1) n.gone(n);
    }

    /// `object` has to stay alive during the call.
    pub fn put(n: *Notice, object: anytype) bool {
        const t = Tag.create(n) orelse return false;
        _ = n.references.fetchAdd(1, .monotonic);
        var guid = key;
        // 1 is D3D9's flag for reference-counted data
        const hr = if (comptime isOld(@TypeOf(object))) object.SetPrivateData(&guid, &t.base, @sizeOf(*IUnknown), 1) else object.SetPrivateDataInterface(&guid, &t.base);
        // The object has its own reference by now
        _ = t.Release();
        if (!com.ok(hr)) return false;
        n.tag.store(t, .seq_cst);
        // `takeOff` was called meanwhile
        if (n.is_off.load(.seq_cst)) n.letGo();
        return true;
    }

    /// Doesn't touch the object, which may be half freed. Call with the lock `gone` takes.
    pub fn takeOff(n: *Notice) void {
        n.is_off.store(true, .seq_cst);
        n.letGo();
    }

    fn letGo(n: *Notice) void {
        const t = n.tag.swap(null, .seq_cst) orelse return;
        // If the tag is being released, that thread drops the notice
        if (t.leave()) n.drop();
    }
};

/// Private data on the object. If it outlives Wraith, Windows frees it.
const Tag = extern struct {
    /// Must be first, as D3D gets a pointer to this.
    base: IUnknown = .{ .vtbl = &IUnknown.Impl(Tag).vtable },

    references: os.atomic.Value(u32) = .init(1),

    is_over: os.atomic.Value(bool) = .init(false),

    notice: *Notice,

    /// Used once the notice is off. Has none of our code.
    after: IUnknown.VTable,

    /// Allocated with `LocalAlloc`, freed by its last `Release`.
    fn create(n: *Notice) ?*Tag {
        const free = os.module.lazy("kernel32.dll", "LocalFree", *const anyopaque) orelse return null;
        const size = os.module.lazy("kernel32.dll", "LocalSize", *const anyopaque) orelse return null;
        const memory: usize = @bitCast(@backingInt(Memory.LocalAlloc(.{}, @sizeOf(Tag))));
        if (memory == 0) return null;
        const t: *Tag = @ptrFromInt(memory);
        t.* = .{ .notice = n, .after = .{ .QueryInterface = @ptrCast(size), .AddRef = @ptrCast(size), .Release = @ptrCast(free) } };
        return t;
    }

    /// Detaches it from its notice. If true, the object frees the tag, so don't use it after.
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

/// D3D9's objects have other functions for private data.
pub fn isOld(comptime T: type) bool {
    return @hasDecl(@typeInfo(T).pointer.child, "FreePrivateData");
}

/// `object` has to stay alive during the call.
pub fn clear(object: anytype) void {
    var guid = key;
    _ = object.SetPrivateDataInterface(&guid, null);
}

/// Takes all notices off, with the lock `gone` takes held, so nothing listed is freed yet.
pub const Clearing = struct {
    thread: os.atomic.Value(u32) = .init(0),

    pub fn begin(c: *Clearing) void {
        c.thread.store(os.thread.currentId(), .monotonic);
    }

    pub fn end(c: *Clearing) void {
        c.thread.store(0, .monotonic);
    }

    /// This thread is taking all notices off, and empties the list itself.
    pub fn isHere(c: *const Clearing) bool {
        return c.thread.load(.monotonic) == os.thread.currentId();
    }
};

/// Waits for `gone` calls on other threads. Logs `what` if some are left.
pub fn waitFor(count: *const os.atomic.Value(u32), what: []const u8) bool {
    for (0..patience) |_| {
        if (count.load(.acquire) == 0 and telling.load(.acquire) == 0) return true;
        os.thread.sleepMs(1);
    }
    log.warn("{d} of the game's {s} still have Wraith's notice", .{ count.load(.acquire), what });
    return false;
}
