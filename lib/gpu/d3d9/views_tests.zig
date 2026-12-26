//! Tests what a D3D8 or D3D9 game's textures show, and that their bytes are right.

const std = @import("std");
const os = @import("lib_os");
const texzel = @import("texzel");
const Game = @import("lib_devices").Game;
const root = @import("../root.zig");
const Viewing = @import("../viewing.zig");
const Shared = root.Shared;

const testing = std.testing;
const a = testing.allocator;
const com = os.com;
const sys = os.sys;
const check = root.d3d9.check;
const n = root.d3d9.n;
const Reader = root.d3d11.Viewer.Reader;

fn Tests(comptime D: type) type {
    const is_8 = @hasDecl(D, "IDirect3DDevice8");
    const v = if (is_8) "8" else "9";
    const Device = @field(D, "IDirect3DDevice" ++ v);
    const Surface = @field(D, "IDirect3DSurface" ++ v);
    const Texture = @field(D, "IDirect3DTexture" ++ v);
    const Cube = @field(D, "IDirect3DCubeTexture" ++ v);
    const Volume = @field(D, "IDirect3DVolumeTexture" ++ v);
    const Pool = D.D3DPOOL;

    return struct {
        const api: Game.Api = if (is_8) .d3d8 else .d3d9;

        fn make(d: *Device, comptime T: type, pool: Pool, usage: u32, format: D.D3DFORMAT, size: [3]u32, levels: u32) !*T {
            var out: *T = undefined;
            const last = if (is_8) .{&out} else .{ &out, null };
            const args = if (T == Cube) .{ d, size[0], levels, usage, format, pool } else if (T == Volume) .{ d, size[0], size[1], size[2], levels, usage, format, pool } else .{ d, size[0], size[1], levels, usage, format, pool };
            try check(@call(.auto, switch (T) {
                Cube => Device.CreateCubeTexture,
                Volume => Device.CreateVolumeTexture,
                else => Device.CreateTexture,
            }, args ++ last));
            return out;
        }

        /// One in `pool`, filled by way of memory if that's only the GPU's.
        fn filled(d: *Device, comptime T: type, pool: Pool, format: D.D3DFORMAT, size: [3]u32, levels: u32, fill: anytype) !*T {
            const is_gpu = pool == .D3DPOOL_DEFAULT;
            const made = try make(d, T, if (is_gpu) .D3DPOOL_SYSTEMMEM else pool, 0, format, size, levels);
            errdefer com.release(made);
            try fill.fill(made);
            if (!is_gpu) return made;
            const out = try make(d, T, pool, 0, format, size, levels);
            errdefer com.release(out);
            try check(d.UpdateTexture(@ptrCast(made), @ptrCast(out)));
            com.release(made);
            return out;
        }

        /// Values in halves, as `Viewing.pixels` has them, each of `block` pixels across and down.
        const Halved = struct {
            values: [2][]const u8,
            block: usize = 1,

            fn fill(h: Halved, texture: *Texture) !void {
                for (0..texture.GetLevelCount()) |l| {
                    const wide = (@as(usize, 256) >> @intCast(l)) / h.block;
                    const high = (@as(usize, 128) >> @intCast(l)) / h.block;
                    var locked: D.D3DLOCKED_RECT = .{};
                    try check(texture.LockRect(@intCast(l), &locked, null, 0));
                    defer _ = texture.UnlockRect(@intCast(l));
                    const size = h.values[0].len;
                    for (0..high) |y| for (0..wide) |x| {
                        @memcpy((@as([*]u8, @ptrCast(locked.pBits.?)) + y * @as(usize, @intCast(locked.Pitch)) + x * size)[0..size], h.values[@intFromBool((x >= wide / 2) != (y < high / 2))]);
                    };
                }
            }
        };

        /// Every pixel tells where it is.
        const Numbered = struct {
            fn value(layer: usize, level: usize, x: usize, y: usize) u32 {
                return @intCast(0xFF000000 + (layer << 16) + ((level * 32 + y) << 8) + x);
            }

            fn row(to: *anyopaque, pitch: usize, layer: usize, level: usize, size: [2]usize) void {
                for (0..size[1]) |y| for (0..size[0]) |x| std.mem.writeInt(u32, (@as([*]u8, @ptrCast(to)) + y * pitch + x * 4)[0..4], value(layer, level, x, y), .little);
            }

            fn fill(_: Numbered, texture: anytype) !void {
                for (0..texture.GetLevelCount()) |l| {
                    const wide = @max(@as(usize, 16) >> @intCast(l), 1);
                    if (@TypeOf(texture) == *Volume) {
                        var locked: D.D3DLOCKED_BOX = .{};
                        try check(texture.LockBox(@intCast(l), &locked, null, 0));
                        defer _ = texture.UnlockBox(@intCast(l));
                        for (0..@max(@as(usize, 4) >> @intCast(l), 1)) |z| row(@as([*]u8, @ptrCast(locked.pBits.?)) + z * @as(usize, @intCast(locked.SlicePitch)), @intCast(locked.RowPitch), z, l, .{ wide, @max(@as(usize, 8) >> @intCast(l), 1) });
                    } else for (0..6) |face| {
                        var locked: D.D3DLOCKED_RECT = .{};
                        try check(texture.LockRect(@fromBackingInt(@intCast(face)), @intCast(l), &locked, null, 0));
                        defer _ = texture.UnlockRect(@fromBackingInt(@intCast(face)), @intCast(l));
                        row(locked.pBits.?, @intCast(locked.Pitch), face, l, .{ wide, wide });
                    }
                }
            }
        };

        const Case = struct { D.D3DFORMAT, Halved, Viewing.Halves, []const u8 };

        fn fourcc(comptime s: *const [4]u8) D.D3DFORMAT {
            return @fromBackingInt(@bitCast(std.mem.readInt(u32, s, .little)));
        }

        fn u32s(comptime x: u32) []const u8 {
            return std.mem.asBytes(&x);
        }

        const solids: Viewing.Halves = .{ .{ 255, 0, 0, 255 }, .{ 0, 255, 0, 255 } };

        fn texturesShow() !void {
            var game: Game = try .create(api);
            defer game.destroy();
            const d = @field(game.on, @tagName(api)).device;
            var view: Viewing = try .init(&game);
            defer view.deinit();
            const both = [_]Case{
                .{ .D3DFMT_A8R8G8B8, .{ .values = .{ u32s(0xFFFF0000), u32s(0x40008040) } }, Viewing.colors, u32s(0x40008040) },
                .{ .D3DFMT_X8R8G8B8, .{ .values = .{ u32s(0x00FF0000), u32s(0x40008040) } }, Viewing.colors, u32s(0xFF008040) },
                .{ .D3DFMT_R5G6B5, .{ .values = .{ &.{ 0, 0xF8 }, &.{ 0xE0, 0x07 } } }, solids, u32s(0xFF00FF00) },
                .{ .D3DFMT_A8, .{ .values = .{ &.{0x40}, &.{0xC0} } }, Viewing.greys, u32s(0xC0000000) },
                .{ .D3DFMT_L8, .{ .values = .{ &.{0x40}, &.{0xC0} } }, Viewing.greys, u32s(0xFFC0C0C0) },
                .{ fourcc("DXT1"), .{ .values = .{ &.{ 0, 0xF8, 0, 0, 0, 0, 0, 0 }, &.{ 0xE0, 0x07, 0, 0, 0, 0, 0, 0 } }, .block = 4 }, solids, u32s(0xFF00FF00) },
            };
            const float = std.mem.asBytes(&@as(f32, 0.5));
            const others = if (is_8) [_]Case{} else [_]Case{
                .{ .D3DFMT_R32F, .{ .values = .{ std.mem.asBytes(&@as(f32, 0.25)), float } }, Viewing.ends, float },
                .{ .D3DFMT_L16, .{ .values = .{ &.{ 0, 0x40 }, &.{ 0xFF, 0xFF } } }, Viewing.ends, std.mem.asBytes(&@as(f32, 1)) },
            };
            for (both ++ others) |c| for ([_]Pool{ .D3DPOOL_MANAGED, .D3DPOOL_DEFAULT, .D3DPOOL_SYSTEMMEM, .D3DPOOL_SCRATCH }) |pool| {
                errdefer std.debug.print("{s}, {t}\n", .{ root.d3d9.format.nameOf(@fromBackingInt(@bitCast(@backingInt(c[0])))), pool });
                const texture = try filled(d, Texture, pool, c[0], .{ 256, 128, 1 }, 1, c[1]);
                defer com.release(texture);
                // D3D8's are never drawn
                const exact = if (is_8 and c[0] != .D3DFMT_X8R8G8B8) c[1].values[1] else c[3];
                try view.check(.{ .source = @intFromPtr(texture), .want = c[2], .is_data = std.meta.eql(c[2], Viewing.ends), .exact = .{ exact, exact } });
            };

            // What's drawn on
            for ([_]D.D3DMULTISAMPLE_TYPE{ .D3DMULTISAMPLE_NONE, .D3DMULTISAMPLE_4_SAMPLES }) |samples| {
                errdefer std.debug.print("{t}\n", .{samples});
                const surface = try target(d, .D3DFMT_A8R8G8B8, samples);
                defer com.release(surface);
                try halve(d, surface, false, samples);
                try view.check(.{ .source = @intFromPtr(surface), .want = Viewing.colors });
                for ([_]D.D3DFORMAT{ .D3DFMT_D16, .D3DFMT_D24S8 }) |format| {
                    const depth = try depthOn(d, format, samples);
                    defer com.release(depth);
                    try halve(d, depth, true, samples);
                    try view.check(.{ .source = @intFromPtr(depth), .want = Viewing.ends, .is_data = true });
                }
            }
            // A reset works once they're let go of
            view.letGo();
            try testing.expect(@field(game.on, @tagName(api)).reset(128, 96));
        }

        fn target(d: *Device, format: D.D3DFORMAT, samples: D.D3DMULTISAMPLE_TYPE) !*Surface {
            var out: *Surface = undefined;
            try check(if (is_8) d.CreateRenderTarget(256, 128, format, samples, sys.of(false), &out) else d.CreateRenderTarget(256, 128, format, samples, 0, sys.of(false), &out, null));
            return out;
        }

        fn depthOn(d: *Device, format: D.D3DFORMAT, samples: D.D3DMULTISAMPLE_TYPE) !*Surface {
            var out: *Surface = undefined;
            try check(if (is_8) d.CreateDepthStencilSurface(256, 128, format, samples, &out) else d.CreateDepthStencilSurface(256, 128, format, samples, 0, sys.of(false), &out, null));
            return out;
        }

        /// `Viewing.colors` in the halves of `surface`, or 0.25 and 0.5 in a depth's.
        fn halve(d: *Device, surface: *Surface, is_depth: bool, samples: D.D3DMULTISAMPLE_TYPE) !void {
            const back = try backOf(d);
            defer com.release(back);
            const color = if (is_depth) try target(d, .D3DFMT_A8R8G8B8, samples) else surface;
            defer if (is_depth) com.release(color);
            try drawOn(d, color, if (is_depth) surface else null);
            defer drawOn(d, back, null) catch {};
            for ([_]i32{ 0, 128 }, [_]u32{ 0xFFFF0000, 0x40008040 }, [_]f32{ 0.25, 0.5 }) |x, value, z| {
                var r: D.D3DRECT = .{ .x1 = x, .y1 = 0, .x2 = x + 128, .y2 = 128 };
                try check(d.Clear(1, &r, @intCast(if (is_depth) D.D3DCLEAR_ZBUFFER else D.D3DCLEAR_TARGET), value, z, 0));
            }
        }

        fn backOf(d: *Device) !*Surface {
            var back: *Surface = undefined;
            try check(if (is_8) d.GetRenderTarget(&back) else d.GetRenderTarget(0, &back));
            return back;
        }

        fn drawOn(d: *Device, color: *Surface, depth: ?*Surface) !void {
            if (is_8) return check(d.SetRenderTarget(color, depth));
            try check(d.SetDepthStencilSurface(null));
            try check(d.SetRenderTarget(0, color));
            try check(d.SetDepthStencilSurface(depth));
        }

        /// Bytes that differ all over, and what's to be read of them.
        const Bytes = struct {
            want: *std.ArrayList(u8),
            of: *const Exact,

            fn fill(b: Bytes, texture: *Texture) !void {
                for (0..texture.GetLevelCount()) |l| {
                    const rows: root.Rows = .of(b.of.as, 16, 8, @intCast(l));
                    var locked: D.D3DLOCKED_RECT = .{};
                    try check(texture.LockRect(@intCast(l), &locked, null, 0));
                    defer _ = texture.UnlockRect(@intCast(l));
                    const to: [*]u8 = @ptrCast(locked.pBits.?);
                    for (0..rows.count) |y| for (to[y * @as(usize, @intCast(locked.Pitch)) ..][0..rows.row], 0..) |*to_byte, x| {
                        to_byte.* = @truncate(x * 7 + y * 31 + l * 101);
                        try b.want.append(a, to_byte.* | if (b.of.unused.len == 0) 0 else b.of.unused[x % b.of.unused.len]);
                    };
                }
            }
        };

        /// What a format's read as, and which of its bits are left over.
        const Exact = struct { made: D.D3DFORMAT, as: root.Format, unused: []const u8 = "", is_rare: bool = false };

        fn texturesRead() !void {
            var game: Game = try .create(api);
            defer game.destroy();
            const d = @field(game.on, @tagName(api)).device;
            const device: root.Device = try .create(a, game.handles());
            defer device.release();
            var reader: Reader = .{};
            defer reader.deinit();
            const both = [_]Exact{
                .{ .made = .D3DFMT_A8R8G8B8, .as = .b8g8r8a8_unorm },
                .{ .made = .D3DFMT_X8R8G8B8, .as = .b8g8r8a8_unorm, .unused = &.{ 0, 0, 0, 0xFF } },
                .{ .made = .D3DFMT_R5G6B5, .as = .r5g6b5_unorm },
                .{ .made = .D3DFMT_A4R4G4B4, .as = .a4r4g4b4_unorm },
                .{ .made = .D3DFMT_L8, .as = .r8_unorm },
                .{ .made = fourcc("DXT1"), .as = .bc1_rgba_unorm },
                .{ .made = fourcc("DXT5"), .as = .bc3_unorm },
                .{ .made = .D3DFMT_X1R5G5B5, .as = .a1r5g5b5_unorm, .unused = &.{ 0, 0x80 }, .is_rare = true },
                .{ .made = .D3DFMT_A8L8, .as = .r8g8_unorm, .is_rare = true },
                .{ .made = .D3DFMT_R8G8B8, .as = .b8g8r8_unorm, .is_rare = true },
            };
            const others = if (is_8) [_]Exact{} else [_]Exact{.{ .made = .D3DFMT_A2R10G10B10, .as = .a2r10g10b10_unorm }};
            for (both ++ others) |c| for ([_]Pool{ .D3DPOOL_MANAGED, .D3DPOOL_DEFAULT, .D3DPOOL_SYSTEMMEM, .D3DPOOL_SCRATCH }) |pool| {
                errdefer std.debug.print("{t}, {t}\n", .{ c.as, pool });
                var all: std.ArrayList(u8) = .empty;
                defer all.deinit(a);
                // Any can be in scratch, but not every GPU has the rare ones
                const texture = filled(d, Texture, pool, c.made, .{ 16, 8, 1 }, 0, Bytes{ .want = &all, .of = &c }) catch |err| if (c.is_rare and pool != .D3DPOOL_SCRATCH) continue else return err;
                defer com.release(texture);
                const small = try readShared(device, &reader, @intFromPtr(texture), .{ .level = .{ .within = 8 }, .is_exact = true });
                defer a.free(small.pixels);
                try testing.expectEqual([2]u32{ 8, 4 }, [2]u32{ small.width, small.height });
                var want = all.items;
                for (0..5) |l| {
                    errdefer std.debug.print("level {}\n", .{l});
                    const got = try readShared(device, &reader, @intFromPtr(texture), .{ .level = .{ .at = @intCast(l) }, .is_exact = true });
                    defer a.free(got.pixels);
                    const size = Shared.sizeOf(.{ 16, 8 }, @intCast(l));
                    try testing.expectEqual(size, [2]u32{ got.width, got.height });
                    const its = want[0..root.Rows.of(c.as, 16, 8, @intCast(l)).bytes()];
                    want = want[its.len..];
                    if (is_8 or pool != .D3DPOOL_DEFAULT or got.format == c.as) {
                        try testing.expectEqual(c.as, got.format);
                        try testing.expectEqualSlices(u8, its, got.pixels);
                    } else try expectDrawn(c.as, size, its, &got);
                }
                try testing.expectEqual(0, want.len);
            };
        }

        /// That one D3D9 only has on the GPU, and can't draw on, is right in BGRA.
        fn expectDrawn(format: root.Format, size: [2]u32, bytes: []const u8, got: *const root.Read) !void {
            try testing.expectEqual(.b8g8r8a8_unorm, got.format);
            const image = try texzel.decodeSurface(a, texzel.pixel_formats.BGRA8U, format, .{ .width = size[0], .height = size[1] }, bytes, .{});
            defer image.deinit();
            for (std.mem.sliceAsBytes(image.data), got.pixels, 0..) |want, is, i| {
                // D3D9 has luminance in all three, and alpha after it
                if ((format == .r8_unorm or format == .r8g8_unorm) and i % 4 != 2) continue;
                try testing.expect(@abs(@as(i32, want) - is) <= 8);
            }
        }

        fn targetsRead(formats: []const D.D3DFORMAT) !void {
            var game: Game = try .create(api);
            defer game.destroy();
            const d = @field(game.on, @tagName(api)).device;
            const device: root.Device = try .create(a, game.handles());
            defer device.release();
            var reader: Reader = .{};
            defer reader.deinit();
            for (formats) |f| {
                const as = root.d3d9.format.Form.of(@fromBackingInt(@bitCast(@backingInt(f)))).?.format;
                var want: []u8 = &.{};
                defer a.free(want);
                for ([_]D.D3DMULTISAMPLE_TYPE{ .D3DMULTISAMPLE_NONE, .D3DMULTISAMPLE_4_SAMPLES }) |samples| {
                    errdefer std.debug.print("{t}, {t}\n", .{ as, samples });
                    // Not every GPU draws on all of them
                    const surface = target(d, f, samples) catch continue;
                    defer com.release(surface);
                    try halve(d, surface, false, samples);
                    if (want.len == 0) want = try bytesOf(d, surface, f, as);
                    const got = try readShared(device, &reader, @intFromPtr(surface), .{ .is_exact = true });
                    defer a.free(got.pixels);
                    try testing.expectEqual(as, got.format);
                    try testing.expectEqualSlices(u8, want, got.pixels);
                }
            }
        }

        /// What Direct3D itself says is in a target.
        fn bytesOf(d: *Device, surface: *Surface, format: D.D3DFORMAT, as: root.Format) ![]u8 {
            var plain: *Surface = undefined;
            try check(if (is_8) d.CreateImageSurface(256, 128, format, &plain) else d.CreateOffscreenPlainSurface(256, 128, format, .D3DPOOL_SYSTEMMEM, &plain, null));
            defer com.release(plain);
            try check(if (is_8) d.CopyRects(surface, null, 0, plain, null) else d.GetRenderTargetData(surface, plain));
            var locked: D.D3DLOCKED_RECT = .{};
            try check(plain.LockRect(&locked, null, D.D3DLOCK_READONLY));
            defer _ = plain.UnlockRect();
            const rows: root.Rows = .of(as, 256, 128, 0);
            const out = try a.alloc(u8, rows.bytes());
            for (0..rows.count) |y| @memcpy(out[y * rows.row ..][0..rows.row], (@as([*]const u8, @ptrCast(locked.pBits.?)) + y * @as(usize, @intCast(locked.Pitch)))[0..rows.row]);
            if (format == .D3DFMT_X8R8G8B8) for (out, 0..) |*b, i| if (i % 4 == 3) {
                b.* = 255;
            };
            return out;
        }

        /// What's in depths, and what the game had set after.
        fn depthsRead() !void {
            var game: Game = try .create(api);
            defer game.destroy();
            const d = @field(game.on, @tagName(api)).device;
            const device: root.Device = try .create(a, game.handles());
            defer device.release();
            var reader: Reader = .{};
            defer reader.deinit();
            const back = try backOf(d);
            defer com.release(back);
            for ([_]D.D3DFORMAT{ .D3DFMT_D16, .D3DFMT_D24X8, .D3DFMT_D24S8 }) |format| {
                errdefer std.debug.print("{t}\n", .{format});
                const color = try target(d, .D3DFMT_A8R8G8B8, .D3DMULTISAMPLE_NONE);
                defer com.release(color);
                const depth = try depthOn(d, format, .D3DMULTISAMPLE_NONE);
                defer com.release(depth);
                try drawOn(d, color, depth);
                // D3D8 takes a new one at a freed one's address for the same
                defer drawOn(d, back, null) catch {};
                const depths = [_]u16{ 0, 1, 255, 256, 0x1234, 0x7FFF, 0x8000, 0xFF00, 0xFFFE, 0xFFFF };
                try check(d.Clear(0, null, D.D3DCLEAR_ZBUFFER, 0, 0.25, 0));
                for (depths, 0..) |x, i| {
                    var at: D.D3DRECT = .{ .x1 = @intCast(i), .y1 = 2, .x2 = @intCast(i + 1), .y2 = 3 };
                    try check(d.Clear(1, &at, D.D3DCLEAR_ZBUFFER, 0, @as(f32, @floatFromInt(x)) / 65535, 0));
                }
                try check(d.SetRenderState(.D3DRS_ZFUNC, 5));
                for (0..2) |_| {
                    const got = try readShared(device, &reader, @intFromPtr(depth), .{ .is_exact = true });
                    defer a.free(got.pixels);
                    try testing.expectEqual([2]u32{ 256, 128 }, [2]u32{ got.width, got.height });
                    try testing.expectEqual(.r32_sfloat, got.format);
                    const all = std.mem.bytesAsSlice(f32, got.pixels);
                    // A float is a little off in 24 bits
                    const off: f32 = if (format == .D3DFMT_D16) 0.01 else 1.01;
                    for (depths, all[2 * 256 ..][0..depths.len]) |want, is| try testing.expectApproxEqAbs(@as(f32, @floatFromInt(want)), is * 65535, off);
                    try testing.expectApproxEqAbs(16384, all[0] * 65535, 1.01);
                    try testing.expectEqual(all[0], all[all.len - 1]);
                }
                var now: u32 = 0;
                try check(d.GetRenderState(.D3DRS_ZFUNC, &now));
                try testing.expectEqual(5, now);
                var bound: *Surface = undefined;
                try check(d.GetDepthStencilSurface(&bound));
                defer com.release(bound);
                try testing.expectEqual(depth, bound);
            }
        }

        /// Every face and slice, at every level, and what the game had set after.
        fn layersShow() !void {
            var game: Game = try .create(api);
            defer game.destroy();
            const d = @field(game.on, @tagName(api)).device;
            const device: root.Device = try .create(a, game.handles());
            defer device.release();
            var reader: Reader = .{};
            defer reader.deinit();
            const theirs = try make(d, Texture, .D3DPOOL_MANAGED, 0, .D3DFMT_A8R8G8B8, .{ 4, 4, 1 }, 1);
            defer com.release(theirs);
            defer _ = d.SetTexture(0, null);
            try check(d.SetTexture(0, @ptrCast(theirs)));
            try check(d.SetRenderState(.D3DRS_ZFUNC, 5));
            for ([_]Pool{ .D3DPOOL_MANAGED, .D3DPOOL_DEFAULT, .D3DPOOL_SYSTEMMEM, .D3DPOOL_SCRATCH }) |pool| {
                inline for (.{ Cube, Volume }) |T| {
                    const texture = try filled(d, T, pool, .D3DFMT_A8R8G8B8, .{ 16, if (T == Cube) 16 else 8, 4 }, 3, Numbered{});
                    defer com.release(texture);
                    for (0..3) |level| for (0..if (T == Cube) 6 else @as(usize, 4) >> @intCast(level)) |layer| {
                        errdefer std.debug.print("{t}, {s}, level {}, layer {}\n", .{ pool, if (T == Cube) "cube" else "3D", level, layer });
                        const got = try readShared(device, &reader, @intFromPtr(texture), .{ .level = .{ .at = @intCast(level) }, .layer = @intCast(layer) });
                        defer a.free(got.pixels);
                        const size = [2]u32{ @as(u32, 16) >> @intCast(level), @as(u32, if (T == Cube) 16 else 8) >> @intCast(level) };
                        try testing.expectEqual(size, [2]u32{ got.width, got.height });
                        for (0..size[1]) |y| for (0..size[0]) |x| try testing.expectEqual(Numbered.value(layer, level, x, y), std.mem.readInt(u32, got.pixels[(y * size[0] + x) * 4 ..][0..4], .little));
                    };
                }
            }
            var now: u32 = 0;
            try check(d.GetRenderState(.D3DRS_ZFUNC, &now));
            try testing.expectEqual(5, now);
            var bound: @typeInfo(@typeInfo(@TypeOf(Device.GetTexture)).@"fn".param_types[2].?).pointer.child = undefined;
            try check(d.GetTexture(0, &bound));
            const is: *anyopaque = if (@typeInfo(@TypeOf(bound)) == .optional) bound.? else bound;
            defer com.release(is);
            try testing.expectEqual(@intFromPtr(theirs), @intFromPtr(is));
        }
    };
}

