//! Has a D3D10 or D3D11 game bind ours in place of its textures. In only while some are replaced.

const std = @import("std");
const os = @import("lib_os");
const hook = @import("host_hook");
const gpu = @import("lib_gpu");
const root = @import("../root.zig");
const api = @import("api.zig");
const Replaced = @import("../Replaced.zig");

const com = os.com;

pub fn Swaps(comptime which: api.Which) type {
    return struct {
        const Self = @This();
        const X = api.Api(which);
        const Recorder = @import("Recorder.zig").Recorder(which);
        const IDevice = X.IDevice;
        const IContext = X.IContext;
        const IView = X.IView;

        calls: Calls = .{},
        table: api.Table(IContext, Calls.names[0..].*) = .{},

        /// The one ours are on.
        device: ?*IDevice = null,

        /// `Replaced.changes`, as of what's bound.
        applied: u32 = 0,

        /// Views of the game's textures we've bound again, held as D3D10 doesn't.
        again: std.ArrayList(*IView) = .empty,

        const Calls = hook.Group(*Self, root.hooking, if (X.is_10) .{
            .VSSetShaderResources = Swapped("VSSetShaderResources"),
            .GSSetShaderResources = Swapped("GSSetShaderResources"),
            .PSSetShaderResources = Swapped("PSSetShaderResources"),
        } else .{
            .VSSetShaderResources = Swapped("VSSetShaderResources"),
            .HSSetShaderResources = Swapped("HSSetShaderResources"),
            .DSSetShaderResources = Swapped("DSSetShaderResources"),
            .GSSetShaderResources = Swapped("GSSetShaderResources"),
            .PSSetShaderResources = Swapped("PSSetShaderResources"),
            .CSSetShaderResources = Swapped("CSSetShaderResources"),
        });

        fn Swapped(comptime name: []const u8) type {
            return hook.Around("swaps " ++ @typeName(IContext) ++ name, *Self, @typeInfo(@FieldType(IContext.VTable, name)).pointer.child, bind);
        }

        fn of(s: *Self) *Recorder {
            return @alignCast(@fieldParentPtr("swaps", s));
        }

        pub fn leave(s: *Self) void {
            _ = s.calls.leave();
            s.letGo();
        }

        /// False if a call never left.
        pub fn close(s: *Self) bool {
            const is_clear = s.calls.close();
            s.letGo();
            return is_clear;
        }

        fn letGo(s: *Self) void {
            s.of().seen.replaced.letGo(true);
            for (s.again.items) |v| _ = v.Release();
            s.again.clearAndFree(s.of().seen.a);
            s.device = null;
        }

        pub fn findContext(s: *Self, context: *IContext) void {
            s.table.look(s, &s.calls, context);
        }

        /// Each frame, on the thread that shows it.
        pub fn step(s: *Self, device: *IDevice, context: *IContext) void {
            const replaced = &s.of().seen.replaced;
            if (s.device != device) s.letGo();
            s.device = device;
            s.dropUnbound(context);
            const changes = replaced.changes.load(.acquire);
            if (replaced.isAny()) {
                // Each time, as D3D11 swaps a context's functions for others as its state changes
                s.findContext(context);
                if (!X.is_10) s.of().uses.findDeferred(device);
                s.calls.enter(s);
                // The game may never bind it again
                if (changes != s.applied) s.rebind(context);
            }
            s.applied = changes;
            replaced.sweep(true);
            if (!replaced.isAny()) _ = s.calls.leave();
        }

        /// Has what's bound already show what it should.
        fn rebind(s: *Self, context: *IContext) void {
            _ = root.ours.enter();
            defer _ = root.ours.leave();
            const d = s.of();
            inline for (X.stages) |stage| {
                var views: [X.slots]?*IView = @splat(null);
                @field(IContext, stage[1] ++ "GetShaderResources")(context, 0, X.slots, @ptrCast(&views));
                for (views, 0..) |bound, slot| {
                    const view = bound orelse continue;
                    defer _ = view.Release();
                    const now = @intFromPtr(X.resourceOf(view));
                    const handle = d.seen.replaced.theirs(now);
                    var to: ?*IView = null;
                    if (s.oursFor(handle, view)) |ours| {
                        defer ours.one.release();
                        to = ours.view;
                        if (to) |x| _ = x.AddRef();
                    } else if (handle != now) {
                        to = s.viewOf(handle, view);
                        if (X.is_10) if (to) |x| s.hold(x);
                    }
                    const next = to orelse continue;
                    defer _ = next.Release();
                    if (next != view) @field(IContext, stage[1] ++ "SetShaderResources")(context, @intCast(slot), 1, @ptrCast(&to));
                }
            }
        }

        fn hold(s: *Self, view: *IView) void {
            s.again.append(s.of().seen.a, view) catch return;
            _ = view.AddRef();
        }

        fn dropUnbound(s: *Self, context: *IContext) void {
            var i = s.again.items.len;
            while (i > 0) {
                i -= 1;
                if (!isBound(context, s.again.items[i])) _ = s.again.swapRemove(i).Release();
            }
        }

        fn isBound(context: *IContext, view: *IView) bool {
            var is_there = false;
            inline for (X.stages) |stage| {
                var views: [X.slots]?*IView = @splat(null);
                @field(IContext, stage[1] ++ "GetShaderResources")(context, 0, X.slots, @ptrCast(&views));
                for (views) |one| if (one) |x| {
                    if (x == view) is_there = true;
                    _ = x.Release();
                };
            }
            return is_there;
        }

        /// The game's own texture, seen as `ours` was in place of it. The caller's.
        fn viewOf(s: *Self, handle: u64, ours: *IView) ?*IView {
            const held = s.of().seen.hold(handle) orelse return null;
            defer held.drop();
            const texture: *X.ITexture = @ptrFromInt(@as(usize, @intCast(handle)));
            var what: X.S("TEXTURE2D_DESC") = .{};
            texture.GetDesc(&what);
            var desc = X.descOf(ours);
            const format = gpu.fromDxgi(what.Format) orelse return null;
            desc.Format = gpu.toDxgi(gpu.withSrgb(format, isSrgb(&desc))) orelse return null;
            desc.Anonymous = .{ .Texture2D = .{ .MostDetailedMip = 0, .MipLevels = std.math.maxInt(u32) } };
            const device = X.deviceOf(ours);
            defer _ = device.Release();
            var out: *IView = undefined;
            return if (com.ok(device.CreateShaderResourceView(@ptrCast(texture), &desc, &out))) out else null;
        }

        fn isSrgb(desc: *const X.S("SHADER_RESOURCE_VIEW_DESC")) bool {
            return if (gpu.fromDxgi(desc.Format)) |f| f.isSrgb() else false;
        }

        /// `view` is good until `one`'s released.
        const Ours = struct { one: *Replaced.One, view: ?*IView };

        /// What's in place of `handle`, which `theirs` shows. Any thread.
        fn oursFor(s: *Self, handle: u64, theirs: *IView) ?Ours {
            const one = s.of().seen.replaced.get(handle) orelse return null;
            const desc = X.descOf(theirs);
            // A shader takes only the kind of view it's written for
            if (desc.ViewDimension != .D3D_SRV_DIMENSION_TEXTURE2D) return .{ .one = one, .view = null };
            const made = one.object(isSrgb(&desc), theirs, make);
            return .{ .one = one, .view = if (made) |o| @ptrFromInt(@as(usize, @intCast(o.bound))) else null };
        }

        fn bind(s: *Self, original: anytype, a: anytype) void {
            const views = @as(?[*]const ?*IView, @ptrCast(a[3])) orelse return @call(.auto, original, a);
            if (root.isOurs() or a[2] > X.slots) return @call(.auto, original, a);
            defer s.table.look(s, &s.calls, a[0]);
            var swapped: [X.slots]?*IView = undefined;
            var used: [X.slots]*Replaced.One = undefined;
            var count: usize = 0;
            defer for (used[0..count]) |one| one.release();
            for (views[0..a[2]], swapped[0..a[2]]) |view, *to| {
                to.* = view;
                const theirs = view orelse continue;
                const ours = s.oursFor(@intFromPtr(X.resourceOf(theirs)), theirs) orelse continue;
                used[count] = ours.one;
                count += 1;
                if (ours.view) |x| to.* = x;
            }
            if (count == 0) return @call(.auto, original, a);
            var with = a;
            with[3] = @ptrCast(&swapped);
            @call(.auto, original, with);
        }

        /// On `theirs`' device, which can be used on any thread.
        fn make(theirs: *IView, pixels: *const Replaced.Picture, srgb: bool) ?Replaced.Object {
            _ = root.ours.enter();
            defer _ = root.ours.leave();
            const device = X.deviceOf(theirs);
            defer _ = device.Release();
            const view = X.makeView(device, pixels, srgb) orelse return null;
            return .{ .handle = @intFromPtr(X.resourceOf(view)), .bound = @intFromPtr(view), .free = free };
        }

        fn free(o: Replaced.Object) void {
            com.release(@ptrFromInt(@as(usize, @intCast(o.bound))));
        }
    };
}
