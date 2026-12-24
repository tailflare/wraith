//! Tells `Resources` when the game frees a D3D texture, by private data of ours that goes with it.

const std = @import("std");
const os = @import("lib_os");
const Resources = @import("Resources.zig");

const com = os.com;
const HRESULT = os.sys.Win32.Foundation.HRESULT;
const IUnknown = os.sys.Win32.System.Com.IUnknown;
const Guid = @TypeOf(IUnknown.IID);

const key: Guid = .{ .data1 = 0x5b0c61d7, .data2 = 0x93e4, .data3 = 0x4f0a, .data4 = .{ 0xa7, 0x1d, 0x2c, 0x88, 0x5e, 0x3b, 0xf6, 0x49 } };

/// D3D8's and D3D9's flag for private data that has references.
const has_references = 1;

/// D3D8's and D3D9's have other functions for it.
fn isOld(comptime T: type) bool {
    return @hasDecl(@typeInfo(T).pointer.child, "FreePrivateData");
}

/// One texture's, which goes as it does.
pub const Notice = extern struct {
    /// First, as D3D is given this.
    base: IUnknown = .{ .vtbl = &IUnknown.Impl(Notice).vtable },

    references: os.atomic.Value(u32) = .init(1),
    seen: *Resources,
    handle: u64,

    /// Takes it off the texture.
    clear: *const fn (texture: *anyopaque) callconv(.c) void,

    pub fn QueryInterface(f: *Notice, iid: *Guid, out: **anyopaque) HRESULT {
        if (!std.meta.eql(iid.*, IUnknown.IID)) return os.sys.Win32.Foundation.E_NOINTERFACE;
        _ = f.AddRef();
        out.* = f;
        return os.sys.Win32.Foundation.S_OK;
    }

    pub fn AddRef(f: *Notice) u32 {
        return f.references.fetchAdd(1, .monotonic) + 1;
    }

    pub fn Release(f: *Notice) u32 {
        const left = f.references.fetchSub(1, .acq_rel) - 1;
        if (left > 0) return left;
        const seen = f.seen;
        seen.freedTexture(f.handle, f);
        seen.a.destroy(f);
        _ = seen.watching.fetchSub(1, .acq_rel);
        return 0;
    }
};

/// Has `seen` told when `texture`, which it already knows, is freed.
pub fn watch(seen: *Resources, texture: anytype) void {
    const T = @TypeOf(texture);
    const handle = @intFromPtr(texture);
    const f = seen.a.create(Notice) catch return seen.watched(handle, null);
    f.* = .{ .seen = seen, .handle = handle, .clear = struct {
        fn clear(of: *anyopaque) callconv(.c) void {
            const t: T = @ptrCast(@alignCast(of));
            var guid = key;
            if (comptime isOld(T)) _ = t.FreePrivateData(&guid) else _ = t.SetPrivateDataInterface(&guid, null);
        }
    }.clear };
    _ = seen.watching.fetchAdd(1, .acq_rel);
    seen.watched(handle, f);
    var guid = key;
    const hr = if (comptime isOld(T)) texture.SetPrivateData(&guid, f, @sizeOf(*IUnknown), has_references) else texture.SetPrivateDataInterface(&guid, &f.base);
    if (!com.ok(hr)) seen.watched(handle, null);
    // The texture has one now
    _ = f.Release();
}