fn readShared(device: root.Device, reader: *Reader, handle: u64, part: Shared.Part) !root.Read {
    var why: root.Unsupported = .empty;
    const x = device.share(.{ .handle = handle, .states = .{ .all = .{ .access = 0 } } }, part, &why) catch |err| {
        std.debug.print("{t}: {f}\n", .{ err, why });
        return err;
    };
    defer x.release();
    device.sent(x, try device.send(&.{}));
    const until = os.time.nanos() + 60 * std.time.ns_per_s;
    while (!x.isReady()) : (os.thread.sleepMs(1)) {
        try testing.expect(os.time.nanos() < until);
        try device.step();
    }
    return reader.read(a, a, x);
}

const D9 = sys.Win32.Graphics.Direct3D9;
const On9 = Tests(D9);

test "a D3D9 game's textures of any pool show, and its depths" {
    try On9.texturesShow();
}

test "every face of a D3D9 game's cube and slice of its 3D texture show" {
    try On9.layersShow();
}

test "a D3D8 game's textures of any pool show, and its depths" {
    if (!root.has_d3d8) return error.SkipZigTest;
    try Tests(sys.Win32.Graphics.Direct3D8).texturesShow();
}

test "every face of a D3D8 game's cube and slice of its 3D texture show" {
    if (!root.has_d3d8) return error.SkipZigTest;
    try Tests(sys.Win32.Graphics.Direct3D8).layersShow();
}

