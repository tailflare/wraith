//! What a game's D3D8 or D3D9 device makes, until it's freed.

const std = @import("std");
const os = @import("lib_os");
const hook = @import("host_hook");
const gpu = @import("lib_gpu");
const root = @import("../root.zig");
const api = @import("api.zig");
const Noticed = @import("../Noticed.zig").Noticed;
const Program = @import("../Program.zig");
const Programs = @import("../Programs.zig").Programs;
const Released = @import("../Released.zig").Released;
const Shaders = @import("../Shaders.zig");
const Textures = @import("../Textures.zig");
const W = @import("wraith").Wraith;

const com = os.com;
const n = gpu.d3d9.n;
const HRESULT = os.sys.Win32.Foundation.HRESULT;

/// Also a surface by itself.
pub const Place = @import("../Direct.zig").Place;

pub fn Recorder(comptime which: api.Which) type {
    return struct {
        const Self = @This();
        const X = api.Api(which);
        const D = X.D;
        const Swaps = @import("Swaps.zig").Swaps(which);
        const Uses = @import("Uses.zig").Uses(which);
        const IDevice = X.IDevice;
        const IResource = X.IResource;
        const ISurface = X.ISurface;
        const ITexture = X.ITexture;

        creates: Creates = .{},
        makes: Makes = .{},

        /// Its shaders hold no private data.
        programs: Programs(u64, Released),

        uses: Uses,
        swaps: Swaps = .{},

        /// Its textures, as they're listed and replaced.
        seen: Textures,

        /// What tells when they're freed.
        textures: Noticed(IResource, Textures.Listed),

        /// The device last looked at.
        known: os.atomic.Value(usize) = .init(0),

        const Creates = hook.Group(*Self, root.hooking, if (X.is_8) .{
            .Direct3DCreate8 = hook.Heard("render Direct3DCreate8", *Self, @typeInfo(D.Direct3DCreate8_fn).pointer.child, made9),
            .CreateDevice = Of(X.I(""), "CreateDevice", madeDevice),
        } else .{
            .Direct3DCreate9 = hook.Heard("render Direct3DCreate9", *Self, @typeInfo(D.Direct3DCreate9_fn).pointer.child, made9),
            .Direct3DCreate9Ex = hook.Heard("render Direct3DCreate9Ex", *Self, @typeInfo(D.Direct3DCreate9Ex_fn).pointer.child, made9Ex),
            .CreateDevice = Of(D.IDirect3D9, "CreateDevice", madeDevice),
            .CreateDeviceEx = Of(D.IDirect3D9Ex, "CreateDeviceEx", madeDevice),
        });

        const Makes = hook.Group(*Self, root.hooking, if (X.is_8) .{
            .CreateTexture = Of(IDevice, "CreateTexture", made(7)),
            .CreateVolumeTexture = Of(IDevice, "CreateVolumeTexture", made(8)),
            .CreateCubeTexture = Of(IDevice, "CreateCubeTexture", made(6)),
            .CreateRenderTarget = Of(IDevice, "CreateRenderTarget", made(6)),
            .CreateDepthStencilSurface = Of(IDevice, "CreateDepthStencilSurface", made(5)),
            .CreateVertexShader = Of(IDevice, "CreateVertexShader", madeShader(.vertex, 3)),
            .CreatePixelShader = Of(IDevice, "CreatePixelShader", madeShader(.pixel, 2)),
            .DeleteVertexShader = Deletes("DeleteVertexShader", .vertex),
            .DeletePixelShader = Deletes("DeletePixelShader", .pixel),
        } else .{
            .CreateTexture = Of(IDevice, "CreateTexture", made(7)),
            .CreateVolumeTexture = Of(IDevice, "CreateVolumeTexture", made(8)),
            .CreateCubeTexture = Of(IDevice, "CreateCubeTexture", made(6)),
            .CreateRenderTarget = Of(IDevice, "CreateRenderTarget", made(7)),
            .CreateDepthStencilSurface = Of(IDevice, "CreateDepthStencilSurface", made(7)),
            .CreateRenderTargetEx = Of(D.IDirect3DDevice9Ex, "CreateRenderTargetEx", made(7)),
            .CreateDepthStencilSurfaceEx = Of(D.IDirect3DDevice9Ex, "CreateDepthStencilSurfaceEx", made(7)),
            .CreateVertexShader = Of(IDevice, "CreateVertexShader", madeShader(.vertex, 2)),
            .CreatePixelShader = Of(IDevice, "CreatePixelShader", madeShader(.pixel, 2)),
            .ReleaseVertexShader = Releases(D.IDirect3DVertexShader9),
            .ReleasePixelShader = Releases(D.IDirect3DPixelShader9),
        });

        fn Of(comptime I: type, comptime name: []const u8, comptime heard: anytype) type {
            return hook.Heard("render " ++ @typeName(I) ++ name, *Self, @typeInfo(@FieldType(I.VTable, name)).pointer.child, heard);
        }

        fn Releases(comptime I: type) type {
            return hook.Around("render " ++ @typeName(I) ++ "Release", *Self, @typeInfo(@FieldType(I.VTable, "Release")).pointer.child, releases);
        }

        fn Deletes(comptime name: []const u8, comptime stage: W.ShaderStage) type {
            return hook.Around("render " ++ @typeName(IDevice) ++ name, *Self, @typeInfo(@FieldType(IDevice.VTable, name)).pointer.child, struct {
                fn call(d: *Self, original: anytype, a: anytype) HRESULT {
                    const handle = X.handleOf(stage, a[1]);
                    // Another can have its number right after
                    const number = d.programs.made.numberOf(handle);
                    const hr = @call(.auto, original, a);
                    if (com.ok(hr) and number != 0) d.programs.made.released(handle, number);
                    return hr;
                }
            }.call);
        }

        pub fn init(a: std.mem.Allocator) Self {
            var seen: Textures = .init(a);
            seen.by_draw = true;
            seen.tells_draws.store(true, .monotonic);
            return .{ .seen = seen, .textures = .{ .a = a }, .programs = .init(a), .uses = .init(a) };
        }

        /// Where its DLL, at `base`, makes devices and names what's drawn.
        pub fn find(d: *Self, base: usize) void {
            inline for (if (X.is_8) .{"Direct3DCreate8"} else .{ "Direct3DCreate9", "Direct3DCreate9Ex" }) |name| if (os.module.findExport(base, name)) |at| d.creates.find(d, name, at);
            if (!X.is_8) d.uses.findNames(base);
        }

        pub fn enter(d: *Self) void {
            d.creates.enter(d);
            d.makes.enter(d);
        }

        /// Until `enter`, and forgets what it knows.
        pub fn leave(d: *Self) void {
            _ = d.creates.leave();
            _ = d.makes.leave();
            d.swaps.leave();
            d.uses.dropClock();
            d.textures.forget();
            d.programs.made.forget();
        }

        /// False if a call never left.
        pub fn close(d: *Self) bool {
            var is_clear = d.creates.close();
            if (!d.makes.close()) is_clear = false;
            if (!d.swaps.close()) is_clear = false;
            if (!d.uses.close()) is_clear = false;
            if (!is_clear or !d.programs.close()) return false;
            d.textures.forget();
            if (!d.textures.deinit("textures")) return false;
            d.seen.deinit();
            return true;
        }

        /// Each frame, on the thread that shows it.
        pub fn step(d: *Self, device: *IDevice) void {
            d.watch(device);
            d.uses.step(device);
            d.programs.endFrame();
            d.forgetShaders(device);
            d.seen.endFrame();
            d.swaps.step(device);
        }

        /// Every one it's seen, in `a`. Any thread.
        pub fn listShaders(d: *Self, a: std.mem.Allocator) error{OutOfMemory}![]W.SeenShader {
            return d.programs.list(a);
        }

        /// A shader's, by its hash, for the caller to drop. Null if it wasn't recorded.
        pub fn findCode(d: *Self, hash: u64) ?*Shaders.Code {
            return d.programs.shaders.find(hash);
        }

        /// The game's device is only used on its own thread, as ours is.
        pub fn hold(_: *Self) void {}

        pub fn carryOn(_: *Self) void {}

        // Devices

        fn made9(d: *Self, _: anytype, it: ?*X.I("")) void {
            const x = it orelse return;
            if (!root.isOurs()) d.creates.find(d, "CreateDevice", @intFromPtr(x.vtbl.CreateDevice));
        }

        fn made9Ex(d: *Self, a: anytype, hr: HRESULT) void {
            if (!com.ok(hr) or root.isOurs()) return;
            d.creates.find(d, "CreateDevice", @intFromPtr(a[1].*.vtbl.CreateDevice));
            d.creates.find(d, "CreateDeviceEx", @intFromPtr(a[1].*.vtbl.CreateDeviceEx));
        }

        /// Its device is its last argument.
        fn madeDevice(d: *Self, a: anytype, hr: HRESULT) void {
            if (!com.ok(hr) or root.isOurs()) return;
            d.seen.saw_device.store(true, .monotonic);
            d.watch(@ptrCast(a[a.len - 1].*));
        }

        /// Records what `device` makes from here on. Any thread.
        pub fn watch(d: *Self, device: *IDevice) void {
            if (d.known.swap(@intFromPtr(device), .acq_rel) == @intFromPtr(device)) return;
            inline for (.{ "CreateTexture", "CreateVolumeTexture", "CreateCubeTexture", "CreateRenderTarget", "CreateDepthStencilSurface", "CreateVertexShader", "CreatePixelShader" }) |name| {
                d.makes.find(d, name, @intFromPtr(@field(device.vtbl, name)));
            }
            if (X.is_8) {
                inline for (.{ "DeleteVertexShader", "DeletePixelShader" }) |name| d.makes.find(d, name, @intFromPtr(@field(device.vtbl, name)));
                return;
            }
            const ex = com.query(D.IDirect3DDevice9Ex, device) orelse return;
            defer com.release(ex);
            inline for (.{ "CreateRenderTargetEx", "CreateDepthStencilSurfaceEx" }) |name| d.makes.find(d, name, @intFromPtr(@field(ex.vtbl, name)));
        }

        // Textures

        /// `at` is where the new one goes.
        fn made(comptime at: usize) fn (*Self, anytype, HRESULT) void {
            return struct {
                fn heard(d: *Self, a: anytype, hr: HRESULT) void {
                    if (com.ok(hr) and !root.isOurs()) d.add(a[at].*);
                }
            }.heard;
        }

        fn add(d: *Self, it: anytype) void {
            const what = (if (@TypeOf(it) == *ISurface) describeSurface(it) else describe(@ptrCast(it))) orelse return;
            if (root.isDrivers(d.seen.a)) return;
            if (@TypeOf(it) == *ISurface) d.uses.findUnlockSurface(it) else d.uses.findUnlock(@ptrCast(it));
            d.textures.add(@ptrCast(it), .{ .in = &d.seen, .what = what }) catch {};
        }

        /// The game's texture that `it` is or replaces, noting one made before Wraith came.
        pub fn seeTexture(d: *Self, it: *ITexture) ?u64 {
            return d.see(it);
        }

        fn see(d: *Self, it: anytype) ?u64 {
            const handle = d.seen.replaced.theirs(@intFromPtr(it));
            if (handle != @intFromPtr(it) or d.seen.knows(handle)) return handle;
            d.add(it);
            return if (d.seen.knows(handle)) handle else null;
        }

        /// As `seeTexture`, of what `surface` is in.
        pub fn seeSurface(d: *Self, surface: *ISurface) ?Place {
            const t = textureOf(surface) orelse return .{ .handle = d.see(surface) orelse return null };
            defer com.release(t);
            const handle = d.seeTexture(t) orelse return null;
            const what, _ = d.seen.describe(handle) orelse return null;
            var desc: D.D3DSURFACE_DESC = .{};
            _ = surface.GetDesc(&desc);
            // Each has its own size
            for (0..@min(what.levels, 32)) |l| {
                const by: u5 = @intCast(l);
                if (@max(what.size.width >> by, 1) == desc.Width and @max(what.size.height >> by, 1) == desc.Height) return .{ .handle = handle, .level = by };
            }
            return .{ .handle = handle };
        }

        /// The caller's. Null for a surface by itself.
        fn textureOf(surface: *ISurface) ?*ITexture {
            var out: *anyopaque = undefined;
            if (!com.ok(surface.GetContainer(@constCast(&ITexture.IID), @ptrCast(&out)))) return null;
            return @ptrCast(@alignCast(out));
        }

        fn describeSurface(it: *ISurface) ?W.SeenTexture {
            var desc: D.D3DSURFACE_DESC = .{};
            if (!com.ok(it.GetDesc(&desc))) return null;
            return describeAs(.{ .handle = @intFromPtr(it), .shape = .flat, .size = .{ .width = 0, .height = 0 } }, &desc);
        }

        fn describe(it: *ITexture) ?W.SeenTexture {
            var what: W.SeenTexture = .{ .handle = @intFromPtr(it), .shape = .flat, .size = .{ .width = 0, .height = 0 } };
            var desc: D.D3DSURFACE_DESC = .{};
            switch (it.GetType()) {
                .D3DRTYPE_TEXTURE => {
                    const t: *X.IFlat = @ptrCast(it);
                    if (!com.ok(t.GetLevelDesc(0, &desc))) return null;
                    what.levels = t.GetLevelCount();
                },
                .D3DRTYPE_CUBETEXTURE => {
                    const t: *X.ICube = @ptrCast(it);
                    if (!com.ok(t.GetLevelDesc(0, &desc))) return null;
                    what.shape = .cube;
                    what.layers = 6;
                    what.levels = t.GetLevelCount();
                },
                .D3DRTYPE_VOLUMETEXTURE => {
                    const t: *X.IVolume = @ptrCast(it);
                    var of: D.D3DVOLUME_DESC = .{};
                    if (!com.ok(t.GetLevelDesc(0, &of))) return null;
                    desc.Format = of.Format;
                    desc.Width = of.Width;
                    desc.Height = of.Height;
                    desc.Usage = of.Usage;
                    what.shape = .volume;
                    what.depth = of.Depth;
                    what.levels = t.GetLevelCount();
                },
                else => return null,
            }
            return describeAs(what, &desc);
        }

        fn describeAs(given: W.SeenTexture, desc: *const D.D3DSURFACE_DESC) W.SeenTexture {
            var what = given;
            what.size = .{ .width = desc.Width, .height = desc.Height };
            // D3D8's have the same numbers
            what.format = .from(gpu.d3d9.format.nameOf(@fromBackingInt(@bitCast(@backingInt(desc.Format)))));
            what.formatNumber = @bitCast(@backingInt(desc.Format));
            what.target = desc.Usage & (n(D.D3DUSAGE_RENDERTARGET) | n(D.D3DUSAGE_DEPTHSTENCIL)) != 0;
            return what;
        }

        // Shaders

        /// `at` is where the new one goes.
        fn madeShader(comptime stage: W.ShaderStage, comptime at: usize) fn (*Self, anytype, HRESULT) void {
            return struct {
                fn heard(d: *Self, a: anytype, hr: HRESULT) void {
                    if (!com.ok(hr) or root.isOurs()) return;
                    const shader = if (X.is_8) (a[at] orelse return).* else a[at].*;
                    d.addShader(@ptrCast(a[0]), stage, shader);
                }
            }.heard;
        }

        fn addShader(d: *Self, device: *IDevice, comptime stage: W.ShaderStage, shader: if (stage == .vertex) X.Vertex else X.Pixel) void {
            if (!X.is_8) d.makes.find(d, if (stage == .vertex) "ReleaseVertexShader" else "ReleasePixelShader", @intFromPtr(shader.?.vtbl.Release));
            const a = d.seen.a;
            const code = X.codeOf(a, device, stage, shader) catch return;
            defer if (code) |x| a.free(x);
            // Which is only a layout
            if (X.is_8 and code == null) return;
            d.programs.add(X.handleOf(stage, shader), stage, code) catch {};
        }

        /// `shader`'s, noting one made before Wraith came. Good for as long as the caller has it.
        pub fn seeShader(d: *Self, device: *IDevice, comptime stage: W.ShaderStage, shader: if (stage == .vertex) X.Vertex else X.Pixel) ?*Program {
            const handle = X.handleOf(stage, shader);
            if (handle == 0) return null;
            if (d.programs.made.find(handle)) |s| return &s.it;
            d.addShader(device, stage, shader);
            return &(d.programs.made.find(handle) orelse return null).it;
        }

        /// Ours count too, as one that's only set has no reference until it's asked for.
        fn releases(d: *Self, original: anytype, a: anytype) u32 {
            const handle = @intFromPtr(a[0]);
            // Another can be at its address right after
            const number = d.programs.made.numberOf(handle);
            const left = @call(.auto, original, a);
            if (left == 0 and number != 0) d.programs.made.released(handle, number);
            return left;
        }

        /// Those the game's let go of, unless they're set.
        fn forgetShaders(d: *Self, device: *IDevice) void {
            const vs = X.vertexOn(device);
            const ps = X.pixelOn(device);
            const set = [_]u64{ X.handleOf(.vertex, vs), X.handleOf(.pixel, ps) };
            X.drop(vs);
            X.drop(ps);
            d.programs.made.sweep(&set);
        }
    };
}
