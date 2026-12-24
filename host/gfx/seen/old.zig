//! Recording textures, which D3D8 and D3D9 have the same way.

const os = @import("lib_os");
const gfx = @import("../root.zig");
const freed = @import("freed.zig");
const Resources = @import("Resources.zig");
const W = @import("wraith").Wraith;

const com = os.com;
const HRESULT = os.sys.Win32.Foundation.HRESULT;

const usage_target = 0x1 | 0x2;

/// `Recorder`'s, with a `seen` and `uses`, for `D`, whose interfaces' names end with `v`.
pub fn Textures(comptime Recorder: type, comptime D: type, comptime v: []const u8) type {
    return struct {
        const Base = @field(D, "IDirect3DBaseTexture" ++ v);
        const Flat = @field(D, "IDirect3DTexture" ++ v);
        const Volume = @field(D, "IDirect3DVolumeTexture" ++ v);
        const Cube = @field(D, "IDirect3DCubeTexture" ++ v);
        const Surface = @field(D, "IDirect3DSurface" ++ v);
        const Size = @FieldType(W.SeenTexture, "size");

        pub fn madeFlat(r: *Recorder, a: anytype, hr: HRESULT) void {
            if (com.ok(hr) and !Resources.isOurs()) noteFlat(r, a[7].*, .{ .width = a[1], .height = a[2] }, a[4], a[5]);
        }

        fn noteFlat(r: *Recorder, t: *Flat, size: Size, usage: u32, format: D.D3DFORMAT) void {
            r.uses.find(r, "UnlockTexture", @intFromPtr(t.vtbl.UnlockRect));
            var surface: *Surface = undefined;
            if (com.ok(t.GetSurfaceLevel(0, @ptrCast(&surface)))) {
                r.uses.find(r, "UnlockSurface", @intFromPtr(surface.vtbl.UnlockRect));
                _ = surface.Release();
            }
            r.seen.madeTexture(.{ .handle = @intFromPtr(t), .shape = .flat, .size = size, .levels = t.GetLevelCount(), .format = gfx.nameOf(format, "D3DFMT_"), .target = usage & usage_target != 0 });
            freed.watch(r.seen, t);
        }

        pub fn madeVolume(r: *Recorder, a: anytype, hr: HRESULT) void {
            if (com.ok(hr) and !Resources.isOurs()) noteVolume(r, a[8].*, .{ .width = a[1], .height = a[2] }, a[3], a[5], a[6]);
        }

        fn noteVolume(r: *Recorder, t: *Volume, size: Size, depth: u32, usage: u32, format: D.D3DFORMAT) void {
            r.uses.find(r, "UnlockVolume", @intFromPtr(t.vtbl.UnlockBox));
            r.seen.madeTexture(.{ .handle = @intFromPtr(t), .shape = .volume, .size = size, .depth = depth, .levels = t.GetLevelCount(), .format = gfx.nameOf(format, "D3DFMT_"), .target = usage & usage_target != 0 });
            freed.watch(r.seen, t);
        }

        pub fn madeCube(r: *Recorder, a: anytype, hr: HRESULT) void {
            if (com.ok(hr) and !Resources.isOurs()) noteCube(r, a[6].*, a[1], a[3], a[4]);
        }

        fn noteCube(r: *Recorder, t: *Cube, edge: u32, usage: u32, format: D.D3DFORMAT) void {
            r.uses.find(r, "UnlockCube", @intFromPtr(t.vtbl.UnlockRect));
            r.seen.madeTexture(.{ .handle = @intFromPtr(t), .shape = .cube, .size = .{ .width = edge, .height = edge }, .layers = 6, .levels = t.GetLevelCount(), .format = gfx.nameOf(format, "D3DFMT_"), .target = usage & usage_target != 0 });
            freed.watch(r.seen, t);
        }

        /// One that was made before Wraith came.
        fn describe(r: *Recorder, base: *Base) void {
            switch (base.GetType()) {
                .D3DRTYPE_TEXTURE => {
                    const t: *Flat = @ptrCast(base);
                    var d: D.D3DSURFACE_DESC = .{};
                    if (com.ok(t.GetLevelDesc(0, &d))) noteFlat(r, t, .{ .width = d.Width, .height = d.Height }, d.Usage, d.Format);
                },
                .D3DRTYPE_VOLUMETEXTURE => {
                    const t: *Volume = @ptrCast(base);
                    var d: D.D3DVOLUME_DESC = .{};
                    if (com.ok(t.GetLevelDesc(0, &d))) noteVolume(r, t, .{ .width = d.Width, .height = d.Height }, d.Depth, d.Usage, d.Format);
                },
                .D3DRTYPE_CUBETEXTURE => {
                    const t: *Cube = @ptrCast(base);
                    var d: D.D3DSURFACE_DESC = .{};
                    if (com.ok(t.GetLevelDesc(0, &d))) noteCube(r, t, d.Width, d.Usage, d.Format);
                },
                else => {},
            }
        }

        /// `t` was bound.
        pub fn used(r: *Recorder, t: *Base) void {
            if (r.seen.usedTexture(@intFromPtr(t))) return;
            describe(r, t);
            _ = r.seen.usedTexture(@intFromPtr(t));
        }

        pub fn unlocked(r: *Recorder, a: anytype, hr: HRESULT) void {
            if (com.ok(hr)) r.seen.wroteTexture(@intFromPtr(a[0]));
        }

        pub fn unlockedSurface(r: *Recorder, a: anytype, hr: HRESULT) void {
            if (!com.ok(hr)) return;
            // Asked for, in case its code is shared with something else's
            const surface = com.query(Surface, a[0]) orelse return;
            defer _ = surface.Release();
            wroteSurface(r, surface);
        }

        /// A level's is its texture's. Others are in none.
        pub fn wroteSurface(r: *Recorder, surface: *Surface) void {
            var out: *anyopaque = undefined;
            if (!com.ok(surface.GetContainer(@constCast(&Base.IID), @ptrCast(&out)))) return;
            const t: *Base = @ptrCast(@alignCast(out));
            defer _ = t.Release();
            r.seen.wroteTexture(@intFromPtr(t));
        }
    };
}