test "a D3D9 game's textures of any pool read back" {
    try On9.texturesRead();
}

test "a D3D8 game's textures of any pool read back" {
    if (!root.has_d3d8) return error.SkipZigTest;
    try Tests(sys.Win32.Graphics.Direct3D8).texturesRead();
}

test "what a D3D9 game draws on reads back in its own format" {
    var formats: [root.d3d9.format.alike.len + 4]D9.D3DFORMAT = undefined;
    for (formats[4..], root.d3d9.format.alike) |*to, f| to.* = f[0];
    formats[0..4].* = .{ .D3DFMT_R5G6B5, .D3DFMT_A2R10G10B10, .D3DFMT_A1R5G5B5, .D3DFMT_A8B8G8R8 };
    try On9.targetsRead(&formats);
}

test "what a D3D8 game draws on reads back in its own format" {
    if (!root.has_d3d8) return error.SkipZigTest;
    try Tests(sys.Win32.Graphics.Direct3D8).targetsRead(&.{ .D3DFMT_A8R8G8B8, .D3DFMT_X8R8G8B8, .D3DFMT_R5G6B5 });
}

test "a D3D9 game's depth reads back, and is left as it was" {
    try On9.depthsRead();
}

test "a D3D8 game's depth reads back, and is left as it was" {
    if (!root.has_d3d8) return error.SkipZigTest;
    try Tests(sys.Win32.Graphics.Direct3D8).depthsRead();
}

