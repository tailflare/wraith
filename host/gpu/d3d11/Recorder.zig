//! What a game's D3D10 or D3D11 device makes, until it's freed.

const std = @import("std");
const os = @import("lib_os");
const hook = @import("host_hook");
const gpu = @import("lib_gpu");
const root = @import("../root.zig");
const api = @import("api.zig");
const level = @import("level.zig");
const Noticed = @import("../Noticed.zig").Noticed;
const Programs = @import("../Programs.zig").Programs;
const Shaders = @import("../Shaders.zig");
const Swaps = @import("Swaps.zig").Swaps;
const Textures = @import("../Textures.zig");
const Uses = @import("Uses.zig").Uses;
const W = @import("wraith").Wraith;

const com = os.com;
const findIn = api.findIn;
const HRESULT = os.sys.Win32.Foundation.HRESULT;

pub fn Recorder(comptime which: api.Which) type {
    return struct {
        const Self = @This();
        const X = api.Api(which);
        const D = X.D;
        const IDevice = X.IDevice;
        const IContext = X.IContext;

        devices: Devices = .{},
        makes: Makes = .{},
        programs: Programs(X.IObject, Noticed),
        uses: Uses(which),
        swaps: Swaps(which) = .{},

        /// Its textures, as they're listed and replaced.
        seen: Textures,

        /// What tells when they're freed.
        textures: Noticed(X.IObject, Textures.Listed),

        /// The device last looked at.
        known: os.atomic.Value(usize) = .init(0),

        const Devices = hook.Group(*Self, root.hooking, if (X.is_10) .{
            .D3D10CreateDevice = Export("D3D10CreateDevice", D.D3D10CreateDevice_fn, 5),
            .D3D10CreateDeviceAndSwapChain = Export("D3D10CreateDeviceAndSwapChain", D.D3D10CreateDeviceAndSwapChain_fn, 7),
            .D3D10CreateDevice1 = Export("D3D10CreateDevice1", D.D3D10CreateDevice1_fn, 6),
            .D3D10CreateDeviceAndSwapChain1 = Export("D3D10CreateDeviceAndSwapChain1", D.D3D10CreateDeviceAndSwapChain1_fn, 8),
        } else .{
            .D3D11CreateDevice = Export("D3D11CreateDevice", D.D3D11CreateDevice_fn, 7),
            .D3D11CreateDeviceAndSwapChain = Export("D3D11CreateDeviceAndSwapChain", D.D3D11CreateDeviceAndSwapChain_fn, 9),
        });

        const Makes = hook.Group(*Self, root.hooking, if (X.is_10) .{
            .CreateTexture1D = Of(IDevice, "CreateTexture1D", made),
            .CreateTexture2D = Of(IDevice, "CreateTexture2D", made),
            .CreateTexture3D = Of(IDevice, "CreateTexture3D", made),
            .CreateVertexShader = Of(IDevice, "CreateVertexShader", madeShader(.vertex)),
            .CreateGeometryShader = Of(IDevice, "CreateGeometryShader", madeShader(.geometry)),
            .CreateGeometryShaderWithStreamOutput = Of(IDevice, "CreateGeometryShaderWithStreamOutput", madeShader(.geometry)),
            .CreatePixelShader = Of(IDevice, "CreatePixelShader", madeShader(.pixel)),
        } else .{
            .CreateTexture1D = Of(IDevice, "CreateTexture1D", made),
            .CreateTexture2D = Of(IDevice, "CreateTexture2D", made),
            .CreateTexture3D = Of(IDevice, "CreateTexture3D", made),
            .CreateTexture2D1 = Of(D.ID3D11Device3, "CreateTexture2D1", made),
            .CreateTexture3D1 = Of(D.ID3D11Device3, "CreateTexture3D1", made),
            .CreateVertexShader = Of(IDevice, "CreateVertexShader", madeShader(.vertex)),
            .CreateHullShader = Of(IDevice, "CreateHullShader", madeShader(.hull)),
            .CreateDomainShader = Of(IDevice, "CreateDomainShader", madeShader(.domain)),
            .CreateGeometryShader = Of(IDevice, "CreateGeometryShader", madeShader(.geometry)),
            .CreateGeometryShaderWithStreamOutput = Of(IDevice, "CreateGeometryShaderWithStreamOutput", madeShader(.geometry)),
            .CreatePixelShader = Of(IDevice, "CreatePixelShader", madeShader(.pixel)),
            .CreateComputeShader = Of(IDevice, "CreateComputeShader", madeShader(.compute)),
        });

        /// Its device is its `out`th argument.
        fn Export(comptime name: []const u8, comptime F: type, comptime out: usize) type {
            return hook.Around("render " ++ name, *Self, @typeInfo(F).pointer.child, struct {
                fn call(d: *Self, original: anytype, a: anytype) HRESULT {
                    if (root.isOurs()) return @call(.auto, original, a);
                    const hr = if (X.is_10) level.make(name, original, a) else @call(.auto, original, a);
                    if (!com.ok(hr)) return hr;
                    const it = a[out] orelse return hr;
                    if (@intFromPtr(it.*) == 0) return hr;
                    d.seen.saw_device.store(true, .monotonic);
                    d.watch(@ptrCast(it.*));
                    return hr;
                }
            }.call);
        }

        fn Of(comptime I: type, comptime name: []const u8, comptime heard: anytype) type {
            return hook.Heard("render " ++ @typeName(I) ++ name, *Self, @typeInfo(@FieldType(I.VTable, name)).pointer.child, heard);
        }

        pub fn init(a: std.mem.Allocator) Self {
            var seen: Textures = .init(a);
            seen.by_draw = true;
            seen.tells_draws.store(true, .monotonic);
            return .{ .seen = seen, .textures = .{ .a = a }, .programs = .init(a), .uses = .init(a) };
        }

        /// Where its DLL, at `base`, makes devices.
        pub fn find(d: *Self, base: usize) void {
            inline for (Devices.names) |name| if (os.module.findExport(base, name)) |at| d.devices.find(d, name, at);
        }

        pub fn enter(d: *Self) void {
            d.devices.enter(d);
            d.makes.enter(d);
        }

        /// Until `enter`, and forgets what it knows.
        pub fn leave(d: *Self) void {
            _ = d.devices.leave();
            _ = d.makes.leave();
            d.swaps.leave();
            d.uses.dropClock();
            d.textures.forget();
            d.programs.made.forget();
        }

        /// False if a call never left.
        pub fn close(d: *Self) bool {
            var is_clear = d.devices.close();
            if (!d.makes.close()) is_clear = false;
            if (!d.swaps.close()) is_clear = false;
            if (!d.uses.close()) is_clear = false;
            if (!is_clear or !d.programs.close()) return false;
            d.textures.forget();
            if (!d.textures.deinit("textures")) return false;
            d.seen.deinit();
            return true;
        }

        /// Records what `device` makes from here on. Any thread.
        pub fn watch(d: *Self, device: *IDevice) void {
            if (d.known.swap(@intFromPtr(device), .acq_rel) == @intFromPtr(device)) return;
            if (X.is_10) return findIn(d, &d.makes, IDevice, device, Makes.names[0..].*);
            findIn(d, &d.makes, IDevice, device, .{
                "CreateTexture1D",      "CreateTexture2D",                      "CreateTexture3D",   "CreateVertexShader",  "CreateHullShader", "CreateDomainShader",
                "CreateGeometryShader", "CreateGeometryShaderWithStreamOutput", "CreatePixelShader", "CreateComputeShader",
            });
            // Windows 10's
            findIn(d, &d.makes, D.ID3D11Device3, device, .{ "CreateTexture2D1", "CreateTexture3D1" });
        }

        /// Each frame, on the thread that shows it.
        pub fn step(d: *Self, device: *IDevice, context: *IContext) void {
            d.watch(device);
            d.uses.step(device, context);
            d.programs.endFrame();
            d.seen.endFrame();
            d.swaps.step(device, context);
        }

        /// Every stage it's seen, in `a`. Any thread.
        pub fn listShaders(d: *Self, a: std.mem.Allocator) error{OutOfMemory}![]W.SeenShader {
            return d.programs.list(a);
        }

        /// A shader's, by its hash, for the caller to drop. Null if it wasn't recorded.
        pub fn findCode(d: *Self, hash: u64) ?*Shaders.Code {
            return d.programs.shaders.find(hash);
        }

        /// The game's context can't be used while ours is anyway, as it's one for both.
        pub fn hold(_: *Self) void {}

        pub fn carryOn(_: *Self) void {}

        // Textures

        fn made(d: *Self, a: anytype, hr: HRESULT) void {
            if (!com.ok(hr) or root.isOurs()) return;
            // Only checks its arguments when there's nowhere to put it
            const out = @as(?**X.IResource, @ptrCast(a[3])) orelse return;
            d.add(out.*, @intFromBool(a[2] != null));
        }

        /// `writes` is how often it's been filled.
        fn add(d: *Self, it: *X.IResource, writes: u32) void {
            var what = describe(it) orelse return;
            if (root.isDrivers(d.seen.a)) return;
            if (X.is_10) d.uses.findMap(it, what.shape);
            what.writes = writes;
            d.textures.add(@ptrCast(it), .{ .in = &d.seen, .what = what }) catch {};
        }

        /// The game's texture that `it` is or replaces, noting one made before Wraith came. Null for a buffer.
        pub fn seeResource(d: *Self, it: *X.IResource) ?u64 {
            const handle = d.seen.replaced.theirs(@intFromPtr(it));
            if (handle != @intFromPtr(it) or d.seen.knows(handle)) return handle;
            d.add(it, 0);
            return if (d.seen.knows(handle)) handle else null;
        }

        /// As `seeResource`, of what `view` shows.
        pub fn seeView(d: *Self, view: anytype) ?u64 {
            return d.seeResource(X.resourceOf(view));
        }

        /// Null for a buffer.
        fn describe(it: *X.IResource) ?W.SeenTexture {
            var kind: X.S("RESOURCE_DIMENSION") = undefined;
            it.GetType(&kind);
            var what: W.SeenTexture = .{ .handle = @intFromPtr(it), .shape = .flat, .size = .{ .width = 0, .height = 1 } };
            if (X.is(kind, "RESOURCE_DIMENSION_TEXTURE1D")) {
                what.shape = .line;
                describeAs(X.I("Texture1D"), X.S("TEXTURE1D_DESC"), it, &what);
            } else if (X.is(kind, "RESOURCE_DIMENSION_TEXTURE2D")) {
                describeAs(X.ITexture, X.S("TEXTURE2D_DESC"), it, &what);
            } else if (X.is(kind, "RESOURCE_DIMENSION_TEXTURE3D")) {
                what.shape = .volume;
                describeAs(X.I("Texture3D"), X.S("TEXTURE3D_DESC"), it, &what);
            } else return null;
            return what;
        }

        fn describeAs(comptime ITexture: type, comptime Desc: type, it: *X.IResource, what: *W.SeenTexture) void {
            const t: *ITexture = @ptrCast(it);
            var desc: Desc = .{};
            t.GetDesc(&desc);
            what.size.width = desc.Width;
            if (@hasField(Desc, "Height")) what.size.height = desc.Height;
            if (@hasField(Desc, "Depth")) what.depth = desc.Depth;
            if (@hasField(Desc, "ArraySize")) what.layers = desc.ArraySize;
            if (@as(u32, @bitCast(desc.MiscFlags)) & X.is_cube != 0) what.shape = .cube;
            what.levels = desc.MipLevels;
            what.format = .from(gpu.dxgi.nameOf(desc.Format));
            what.formatNumber = @bitCast(@backingInt(desc.Format));
            what.target = @as(u32, @bitCast(desc.BindFlags)) & X.binds_target != 0;
            what.storage = @as(u32, @bitCast(desc.BindFlags)) & X.binds_storage != 0;
        }

        // Shaders

        fn madeShader(comptime stage: W.ShaderStage) fn (*Self, anytype, HRESULT) void {
            return struct {
                fn heard(d: *Self, a: anytype, hr: HRESULT) void {
                    if (!com.ok(hr) or root.isOurs()) return;
                    const out = a[a.len - 1] orelse return;
                    d.programs.add(@ptrCast(out.*), stage, @as([*]const u8, @ptrCast(a[1]))[0..a[2]]) catch {};
                }
            }.heard;
        }
    };
}
