//! What marked draws are drawn with, and the game's state to put back.

const std = @import("std");
const os = @import("lib_os");
const root = @import("../root.zig");
const api = @import("api.zig");

const com = os.com;
const log = std.log.scoped(.render);

pub fn Marks(comptime which: api.Which) type {
    return struct {
        const X = api.Api(which);
        const Recorder = @import("Recorder.zig").Recorder(which);
        const Swaps = @import("Swaps.zig").Swaps(which);
        const IDevice = X.IDevice;
        const ITexture = X.ITexture;

        /// The game's textures that ours replaced, to put back.
        pub const Shown = struct {
            all: [X.stages.len]?*ITexture = @splat(null),

            /// False if it isn't set anywhere that works.
            pub fn show(s: *Shown, d: *Recorder, device: *IDevice, handle: u64, ours: *ITexture) bool {
                var is_any = false;
                for (X.stages, &s.all) |stage, *theirs| {
                    const t = X.textureAt(device, stage) orelse continue;
                    // A shader only takes the kind of texture it's written for
                    if (d.seeTexture(t) != handle or t.GetType() != .D3DRTYPE_TEXTURE) {
                        com.release(t);
                        continue;
                    }
                    theirs.* = t;
                    _ = device.SetTexture(stage, ours);
                    is_any = true;
                }
                return is_any;
            }

            pub fn putBack(s: *const Shown, device: *IDevice) void {
                for (X.stages, s.all) |stage, theirs| if (theirs) |t| {
                    _ = device.SetTexture(stage, t);
                    com.release(t);
                }
            }
        };

        /// Our texture and pixel shaders, all magenta. A game can draw on any thread.
        pub const Flat = struct {
            lock: os.sync.Mutex = .{},

            /// The device they were made on, even if that failed.
            device: ?*IDevice = null,

            texture: ?*X.IFlat = null,

            /// For shader models 2 and 3, as 3's vertex and pixel shaders only work together. D3D8 only has the first, for model 1.
            shaders: [2]X.Pixel = @splat(none),

            const none: X.Pixel = if (X.is_8) 0 else null;

            pub fn ready(f: *Flat, device: *IDevice) void {
                f.lock.lock();
                defer f.lock.unlock();
                if (f.device == device) return;
                f.clear();
                f.device = device;
                _ = root.ours.enter();
                defer _ = root.ours.leave();
                f.texture = makeTexture(device);
                if (X.is_8) {
                    f.shaders[0] = makeShader(device, 0xFFFF0101);
                    // Needed to delete the shader
                    com.addRef(device);
                } else for (&f.shaders, [_]u32{ 0xFFFF0200, 0xFFFF0300 }) |*to, version| to.* = makeShader(device, version);
                if (f.texture == null or f.shaders[0] == none) log.warn("can't make what " ++ X.label ++ " draws are highlighted with", .{});
            }

            fn makeTexture(device: *IDevice) ?*X.IFlat {
                return Swaps.makeTexture(device, &.{ .format = .b8g8r8a8_unorm, .width = 1, .height = 1, .levels = 1, .bytes = &.{ 0xFF, 0, 0xFF, 0xFF } });
            }

            fn makeShader(device: *IDevice, version: u32) X.Pixel {
                const one: u32 = @bitCast(@as(f32, 1));
                // def c0, 1, 0, 1, 1 and mov oC0, c0, or r0 in model 1
                var tokens = if (X.is_8)
                    [_]u32{ version, 0x00000051, 0xA00F0000, one, 0, one, one, 0x00000001, 0x800F0000, 0xA0E40000, 0x0000FFFF }
                else
                    [_]u32{ version, 0x05000051, 0xA00F0000, one, 0, one, one, 0x02000001, 0x800F0800, 0xA0E40000, 0x0000FFFF };
                var s = none;
                return if (com.ok(device.CreatePixelShader(&tokens[0], @ptrCast(&s)))) s else none;
            }

            pub fn drop(f: *Flat) void {
                f.lock.lock();
                defer f.lock.unlock();
                f.clear();
            }

            fn clear(f: *Flat) void {
                if (f.texture) |t| com.release(t);
                if (X.is_8) {
                    if (f.device) |d| {
                        _ = root.ours.enter();
                        defer _ = root.ours.leave();
                        if (f.shaders[0] != 0) _ = d.DeletePixelShader(f.shaders[0]);
                        com.release(d);
                    }
                } else for (f.shaders) |s| X.drop(s);
                f.texture = null;
                f.shaders = @splat(none);
                f.device = null;
            }

            /// The caller releases it. Null for another device.
            pub fn takeTexture(f: *Flat, device: *IDevice) ?*X.IFlat {
                f.lock.lock();
                defer f.lock.unlock();
                if (f.device != device) return null;
                com.addRef(f.texture orelse return null);
                return f.texture;
            }

            /// The caller calls `drop`. `newer` means the vertex shader is 3.0.
            pub fn takeShader(f: *Flat, device: *IDevice, newer: bool) ?X.Pixel {
                f.lock.lock();
                defer f.lock.unlock();
                const s = f.shaders[@intFromBool(newer)];
                if (f.device != device or s == none) return null;
                if (!X.is_8) com.addRef(s.?);
                return s;
            }
        };
    };
}