test "a D3D9 game's depth that shaders read shows, and what's drawn on that can't be shared" {
    var game: Game = try .create(.d3d9);
    defer game.destroy();
    const d = game.on.d3d9.device;
    var view: Viewing = try .init(&game);
    defer view.deinit();
    if (On9.make(d, D9.IDirect3DTexture9, .D3DPOOL_DEFAULT, n(D9.D3DUSAGE_DEPTHSTENCIL), On9.fourcc("INTZ"), .{ 256, 128, 1 }, 1)) |texture| {
        defer com.release(texture);
        var surface: *D9.IDirect3DSurface9 = undefined;
        try check(texture.GetSurfaceLevel(0, &surface));
        defer com.release(surface);
        try On9.halve(d, surface, true, .D3DMULTISAMPLE_NONE);
        for ([_]usize{ @intFromPtr(texture), @intFromPtr(surface) }) |of| try view.check(.{ .source = of, .want = Viewing.ends, .is_data = true });
    } else |_| {}

    for ([_]D9.D3DFORMAT{ .D3DFMT_A2R10G10B10, .D3DFMT_R5G6B5, .D3DFMT_A1R5G5B5 }) |format| for ([_]D9.D3DMULTISAMPLE_TYPE{ .D3DMULTISAMPLE_NONE, .D3DMULTISAMPLE_4_SAMPLES }) |samples| {
        errdefer std.debug.print("{t}, {t}\n", .{ format, samples });
        // Not every GPU draws on all of them
        const surface = On9.target(d, format, samples) catch continue;
        defer com.release(surface);
        try check(d.ColorFill(surface, null, 0xFFFF0000));
        try view.check(.{ .source = @intFromPtr(surface), .want = @splat(.{ 255, 0, 0, 255 }) });
    };
}
