//! Tests what's shared of a D3D12 game's textures.

const std = @import("std");
const os = @import("lib_os");
const Game = @import("lib_devices").Game;
const root = @import("../root.zig");
const dxgi = @import("../dxgi.zig");
const d3d12 = @import("root.zig");
const Viewing = @import("../viewing.zig");

const testing = std.testing;
const a = testing.allocator;
const com = os.com;
const D = os.sys.Win32.Graphics.Direct3D12;
const Resource = D.ID3D12Resource;
const check = dxgi.check;
const colors = Viewing.colors;
const ends = Viewing.ends;

const read: D.D3D12_RESOURCE_STATES = .{ .D3D12_RESOURCE_STATE_PIXEL_SHADER_RESOURCE = true, .D3D12_RESOURCE_STATE_NON_PIXEL_SHADER_RESOURCE = true };
const written: D.D3D12_RESOURCE_STATES = .{ .D3D12_RESOURCE_STATE_COPY_DEST = true };
const target: D.D3D12_RESOURCE_STATES = .{ .D3D12_RESOURCE_STATE_RENDER_TARGET = true };
const depth: D.D3D12_RESOURCE_STATES = .{ .D3D12_RESOURCE_STATE_DEPTH_WRITE = true };

/// The game, and what makes its textures.
const Maker = struct {
    game: *Game,
    device: *d3d12.Device,
    v: Viewing,

    fn init(game: *Game) !Maker {
        const on = game.on.d3d12;
        const device: *d3d12.Device = try .create(a, on.device, on.queue);
        errdefer device.release();
        var v: Viewing = try .init(game);
        v.device = try .create(a, game.handles());
        return .{ .game = game, .device = device, .v = v };
    }

    fn deinit(m: *Maker) void {
        m.v.deinit();
        m.device.release();
    }

    fn make(m: *Maker, desc: *const D.D3D12_RESOURCE_DESC, state: D.D3D12_RESOURCE_STATES) !*Resource {
        var heap: D.D3D12_HEAP_PROPERTIES = .{ .Type = .D3D12_HEAP_TYPE_DEFAULT };
        return d3d12.made(Resource, D.ID3D12Device.CreateCommittedResource, .{ m.device.device, &heap, D.D3D12_HEAP_FLAGS{}, @constCast(desc), state, null });
    }

    /// `bytes` has each part's rows with no gaps. As shaders read it, unless it's a depth.
    fn filled(m: *Maker, desc: *const D.D3D12_RESOURCE_DESC, bytes: []const u8) !*Resource {
        const texture = try m.make(desc, written);
        errdefer com.release(texture);
        const parts: Parts = try .of(m, desc);
        defer parts.deinit();
        try testing.expectEqual(parts.size, bytes.len);
        var buffer = try m.device.takeBuffer(.write, parts.room);
        defer m.device.giveBuffer(buffer);
        const c = try m.device.takeCommands();
        var out: *anyopaque = undefined;
        try check(buffer.resource.Map(0, null, &out));
        for (parts.all, 0..) |*p, i| {
            const to = @as([*]u8, @ptrCast(out)) + @as(usize, @intCast(p.print.Offset));
            const pitch = p.print.Footprint.RowPitch;
            for (0..p.rows * p.print.Footprint.Depth) |y| @memcpy(to[y * pitch ..][0..p.row], bytes[p.at + y * p.row ..][0..p.row]);
            var into: D.D3D12_TEXTURE_COPY_LOCATION = .{ .pResource = texture, .Type = .D3D12_TEXTURE_COPY_TYPE_SUBRESOURCE_INDEX, .Anonymous = .{ .SubresourceIndex = @intCast(i) } };
            var from: D.D3D12_TEXTURE_COPY_LOCATION = .{ .pResource = buffer.resource, .Type = .D3D12_TEXTURE_COPY_TYPE_PLACED_FOOTPRINT, .Anonymous = .{ .PlacedFootprint = p.print } };
            c.list.CopyTextureRegion(&into, 0, 0, 0, &from, null);
        }
        buffer.resource.Unmap(0, null);
        d3d12.move(c.list, texture, D.D3D12_RESOURCE_BARRIER_ALL_SUBRESOURCES, written, if (desc.Flags.D3D12_RESOURCE_FLAG_ALLOW_DEPTH_STENCIL) depth else read);
        try check(c.list.Close());
        buffer.done = try m.device.submit(c);
        _ = m.device.settle();
        return texture;
    }

    /// One with samples whose halves are `values`, as `Viewing.pixels` has them, in its last layer.
    fn sampled(m: *Maker, format: root.Dxgi, as: root.Dxgi, layers: u16, values: [2][4]f32) !*Resource {
        const is_depth = std.mem.startsWith(u8, dxgi.nameOf(as), "D");
        var desc = flat(format);
        desc.DepthOrArraySize = layers;
        desc.SampleDesc.Count = 4;
        desc.Flags = .{ .D3D12_RESOURCE_FLAG_ALLOW_DEPTH_STENCIL = is_depth, .D3D12_RESOURCE_FLAG_ALLOW_RENDER_TARGET = !is_depth };
        const texture = try m.make(&desc, if (is_depth) depth else target);
        errdefer com.release(texture);
        var what: D.D3D12_DESCRIPTOR_HEAP_DESC = .{ .Type = if (is_depth) .D3D12_DESCRIPTOR_HEAP_TYPE_DSV else .D3D12_DESCRIPTOR_HEAP_TYPE_RTV, .NumDescriptors = 1 };
        const heap = try d3d12.made(D.ID3D12DescriptorHeap, D.ID3D12Device.CreateDescriptorHeap, .{ m.device.device, &what });
        defer com.release(heap);
        const at = heap.GetCPUDescriptorHandleForHeapStart();
        if (is_depth) {
            var view: D.D3D12_DEPTH_STENCIL_VIEW_DESC = .{ .Format = as, .ViewDimension = .D3D12_DSV_DIMENSION_TEXTURE2DMSARRAY, .Anonymous = .{ .Texture2DMSArray = .{ .FirstArraySlice = layers - 1, .ArraySize = 1 } } };
            m.device.device.CreateDepthStencilView(texture, &view, at);
        } else {
            var view: D.D3D12_RENDER_TARGET_VIEW_DESC = .{ .Format = as, .ViewDimension = .D3D12_RTV_DIMENSION_TEXTURE2DMSARRAY, .Anonymous = .{ .Texture2DMSArray = .{ .FirstArraySlice = layers - 1, .ArraySize = 1 } } };
            m.device.device.CreateRenderTargetView(texture, &view, at);
        }
        const c = try m.device.takeCommands();
        for (values, 0..) |value, i| {
            const other: i32 = @intCast(1 - i);
            const x: i32 = @intCast(i);
            var rects = [2]os.sys.Win32.Foundation.RECT{
                .{ .left = x * 128, .top = 64, .right = (x + 1) * 128, .bottom = 128 },
                .{ .left = other * 128, .top = 0, .right = (other + 1) * 128, .bottom = 64 },
            };
            var color = value;
            if (is_depth) c.list.ClearDepthStencilView(at, .{ .D3D12_CLEAR_FLAG_DEPTH = true }, value[0], 0, 2, &rects[0]) else c.list.ClearRenderTargetView(at, &color[0], 2, &rects[0]);
        }
        try check(c.list.Close());
        _ = try m.device.submit(c);
        _ = m.device.settle();
        return texture;
    }

    /// The bytes of a part, which can be any there is. For the caller to free.
    fn bytesOf(m: *Maker, texture: *Resource, state: D.D3D12_RESOURCE_STATES, part: root.Shared.Part) !root.Read {
        const device = m.v.device.?;
        var why: root.Unsupported = .empty;
        errdefer std.debug.print("{f}\n", .{why});
        const x = try device.share(.{ .handle = @intFromPtr(texture), .states = .{ .all = .{ .access = @bitCast(state) } } }, part, &why);
        defer x.release();
        device.sent(x, try device.send(&.{}));
        const until = os.time.nanos() + 60 * std.time.ns_per_s;
        while (!x.isReady()) : (os.thread.sleepMs(1)) {
            try testing.expect(os.time.nanos() < until);
            try device.step();
        }
        return m.v.views.read(a, x);
    }

    fn supports(m: *Maker, format: root.Dxgi) D.D3D12_FORMAT_SUPPORT1 {
        var told: D.D3D12_FEATURE_DATA_FORMAT_SUPPORT = .{ .Format = format };
        return if (com.ok(m.device.device.CheckFeatureSupport(.D3D12_FEATURE_FORMAT_SUPPORT, &told, @sizeOf(@TypeOf(told))))) told.Support1 else .{};
    }
};

