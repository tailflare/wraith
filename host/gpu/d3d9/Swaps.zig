//! Sets our textures in place of the game's. Hooked only while some are replaced.

const std = @import("std");
const os = @import("lib_os");
const hook = @import("host_hook");
const gpu = @import("lib_gpu");
const root = @import("../root.zig");
const api = @import("api.zig");
const Replaced = @import("../Replaced.zig");

const com = os.com;
const HRESULT = os.sys.Win32.Foundation.HRESULT;

pub fn Swaps(comptime which: api.Which) type {
    return struct {
        const Self = @This();
        const X = api.Api(which);
        const D = X.D;
        const Recorder = @import("Recorder.zig").Recorder(which);
        const IDevice = X.IDevice;
        const ITexture = X.ITexture;

        /// Has `Capture` and `Apply`. In D3D8 they're on the device, as its blocks are only numbers.
        const IBlock = if (X.is_8) IDevice else D.IDirect3DStateBlock9;

        calls: Calls = .{},

        device: ?*IDevice = null,

        /// `Replaced.changes`, as of the last update.
        applied: u32 = 0,

        /// The game is recording a state block, so what it sets doesn't go to the device.
        is_recording: os.atomic.Value(bool) = .init(false),

        const Calls = hook.Group(*Self, root.hooking, if (X.is_8) .{
            .SetTexture = Of(IDevice, "SetTexture", set),
            .BeginStateBlock = Of(IDevice, "BeginStateBlock", begins),
            .EndStateBlock = Of(IDevice, "EndStateBlock", ends),
            .CreateStateBlock = Of(IDevice, "CreateStateBlock", creates),
            .CaptureStateBlock = Of(IDevice, "CaptureStateBlock", captures),
            .ApplyStateBlock = Of(IDevice, "ApplyStateBlock", applies),
        } else .{
            .SetTexture = Of(IDevice, "SetTexture", set),
            .BeginStateBlock = Of(IDevice, "BeginStateBlock", begins),
            .EndStateBlock = Of(IDevice, "EndStateBlock", ends),
            .CreateStateBlock = Of(IDevice, "CreateStateBlock", creates),
            .Capture = Of(IBlock, "Capture", captures),
            .Apply = Of(IBlock, "Apply", applies),
        });

        fn Of(comptime I: type, comptime name: []const u8, comptime call: anytype) type {
            return hook.Around("swaps " ++ @typeName(I) ++ name, *Self, @typeInfo(@FieldType(I.VTable, name)).pointer.child, struct {
                fn run(s: *Self, original: anytype, a: anytype) HRESULT {
                    return if (root.isOurs()) @call(.auto, original, a) else call(s, original, a);
                }
            }.run);
        }

        fn of(s: *Self) *Recorder {
            return @alignCast(@fieldParentPtr("swaps", s));
        }

        pub fn leave(s: *Self) void {
            _ = s.calls.leave();
            s.letGo();
        }

        /// False if a call is stuck.
        pub fn close(s: *Self) bool {
            const is_clear = s.calls.close();
            s.letGo();
            return is_clear;
        }

        fn letGo(s: *Self) void {
            s.of().seen.replaced.letGo(true);
            s.device = null;
        }

        /// Each frame, on the thread that shows it.
        pub fn step(s: *Self, device: *IDevice) void {
            const replaced = &s.of().seen.replaced;
            if (s.device != device) s.letGo();
            const changes = replaced.changes.load(.acquire);
            if (replaced.isAny()) {
                if (s.device != device) s.find(device);
                s.device = device;
                s.calls.enter(s);
                // The game may never set them again
                if (changes != s.applied) s.setAll(device, true);
            }
            s.applied = changes;
            replaced.sweep(true);
            if (!replaced.isAny()) {
                _ = s.calls.leave();
                s.is_recording.store(false, .monotonic);
            }
        }

        fn find(s: *Self, device: *IDevice) void {
            inline for (.{ "SetTexture", "BeginStateBlock", "EndStateBlock", "CreateStateBlock" } ++ (if (X.is_8) .{ "CaptureStateBlock", "ApplyStateBlock" } else .{})) |name| s.calls.find(s, name, @intFromPtr(@field(device.vtbl, name)));
            if (X.is_8) return;
            // Make a state block of ours to find the functions of the game's
            _ = root.ours.enter();
            defer _ = root.ours.leave();
            var block: *IBlock = undefined;
            if (!com.ok(device.CreateStateBlock(.D3DSBT_PIXELSTATE, &block))) return;
            defer com.release(block);
            inline for (.{ "Capture", "Apply" }) |name| s.calls.find(s, name, @intFromPtr(@field(block.vtbl, name)));
        }

        /// Puts the game's back if `shows` is false.
        fn setAll(s: *Self, device: *IDevice, shows: bool) void {
            _ = root.ours.enter();
            defer _ = root.ours.leave();
            const seen = &s.of().seen;
            for (X.stages) |stage| {
                const t = X.textureAt(device, stage) orelse continue;
                defer com.release(t);
                const now = @intFromPtr(t);
                const handle = seen.replaced.theirs(now);
                if (shows) if (s.oursFor(device, handle, t)) |ours| {
                    defer ours.one.release();
                    if (ours.texture != t) _ = device.SetTexture(stage, ours.texture);
                    continue;
                }
                if (handle == now) continue;
                const held = seen.hold(handle) orelse continue;
                defer held.drop();
                _ = device.SetTexture(stage, @ptrFromInt(@as(usize, @intCast(handle))));
            }
        }

        /// `texture` is valid until `one` is released.
        const Ours = struct { one: *Replaced.One, texture: *ITexture };

        /// `t` is the texture that's set, the game's or ours.
        fn oursFor(s: *Self, device: *IDevice, handle: u64, t: *ITexture) ?Ours {
            const one = s.of().seen.replaced.get(handle) orelse return null;
            // A shader only takes the kind of texture it's written for
            if (t.GetType() == .D3DRTYPE_TEXTURE) if (one.object(false, device, make)) |o| return .{ .one = one, .texture = @ptrFromInt(@as(usize, @intCast(o.bound))) };
            one.release();
            return null;
        }

        fn set(s: *Self, original: anytype, a: anytype) HRESULT {
            const t = a[2] orelse return @call(.auto, original, a);
            if (s.is_recording.load(.monotonic)) return @call(.auto, original, a);
            const ours = s.oursFor(@ptrCast(a[0]), @intFromPtr(t), t) orelse return @call(.auto, original, a);
            defer ours.one.release();
            var with = a;
            with[2] = ours.texture;
            return @call(.auto, original, with);
        }

        // State blocks record the game's textures, and ours are set again after one is applied

        fn begins(s: *Self, original: anytype, a: anytype) HRESULT {
            const hr = @call(.auto, original, a);
            if (com.ok(hr)) s.is_recording.store(true, .monotonic);
            return hr;
        }

        fn ends(s: *Self, original: anytype, a: anytype) HRESULT {
            s.is_recording.store(false, .monotonic);
            return @call(.auto, original, a);
        }

        fn creates(s: *Self, original: anytype, a: anytype) HRESULT {
            const device: *IDevice = @ptrCast(a[0]);
            s.setAll(device, false);
            defer s.setAll(device, true);
            return @call(.auto, original, a);
        }

        fn captures(s: *Self, original: anytype, a: anytype) HRESULT {
            const device = deviceOf(@ptrCast(a[0])) orelse return @call(.auto, original, a);
            defer com.release(device);
            s.setAll(device, false);
            defer s.setAll(device, true);
            return @call(.auto, original, a);
        }

        fn applies(s: *Self, original: anytype, a: anytype) HRESULT {
            const hr = @call(.auto, original, a);
            const device = deviceOf(@ptrCast(a[0])) orelse return hr;
            defer com.release(device);
            s.setAll(device, true);
            return hr;
        }

        /// The caller releases it.
        fn deviceOf(block: *IBlock) ?*IDevice {
            if (X.is_8) {
                com.addRef(block);
                return block;
            }
            var out: *IDevice = undefined;
            return if (com.ok(block.GetDevice(&out))) out else null;
        }

        fn make(device: *IDevice, pixels: *const Replaced.Picture, _: bool) ?Replaced.Object {
            _ = root.ours.enter();
            defer _ = root.ours.leave();
            const t = makeTexture(device, pixels) orelse return null;
            return .{ .handle = @intFromPtr(t), .bound = @intFromPtr(t), .free = free };
        }

        fn free(o: Replaced.Object) void {
            com.release(@ptrFromInt(@as(usize, @intCast(o.bound))));
        }

        /// Survives a device reset.
        pub fn makeTexture(device: *IDevice, pixels: *const gpu.Picture) ?*X.IFlat {
            const format: D.D3DFORMAT = @fromBackingInt(@bitCast(gpu.d3d9.format.numberOf(pixels.format) orelse return null));
            // Ex devices have no managed pool, but their default pool survives resets
            const t = makeSized(device, pixels, format, 0, .D3DPOOL_MANAGED) orelse (if (X.is_8) null else makeSized(device, pixels, format, gpu.d3d9.n(D.D3DUSAGE_DYNAMIC), .D3DPOOL_DEFAULT)) orelse return null;
            if (fill(t, pixels)) return t;
            com.release(t);
            return null;
        }

        fn makeSized(device: *IDevice, pixels: *const gpu.Picture, format: D.D3DFORMAT, usage: u32, pool: D.D3DPOOL) ?*X.IFlat {
            return X.makeTexture(device, pixels.width, pixels.height, pixels.levels, usage, format, pool);
        }

        fn fill(t: *X.IFlat, pixels: *const gpu.Picture) bool {
            var levels = pixels.each();
            var i: u32 = 0;
            while (levels.next()) |l| : (i += 1) {
                var locked: D.D3DLOCKED_RECT = .{};
                if (!com.ok(t.LockRect(i, &locked, null, 0))) return false;
                defer _ = t.UnlockRect(i);
                const to: [*]u8 = @ptrCast(locked.pBits.?);
                for (0..l.rows) |y| @memcpy(to[y * @as(usize, @intCast(locked.Pitch)) ..][0..l.row], l.bytes[y * l.row ..][0..l.row]);
            }
            return true;
        }
    };
}
