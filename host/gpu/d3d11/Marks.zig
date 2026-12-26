//! What marked draws are drawn with, and what the game had there.

const std = @import("std");
const os = @import("lib_os");
const gpu = @import("lib_gpu");
const root = @import("../root.zig");
const api = @import("api.zig");

const log = std.log.scoped(.render);

pub fn Marks(comptime which: api.Which) type {
    return struct {
        const X = api.Api(which);
        const Recorder = @import("Recorder.zig").Recorder(which);
        const IDevice = X.IDevice;
        const IContext = X.IContext;
        const IPixelShader = X.IPixelShader;

        pub fn setPixel(context: *IContext, shader: *IPixelShader) void {
            if (X.is_10) context.PSSetShader(shader) else context.PSSetShader(shader, null, 0);
        }

        /// The game's pixel shader, with what it's set with.
        pub const Pixel = struct {
            shader: ?*IPixelShader = null,
            instances: if (X.is_10) void else [256]?*X.I("ClassInstance") = if (X.is_10) {} else @splat(null),
            count: u32 = 0,

            pub fn of(context: *IContext) Pixel {
                var p: Pixel = .{};
                if (X.is_10) {
                    context.PSGetShader(@ptrCast(&p.shader));
                } else {
                    p.count = p.instances.len;
                    context.PSGetShader(@ptrCast(&p.shader), @ptrCast(&p.instances), &p.count);
                }
                return p;
            }

            pub fn putBack(p: *Pixel, context: *IContext) void {
                if (X.is_10) return context.PSSetShader(p.shader);
                context.PSSetShader(p.shader, if (p.count == 0) null else @ptrCast(&p.instances), p.count);
            }

            pub fn drop(p: *const Pixel) void {
                if (p.shader) |x| _ = x.Release();
                if (!X.is_10) for (p.instances[0..p.count]) |i| if (i) |x| {
                    _ = x.Release();
                };
            }
        };

        /// The game's textures for its pixel shader, some with ours in their place.
        pub const Views = struct {
            all: [X.slots]?*X.IView = @splat(null),
            shown: std.StaticBitSet(X.slots) = .empty,

            pub fn of(context: *IContext) Views {
                var v: Views = .{};
                context.PSGetShaderResources(0, X.slots, @ptrCast(&v.all));
                return v;
            }

            pub fn drop(v: *const Views) void {
                for (v.all) |one| if (one) |x| {
                    _ = x.Release();
                };
            }

            /// Has `ours` in place of `handle`. False if it's nowhere that can be.
            pub fn show(v: *Views, d: *Recorder, context: *IContext, handle: u64, ours: *X.IView) bool {
                const to: ?*X.IView = ours;
                for (v.all, 0..) |one, slot| {
                    const view = one orelse continue;
                    if (d.seeView(view) != handle) continue;
                    // A shader takes only the kind of view it's written for
                    if (X.descOf(view).ViewDimension != .D3D_SRV_DIMENSION_TEXTURE2D) continue;
                    context.PSSetShaderResources(@intCast(slot), 1, @ptrCast(@constCast(&to)));
                    v.shown.set(slot);
                }
                return v.shown.count() != 0;
            }

            pub fn putBack(v: *Views, context: *IContext) void {
                var it = v.shown.iterator(.{});
                while (it.next()) |slot| context.PSSetShaderResources(@intCast(slot), 1, @ptrCast(&v.all[slot]));
            }
        };

        /// A pixel shader and a texture of ours, all magenta. Any thread, for deferred contexts.
        pub const Flat = struct {
            lock: os.sync.Mutex = .{},

            /// The one they've been made on, or couldn't be.
            device: ?*IDevice = null,

            made: ?Made = null,

            const Made = struct {
                shader: *IPixelShader,
                view: *X.IView,

                fn on(device: *IDevice) ?Made {
                    const view = X.makeView(device, &.{ .format = .r8g8b8a8_unorm, .width = 1, .height = 1, .levels = 1, .bytes = &.{ 0xFF, 0, 0xFF, 0xFF } }, false) orelse return null;
                    if (X.makePixelShader(device, gpu.shaders.dxbc.psFlat)) |shader| return .{ .shader = shader, .view = view };
                    _ = view.Release();
                    return null;
                }

                pub fn drop(m: Made) void {
                    _ = m.shader.Release();
                    _ = m.view.Release();
                }
            };

            pub fn ready(f: *Flat, device: *IDevice) void {
                f.lock.lock();
                defer f.lock.unlock();
                if (f.device == device) return;
                f.clear();
                f.device = device;
                _ = root.ours.enter();
                defer _ = root.ours.leave();
                f.made = .on(device);
                if (f.made == null) log.warn("can't make what " ++ X.label ++ " draws are highlighted with", .{});
            }

            pub fn drop(f: *Flat) void {
                f.lock.lock();
                defer f.lock.unlock();
                f.clear();
            }

            fn clear(f: *Flat) void {
                if (f.made) |m| m.drop();
                f.made = null;
                f.device = null;
            }

            /// The caller's. Null for another device's context.
            pub fn take(f: *Flat, context: *IContext) ?Made {
                f.lock.lock();
                defer f.lock.unlock();
                const m = f.made orelse return null;
                const device = X.deviceOf(context);
                defer _ = device.Release();
                if (device != f.device) return null;
                _ = m.shader.AddRef();
                _ = m.view.AddRef();
                return m;
            }
        };
    };
}