/// Where each part's bytes are, but for the stencil's.
const Parts = struct {
    all: []One,

    /// Of all the bytes, and in a buffer.
    size: usize,
    room: u64,

    const One = struct { print: D.D3D12_PLACED_SUBRESOURCE_FOOTPRINT, rows: u32, row: usize, at: usize };

    fn of(m: *Maker, desc: *const D.D3D12_RESOURCE_DESC) !Parts {
        const layers: u32 = if (desc.Dimension == .D3D12_RESOURCE_DIMENSION_TEXTURE3D) 1 else desc.DepthOrArraySize;
        const all = try a.alloc(One, desc.MipLevels * layers);
        var p: Parts = .{ .all = all, .size = 0, .room = 0 };
        for (all, 0..) |*one, i| {
            var row: u64 = 0;
            var total: u64 = 0;
            m.device.device.GetCopyableFootprints(@constCast(desc), @intCast(i), 1, p.room, &one.print, &one.rows, &row, &total);
            one.row = @intCast(row);
            one.at = p.size;
            p.size += one.row * one.rows * one.print.Footprint.Depth;
            p.room = std.mem.alignForward(u64, p.room + total, 512);
        }
        return p;
    }

    fn deinit(p: *const Parts) void {
        a.free(p.all);
    }
};

