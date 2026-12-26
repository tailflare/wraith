//! What D3D10 and D3D11 name and call differently.

const std = @import("std");
const os = @import("lib_os");
const gpu = @import("lib_gpu");
const W = @import("wraith").Wraith;

const com = os.com;
const Direct3D = os.sys.Win32.Graphics;

pub const Which = gpu.d3d11.Of;

pub const Stage = struct { W.ShaderStage, []const u8 };

pub fn Api(comptime of: Which) type {
    return struct {
        pub const which = of;
        pub const is_10 = of == .d3d10;
        pub const label = if (is_10) "D3D10" else "D3D11";
        pub const D = if (is_10) Direct3D.Direct3D10 else Direct3D.Direct3D11;

        pub const IDevice = I("Device");

        /// D3D10's device is its own.
        pub const IContext = if (is_10) IDevice else I("DeviceContext");

        pub const IObject = I("DeviceChild");
        pub const IResource = I("Resource");
        pub const ITexture = I("Texture2D");
        pub const IView = I("ShaderResourceView");
        pub const ITarget = I("RenderTargetView");
        pub const IDepth = I("DepthStencilView");
        pub const IPixelShader = I("PixelShader");

        /// The most a stage has.
        pub const slots = 128;

        pub const stages = if (is_10)
            [_]Stage{ .{ .vertex, "VS" }, .{ .geometry, "GS" }, .{ .pixel, "PS" } }
        else
            [_]Stage{ .{ .vertex, "VS" }, .{ .hull, "HS" }, .{ .domain, "DS" }, .{ .geometry, "GS" }, .{ .pixel, "PS" }, .{ .compute, "CS" } };

        /// Its place in `stages`.
        pub const pixel = if (is_10) 2 else 4;

        // Of `BIND_FLAG` and `RESOURCE_MISC_FLAG`, which are the same in both
        pub const binds_shader = 0x8;
        pub const binds_target = 0x20 | 0x40;
        pub const binds_storage = 0x80;
        pub const is_cube = 0x4;

        /// `ID3D11` and `name`.
        pub fn I(comptime name: []const u8) type {
            return @field(D, "I" ++ label ++ name);
        }

        /// `D3D11_` and `name`.
        pub fn S(comptime name: []const u8) type {
            return @field(D, label ++ "_" ++ name);
        }

        /// Whether `value` is the one named `D3D11_` and `name`.
        pub fn is(value: anytype, comptime name: []const u8) bool {
            return value == @field(@TypeOf(value), label ++ "_" ++ name);
        }

        /// The caller's.
        pub fn deviceOf(it: anytype) *IDevice {
            if (@TypeOf(it) == *IDevice) {
                _ = it.AddRef();
                return it;
            }
            var out: *IDevice = undefined;
            it.GetDevice(&out);
            return out;
        }

        /// Good for as long as `view` is.
        pub fn resourceOf(view: anytype) *IResource {
            var it: *IResource = undefined;
            view.GetResource(&it);
            // The view has one too
            _ = it.Release();
            return it;
        }

        /// The caller's.
        pub fn getShader(context: *IContext, comptime stage: []const u8) ?*IObject {
            var out: ?*IObject = null;
            const get = @field(IContext, stage ++ "GetShader");
            if (is_10) get(context, @ptrCast(&out)) else get(context, @ptrCast(&out), null, null);
            return out;
        }

        pub fn makePixelShader(device: *IDevice, code: []const u8) ?*IPixelShader {
            var out: *IPixelShader = undefined;
            const from: *anyopaque = @constCast(code.ptr);
            const hr = if (is_10) device.CreatePixelShader(from, code.len, &out) else device.CreatePixelShader(from, code.len, null, &out);
            return if (com.ok(hr)) out else null;
        }

        /// A view of a texture of `pixels`. The caller's.
        pub fn makeView(device: *IDevice, pixels: *const gpu.Picture, srgb: bool) ?*IView {
            const format = gpu.toDxgi(gpu.withSrgb(pixels.format, srgb)) orelse return null;
            var desc: S("TEXTURE2D_DESC") = .{ .Width = pixels.width, .Height = pixels.height, .MipLevels = pixels.levels, .ArraySize = 1, .Format = format, .SampleDesc = .{ .Count = 1 }, .BindFlags = @bitCast(@as(u32, binds_shader)) };
            var data: [16]S("SUBRESOURCE_DATA") = undefined;
            if (pixels.levels > data.len) return null;
            var levels = pixels.each();
            for (data[0..pixels.levels]) |*to| {
                const l = levels.next().?;
                to.* = .{ .pSysMem = @constCast(l.bytes.ptr), .SysMemPitch = l.row };
            }
            var texture: *ITexture = undefined;
            if (!com.ok(device.CreateTexture2D(&desc, &data[0], &texture))) return null;
            defer _ = texture.Release();
            var view: *IView = undefined;
            return if (com.ok(device.CreateShaderResourceView(@ptrCast(texture), null, &view))) view else null;
        }

        pub fn descOf(view: *IView) S("SHADER_RESOURCE_VIEW_DESC") {
            var desc: S("SHADER_RESOURCE_VIEW_DESC") = undefined;
            view.GetDesc(&desc);
            return desc;
        }
    };
}

/// Finds `names` of `I`'s in `group`, whose context is `ctx`, if `object` is one.
pub fn findIn(ctx: anytype, group: anytype, comptime I: type, object: *anyopaque, comptime names: anytype) void {
    const it = com.query(I, object) orelse return;
    defer _ = it.Release();
    inline for (names) |name| group.find(ctx, name, @intFromPtr(@field(it.vtbl, name)));
}

/// Finds a context's functions as they're swapped for others, which happens within a frame too.
pub fn Table(comptime I: type, comptime names: anytype) type {
    return struct {
        last: [names.len]os.atomic.Value(usize) = @splat(.init(0)),

        /// After each call that's heard. Any thread.
        pub fn look(t: *@This(), ctx: anytype, group: anytype, object: *anyopaque) void {
            const context: *I = @ptrCast(@alignCast(object));
            inline for (names, &t.last) |name, *last| {
                const now = @intFromPtr(@field(context.vtbl, name));
                if (last.load(.monotonic) != now) {
                    group.find(ctx, name, now);
                    last.store(now, .monotonic);
                }
            }
        }
    };
}
