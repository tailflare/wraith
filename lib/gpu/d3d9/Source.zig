//! Part of a D3D8 or D3D9 texture to copy, and how shaders read it.

const std = @import("std");
const os = @import("lib_os");
const root = @import("../root.zig");
const Shared = @import("../Shared.zig");
const d3d9 = @import("root.zig");

const com = os.com;
const check = d3d9.check;
const n = d3d9.n;
const Form = d3d9.format.Form;
const Failure = root.Failure;

/// `D` is D3D8's or D3D9's bindings.
pub fn Source(comptime D: type) type {
    const is_8 = @hasDecl(D, "IDirect3DDevice8");
    const v = if (is_8) "8" else "9";
    const Device = @field(D, "IDirect3DDevice" ++ v);
    const Surface = @field(D, "IDirect3DSurface" ++ v);
    const Texture = @field(D, "IDirect3DTexture" ++ v);
    const Base = @field(D, "IDirect3DBaseTexture" ++ v);

    return struct {
        const Self = @This();

        pub const Kind = enum { flat, deep, cube };

        desc: D.D3DSURFACE_DESC,

        full: [2]u32,
        levels: u32 = 1,
        level: u32 = 0,

        /// Null for a slice of a 3D texture.
        surface: ?*Surface = null,

        /// Null for a lone surface, which shaders can't read.
        texture: ?*Base = null,

        kind: Kind = .flat,

        slice: u32 = 0,

        /// Texture coordinates: top left, top right, bottom left, bottom right.
        corners: [4][3]f32 = flat,

        const Volume = @field(D, "IDirect3DVolumeTexture" ++ v);
        const flat: [4][3]f32 = .{ .{ 0, 0, 0 }, .{ 1, 0, 0 }, .{ 0, 1, 0 }, .{ 1, 1, 0 } };

        pub fn of(texture: root.Texture, part: Shared.Part, why: *root.Unsupported) root.Error!Self {
            if (texture.handle == 0) return error.Failed;
            const object: *anyopaque = @ptrFromInt(std.math.cast(usize, texture.handle) orelse return error.Failed);
            var desc: D.D3DSURFACE_DESC = .{};
            if (com.query(Surface, object)) |surface| {
                errdefer com.release(surface);
                try check(surface.GetDesc(&desc));
                return .{ .desc = desc, .full = .{ desc.Width, desc.Height }, .surface = surface };
            }
            const base = com.query(Base, object) orelse return root.unsupported(why, .not_2d);
            errdefer com.release(base);
            return switch (base.GetType()) {
                .D3DRTYPE_TEXTURE => ofLevel(@as(*Texture, @ptrCast(base)), base, part),
                .D3DRTYPE_CUBETEXTURE => ofLevel(@as(*@field(D, "IDirect3DCubeTexture" ++ v), @ptrCast(base)), base, part),
                .D3DRTYPE_VOLUMETEXTURE => ofSlice(@ptrCast(base), base, part),
                else => root.unsupported(why, .not_2d),
            };
        }

        fn ofLevel(texture: anytype, base: *Base, part: Shared.Part) Failure!Self {
            const is_cube = @TypeOf(texture) != *Texture;
            var desc: D.D3DSURFACE_DESC = .{};
            try check(texture.GetLevelDesc(0, &desc));
            const levels = base.GetLevelCount();
            var s: Self = .{ .desc = .{}, .full = .{ desc.Width, desc.Height }, .levels = levels, .level = part.levelOf(.{ desc.Width, desc.Height }, levels), .texture = base };
            var surface: *Surface = undefined;
            if (is_cube) {
                const face = @min(part.layer, 5);
                s.kind = .cube;
                s.corners = faceOf(face);
                try check(texture.GetCubeMapSurface(@fromBackingInt(@intCast(face)), s.level, &surface));
            } else surface = try levelOf(texture, s.level);
            errdefer com.release(surface);
            try check(surface.GetDesc(&s.desc));
            s.surface = surface;
            return s;
        }

        fn ofSlice(texture: *Volume, base: *Base, part: Shared.Part) Failure!Self {
            var desc: D.D3DVOLUME_DESC = .{};
            try check(texture.GetLevelDesc(0, &desc));
            const full = [2]u32{ desc.Width, desc.Height };
            const levels = base.GetLevelCount();
            const level = part.levelOf(full, levels);
            try check(texture.GetLevelDesc(level, &desc));
            const slice = @min(part.layer, desc.Depth - 1);
            var corners = flat;
            for (&corners) |*c| c[2] = (@as(f32, @floatFromInt(slice)) + 0.5) / @as(f32, @floatFromInt(desc.Depth));
            return .{ .desc = .{ .Format = desc.Format, .Usage = desc.Usage, .Pool = desc.Pool, .Width = desc.Width, .Height = desc.Height }, .full = full, .levels = levels, .level = level, .texture = base, .kind = .deep, .slice = slice, .corners = corners };
        }

        fn faceOf(face: u32) [4][3]f32 {
            var out: [4][3]f32 = undefined;
            for (&out, flat) |*c, at| {
                const x = at[0] * 2 - 1;
                const y = at[1] * 2 - 1;
                c.* = switch (face) {
                    0 => .{ 1, -y, -x },
                    1 => .{ -1, -y, x },
                    2 => .{ x, 1, y },
                    3 => .{ x, -1, -y },
                    4 => .{ x, -y, 1 },
                    else => .{ -x, -y, -1 },
                };
            }
            return out;
        }

        pub fn release(s: *const Self) void {
            if (s.surface) |x| com.release(x);
            if (s.texture) |x| com.release(x);
        }

        pub fn format(s: *const Self) d3d9.format.D3DFORMAT {
            return @fromBackingInt(@bitCast(@backingInt(s.desc.Format)));
        }

        /// Only `depth.draw` can read it.
        pub fn isDepth(s: *const Self) bool {
            return n(s.desc.Usage) & n(D.D3DUSAGE_DEPTHSTENCIL) != 0 and (s.texture == null or Form.of(s.format()) == null);
        }

        /// Describes a copy in format `as`.
        pub fn shown(s: *const Self, as: root.Dxgi) Shared.Of {
            // All of these formats are plain
            var out = Shared.Of.init(as, s.full, s.levels, s.level) catch unreachable;
            if (as == .DXGI_FORMAT_B8G8R8X8_UNORM) out.form = .solid;
            if (s.isDepth()) {
                out.format = .r32_sfloat;
                out.form = .{ .plain = .r32_sfloat };
                out.unpack = .depth16;
            } else out.format = if (Form.of(s.format())) |f| f.format else null;
            return out;
        }

        /// Describes an exact copy in memory. Null if it has to be drawn.
        pub fn asIs(s: *const Self, is_exact: bool) ?struct { of: Shared.Of, shape: Shared.Shape } {
            const form = Form.of(s.format()) orelse return null;
            // The GPU can't copy a slice to memory
            if (s.isDepth() or (s.isOnGpu() and s.surface == null)) return null;
            const as: root.Dxgi = switch (form.format) {
                // Luminance and alpha
                .r8g8_unorm => if (is_exact) .DXGI_FORMAT_R8G8_UNORM else return null,
                // D3D11 has neither of these two
                .a2r10g10b10_unorm => if (is_exact) .DXGI_FORMAT_R10G10B10A2_UNORM else return null,
                .b8g8r8_unorm => if (is_exact) .DXGI_FORMAT_R8_UNORM else return null,
                else => |f| d3d9.format.toDxgi(s.format()) orelse root.toDxgi(f) orelse return null,
            };
            var its = s.shown(as);
            var shape = its.shape(as, 1);
            shape.native = n(s.desc.Format);
            if (its.form != .solid) its.form = .{ .plain = form.format };
            if (form.format == .b8g8r8_unorm) shape.size[0] *= 3;
            return .{ .of = its, .shape = shape };
        }

        /// Lets `x` read `surface`, in system memory, until it's unlocked.
        pub fn lend(x: *Shared, surface: *Surface) Failure!void {
            const form = Form.of(@fromBackingInt(@bitCast(x.shape.native))) orelse Form{ .format = .b8g8r8a8_unorm };
            var locked: D.D3DLOCKED_RECT = .{};
            try check(surface.LockRect(&locked, null, if (form.unused.len == 0) D.D3DLOCK_READONLY else 0));
            const bytes: [*]u8 = @ptrCast(locked.pBits.?);
            const row: u32 = @intCast(locked.Pitch);
            if (form.unused.len != 0) for (0..x.shape.size[1]) |y| form.finish(bytes[y * row ..][0 .. x.shape.size[0] * form.unused.len]);
            x.memory = .{ .bytes = bytes, .row = row };
        }

        /// The CPU can't lock it.
        pub fn isOnGpu(s: *const Self) bool {
            return s.desc.Pool == .D3DPOOL_DEFAULT;
        }

        /// Only the CPU can use it.
        pub fn isAway(s: *const Self) bool {
            return s.desc.Pool == .D3DPOOL_SYSTEMMEM or s.desc.Pool == .D3DPOOL_SCRATCH;
        }

        pub fn upload(s: *Self, d: *Device) Failure!void {
            const made = try create(d, s.full, s.level + 1, D.D3DUSAGE_DYNAMIC, s.desc.Format);
            errdefer com.release(made);
            const into = try levelOf(made, s.level);
            errdefer com.release(into);
            try s.fill(into);
            s.become(made, into);
        }

        /// Switches to `surface` of `texture`, and takes over both.
        pub fn become(s: *Self, texture: *Texture, surface: *Surface) void {
            s.release();
            s.surface = surface;
            s.texture = @ptrCast(texture);
            s.kind = .flat;
            s.corners = flat;
        }

        /// Copies it row by row. It can't be on the GPU only.
        pub fn fill(s: *const Self, to: *Surface) Failure!void {
            var into: D.D3DLOCKED_RECT = .{};
            try check(to.LockRect(&into, null, 0));
            defer _ = to.UnlockRect();
            if (s.surface) |x| {
                var from: D.D3DLOCKED_RECT = .{};
                try check(x.LockRect(&from, null, D.D3DLOCK_READONLY));
                defer _ = x.UnlockRect();
                return s.copyRows(@ptrCast(into.pBits.?), @intCast(into.Pitch), @ptrCast(from.pBits.?), @intCast(from.Pitch));
            }
            const deep: *Volume = @ptrCast(s.texture.?);
            var from: D.D3DLOCKED_BOX = .{};
            try check(deep.LockBox(s.level, &from, null, D.D3DLOCK_READONLY));
            defer _ = deep.UnlockBox(s.level);
            s.copyRows(@ptrCast(into.pBits.?), @intCast(into.Pitch), @as([*]const u8, @ptrCast(from.pBits.?)) + s.slice * @as(usize, @intCast(from.SlicePitch)), @intCast(from.RowPitch));
        }

        fn copyRows(s: *const Self, to: [*]u8, to_pitch: usize, from: [*]const u8, from_pitch: usize) void {
            const is_blocks = if (Form.of(s.format())) |f| root.isCompressed(f.format) else false;
            const row = @min(to_pitch, from_pitch);
            for (0..if (is_blocks) (s.desc.Height + 3) / 4 else s.desc.Height) |y| @memcpy(to[y * to_pitch ..][0..row], from[y * from_pitch ..][0..row]);
        }

        /// On the GPU only.
        pub fn create(d: *Device, size: [2]u32, levels: u32, usage: anytype, as: D.D3DFORMAT) Failure!*Texture {
            var out: *Texture = undefined;
            try check(if (is_8)
                d.CreateTexture(size[0], size[1], levels, n(usage), as, .D3DPOOL_DEFAULT, &out)
            else
                d.CreateTexture(size[0], size[1], levels, n(usage), as, .D3DPOOL_DEFAULT, &out, null));
            return out;
        }

        /// The caller releases it.
        pub fn levelOf(texture: *Texture, level: u32) Failure!*Surface {
            var out: *Surface = undefined;
            try check(texture.GetSurfaceLevel(level, &out));
            return out;
        }

        /// A target that shaders can also read, reused for the same size and format.
        pub const Between = struct {
            texture: ?*Texture = null,

            /// When, in nanoseconds.
            used: u64 = 0,

            /// The size of `like`. The caller releases it.
            pub fn get(b: *Between, d: *Device, like: *const D.D3DSURFACE_DESC, as: D.D3DFORMAT) Failure!*Texture {
                b.used = os.time.nanos();
                if (b.texture) |t| {
                    var desc: D.D3DSURFACE_DESC = .{};
                    try check(t.GetLevelDesc(0, &desc));
                    if (desc.Format != as or desc.Width != like.Width or desc.Height != like.Height) b.letGo();
                }
                if (b.texture == null) b.texture = try create(d, .{ like.Width, like.Height }, 1, D.D3DUSAGE_RENDERTARGET, as);
                com.addRef(b.texture.?);
                return b.texture.?;
            }

            /// Releases it if unused. Call once a frame.
            pub fn tidy(b: *Between) void {
                if (os.time.nanos() -| b.used > std.time.ns_per_s) b.letGo();
            }

            pub fn letGo(b: *Between) void {
                if (b.texture) |t| com.release(t);
                b.texture = null;
            }
        };
    };
}