fn flat(format: root.Dxgi) D.D3D12_RESOURCE_DESC {
    return .{ .Dimension = .D3D12_RESOURCE_DIMENSION_TEXTURE2D, .Width = 256, .Height = 128, .DepthOrArraySize = 1, .MipLevels = 1, .Format = format, .SampleDesc = .{ .Count = 1 } };
}

fn isStencilled(format: root.Dxgi) bool {
    const form = dxgi.Form.of(format).?;
    return form == .depth24 or form == .depth32;
}

/// Bytes for `desc`, which a depth can have. For the caller to free.
fn bytesFor(m: *Maker, desc: *const D.D3D12_RESOURCE_DESC) ![]u8 {
    const parts: Parts = try .of(m, desc);
    defer parts.deinit();
    const out = try a.alloc(u8, parts.size);
    var random: std.Random.DefaultPrng = .init(7);
    const form = dxgi.Form.of(desc.Format).?;
    if (form == .depth32 or std.meta.eql(form, .{ .plain = .r32_sfloat })) {
        for (std.mem.bytesAsSlice(f32, out)) |*x| x.* = random.random().float(f32);
    } else random.random().bytes(out);
    return out;
}

test "a D3D12 game's textures in every format it can have, to the bit" {
    var game: Game = try .create(.d3d12);
    defer game.destroy();
    var m: Maker = try .init(&game);
    defer m.deinit();
    m.v.texture.states = .{ .all = .{ .access = @bitCast(read) } };
    var failed: usize = 0;
    var done: usize = 0;
    for (std.enums.values(root.Dxgi)) |format| {
        // Only a view is one of these
        if (format == .DXGI_FORMAT_X32_TYPELESS_G8X24_UINT or format == .DXGI_FORMAT_X24_TYPELESS_G8_UINT) continue;
        if (!m.supports(format).D3D12_FORMAT_SUPPORT1_TEXTURE2D or dxgi.Seen.of(format) == null or dxgi.Form.of(format) == null) continue;
        everyByte(&m, format) catch |err| {
            std.debug.print("{t}: {t}\n", .{ format, err });
            failed += 1;
            continue;
        };
        done += 1;
    }
    try testing.expectEqual(0, failed);
    try testing.expect(done > 60);
}

