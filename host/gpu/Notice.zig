//! Private data of ours on one of the game's Direct3D objects, which goes as it does.

const std = @import("std");
const os = @import("lib_os");

const com = os.com;
const sys = os.sys;
const HRESULT = sys.Win32.Foundation.HRESULT;
const IUnknown = sys.Win32.System.Com.IUnknown;
const Guid = @TypeOf(IUnknown.IID);

const log = std.log.scoped(.render);

/// In milliseconds.
const patience = 2000;

const key: Guid = .{ .data1 = 0x2f9d4e18, .data2 = 0x7b63, .data3 = 0x4ac1, .data4 = .{ 0x8e, 0x57, 0x0d, 0xb2, 0x94, 0x6f, 0x31, 0xca } };

pub const Notice = extern struct {
    /// First, as D3D is given this.
    base: IUnknown = .{ .vtbl = &IUnknown.Impl(Notice).vtable },

    references: os.atomic.Value(u32) = .init(1),

    /// What it's on.
    handle: usize,

    /// Told once nothing has it, and frees it.
    gone: *const fn (n: *Notice) callconv(.c) void,

    pub fn QueryInterface(n: *Notice, iid: *Guid, out: **anyopaque) HRESULT {
        if (!std.meta.eql(iid.*, IUnknown.IID)) return sys.Win32.Foundation.E_NOINTERFACE;
        _ = n.AddRef();
        out.* = n;
        return sys.Win32.Foundation.S_OK;
    }

    pub fn AddRef(n: *Notice) u32 {
        return n.references.fetchAdd(1, .monotonic) + 1;
    }

    pub fn Release(n: *Notice) u32 {
        const left = n.references.fetchSub(1, .acq_rel) - 1;
        if (left == 0) n.gone(n);
        return left;
    }

    /// False if it can't be.
    pub fn put(n: *Notice, object: anytype) bool {
        var guid = key;
        // D3D9's flag for data that has references
        if (comptime isOld(@TypeOf(object))) return com.ok(object.SetPrivateData(&guid, &n.base, @sizeOf(*IUnknown), 1));
        return com.ok(object.SetPrivateDataInterface(&guid, &n.base));
    }
};

/// D3D9's objects have other functions for it.
pub fn isOld(comptime T: type) bool {
    return @hasDecl(@typeInfo(T).pointer.child, "FreePrivateData");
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

    /// Whether `gone` is told by `clear`, which holds its lock and empties its list.
    pub fn isHere(c: *const Clearing) bool {
        return c.thread.load(.monotonic) == os.thread.currentId();
    }

    /// Takes one off `object`.
    pub fn clear(_: *Clearing, object: anytype) void {
        var guid = key;
        if (comptime isOld(@TypeOf(object))) _ = object.FreePrivateData(&guid) else _ = object.SetPrivateDataInterface(&guid, null);
    }
};

/// Waits for those being told on other threads. False if some are left, logged as `what`.
pub fn waitFor(count: *const os.atomic.Value(u32), what: []const u8) bool {
    for (0..patience) |_| {
        if (count.load(.acquire) == 0) return true;
        os.thread.sleepMs(1);
    }
    log.warn("{d} of the game's {s} still have Wraith's notice", .{ count.load(.acquire), what });
    return false;
}
