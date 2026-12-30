//! The vertices and indices of a frame that's drawn on D3D8 or D3D9.

const os = @import("lib_os");
const root = @import("../root.zig");
const drawing = @import("../drawing.zig");
const d3d9 = @import("root.zig");

const com = os.com;
const check = d3d9.check;
const n = d3d9.n;
const Failure = root.Failure;

/// RGBA, red lowest, as ARGB, and back.
pub fn swapped(rgba: u32) u32 {
    return (rgba & 0xFF00FF00) | ((rgba & 0xFF) << 16) | ((rgba >> 16) & 0xFF);
}

/// `D`'s, whose interfaces' names end with `v`, remade bigger when needed. `Vertex` is in its `format`.
pub fn Buffers(comptime D: type, comptime v: []const u8, comptime Vertex: type, comptime format: u32) type {
    return struct {
        const Self = @This();
        const Device = @field(D, "IDirect3DDevice" ++ v);
        const Vertices = @field(D, "IDirect3DVertexBuffer" ++ v);
        const Indices = @field(D, "IDirect3DIndexBuffer" ++ v);

        /// Its functions that make them can share them.
        const shares = v[0] == '9';

        vertices: ?*Vertices = null,
        indices: ?*Indices = null,
        vertices_room: usize = 0,
        indices_room: usize = 0,

        pub fn letGo(b: *Self) void {
            if (b.vertices) |x| com.release(x);
            if (b.indices) |x| com.release(x);
            b.* = .{};
        }

        pub fn upload(b: *Self, device: *Device, f: *const drawing.Frame) Failure!void {
            const want = f.count();
            const usage = n(D.D3DUSAGE_DYNAMIC) | n(D.D3DUSAGE_WRITEONLY);
            if (want.vertices > b.vertices_room) {
                const room = drawing.roomFor(want.vertices);
                var made: *Vertices = undefined;
                const size: u32 = @intCast(room * @sizeOf(Vertex));
                try check(if (shares) device.CreateVertexBuffer(size, usage, format, .D3DPOOL_DEFAULT, &made, null) else device.CreateVertexBuffer(size, usage, format, .D3DPOOL_DEFAULT, &made));
                if (b.vertices) |old| com.release(old);
                b.vertices = made;
                b.vertices_room = room;
            }
            if (want.indices > b.indices_room) {
                const room = drawing.roomFor(want.indices);
                var made: *Indices = undefined;
                const size: u32 = @intCast(room * @sizeOf(drawing.Index));
                try check(if (shares) device.CreateIndexBuffer(size, usage, .D3DFMT_INDEX32, .D3DPOOL_DEFAULT, &made, null) else device.CreateIndexBuffer(size, usage, .D3DFMT_INDEX32, .D3DPOOL_DEFAULT, &made));
                if (b.indices) |old| com.release(old);
                b.indices = made;
                b.indices_room = room;
            }
            {
                const out = try lock(Vertex, b.vertices.?);
                defer _ = b.vertices.?.Unlock();
                var i: usize = 0;
                // Its pixels' centres are on whole numbers
                for (f.lists) |l| for (l.vertices) |x| {
                    out[i] = .{ .x = (x.pos[0] - f.origin[0]) * f.scale - 0.5, .y = (x.pos[1] - f.origin[1]) * f.scale - 0.5, .color = swapped(@bitCast(x.color)), .u = x.uv[0], .v = x.uv[1] };
                    i += 1;
                };
            }
            const out = try lock(drawing.Index, b.indices.?);
            defer _ = b.indices.?.Unlock();
            f.gatherIndices(out);
        }

        fn lock(comptime T: type, buffer: anytype) Failure![*]T {
            var out: *anyopaque = undefined;
            try check(buffer.Lock(0, 0, @ptrCast(&out), n(D.D3DLOCK_DISCARD)));
            return @ptrCast(@alignCast(out));
        }
    };
}

/// Writes RGBA `pixels` to `at` in level `level` of `texture`, a BGRA one of `D`'s.
pub fn fill(comptime D: type, texture: anytype, level: u32, at: drawing.Region, pixels: [*]const u8, pitch: u32) Failure!void {
    var rect: os.sys.Win32.Foundation.RECT = .{ .left = @intCast(at.x), .top = @intCast(at.y), .right = @intCast(at.x + at.width), .bottom = @intCast(at.y + at.height) };
    var locked: D.D3DLOCKED_RECT = .{};
    try check(texture.LockRect(level, &locked, &rect, 0));
    defer _ = texture.UnlockRect(level);
    const to: [*]u8 = @ptrCast(locked.pBits.?);
    for (0..at.height) |y| {
        const out: [*]align(1) u32 = @ptrCast(to + y * @as(usize, @intCast(locked.Pitch)));
        const in: [*]align(1) const u32 = @ptrCast(pixels + y * pitch);
        for (0..at.width) |x| out[x] = swapped(in[x]);
    }
}

const tests = struct {
    test swapped {
        try @import("std").testing.expectEqual(0x80332211, swapped(0x80112233));
    }
};

test {
    _ = tests;
}