fn everyByte(m: *Maker, format: root.Dxgi) !void {
    var desc = flat(format);
    const is_depth = std.mem.startsWith(u8, dxgi.nameOf(format), "D");
    desc.Flags.D3D12_RESOURCE_FLAG_ALLOW_DEPTH_STENCIL = is_depth;
    const bytes = try bytesFor(m, &desc);
    defer a.free(bytes);
    const texture = try m.filled(&desc, bytes);
    defer com.release(texture);
    m.v.texture.states = .{ .all = .{ .access = @bitCast(if (is_depth) depth else read) } };
    const x = try m.v.views.view(.{ .texture = .{ .handle = @intFromPtr(texture) } }, 0);
    defer x.release();
    const s = try m.v.next(x, null);
    defer s.release();
    m.v.picture.deinit();
    _ = try m.v.shown(x, s, .{});
    const got = try m.v.views.read(a, s);
    defer a.free(got.pixels);
    dxgi.Form.of(format).?.finish(bytes);
    try testing.expectEqualSlices(u8, bytes, got.pixels);
}

test "a D3D12 game's textures, solid, with depths and whole numbers stretched" {
    var game: Game = try .create(.d3d12);
    defer game.destroy();
    var m: Maker = try .init(&game);
    defer m.deinit();
    const Case = struct { root.Dxgi, []const u8, Viewing.Halves };
    const plain = try Viewing.pixels(u32, .{ 0xFF0000FF, 0x40408000 });
    defer a.free(plain);
    const swapped = try Viewing.pixels(u32, .{ 0xFFFF0000, 0x40008040 });
    defer a.free(swapped);
    const floats = try Viewing.pixels(f32, .{ 0.25, 0.5 });
    defer a.free(floats);
    const depths = try Viewing.pixels(u32, .{ 0x01100000, 0x01180000 });
    defer a.free(depths);
    const shallow = try Viewing.pixels(u16, .{ 0x4000, 0x8000 });
    defer a.free(shallow);
    const wholes = try Viewing.pixels(u32, .{ 7, 70000 });
    defer a.free(wholes);
    const signed = try Viewing.pixels(i32, .{ -7, 7 });
    defer a.free(signed);
    const pairs = try Viewing.pixels([2]i32, .{ .{ -7, 0 }, .{ 7, 0 } });
    defer a.free(pairs);
    const b565 = try Viewing.pixels(u16, .{ 0xF800, 0x001F });
    defer a.free(b565);
    const b5551 = try Viewing.pixels(u16, .{ 0xFC00, 0x83E0 });
    defer a.free(b5551);
    const b4444 = try Viewing.pixels(u16, .{ 0xF800, 0xF04F });
    defer a.free(b4444);
    // A block of one color each, whose picks are all of the first
    const blocks = try a.alloc(u64, 64 * 32);
    defer a.free(blocks);
    for (blocks, 0..) |*b, i| b.* = if ((i % 64 >= 32) != (i / 64 < 16)) 0x001F else 0xF800;
    const blue: [4]u8 = .{ 0, 0, 255, 255 };
    const red = colors[0];
    for ([_]Case{
        .{ .DXGI_FORMAT_R8G8B8A8_UNORM, std.mem.sliceAsBytes(plain), colors },
        .{ .DXGI_FORMAT_R8G8B8A8_UNORM_SRGB, std.mem.sliceAsBytes(plain), colors },
        .{ .DXGI_FORMAT_R8G8B8A8_TYPELESS, std.mem.sliceAsBytes(plain), colors },
        .{ .DXGI_FORMAT_B8G8R8A8_UNORM, std.mem.sliceAsBytes(swapped), colors },
        .{ .DXGI_FORMAT_B8G8R8X8_UNORM, std.mem.sliceAsBytes(swapped), colors },
        .{ .DXGI_FORMAT_B5G6R5_UNORM, std.mem.sliceAsBytes(b565), .{ red, blue } },
        .{ .DXGI_FORMAT_B5G5R5A1_UNORM, std.mem.sliceAsBytes(b5551), .{ red, .{ 0, 255, 0, 255 } } },
        .{ .DXGI_FORMAT_B4G4R4A4_UNORM, std.mem.sliceAsBytes(b4444), .{ .{ 136, 0, 0, 255 }, .{ 0, 68, 255, 255 } } },
        .{ .DXGI_FORMAT_BC1_UNORM, std.mem.sliceAsBytes(blocks), .{ red, blue } },
        .{ .DXGI_FORMAT_D24_UNORM_S8_UINT, std.mem.sliceAsBytes(depths), ends },
        .{ .DXGI_FORMAT_D32_FLOAT_S8X24_UINT, std.mem.sliceAsBytes(floats), ends },
        .{ .DXGI_FORMAT_D32_FLOAT, std.mem.sliceAsBytes(floats), ends },
        .{ .DXGI_FORMAT_D16_UNORM, std.mem.sliceAsBytes(shallow), ends },
        .{ .DXGI_FORMAT_R32_FLOAT, std.mem.sliceAsBytes(floats), ends },
        .{ .DXGI_FORMAT_R32_UINT, std.mem.sliceAsBytes(wholes), ends },
        .{ .DXGI_FORMAT_R32_SINT, std.mem.sliceAsBytes(signed), ends },
        .{ .DXGI_FORMAT_R32G32_SINT, std.mem.sliceAsBytes(pairs), .{ .{ 0, 128, 128, 255 }, .{ 255, 128, 128, 255 } } },
    }) |c| {
        errdefer std.debug.print("{t}\n", .{c[0]});
        var desc = flat(c[0]);
        const is_depth = std.mem.startsWith(u8, dxgi.nameOf(c[0]), "D");
        desc.Flags.D3D12_RESOURCE_FLAG_ALLOW_DEPTH_STENCIL = is_depth;
        const texture = try m.filled(&desc, c[1]);
        defer com.release(texture);
        m.v.texture.states = .{ .all = .{ .access = @bitCast(if (is_depth) depth else read) } };
        try m.v.check(.{ .source = @intFromPtr(texture), .want = c[2], .is_data = std.meta.eql(c[2], ends) or c[0] == .DXGI_FORMAT_R32G32_SINT });
    }
}

