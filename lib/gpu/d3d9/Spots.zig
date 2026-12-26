//! Tells which pixels each D3D8 or D3D9 draw writes, by drawing it again into a channel of a canvas of ours.

const std = @import("std");
const os = @import("lib_os");
const root = @import("../root.zig");
const d3d9 = @import("root.zig");
const canvases = @import("../Canvases.zig");

const com = os.com;
const check = d3d9.check;
const n = d3d9.n;
const Lists = root.Lists;
const Failure = root.Failure;

/// `D` is either's, and so are `Device` and the `Targets` its game has set.
pub fn Spots(comptime D: type, comptime Device: type, comptime Targets: type) type {
    const is_8 = @hasDecl(D, "IDirect3DDevice8");
    const Surface = @field(D, if (is_8) "IDirect3DSurface8" else "IDirect3DSurface9");
    const Block = if (is_8) u32 else d3d9.State.Block;

    return struct {
        const Self = @This();

        canvases: canvases.Canvases(Device, Target),
        lists: *Lists,

        /// What the game has set at each draw.
        block: Block,

        const Target = struct {
            surface: *Surface,

            pub fn init(d: *Device, shape: *const canvases.Shape) root.Error!Target {
                const type_: D.D3DMULTISAMPLE_TYPE = if (shape.samples == 1) .D3DMULTISAMPLE_NONE else @fromBackingInt(@intCast(shape.samples));
                const how = .{ shape.width, shape.height, .D3DFMT_A8R8G8B8, type_ } ++ (if (is_8) .{} else .{shape.quality}) ++ .{os.sys.of(false)};
                var out: *Surface = undefined;
                try check(@call(.auto, @TypeOf(d.device.*).CreateRenderTarget, .{d.device} ++ how ++ (if (is_8) .{&out} else .{ &out, null })));
                return .{ .surface = out };
            }

            pub fn deinit(t: *const Target) void {
                com.release(t.surface);
            }

            pub fn share(t: *const Target, d: *Device) root.Error!*root.Shared {
                var why: root.Unsupported = undefined;
                return d.share(.{ .handle = @intFromPtr(t.surface), .states = .{ .all = .{ .access = 0 } } }, .{}, &why);
            }
        };

        pub fn create(a: std.mem.Allocator, d: *Device, room: Lists.Room) root.Error!*Self {
            const s = try a.create(Self);
            errdefer a.destroy(s);
            s.canvases = try .create(d, room);
            errdefer s.canvases.deinit();
            s.lists = s.canvases.lists();
            if (is_8) try check(d.device.CreateStateBlock(.D3DSBT_ALL, &s.block)) else s.block = try .create(d.device);
            return s;
        }

        pub fn drop(s: *Self) void {
            const d = s.canvases.device;
            _ = if (is_8) d.device.DeleteStateBlock(s.block) else s.block.drop();
            s.canvases.deinit();
            d.a.destroy(s);
        }

        /// Empties its lists, for another frame.
        pub fn clear(s: *Self) Failure!void {
            try s.canvases.clear();
        }

        pub fn finish(s: *Self) root.Error!void {
            try s.canvases.finish();
        }

        /// Adds what the draw that `again.run()` does would write. Puts the game's state back.
        pub fn add(s: *Self, again: anytype) root.Error!Lists.Added {
            const cx = s.canvases.device.device;
            if (is_8) try check(cx.CaptureStateBlock(s.block)) else try s.block.capture(cx);
            const theirs: Targets = .of(cx);
            defer {
                theirs.restore(cx);
                // Last, as the viewport changes with the target
                s.apply();
            }
            var desc: D.D3DSURFACE_DESC = .{};
            try check(((if (is_8) theirs.color else theirs.color[0]) orelse return error.Failed).GetDesc(&desc));
            const c = try s.canvases.next(.{ .width = desc.Width, .height = desc.Height, .samples = @max(n(desc.MultiSampleType), 1), .quality = if (is_8) 0 else desc.MultiSampleQuality });
            const target = c.target.surface;
            if (is_8) try check(cx.SetRenderTarget(target, theirs.depth)) else {
                try check(cx.SetRenderTarget(0, target));
                for (theirs.color[1..], 1..) |x, i| if (x != null) {
                    _ = cx.SetRenderTarget(@intCast(i), null);
                };
            }
            if (c.count == 0) try check(cx.Clear(0, null, n(D.D3DCLEAR_TARGET), 0xFFFFFFFF, 0, 0));
            s.apply();
            for ([_]struct { D.D3DRENDERSTATETYPE, u32 }{
                .{ .D3DRS_COLORWRITEENABLE, @as(u32, 1) << @intCast(c.count) },
                .{ .D3DRS_ZWRITEENABLE, 0 },
                .{ .D3DRS_STENCILWRITEMASK, 0 },
                // All it writes is 0
                .{ .D3DRS_ALPHABLENDENABLE, 1 },
                .{ .D3DRS_SRCBLEND, n(D.D3DBLEND.D3DBLEND_ZERO) },
                .{ .D3DRS_DESTBLEND, n(D.D3DBLEND.D3DBLEND_ZERO) },
                .{ .D3DRS_BLENDOP, n(D.D3DBLENDOP.D3DBLENDOP_ADD) },
            }) |x| _ = cx.SetRenderState(x[0], x[1]);
            if (!is_8) _ = cx.SetRenderState(.D3DRS_SEPARATEALPHABLENDENABLE, 0);
            again.run();
            return s.canvases.drew(c);
        }

        fn apply(s: *Self) void {
            const cx = s.canvases.device.device;
            _ = if (is_8) cx.ApplyStateBlock(s.block) else s.block.apply(cx);
        }
    };
}
