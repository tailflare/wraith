//! Follows a game's D3D8 or D3D9 device to count, mark or capture draws.

const std = @import("std");
const os = @import("lib_os");
const hook = @import("host_hook");
const gpu = @import("lib_gpu");
const root = @import("../root.zig");
const Frame = @import("../Frame.zig");
const Program = @import("../Program.zig");
const api = @import("api.zig");
const Place = @import("Recorder.zig").Place;
const Textures = @import("../Textures.zig");
const W = @import("wraith").Wraith;

const com = os.com;
const log = std.log.scoped(.render);
const With = @import("../Taking.zig").With;
const n = gpu.d3d9.n;
const HRESULT = os.sys.Win32.Foundation.HRESULT;

/// Unused in D3D8, which has no queries.
const Clock = gpu.d3d9.Clock;

const Counter = os.atomic.Value(u32);
const none = Frame.none;

pub fn Uses(comptime which: api.Which) type {
    return struct {
        const Self = @This();
        const X = api.Api(which);
        const D = X.D;
        const Marks = @import("Marks.zig").Marks(which);
        const Recorder = @import("Recorder.zig").Recorder(which);
        const IDevice = X.IDevice;
        const ISurface = X.ISurface;
        const Its = if (X.is_8) gpu.d3d8 else gpu.d3d9;
        const Taking = @import("../Taking.zig").Taking(Clock, Its.Device, Spots);
        const Spots = Its.Spots;

        a: std.mem.Allocator,
        calls: Calls = .{},

        /// Set once a frame was shown. Only for the thread that shows frames.
        device: ?*IDevice = null,

        /// This frame's, then the last one's.
        draws: Counter = .init(0),

        last_draws: Counter = .init(0),

        /// Always 0, as there's no compute.
        last_dispatches: Counter = .init(0),

        /// Marked draws use this.
        flat: Marks.Flat = .{},

        /// Its lock also guards the fields below.
        taking: Taking,

        direct: Direct = .{},

        const Direct = @import("../Direct.zig").Direct(Self, Taking, void);

        const Calls = hook.Group(*Self, root.hooking, if (X.is_8) .{
            .DrawPrimitive = Drawn("DrawPrimitive"),
            .DrawIndexedPrimitive = Drawn("DrawIndexedPrimitive"),
            .DrawPrimitiveUP = Drawn("DrawPrimitiveUP"),
            .DrawIndexedPrimitiveUP = Drawn("DrawIndexedPrimitiveUP"),
            .SetRenderTarget = Before(IDevice, "SetRenderTarget", setsTargets),
            .Clear = Before(IDevice, "Clear", clears),
            .CopyRects = Before(IDevice, "CopyRects", copies),
            .UpdateTexture = Before(IDevice, "UpdateTexture", updatesTexture),
            .UnlockTexture = Unlocked(X.IFlat, "UnlockRect"),
            .UnlockVolume = Unlocked(X.IVolume, "UnlockBox"),
            .UnlockCube = Unlocked(X.ICube, "UnlockRect"),
            .UnlockSurface = Unlocked(ISurface, "UnlockRect"),
        } else .{
            .DrawPrimitive = Drawn("DrawPrimitive"),
            .DrawIndexedPrimitive = Drawn("DrawIndexedPrimitive"),
            .DrawPrimitiveUP = Drawn("DrawPrimitiveUP"),
            .DrawIndexedPrimitiveUP = Drawn("DrawIndexedPrimitiveUP"),
            .SetRenderTarget = Before(IDevice, "SetRenderTarget", setsTarget),
            .SetDepthStencilSurface = Before(IDevice, "SetDepthStencilSurface", setsTarget),
            .Clear = Before(IDevice, "Clear", clears),
            .ColorFill = Before(IDevice, "ColorFill", fills),
            .StretchRect = Before(IDevice, "StretchRect", stretches),
            .UpdateSurface = Before(IDevice, "UpdateSurface", updatesSurface),
            .UpdateTexture = Before(IDevice, "UpdateTexture", updatesTexture),
            .GetRenderTargetData = Before(IDevice, "GetRenderTargetData", reads),
            .UnlockTexture = Unlocked(X.IFlat, "UnlockRect"),
            .UnlockVolume = Unlocked(X.IVolume, "UnlockBox"),
            .UnlockCube = Unlocked(X.ICube, "UnlockRect"),
            .UnlockSurface = Unlocked(ISurface, "UnlockRect"),
            .D3DPERF_BeginEvent = Around("D3DPERF_BeginEvent", @typeInfo(D.D3DPERF_BeginEvent_fn).pointer.child, beginsEvent),
            .D3DPERF_EndEvent = Around("D3DPERF_EndEvent", @typeInfo(D.D3DPERF_EndEvent_fn).pointer.child, endsEvent),
        });

        const on_device = if (X.is_8) .{
            "DrawPrimitive", "DrawIndexedPrimitive", "DrawPrimitiveUP", "DrawIndexedPrimitiveUP", "SetRenderTarget", "Clear", "CopyRects", "UpdateTexture",
        } else .{
            "DrawPrimitive", "DrawIndexedPrimitive", "DrawPrimitiveUP", "DrawIndexedPrimitiveUP", "SetRenderTarget", "SetDepthStencilSurface",
            "Clear",         "ColorFill",            "StretchRect",     "UpdateSurface",          "UpdateTexture",   "GetRenderTargetData",
        };

        fn FnOf(comptime I: type, comptime name: []const u8) type {
            return @typeInfo(@FieldType(I.VTable, name)).pointer.child;
        }

        /// Runs `heard` before each call.
        fn Before(comptime I: type, comptime name: []const u8, comptime heard: anytype) type {
            return Around(@typeName(I) ++ name, FnOf(I, name), heard);
        }

        fn Around(comptime name: []const u8, comptime F: type, comptime heard: anytype) type {
            return hook.Around("uses " ++ name, *Self, F, struct {
                fn call(u: *Self, original: anytype, a: anytype) @typeInfo(F).@"fn".return_type.? {
                    if (!root.isOurs()) heard(u, a);
                    return @call(.auto, original, a);
                }
            }.call);
        }

        fn Unlocked(comptime I: type, comptime name: []const u8) type {
            return hook.Heard("uses " ++ @typeName(I) ++ name, *Self, FnOf(I, name), struct {
                fn heard(u: *Self, a: anytype, hr: HRESULT) void {
                    if (com.ok(hr) and !root.isOurs()) u.unlocked(I, @ptrCast(a[0]));
                }
            }.heard);
        }

        fn Drawn(comptime name: []const u8) type {
            return hook.Around("uses " ++ @typeName(IDevice) ++ name, *Self, FnOf(IDevice, name), struct {
                fn call(u: *Self, original: anytype, a: anytype) HRESULT {
                    return if (root.isOurs()) @call(.auto, original, a) else u.drawn(original, a, name);
                }
            }.call);
        }

        pub fn init(a: std.mem.Allocator) Self {
            return .{ .a = a, .taking = .{ .a = a } };
        }

        pub fn of(u: *Self) *Recorder {
            return @alignCast(@fieldParentPtr("uses", u));
        }

        /// False if a call is stuck.
        pub fn close(u: *Self) bool {
            if (!u.calls.close()) return false;
            u.taking.stop();
            u.forget();
            u.flat.drop();
            return true;
        }

        /// Each frame, on the thread that shows it.
        pub fn step(u: *Self, device: *IDevice) void {
            u.last_draws.store(u.draws.swap(0, .monotonic), .monotonic);
            u.device = device;
            {
                u.taking.lock.lock();
                defer u.taking.lock.unlock();
                if (u.directOf(device)) |l| {
                    l.endRun(u, {});
                    l.copyAfter(u, {}, 0);
                }
            }
            u.taking.endFrame();
            if (!u.taking.isOn()) u.forget();
            const marked = root.getMarked();
            if (marked != null and marked.?.how == .highlight) u.flat.ready(device) else u.flat.drop();
            if (marked != null or root.counting.load(.monotonic) or Textures.matching.load(.monotonic) or root.previewed.load(.monotonic) != 0 or u.taking.isOn()) u.follow() else _ = u.calls.leave();
        }

        fn follow(u: *Self) void {
            const device = u.device orelse return;
            inline for (on_device) |name| u.calls.find(u, name, @intFromPtr(@field(device.vtbl, name)));
            u.calls.enter(u);
        }

        /// Hooks the functions in the DLL at `base` that games name draws with.
        pub fn findNames(u: *Self, base: usize) void {
            inline for (.{ "D3DPERF_BeginEvent", "D3DPERF_EndEvent" }) |name| if (os.module.findExport(base, name)) |at| u.calls.find(u, name, at);
        }

        /// Each kind of texture has its own unlock function.
        pub fn findUnlock(u: *Self, it: *X.ITexture) void {
            switch (it.GetType()) {
                .D3DRTYPE_TEXTURE => {
                    const t: *X.IFlat = @ptrCast(it);
                    u.calls.find(u, "UnlockTexture", @intFromPtr(t.vtbl.UnlockRect));
                    // It can also be filled through its levels
                    var level: *ISurface = undefined;
                    if (!com.ok(t.GetSurfaceLevel(0, &level))) return;
                    defer com.release(level);
                    u.findUnlockSurface(level);
                },
                .D3DRTYPE_VOLUMETEXTURE => u.calls.find(u, "UnlockVolume", @intFromPtr(@as(*X.IVolume, @ptrCast(it)).vtbl.UnlockBox)),
                .D3DRTYPE_CUBETEXTURE => u.calls.find(u, "UnlockCube", @intFromPtr(@as(*X.ICube, @ptrCast(it)).vtbl.UnlockRect)),
                else => {},
            }
        }

        pub fn findUnlockSurface(u: *Self, surface: *ISurface) void {
            u.calls.find(u, "UnlockSurface", @intFromPtr(surface.vtbl.UnlockRect));
        }

        // Capturing a frame

        pub fn take(u: *Self, clock: ?*Clock, device: ?*Its.Device, with: With) gpu.Failure!bool {
            if (u.taking.isAny()) return false;
            u.forget();
            const its = if (clock) |c| (if (c.begin()) |_| c else |_| null) else null;
            if (!try u.taking.start(its, device, with)) return false;
            u.follow();
            return true;
        }

        /// Stops all use of the clock and device it was given.
        pub fn dropClock(u: *Self) void {
            u.taking.stop();
            _ = u.calls.leave();
            u.forget();
        }

        /// Drops what was recorded for a frame no longer being captured.
        fn forget(u: *Self) void {
            u.taking.lock.lock();
            defer u.taking.lock.unlock();
            u.direct.clear(u.a);
        }

        /// Null if `device` doesn't show the frame being captured. Needs `taking.lock`.
        fn directOf(u: *Self, device: *IDevice) ?*Direct {
            if (!u.taking.isOn() or u.device != device) return null;
            u.direct.frame = u.taking.frame orelse return null;
            return &u.direct;
        }

        pub fn copyOf(u: *Self, s: *Taking.Saving, _: void, t: *const W.DrawnTarget, why: *gpu.Unsupported) gpu.Error!*gpu.Shared {
            // The device can only be used on that thread
            if (os.thread.currentId() != s.thread) return error.Failed;
            const held = u.of().seen.hold(t.handle) orelse return error.Failed;
            defer held.drop();
            _ = root.ours.enter();
            defer _ = root.ours.leave();
            return s.device.share(.{ .handle = t.handle, .states = .{ .all = .{ .access = 0 } } }, .{ .level = .{ .at = t.level }, .layer = t.layer }, why);
        }

        // The game's names

        fn beginsEvent(u: *Self, a: anytype) void {
            if (!u.taking.isOn()) return;
            u.taking.lock.lock();
            defer u.taking.lock.unlock();
            const l = u.directOf(u.device orelse return) orelse return;
            l.pushWide(u.a, std.mem.span(a[1])) catch l.lose();
        }

        fn endsEvent(u: *Self, _: anytype) void {
            if (!u.taking.isOn()) return;
            u.taking.lock.lock();
            defer u.taking.lock.unlock();
            u.direct.pop(u.a);
        }

        // Targets

        fn setsTarget(u: *Self, a: anytype) void {
            if (!root.counting.load(.monotonic)) return;
            const d = u.of();
            if (d.seeSurface(a[a.len - 1] orelse return)) |at| _ = d.seen.used(at.handle);
        }

        fn setsTargets(u: *Self, a: anytype) void {
            if (!root.counting.load(.monotonic)) return;
            const d = u.of();
            for ([_]?*ISurface{ a[1], a[2] }) |surface| if (d.seeSurface(surface orelse continue)) |at| {
                _ = d.seen.used(at.handle);
            }
        }

        fn targetOf(d: *Recorder, surface: *ISurface, is_depth: bool) ?W.DrawnTarget {
            const at = d.seeSurface(surface) orelse return null;
            const what, _ = d.seen.describe(at.handle) orelse return null;
            const by: u5 = @intCast(at.level);
            return .{
                .handle = at.handle,
                .size = .{ .width = @max(what.size.width >> by, 1), .height = @max(what.size.height >> by, 1) },
                .level = at.level,
                .format = what.format,
                .depth = is_depth,
            };
        }

        const most_targets = if (X.is_8) 1 else 4;

        const Targets = [most_targets + 1]W.DrawnTarget;

        /// The targets set now, written to `out`: colors, depth, or both.
        fn intoNow(d: *Recorder, device: *IDevice, out: *Targets, colors: bool, depth: bool) []const W.DrawnTarget {
            var count: usize = 0;
            if (colors) for (0..most_targets) |i| {
                const surface = X.targetOn(device, @intCast(i)) orelse continue;
                defer com.release(surface);
                out[count] = targetOf(d, surface, false) orelse continue;
                count += 1;
            }
            var surface: *ISurface = undefined;
            if (depth and com.ok(device.GetDepthStencilSurface(&surface))) {
                defer com.release(surface);
                if (targetOf(d, surface, true)) |t| {
                    out[count] = t;
                    count += 1;
                }
            }
            return out[0..count];
        }

        // Commands other than draws

        fn moves(u: *Self, on: anytype, it: W.DrawnCommand, targets: []const W.DrawnTarget, read: ?Place, written: ?Place) void {
            u.taking.lock.lock();
            defer u.taking.lock.unlock();
            const l = u.directOf(@ptrCast(on)) orelse return;
            l.noteMove(u, {}, it, targets, read, written) catch l.lose();
        }

        fn clears(u: *Self, a: anytype) void {
            if (!u.taking.isOn()) return;
            var targets: Targets = undefined;
            const what: u32 = a[3];
            const into = intoNow(u.of(), @ptrCast(a[0]), &targets, what & n(D.D3DCLEAR_TARGET) != 0, what & (n(D.D3DCLEAR_ZBUFFER) | n(D.D3DCLEAR_STENCIL)) != 0);
            u.moves(a[0], .{ .kind = .clear, .name = .from("Clear") }, into, null, null);
        }

        fn wroteSurface(u: *Self, surface: *ISurface) ?Place {
            const d = u.of();
            const at = d.seeSurface(surface) orelse return null;
            d.seen.wrote(at.handle);
            return at;
        }

        fn fills(u: *Self, a: anytype) void {
            _ = u.wroteSurface(a[1]);
            if (!u.taking.isOn()) return;
            const into = targetOf(u.of(), a[1], false) orelse return;
            u.moves(a[0], .{ .kind = .clear, .name = .from("ColorFill") }, &.{into}, null, null);
        }

        fn copies(u: *Self, a: anytype) void {
            const to = u.wroteSurface(a[4] orelse return);
            if (u.taking.isOn()) u.moves(a[0], .{ .kind = .copy, .name = .from("CopyRects") }, &.{}, u.of().seeSurface(a[1] orelse return), to);
        }

        fn stretches(u: *Self, a: anytype) void {
            const to = u.wroteSurface(a[3]);
            if (!u.taking.isOn()) return;
            const resolves = isMultisampled(a[1]) and !isMultisampled(a[3]);
            u.moves(a[0], .{ .kind = if (resolves) .resolve else .copy, .name = .from("StretchRect") }, &.{}, u.of().seeSurface(a[1]), to);
        }

        fn isMultisampled(surface: *ISurface) bool {
            var desc: D.D3DSURFACE_DESC = .{};
            return com.ok(surface.GetDesc(&desc)) and desc.MultiSampleType != .D3DMULTISAMPLE_NONE;
        }

        fn updatesSurface(u: *Self, a: anytype) void {
            const to = u.wroteSurface(a[3]);
            if (u.taking.isOn()) u.moves(a[0], .{ .kind = .copy, .name = .from("UpdateSurface") }, &.{}, u.of().seeSurface(a[1]), to);
        }

        fn updatesTexture(u: *Self, a: anytype) void {
            const d = u.of();
            const to = d.seeTexture(@as(?*X.ITexture, a[2]) orelse return) orelse return;
            d.seen.wrote(to);
            if (!u.taking.isOn()) return;
            const from = d.seeTexture(@as(?*X.ITexture, a[1]) orelse return) orelse return;
            u.moves(a[0], .{ .kind = .copy, .name = .from("UpdateTexture") }, &.{}, .{ .handle = from }, .{ .handle = to });
        }

        fn reads(u: *Self, a: anytype) void {
            const to = u.wroteSurface(a[2]);
            if (u.taking.isOn()) u.moves(a[0], .{ .kind = .copy, .name = .from("GetRenderTargetData") }, &.{}, u.of().seeSurface(a[1]), to);
        }

        fn unlocked(u: *Self, comptime I: type, it: *I) void {
            // Different kinds can share the function's code
            const kind: D.D3DRESOURCETYPE = switch (I) {
                ISurface => .D3DRTYPE_SURFACE,
                X.IFlat => .D3DRTYPE_TEXTURE,
                X.IVolume => .D3DRTYPE_VOLUMETEXTURE,
                else => .D3DRTYPE_CUBETEXTURE,
            };
            if (X.is_8 and I == ISurface) {
                // Only D3D8 surfaces have this interface
                const surface = com.query(ISurface, it) orelse return;
                defer com.release(surface);
                _ = u.wroteSurface(surface);
                return;
            }
            if (it.GetType() != kind) return;
            if (I == ISurface) _ = u.wroteSurface(it) else u.of().seen.wrote(@intFromPtr(it));
        }

        // Drawing

        /// Read for each draw, as a state block can change it all. Holds references.
        const Bound = struct {
            vertex: X.Vertex,
            pixel: X.Pixel,

            /// Vertex, then pixel. Null for fixed-function.
            programs: [2]?*Program = @splat(null),

            fn now(d: *Recorder, device: *IDevice) Bound {
                var b: Bound = .{ .vertex = X.vertexOn(device), .pixel = X.pixelOn(device) };
                b.programs = .{ d.seeShader(device, .vertex, b.vertex), d.seeShader(device, .pixel, b.pixel) };
                return b;
            }

            fn drop(b: *const Bound) void {
                X.drop(b.vertex);
                X.drop(b.pixel);
            }

            fn has(b: *const Bound, handle: u64) bool {
                return handle != 0 and (X.handleOf(.vertex, b.vertex) == handle or X.handleOf(.pixel, b.pixel) == handle);
            }

            /// The vertex shader is model 3, which only works with a model 3 pixel shader.
            fn isNewer(b: *const Bound) bool {
                if (X.is_8) return false;
                const p = b.programs[0] orelse return false;
                const code = p.stages[0].code orelse return false;
                return code.bytes.len >= 4 and std.mem.readInt(u32, code.bytes[0..4], .little) & 0xFFFF >= 0x0300;
            }

            /// Some may come twice.
            fn eachTexture(b: *const Bound, d: *Recorder, device: *IDevice, to: anytype) !void {
                if (X.handleOf(.pixel, b.pixel) == 0) {
                    for (0..8) |stage| {
                        // The fixed-function pipeline stops at the first disabled stage. A pure device can't be asked
                        var op: u32 = 0;
                        if (com.ok(device.GetTextureStageState(@intCast(stage), .D3DTSS_COLOROP, &op)) and op == n(D.D3DTEXTUREOP.D3DTOP_DISABLE)) break;
                        try giveOne(d, device, .pixel, @intCast(stage), to);
                    }
                } else try giveStage(d, device, .pixel, b.programs[1], to);
                if (!X.is_8 and b.vertex != null) try giveStage(d, device, .vertex, b.programs[0], to);
            }

            fn giveStage(d: *Recorder, device: *IDevice, comptime stage: W.ShaderStage, program: ?*Program, to: anytype) !void {
                const count = if (stage == .pixel) X.pixel_stages else X.vertex_stages;
                const code = if (program) |p| p.stages[0].code else null;
                // Use every stage if the code doesn't say
                const its = (if (code) |c| c.bindings else null) orelse {
                    for (0..count) |i| try giveOne(d, device, stage, @intCast(i), to);
                    return;
                };
                for (its) |x| if (x.first < count) try giveOne(d, device, stage, x.first, to);
            }

            fn giveOne(d: *Recorder, device: *IDevice, stage: W.ShaderStage, register: u32, to: anytype) !void {
                const t = X.textureAt(device, if (stage == .pixel) register else X.first_vertex + register) orelse return;
                defer com.release(t);
                if (d.seeTexture(t)) |handle| try to.add(handle, stage, register);
            }
        };

        const Handles = struct {
            all: [X.stages.len]u64 = undefined,
            len: usize = 0,

            fn add(h: *Handles, handle: u64, _: W.ShaderStage, _: u32) error{}!void {
                h.all[h.len] = handle;
                h.len += 1;
            }
        };

        const Noting = struct {
            f: *Frame,

            fn add(x: Noting, handle: u64, stage: W.ShaderStage, register: u32) !void {
                try x.f.textures.append(x.f.arena.allocator(), .{ .handle = handle, .stage = .from(stage), .register = register });
            }
        };

        fn drawn(u: *Self, original: anytype, a: anytype, comptime name: []const u8) HRESULT {
            const device: *IDevice = @ptrCast(a[0]);
            _ = u.draws.fetchAdd(1, .monotonic);
            const marked = root.getMarked();
            const is_counted = root.counting.load(.monotonic);
            const looks = is_counted or Textures.matching.load(.monotonic) or (marked != null and marked.?.what == .texture);
            if (!looks and marked == null and !u.taking.isOn()) return @call(.auto, original, a);
            const d = u.of();
            const b: Bound = .now(d, device);
            defer b.drop();
            if (is_counted) d.programs.drew(&b.programs);
            var textures: Handles = .{};
            if (looks) {
                b.eachTexture(d, device, &textures) catch |err| switch (err) {};
                d.seen.drewWith(textures.all[0..textures.len]);
            }
            if (u.taking.isOn()) u.noteDrawn(device, &b, countOf(device, a, name), Again(@TypeOf(original), @TypeOf(a)){ .original = original, .a = a });
            const m = marked orelse return @call(.auto, original, a);
            const is_there = switch (m.what) {
                .pipeline => b.has(m.handle),
                .texture => std.mem.findScalar(u64, textures.all[0..textures.len], m.handle) != null,
            };
            if (!is_there) return @call(.auto, original, a);
            if (m.how == .hide) return os.sys.Win32.Foundation.S_OK;
            _ = root.ours.enter();
            defer _ = root.ours.leave();
            if (m.what == .texture) if (u.flat.takeTexture(device)) |flat| {
                defer com.release(flat);
                var shown: Marks.Shown = .{};
                if (shown.show(d, device, m.handle, @ptrCast(flat))) {
                    defer shown.putBack(device);
                    return @call(.auto, original, a);
                }
            }
            // Ours can't replace the texture here
            const flat = u.flat.takeShader(device, b.isNewer()) orelse return @call(.auto, original, a);
            defer X.drop(flat);
            _ = device.SetPixelShader(flat);
            defer _ = device.SetPixelShader(b.pixel);
            return @call(.auto, original, a);
        }

        fn countOf(device: *IDevice, a: anytype, comptime name: []const u8) W.DrawnCommand {
            const is_indexed = comptime std.mem.startsWith(u8, name, "DrawIndexed");
            // The last arguments are the game's own vertices and indices
            const primitives: u32 = if (comptime std.mem.eql(u8, name, "DrawPrimitive")) a[3] else if (comptime std.mem.eql(u8, name, "DrawIndexedPrimitive")) a[if (X.is_8) 5 else 6] else if (is_indexed) a[4] else a[2];
            var it: W.DrawnCommand = .{ .kind = .draw, .name = .from(name), .instances = 1 };
            const kind: D.D3DPRIMITIVETYPE = a[1];
            it.count = switch (kind) {
                .D3DPT_POINTLIST => primitives,
                .D3DPT_LINELIST => primitives *| 2,
                .D3DPT_LINESTRIP => primitives +| 1,
                .D3DPT_TRIANGLELIST => primitives *| 3,
                else => primitives +| 2,
            };
            if (X.is_8) return it;
            var often: u32 = 0;
            if (is_indexed and com.ok(device.GetStreamSourceFreq(0, &often)) and often & n(D.D3DSTREAMSOURCE_INDEXEDDATA) != 0) it.instances = often & 0x3FFF_FFFF;
            return it;
        }

        fn Again(comptime Original: type, comptime Args: type) type {
            return struct {
                original: Original,
                a: Args,

                pub fn run(x: @This()) void {
                    _ = @call(.auto, x.original, x.a);
                }
            };
        }

        fn noteDrawn(u: *Self, device: *IDevice, b: *const Bound, it: W.DrawnCommand, again: anytype) void {
            u.taking.lock.lock();
            defer u.taking.lock.unlock();
            const l = u.directOf(device) orelse return;
            u.addDrawn(l, device, b, it, again) catch l.lose();
        }

        fn addDrawn(u: *Self, l: *Direct, device: *IDevice, b: *const Bound, given: W.DrawnCommand, again: anytype) !void {
            const d = u.of();
            const f = l.frame.?;
            var it = given;
            var parts: [2]*const Program = undefined;
            var count: usize = 0;
            for (b.programs) |p| if (p) |x| {
                parts[count] = x;
                count += 1;
            }
            if (count != 0) it.pipeline = parts[count - 1].handle;
            const first = f.textures.items.len;
            try b.eachTexture(d, device, Noting{ .f = f });
            var targets: Targets = undefined;
            const c = try l.note(u, {}, it, intoNow(d, device, &targets, true, true), first);
            c.program = try f.programOf(parts[0..count]);
            c.state = stateOf(device);
            if (u.taking.spots) |s| {
                // End the run, so this isn't in the earlier draws' time
                l.endRun(u, {});
                c.spots = spotsOf(s, device, again);
            }
            l.time(u, {});
        }

        fn spotsOf(s: *Spots, device: *IDevice, again: anytype) Frame.Spots {
            _ = root.ours.enter();
            defer _ = root.ours.leave();
            const it = s.add(again) catch |err| {
                if (err != error.Unsupported) log.debug("can't tell where a draw writes: {t}", .{err});
                return .{};
            };
            var v: (if (X.is_8) D.D3DVIEWPORT8 else D.D3DVIEWPORT9) = .{};
            // A pure device can't be asked
            if (!com.ok(device.GetViewport(&v))) v = .{ .Width = it.width, .Height = it.height };
            return .{ .draw = it.draw, .size = .{ it.width, it.height }, .view = .{ .x = @floatFromInt(v.X), .y = @floatFromInt(v.Y), .width = @floatFromInt(v.Width), .height = @floatFromInt(v.Height) } };
        }

        /// Null for a pure device, which can't be asked.
        fn stateOf(device: *IDevice) ?W.DrawState {
            const get = struct {
                fn get(on: *IDevice, what: D.D3DRENDERSTATETYPE) ?u32 {
                    var out: u32 = 0;
                    return if (com.ok(on.GetRenderState(what, &out))) out else null;
                }
            }.get;
            const cull = get(device, .D3DRS_CULLMODE) orelse return null;
            const tests = (get(device, .D3DRS_ZENABLE) orelse return null) != 0;
            return .{
                // D3D9 names the winding it culls, and clockwise is the front
                .cull = if (cull == n(D.D3DCULL.D3DCULL_CW)) .front else if (cull == n(D.D3DCULL.D3DCULL_CCW)) .back else .none,
                .wireframe = get(device, .D3DRS_FILLMODE) == n(D.D3DFILLMODE.D3DFILL_WIREFRAME),
                .depth = if (tests) .from(Program.comparisonOf(@bitCast(get(device, .D3DRS_ZFUNC) orelse 0))) else .none,
                .writesDepth = tests and (get(device, .D3DRS_ZWRITEENABLE) orelse 0) != 0,
                .stencil = (get(device, .D3DRS_STENCILENABLE) orelse 0) != 0,
                .blends = (get(device, .D3DRS_ALPHABLENDENABLE) orelse 0) != 0,
            };
        }
    };
}