/// What's told of the last pixel of `texture`.
fn lastOf(m: *Maker, texture: *Resource) ![4]f32 {
    m.v.picture.deinit();
    const x = try m.v.views.view(.{ .texture = .{ .handle = @intFromPtr(texture) } }, 0);
    defer x.release();
    const s = try m.v.next(x, null);
    defer s.release();
    for (0..5000) |_| {
        const told = x.getTold(.{ .at = .{ 255, 127 } });
        if (told.pixel) |p| return p.is;
        _ = try m.v.shown(x, s, .{});
        os.thread.sleepMs(1);
    }
    return error.NeverTold;
}

test "what a D3D12 texture's pixel is, where whole numbers carry it" {
    var game: Game = try .create(.d3d12);
    defer game.destroy();
    var m: Maker = try .init(&game);
    defer m.deinit();
    m.v.texture.states = .{ .all = .{ .access = @bitCast(read) } };
    for ([_]struct { root.Dxgi, []const u8, [4]f32 }{
        .{ .DXGI_FORMAT_R32G32_FLOAT, std.mem.sliceAsBytes(&[2]f32{ 1.5, -70000 }), .{ 1.5, -70000, 0, 1 } },
        .{ .DXGI_FORMAT_R32G32_UINT, std.mem.sliceAsBytes(&[2]u32{ 5, 70000 }), .{ 5, 70000, 0, 1 } },
        .{ .DXGI_FORMAT_R32G32_SINT, std.mem.sliceAsBytes(&[2]i32{ -5, 70000 }), .{ -5, 70000, 0, 1 } },
        .{ .DXGI_FORMAT_R32G32B32_FLOAT, std.mem.sliceAsBytes(&[3]f32{ 1.5, -2, 0.25 }), .{ 1.5, -2, 0.25, 1 } },
        .{ .DXGI_FORMAT_R32G32B32_UINT, std.mem.sliceAsBytes(&[3]u32{ 5, 70000, 7 }), .{ 5, 70000, 7, 1 } },
        .{ .DXGI_FORMAT_R32G32B32_SINT, std.mem.sliceAsBytes(&[3]i32{ -5, 70000, -7 }), .{ -5, 70000, -7, 1 } },
        .{ .DXGI_FORMAT_R32G32B32A32_FLOAT, std.mem.sliceAsBytes(&[4]f32{ 1.5, -70000, 0.25, 3 }), .{ 1.5, -70000, 0.25, 3 } },
        .{ .DXGI_FORMAT_R32G32B32A32_UINT, std.mem.sliceAsBytes(&[4]u32{ 5, 70000, 7, 65536 }), .{ 5, 70000, 7, 65536 } },
        .{ .DXGI_FORMAT_R32G32B32A32_SINT, std.mem.sliceAsBytes(&[4]i32{ -5, 70000, -7, 1 }), .{ -5, 70000, -7, 1 } },
        .{ .DXGI_FORMAT_A8_UNORM, &.{51}, .{ 0, 0, 0, 0.2 } },
        // The last pixel has the second green
        .{ .DXGI_FORMAT_R8G8_B8G8_UNORM, &.{ 255, 0, 51, 102 }, .{ 1, 0.4, 0.2, 1 } },
        .{ .DXGI_FORMAT_G8R8_G8B8_UNORM, &.{ 0, 255, 102, 51 }, .{ 1, 0.4, 0.2, 1 } },
        // 894, 384 and 639, with an alpha of 3
        .{ .DXGI_FORMAT_R10G10B10_XR_BIAS_A2_UNORM, std.mem.sliceAsBytes(&[1]u32{894 | (384 << 10) | (639 << 20) | (3 << 30)}), .{ 1, 0, 0.5, 1 } },
        // Blocks that are all green, opaque in the first
        .{ .DXGI_FORMAT_BC3_UNORM, &.{ 255, 255, 0, 0, 0, 0, 0, 0, 0xE0, 0x07, 0xE0, 0x07, 0, 0, 0, 0 }, .{ 0, 1, 0, 1 } },
        // 1, 0.5 and 0.25, with 2 to the power of 16 - 24
        .{ .DXGI_FORMAT_R9G9B9E5_SHAREDEXP, std.mem.sliceAsBytes(&[1]u32{256 | (128 << 9) | (64 << 18) | (16 << 27)}), .{ 1, 0.5, 0.25, 1 } },
    }) |c| {
        errdefer std.debug.print("{t}\n", .{c[0]});
        if (!m.supports(c[0]).D3D12_FORMAT_SUPPORT1_TEXTURE2D) continue;
        const parts: Parts = try .of(&m, &flat(c[0]));
        defer parts.deinit();
        const bytes = try a.alloc(u8, parts.size);
        defer a.free(bytes);
        for (bytes, 0..) |*b, i| b.* = c[1][i % c[1].len];
        const texture = try m.filled(&flat(c[0]), bytes);
        defer com.release(texture);
        for (c[2], try lastOf(&m, texture)) |want, got| try testing.expectApproxEqAbs(want, got, 0.001);
    }
}

