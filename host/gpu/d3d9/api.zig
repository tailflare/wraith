//! What D3D8 and D3D9 name and call differently.

const std = @import("std");
const os = @import("lib_os");
const W = @import("wraith").Wraith;

const com = os.com;
const Direct3D = os.sys.Win32.Graphics;

pub const Which = enum { d3d8, d3d9 };

pub fn Api(comptime of: Which) type {
    return struct {
        pub const which = of;
        pub const is_8 = of == .d3d8;
        pub const label = if (is_8) "D3D8" else "D3D9";
        pub const D = if (is_8) Direct3D.Direct3D8 else Direct3D.Direct3D9;

        pub const IDevice = I("Device");
        pub const ISurface = I("Surface");

        /// D3D8's surfaces aren't one, but hold private data by the same functions.
        pub const IResource = I("Resource");

        pub const ITexture = I("BaseTexture");
        pub const IFlat = I("Texture");
        pub const IVolume = I("VolumeTexture");
        pub const ICube = I("CubeTexture");

        /// `IDirect3D`, `name` and its number.
        pub fn I(comptime name: []const u8) type {
            return @field(D, "IDirect3D" ++ name ++ label[3..]);
        }

        pub const pixel_stages = if (is_8) 8 else 16;
        pub const vertex_stages = if (is_8) 0 else 4;
        pub const first_vertex = if (is_8) pixel_stages else Direct3D.Direct3D9.D3DVERTEXTEXTURESAMPLER0;

        /// Its pixel shader's textures, then its vertex shader's.
        pub const stages = list: {
            var all: [pixel_stages + vertex_stages]u32 = undefined;
            for (&all, 0..) |*to, i| to.* = if (i < pixel_stages) i else first_vertex + i - pixel_stages;
            break :list all;
        };

        // Shaders, which are only numbers in D3D8

        pub const Vertex = if (is_8) u32 else ?*D.IDirect3DVertexShader9;
        pub const Pixel = if (is_8) u32 else ?*D.IDirect3DPixelShader9;

        /// D3D8's vertex shaders have their own numbers, so theirs are past its pixel shaders'.
        const first_vertex_shader: u64 = 1 << 32;

        /// Tells it apart from every other, 0 for none.
        pub fn handleOf(comptime stage: W.ShaderStage, shader: anytype) u64 {
            if (!is_8) return @intFromPtr(shader);
            if (stage == .pixel) return shader;
            // An even one is a vertex format
            return if (shader & 1 == 0) 0 else first_vertex_shader | shader;
        }

        /// The one that's set, for the caller to `drop`.
        pub fn vertexOn(device: *IDevice) Vertex {
            var out: Vertex = if (is_8) 0 else null;
            return if (com.ok(device.GetVertexShader(@ptrCast(&out)))) out else if (is_8) 0 else null;
        }

        /// As `vertexOn`.
        pub fn pixelOn(device: *IDevice) Pixel {
            var out: Pixel = if (is_8) 0 else null;
            return if (com.ok(device.GetPixelShader(@ptrCast(&out)))) out else if (is_8) 0 else null;
        }

        pub fn drop(shader: anytype) void {
            if (!is_8) if (shader) |x| com.release(x);
        }

        /// In `a`. Null if the device doesn't give it, or for a D3D8 vertex shader that's only a layout.
        pub fn codeOf(a: std.mem.Allocator, device: *IDevice, comptime stage: W.ShaderStage, shader: anytype) error{OutOfMemory}!?[]align(4) u8 {
            const get = struct {
                fn get(on: *IDevice, of_it: @TypeOf(shader), to: ?*anyopaque, size: *u32) bool {
                    if (!is_8) return com.ok(of_it.?.GetFunction(to, size));
                    return com.ok(if (stage == .vertex) on.GetVertexShaderFunction(of_it, to, size) else on.GetPixelShaderFunction(of_it, to, size));
                }
            }.get;
            var size: u32 = 0;
            if (!get(device, shader, null, &size) or size == 0) return null;
            const code = try a.alignedAlloc(u8, .of(u32), size);
            if (get(device, shader, code.ptr, &size)) return code;
            a.free(code);
            return null;
        }

        // Textures and surfaces

        /// The caller's.
        pub fn textureAt(device: *IDevice, stage: u32) ?*ITexture {
            var t: ?*ITexture = null;
            return if (com.ok(device.GetTexture(stage, @ptrCast(&t)))) t else null;
        }

        /// The caller's.
        pub fn makeTexture(device: *IDevice, width: u32, height: u32, levels: u32, usage: u32, format: D.D3DFORMAT, pool: D.D3DPOOL) ?*IFlat {
            var t: *IFlat = undefined;
            const hr = if (is_8) device.CreateTexture(width, height, levels, usage, format, pool, &t) else device.CreateTexture(width, height, levels, usage, format, pool, &t, null);
            return if (com.ok(hr)) t else null;
        }

        /// The `i`th that's drawn into. The caller's.
        pub fn targetOn(device: *IDevice, i: u32) ?*ISurface {
            var out: *ISurface = undefined;
            return if (com.ok(if (is_8) device.GetRenderTarget(&out) else device.GetRenderTarget(i, &out))) out else null;
        }
    };
}