test "a D3D12 game's multisampled textures, colors, whole numbers and depths" {
    var game: Game = try .create(.d3d12);
    defer game.destroy();
    var m: Maker = try .init(&game);
    defer m.deinit();
    const as_colors = [2][4]f32{ .{ 1, 0, 0, 1 }, .{ 0, 128.0 / 255.0, 64.0 / 255.0, 1 } };
    const as_depths = [2][4]f32{ @splat(0.25), @splat(0.5) };
    for ([_]struct { root.Dxgi, root.Dxgi, [2][4]f32, Viewing.Halves }{
        .{ .DXGI_FORMAT_R8G8B8A8_UNORM, .DXGI_FORMAT_R8G8B8A8_UNORM, as_colors, colors },
        .{ .DXGI_FORMAT_R8G8B8A8_TYPELESS, .DXGI_FORMAT_R8G8B8A8_UNORM, as_colors, colors },
        .{ .DXGI_FORMAT_B8G8R8A8_UNORM, .DXGI_FORMAT_B8G8R8A8_UNORM, as_colors, colors },
        .{ .DXGI_FORMAT_R8G8B8A8_UNORM_SRGB, .DXGI_FORMAT_R8G8B8A8_UNORM_SRGB, .{ .{ 1, 0, 0, 1 }, .{ 0, 1, 1, 1 } }, .{ colors[0], .{ 0, 255, 255, 255 } } },
        .{ .DXGI_FORMAT_R32_UINT, .DXGI_FORMAT_R32_UINT, .{ @splat(7), @splat(70000) }, ends },
        .{ .DXGI_FORMAT_R32_FLOAT, .DXGI_FORMAT_R32_FLOAT, as_depths, ends },
        .{ .DXGI_FORMAT_D32_FLOAT, .DXGI_FORMAT_D32_FLOAT, as_depths, ends },
        .{ .DXGI_FORMAT_R32_TYPELESS, .DXGI_FORMAT_D32_FLOAT, as_depths, ends },
        .{ .DXGI_FORMAT_D16_UNORM, .DXGI_FORMAT_D16_UNORM, as_depths, ends },
        .{ .DXGI_FORMAT_D24_UNORM_S8_UINT, .DXGI_FORMAT_D24_UNORM_S8_UINT, as_depths, ends },
        .{ .DXGI_FORMAT_R24G8_TYPELESS, .DXGI_FORMAT_D24_UNORM_S8_UINT, as_depths, ends },
        .{ .DXGI_FORMAT_R32G8X24_TYPELESS, .DXGI_FORMAT_D32_FLOAT_S8X24_UINT, as_depths, ends },
    }) |c| {
        errdefer std.debug.print("{t} as {t}\n", .{ c[0], c[1] });
        const texture = try m.sampled(c[0], c[1], 1, c[2]);
        defer com.release(texture);
        const state = if (std.mem.startsWith(u8, dxgi.nameOf(c[1]), "D")) depth else target;
        m.v.texture.states = .{ .all = .{ .access = @bitCast(state) } };
        try m.v.check(.{ .source = @intFromPtr(texture), .want = c[3], .is_data = std.meta.eql(c[3], ends) });
    }
    // Its numbers are in the last layer
    for ([_]struct { root.Dxgi, D.D3D12_RESOURCE_STATES }{ .{ .DXGI_FORMAT_R32G32_FLOAT, target }, .{ .DXGI_FORMAT_D32_FLOAT, depth }, .{ .DXGI_FORMAT_D24_UNORM_S8_UINT, depth } }) |c| {
        errdefer std.debug.print("{t}\n", .{c[0]});
        const texture = try m.sampled(c[0], c[0], 3, as_depths);
        defer com.release(texture);
        const got = try m.bytesOf(texture, c[1], .{ .layer = 2 });
        defer a.free(got.pixels);
        try testing.expectApproxEqAbs(0.5, @as(f32, @bitCast(got.pixels[got.pixels.len - 4 ..][0..4].*)), 0.0001);
    }
}

test "every level, layer and slice of a D3D12 game's textures" {
    var game: Game = try .create(.d3d12);
    defer game.destroy();
    var m: Maker = try .init(&game);
    defer m.deinit();
    for ([_]struct { root.Dxgi, bool }{
        .{ .DXGI_FORMAT_R8G8B8A8_UNORM, false },
        .{ .DXGI_FORMAT_R32G32_FLOAT, false },
        .{ .DXGI_FORMAT_BC1_UNORM, false },
        .{ .DXGI_FORMAT_BC7_UNORM, false },
        .{ .DXGI_FORMAT_D32_FLOAT, false },
        .{ .DXGI_FORMAT_D24_UNORM_S8_UINT, false },
        .{ .DXGI_FORMAT_R8G8B8A8_UNORM, true },
        .{ .DXGI_FORMAT_R32G32_FLOAT, true },
        .{ .DXGI_FORMAT_BC3_UNORM, true },
        .{ .DXGI_FORMAT_R32G32B32A32_FLOAT, true },
    }) |c| {
        const format, const is_deep = c;
        const is_depth = std.mem.startsWith(u8, dxgi.nameOf(format), "D");
        var desc = flat(format);
        desc.Width = 40;
        desc.Height = 24;
        desc.MipLevels = 5;
        desc.DepthOrArraySize = 3;
        if (is_deep) desc.Dimension = .D3D12_RESOURCE_DIMENSION_TEXTURE3D;
        desc.Flags.D3D12_RESOURCE_FLAG_ALLOW_DEPTH_STENCIL = is_depth;
        const bytes = try bytesFor(&m, &desc);
        defer a.free(bytes);
        const texture = try m.filled(&desc, bytes);
        defer com.release(texture);
        const parts: Parts = try .of(&m, &desc);
        defer parts.deinit();
        dxgi.Form.of(format).?.finish(bytes);
        for (0..5) |level| for (0..if (is_deep) @max(@as(usize, 3) >> @intCast(level), 1) else 3) |layer| {
            errdefer std.debug.print("{t}, level {d}, layer {d}, deep: {}\n", .{ format, level, layer, is_deep });
            const got = try m.bytesOf(texture, if (is_depth) depth else read, .{ .level = .{ .at = @intCast(level) }, .layer = @intCast(layer) });
            defer a.free(got.pixels);
            const p = &parts.all[level + if (is_deep) 0 else layer * 5];
            const size = p.row * p.rows;
            try testing.expectEqualSlices(u8, bytes[p.at + (if (is_deep) layer * size else 0) ..][0..size], got.pixels);
        };
    }
}

test "copies of a D3D12 game's textures are used again, and freed once no one has them" {
    var game: Game = try .create(.d3d12);
    defer game.destroy();
    var m: Maker = try .init(&game);
    defer m.deinit();
    const device = m.v.device.?;
    var desc = flat(.DXGI_FORMAT_R32G32_FLOAT);
    const bytes = try bytesFor(&m, &desc);
    defer a.free(bytes);
    const texture = try m.filled(&desc, bytes);
    defer com.release(texture);
    const what: root.Texture = .{ .handle = @intFromPtr(texture), .states = .{ .all = .{ .access = @bitCast(read) } } };
    var why: root.Unsupported = .empty;
    for (0..200) |_| {
        try game.paint(.{ 0, 0, 0, 1 });
        try device.step();
        for (0..2) |_| {
            const x = try device.share(what, .{}, &why);
            defer x.release();
            device.sent(x, try device.send(&.{}));
        }
        // One that's never sent
        (try device.share(what, .{}, &why)).release();
        try game.present();
    }
    const d = device.d3d12;
    try testing.expect(d.shares.all.items.len <= 12);
    try testing.expect(d.commands.items.len <= 12);
    try testing.expect(d.retired.items.len <= 12);
    _ = try device.send(&.{});
    const until = os.time.nanos() + 60 * std.time.ns_per_s;
    while (d.shares.all.items.len != 0 or d.retired.items.len != 0) : (os.thread.sleepMs(10)) {
        try testing.expect(os.time.nanos() < until);
        try device.step();
    }
    // Only the game has it now
    com.addRef(texture);
    try testing.expectEqual(1, texture.Release());
}
