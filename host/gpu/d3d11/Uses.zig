//! What a game's D3D10 device or D3D11 contexts do, while it's counted, marked or taken.

const std = @import("std");
const os = @import("lib_os");
const hook = @import("host_hook");
const gpu = @import("lib_gpu");
const root = @import("../root.zig");
const api = @import("api.zig");
const Frame = @import("../Frame.zig");
const Program = @import("../Program.zig");
const With = @import("../Taking.zig").With;
const Textures = @import("../Textures.zig");
const W = @import("wraith").Wraith;

const com = os.com;
const HRESULT = os.sys.Win32.Foundation.HRESULT;
const Clock = gpu.d3d11.Clock;
const Counter = os.atomic.Value(u32);
const none = Frame.none;
const log = std.log.scoped(.graphics);

pub fn Uses(comptime which: api.Which) type {
    return struct {
        const Self = @This();
        const X = api.Api(which);
        const D = X.D;
        const Recorder = @import("Recorder.zig").Recorder(which);
        const Marks = @import("Marks.zig").Marks(which);
        const IDevice = X.IDevice;
        const Spots = if (X.is_10) gpu.d3d10.Spots else gpu.d3d11.Spots;
        const Taking = @import("../Taking.zig").Taking(Clock, gpu.d3d11.Device, Spots);
        const IContext = X.IContext;
        const IAnnotation = if (X.is_10) void else D.ID3DUserDefinedAnnotation;

        a: std.mem.Allocator,
        calls: Calls = .{},
        table: Table = .{},

        /// The game's, once it's shown a frame, for the thread that does.
        device: ?*IDevice = null,

        /// The device whose deferred contexts' functions are known.
        deferred: ?*IDevice = null,

        /// This frame's, then the last one's.
        draws: Counter = .init(0),

        dispatches: Counter = .init(0),
        last_draws: Counter = .init(0),
        last_dispatches: Counter = .init(0),

        /// What's marked is drawn with this.
        flat: Marks.Flat = .{},

        /// Its lock is for what follows too.
        taking: Taking,

        /// The game's own, once it's shown a frame. Only changed by the thread that does.
        context: ?*IContext = null,

        /// The game's own context, whose commands go straight in the frame.
        direct: List = .{},

        /// Deferred contexts, once all they've recorded since they were last empty is known.
        lists: std.hash_map.Auto(usize, *List) = .empty,

        /// What each finished list does.
        finished: std.hash_map.Auto(usize, *Frame) = .empty,

        /// Its frame is the taken one for the game's own context, and its own for a deferred one.
        const List = @import("../Direct.zig").Direct(Self, Taking, *IContext);

        const Calls = hook.Group(*Self, root.hooking, if (X.is_10) .{
            .Draw = Drawn("Draw"),
            .DrawIndexed = Drawn("DrawIndexed"),
            .DrawInstanced = Drawn("DrawInstanced"),
            .DrawIndexedInstanced = Drawn("DrawIndexedInstanced"),
            .DrawAuto = Drawn("DrawAuto"),
            .OMSetRenderTargets = Before(IContext, "OMSetRenderTargets", setsTargets),
            .ClearRenderTargetView = Before(IContext, "ClearRenderTargetView", clearsTarget),
            .ClearDepthStencilView = Before(IContext, "ClearDepthStencilView", clearsTarget),
            .Map1D = hook.Heard("uses Map1D", *Self, FnOf(X.I("Texture1D"), "Map"), mapped),
            .Map2D = hook.Heard("uses Map2D", *Self, FnOf(X.ITexture, "Map"), mapped),
            .Map3D = hook.Heard("uses Map3D", *Self, FnOf(X.I("Texture3D"), "Map"), mapped),
            .UpdateSubresource = Before(IContext, "UpdateSubresource", updates),
            .CopyResource = Before(IContext, "CopyResource", copies),
            .CopySubresourceRegion = Before(IContext, "CopySubresourceRegion", copiesRegion),
            .ResolveSubresource = Before(IContext, "ResolveSubresource", resolves),
            .GenerateMips = Before(IContext, "GenerateMips", generates),
        } else .{
            .Draw = Drawn("Draw"),
            .DrawIndexed = Drawn("DrawIndexed"),
            .DrawInstanced = Drawn("DrawInstanced"),
            .DrawIndexedInstanced = Drawn("DrawIndexedInstanced"),
            .DrawAuto = Drawn("DrawAuto"),
            .DrawInstancedIndirect = Drawn("DrawInstancedIndirect"),
            .DrawIndexedInstancedIndirect = Drawn("DrawIndexedInstancedIndirect"),
            .Dispatch = Drawn("Dispatch"),
            .DispatchIndirect = Drawn("DispatchIndirect"),
            .OMSetRenderTargets = Before(IContext, "OMSetRenderTargets", setsTargets),
            .OMSetRenderTargetsAndUnorderedAccessViews = Before(IContext, "OMSetRenderTargetsAndUnorderedAccessViews", setsTargets),
            .ClearRenderTargetView = Before(IContext, "ClearRenderTargetView", clearsTarget),
            .ClearDepthStencilView = Before(IContext, "ClearDepthStencilView", clearsTarget),
            .ClearUnorderedAccessViewUint = Before(IContext, "ClearUnorderedAccessViewUint", clears),
            .ClearUnorderedAccessViewFloat = Before(IContext, "ClearUnorderedAccessViewFloat", clears),
            .ClearView = Before(D.ID3D11DeviceContext1, "ClearView", clearsAny),
            .Map = hook.Heard("uses Map", *Self, FnOf(IContext, "Map"), mapped),
            .UpdateSubresource = Before(IContext, "UpdateSubresource", updates),
            .UpdateSubresource1 = Before(D.ID3D11DeviceContext1, "UpdateSubresource1", updates),
            .CopyResource = Before(IContext, "CopyResource", copies),
            .CopySubresourceRegion = Before(IContext, "CopySubresourceRegion", copiesRegion),
            .CopySubresourceRegion1 = Before(D.ID3D11DeviceContext1, "CopySubresourceRegion1", copiesRegion),
            .ResolveSubresource = Before(IContext, "ResolveSubresource", resolves),
            .GenerateMips = Before(IContext, "GenerateMips", generates),
            .BeginEvent = Before(IAnnotation, "BeginEvent", beginsEvent),
            .EndEvent = Before(IAnnotation, "EndEvent", endsEvent),
            .BeginEventInt = Before(D.ID3D11DeviceContext2, "BeginEventInt", beginsEvent),
            .EndEventInt = Before(D.ID3D11DeviceContext2, "EndEvent", endsEvent),
            .CreateDeferredContext = MadeContext(IDevice, "CreateDeferredContext"),
            .CreateDeferredContext1 = MadeContext(D.ID3D11Device1, "CreateDeferredContext1"),
            .CreateDeferredContext2 = MadeContext(D.ID3D11Device2, "CreateDeferredContext2"),
            .CreateDeferredContext3 = MadeContext(D.ID3D11Device3, "CreateDeferredContext3"),
            .FinishCommandList = hook.Around("uses FinishCommandList", *Self, FnOf(IContext, "FinishCommandList"), finishes),
            .ExecuteCommandList = Before(IContext, "ExecuteCommandList", executes),
        });

        const Table = api.Table(IContext, .{
            "Draw",                  "DrawIndexed",           "DrawInstanced",     "DrawIndexedInstanced", "DrawAuto",              "OMSetRenderTargets",
            "ClearRenderTargetView", "ClearDepthStencilView", "UpdateSubresource", "CopyResource",         "CopySubresourceRegion", "ResolveSubresource",
            "GenerateMips",
        } ++ if (X.is_10) .{} else .{
            "DrawInstancedIndirect",        "DrawIndexedInstancedIndirect",  "Dispatch", "DispatchIndirect",  "OMSetRenderTargetsAndUnorderedAccessViews",
            "ClearUnorderedAccessViewUint", "ClearUnorderedAccessViewFloat", "Map",      "FinishCommandList", "ExecuteCommandList",
        });

        fn FnOf(comptime I: type, comptime name: []const u8) type {
            return @typeInfo(@FieldType(I.VTable, name)).pointer.child;
        }

        /// Hears of the game's calls, before each.
        fn Before(comptime I: type, comptime name: []const u8, comptime heard: anytype) type {
            return hook.Around("uses " ++ @typeName(I) ++ name, *Self, FnOf(I, name), struct {
                fn call(u: *Self, original: anytype, a: anytype) @typeInfo(FnOf(I, name)).@"fn".return_type.? {
                    if (root.isOurs()) return @call(.auto, original, a);
                    heard(u, a);
                    // What its annotations are on isn't one
                    defer if (I != IAnnotation) u.table.look(u, &u.calls, a[0]);
                    // D3D11 does some by calling others
                    _ = root.ours.enter();
                    defer _ = root.ours.leave();
                    return @call(.auto, original, a);
                }
            }.call);
        }

        fn MadeContext(comptime I: type, comptime name: []const u8) type {
            return hook.Heard("uses " ++ @typeName(I) ++ name, *Self, FnOf(I, name), madeContext);
        }

        fn Drawn(comptime name: []const u8) type {
            return hook.Around("uses " ++ @typeName(IContext) ++ name, *Self, FnOf(IContext, name), struct {
                fn call(u: *Self, original: anytype, a: anytype) void {
                    if (root.isOurs()) return @call(.auto, original, a);
                    u.drawn(original, a, name);
                    u.table.look(u, &u.calls, a[0]);
                }
            }.call);
        }

        pub fn init(a: std.mem.Allocator) Self {
            return .{ .a = a, .taking = .{ .a = a } };
        }

        pub fn of(u: *Self) *Recorder {
            return @alignCast(@fieldParentPtr("uses", u));
        }

        /// False if a call never left.
        pub fn close(u: *Self) bool {
            if (!u.calls.close()) return false;
            u.taking.stop();
            u.forget();
            u.lists.deinit(u.a);
            u.finished.deinit(u.a);
            u.flat.drop();
            return true;
        }

        /// Each frame, on the thread that shows it.
        pub fn step(u: *Self, device: *IDevice, context: *IContext) void {
            u.last_draws.store(u.draws.swap(0, .monotonic), .monotonic);
            u.last_dispatches.store(u.dispatches.swap(0, .monotonic), .monotonic);
            u.device = device;
            {
                u.taking.lock.lock();
                defer u.taking.lock.unlock();
                if (u.context) |was| if (u.listOf(was)) |l| {
                    l.endRun(u, was);
                    l.copyAfter(u, was, 0);
                };
                u.context = context;
            }
            u.taking.endFrame();
            if (!u.taking.isOn()) {
                u.forget();
            }
            const marked = root.getMarked();
            if (marked != null and marked.?.how == .highlight) u.flat.ready(device) else u.flat.drop();
            if (marked != null or root.counting.load(.monotonic) or Textures.matching.load(.monotonic) or root.previewed.load(.monotonic) != 0 or u.taking.isOn()) u.follow() else _ = u.calls.leave();
        }

        fn follow(u: *Self) void {
            const device = u.device orelse return;
            // Each time, as D3D11 swaps a context's functions for others as its state changes
            u.findContext(u.context.?);
            if (X.is_10) return u.calls.enter(u);
            u.findDeferred(device);
            api.findIn(u, &u.calls, IDevice, device, .{"CreateDeferredContext"});
            api.findIn(u, &u.calls, D.ID3D11Device1, device, .{"CreateDeferredContext1"});
            api.findIn(u, &u.calls, D.ID3D11Device2, device, .{"CreateDeferredContext2"});
            api.findIn(u, &u.calls, D.ID3D11Device3, device, .{"CreateDeferredContext3"});
            u.calls.enter(u);
        }

        /// Deferred contexts have functions of their own, which one of ours tells.
        pub fn findDeferred(u: *Self, device: *IDevice) void {
            if (u.deferred == device) return;
            u.deferred = device;
            _ = root.ours.enter();
            defer _ = root.ours.leave();
            var ours: *IContext = undefined;
            if (!com.ok(device.CreateDeferredContext(0, &ours))) return;
            defer _ = ours.Release();
            u.findContext(ours);
            u.of().swaps.findContext(ours);
        }

        /// D3D10's textures are mapped by themselves.
        pub fn findMap(u: *Self, it: *X.IResource, shape: W.TextureShape) void {
            switch (shape) {
                .line => u.calls.find(u, "Map1D", @intFromPtr(@as(*X.I("Texture1D"), @ptrCast(it)).vtbl.Map)),
                .volume => u.calls.find(u, "Map3D", @intFromPtr(@as(*X.I("Texture3D"), @ptrCast(it)).vtbl.Map)),
                else => u.calls.find(u, "Map2D", @intFromPtr(@as(*X.ITexture, @ptrCast(it)).vtbl.Map)),
            }
        }

        fn findContext(u: *Self, context: *IContext) void {
            u.table.look(u, &u.calls, context);
            if (X.is_10) return;
            // Windows 8's
            api.findIn(u, &u.calls, D.ID3D11DeviceContext1, context, .{ "ClearView", "UpdateSubresource1", "CopySubresourceRegion1" });
            api.findIn(u, &u.calls, IAnnotation, context, .{ "BeginEvent", "EndEvent" });
            if (com.query(D.ID3D11DeviceContext2, context)) |it| {
                defer _ = it.Release();
                u.calls.find(u, "BeginEventInt", @intFromPtr(it.vtbl.BeginEventInt));
                u.calls.find(u, "EndEventInt", @intFromPtr(it.vtbl.EndEvent));
            }
        }

        // Taking a frame

        /// As `Taking.start`.
        pub fn take(u: *Self, clock: ?*Clock, device: ?*gpu.d3d11.Device, with: With) error{ OutOfMemory, Failed, DeviceLost }!bool {
            if (u.taking.isAny()) return false;
            u.forget();
            const its = if (clock) |c| (if (c.begin()) |_| c else |_| null) else null;
            if (!try u.taking.start(its, device, with)) return false;
            u.follow();
            return true;
        }

        /// Nothing uses the clock or the device it's given from here.
        pub fn dropClock(u: *Self) void {
            u.taking.stop();
            _ = u.calls.leave();
            u.forget();
        }

        /// What's been recorded for a frame that isn't taken now.
        fn forget(u: *Self) void {
            u.taking.lock.lock();
            defer u.taking.lock.unlock();
            u.direct.clear(u.a);
            var lists = u.lists.valueIterator();
            while (lists.next()) |l| u.drop(l.*);
            u.lists.clearRetainingCapacity();
            var finished = u.finished.valueIterator();
            while (finished.next()) |f| f.*.destroy();
            u.finished.clearRetainingCapacity();
        }

        fn drop(u: *Self, l: *List) void {
            if (l.frame) |f| f.destroy();
            l.clear(u.a);
            u.a.destroy(l);
        }

        /// Null for one whose commands aren't all written down. Under `taking.lock`, as is all that takes a `List`.
        fn listOf(u: *Self, context: *IContext) ?*List {
            if (!u.taking.isOn()) return null;
            if (u.context != context) return u.lists.get(@intFromPtr(context));
            u.direct.frame = u.taking.frame orelse return null;
            return &u.direct;
        }

        /// `context` is empty from here.
        fn begin(u: *Self, context: usize) error{OutOfMemory}!void {
            if (u.lists.fetchRemove(context)) |old| u.drop(old.value);
            try u.lists.ensureUnusedCapacity(u.a, 1);
            const l = try u.a.create(List);
            errdefer u.a.destroy(l);
            l.* = .{ .frame = try .create(u.a) };
            u.lists.putAssumeCapacity(context, l);
        }

        pub fn copyOf(u: *Self, s: *Taking.Saving, context: *IContext, t: *const W.DrawnTarget, why: *gpu.Unsupported) gpu.Error!*gpu.Shared {
            const held = u.of().seen.hold(t.handle) orelse return error.Failed;
            defer held.drop();
            _ = root.ours.enter();
            defer _ = root.ours.leave();
            return s.device.share(if (X.is_10) s.device.context else context, .{ .handle = t.handle, .states = .{ .all = .{ .access = 0 } } }, .{ .level = .{ .at = t.level }, .layer = t.layer }, why);
        }

        /// D3D10's are told by the D3D11 it's run on.
        pub fn markOn(clock: *Clock, context: *IContext) ?u32 {
            return clock.mark(if (X.is_10) clock.device.context else context);
        }

        /// Around a run, or the GPU can get its first mark early and count its wait.
        pub fn submit(u: *Self, l: *const List, context: *IContext) void {
            if (u.taking.clock != null and l == &u.direct) context.Flush();
        }

        fn madeContext(u: *Self, a: anytype, hr: HRESULT) void {
            if (!com.ok(hr) or root.isOurs() or !u.taking.isOn()) return;
            const out = a[2] orelse return;
            u.taking.lock.lock();
            defer u.taking.lock.unlock();
            if (u.taking.isOn()) u.begin(@intFromPtr(out.*)) catch {};
        }

        fn finishes(u: *Self, original: anytype, a: anytype) HRESULT {
            if (root.isOurs() or !u.taking.isOn()) return @call(.auto, original, a);
            const context: *IContext = @ptrCast(a[0]);
            {
                u.taking.lock.lock();
                defer u.taking.lock.unlock();
                if (u.listOf(context)) |l| {
                    l.endRun(u, context);
                    l.copyAfter(u, context, 0);
                }
            }
            const hr = done: {
                _ = root.ours.enter();
                defer _ = root.ours.leave();
                break :done @call(.auto, original, a);
            };
            if (com.ok(hr)) u.madeList(context, if (a[2]) |out| @intFromPtr(out.*) else null) catch {};
            return hr;
        }

        /// `context` has made what it's recorded into `list`, if that was asked for.
        fn madeList(u: *Self, context: *IContext, list: ?usize) !void {
            u.taking.lock.lock();
            defer u.taking.lock.unlock();
            if (!u.taking.isOn()) return;
            if (list) |handle| {
                // One that was freed had the same address
                if (u.finished.fetchRemove(handle)) |old| old.value.destroy();
                if (u.lists.get(@intFromPtr(context))) |l| {
                    try u.finished.put(u.a, handle, l.frame.?);
                    l.frame = null;
                }
            }
            try u.begin(@intFromPtr(context));
        }

        fn executes(u: *Self, a: anytype) void {
            if (!u.taking.isOn()) return;
            const context: *IContext = @ptrCast(a[0]);
            u.taking.lock.lock();
            defer u.taking.lock.unlock();
            const l = u.listOf(context) orelse return;
            l.endRun(u, context);
            l.copyAfter(u, context, 0);
            const f = l.frame.?;
            if (u.finished.get(@intFromPtr(a[1]))) |done| {
                const first = f.commands.items.len;
                if (f.append(done)) return l.copyReads(u, context, first) else |_| {}
            }
            f.missed += 1;
            f.commands.append(f.arena.allocator(), .{ .it = .{ .kind = .unknown, .name = .from("ExecuteCommandList") } }) catch {};
        }

        // The game's names

        /// Either of a context's own, or its annotation's.
        fn beginsEvent(u: *Self, a: anytype) void {
            if (!u.taking.isOn()) return;
            const context = com.query(IContext, a[0]) orelse return;
            defer _ = context.Release();
            u.taking.lock.lock();
            defer u.taking.lock.unlock();
            const l = u.listOf(context) orelse return;
            l.pushWide(u.a, std.mem.span(a[1])) catch l.lose();
        }

        fn endsEvent(u: *Self, a: anytype) void {
            if (!u.taking.isOn()) return;
            const context = com.query(IContext, a[0]) orelse return;
            defer _ = context.Release();
            u.taking.lock.lock();
            defer u.taking.lock.unlock();
            const l = u.listOf(context) orelse return;
            l.pop(u.a);
        }

        // What's drawn into

        fn setsTargets(u: *Self, a: anytype) void {
            if (!root.counting.load(.monotonic)) return;
            const d = u.of();
            const keeps = std.math.maxInt(u32);
            if (a[1] != keeps) if (a[2]) |first| for (@as([*]const ?*X.ITarget, @ptrCast(first))[0..a[1]]) |one| if (one) |view| {
                if (d.seeView(view)) |handle| _ = d.seen.used(handle);
            };
            if (a[3]) |view| if (d.seeView(view)) |handle| {
                _ = d.seen.used(handle);
            };
        }

        /// Null if it's a buffer.
        fn targetOf(d: *Recorder, view: anytype) ?W.DrawnTarget {
            const handle = d.seeView(view) orelse return null;
            const what, _ = d.seen.describe(handle) orelse return null;
            const level = levelOf(view);
            const by: u5 = @intCast(@min(level, 31));
            return .{
                .handle = handle,
                .size = .{ .width = @max(what.size.width >> by, 1), .height = @max(what.size.height >> by, 1) },
                .level = level,
                .layer = layerOf(view),
                .format = what.format,
                .depth = @TypeOf(view) == *X.IDepth,
            };
        }

        /// The first level a view of a texture shows.
        fn levelOf(view: anytype) u32 {
            var desc: @typeInfo(@typeInfo(@TypeOf(@TypeOf(view.*).GetDesc)).@"fn".param_types[1].?).pointer.child = undefined;
            view.GetDesc(&desc);
            const name = std.enums.tagName(@TypeOf(desc.ViewDimension), desc.ViewDimension) orelse return 0;
            if (std.mem.find(u8, name, "2DMS") != null) return 0;
            // First in all of the rest
            return @as(*const u32, @ptrCast(&desc.Anonymous)).*;
        }

        /// The first layer a target's view of an array shows.
        fn layerOf(view: anytype) u32 {
            var desc: @typeInfo(@typeInfo(@TypeOf(@TypeOf(view.*).GetDesc)).@"fn".param_types[1].?).pointer.child = undefined;
            view.GetDesc(&desc);
            const name = std.enums.tagName(@TypeOf(desc.ViewDimension), desc.ViewDimension) orelse return 0;
            if (!std.mem.endsWith(u8, name, "ARRAY")) return 0;
            const all: *const [2]u32 = @ptrCast(&desc.Anonymous);
            return all[@intFromBool(std.mem.find(u8, name, "2DMS") == null)];
        }

        /// What's drawn into now, in `out`.
        fn intoNow(d: *Recorder, context: *IContext, out: *[9]W.DrawnTarget) []const W.DrawnTarget {
            var views: [8]?*X.ITarget = @splat(null);
            var depth: ?*X.IDepth = null;
            context.OMGetRenderTargets(views.len, @ptrCast(&views), @ptrCast(&depth));
            var n: usize = 0;
            for (views) |one| if (one) |view| {
                defer _ = view.Release();
                out[n] = targetOf(d, view) orelse continue;
                n += 1;
            };
            if (depth) |view| {
                defer _ = view.Release();
                if (targetOf(d, view)) |t| {
                    out[n] = t;
                    n += 1;
                }
            }
            return out[0..n];
        }

        // What's done besides drawing

        /// A command that isn't a draw. Buffers are left out of `read` and `written`.
        fn moves(u: *Self, on: anytype, kind: W.DrawnKind, name: []const u8, targets: []const W.DrawnTarget, read: ?*X.IResource, written: ?*X.IResource) void {
            if (!u.taking.isOn()) return;
            const context: *IContext = @ptrCast(on);
            const d = u.of();
            const from = if (read) |x| d.seeResource(x) else null;
            const to = if (written) |x| d.seeResource(x) else null;
            // Games fill buffers all the time
            if (to == null and std.mem.eql(u8, name, "UpdateSubresource")) return;
            u.taking.lock.lock();
            defer u.taking.lock.unlock();
            const l = u.listOf(context) orelse return;
            l.noteMove(u, context, .{ .kind = kind, .name = .from(name) }, targets, if (from) |x| .{ .handle = x } else null, if (to) |x| .{ .handle = x } else null) catch l.lose();
        }

        fn clearsTarget(u: *Self, a: anytype) void {
            if (!u.taking.isOn()) return;
            const into = targetOf(u.of(), a[1]) orelse return;
            u.moves(a[0], .clear, if (into.depth) "ClearDepthStencilView" else "ClearRenderTargetView", &.{into}, null, null);
        }

        fn clears(u: *Self, a: anytype) void {
            if (u.taking.isOn()) u.moves(a[0], .clear, "ClearUnorderedAccessView", &.{}, null, X.resourceOf(a[1]));
        }

        fn clearsAny(u: *Self, a: anytype) void {
            if (!u.taking.isOn()) return;
            if (com.query(X.ITarget, a[1])) |view| {
                defer _ = view.Release();
                const into = targetOf(u.of(), view) orelse return;
                return u.moves(a[0], .clear, "ClearView", &.{into}, null, null);
            }
            u.moves(a[0], .clear, "ClearView", &.{}, null, X.resourceOf(a[1]));
        }

        fn wrote(u: *Self, it: *X.IResource) void {
            u.of().seen.wrote(@intFromPtr(it));
        }

        fn mapped(u: *Self, a: anytype, hr: HRESULT) void {
            const it, const how = if (X.is_10) .{ a[0], a[2] } else .{ a[1], a[3] };
            if (!com.ok(hr) or X.is(how, "MAP_READ") or root.isOurs()) return;
            u.wrote(@ptrCast(it));
            // A deferred one's isn't there till that's run
            if (!X.is_10 and u.taking.isOn() and a[0].GetType() == .D3D11_DEVICE_CONTEXT_DEFERRED) if (u.of().seeResource(@ptrCast(it)) != null) u.moves(a[0], .copy, "Map", &.{}, null, @ptrCast(it));
        }

        fn updates(u: *Self, a: anytype) void {
            u.wrote(a[1]);
            u.moves(a[0], .copy, "UpdateSubresource", &.{}, null, a[1]);
        }

        fn copies(u: *Self, a: anytype) void {
            u.wrote(a[1]);
            u.moves(a[0], .copy, "CopyResource", &.{}, a[2], a[1]);
        }

        fn copiesRegion(u: *Self, a: anytype) void {
            u.wrote(a[1]);
            u.moves(a[0], .copy, "CopySubresourceRegion", &.{}, a[6], a[1]);
        }

        fn resolves(u: *Self, a: anytype) void {
            u.moves(a[0], .resolve, "ResolveSubresource", &.{}, a[3], a[1]);
        }

        fn generates(u: *Self, a: anytype) void {
            if (!u.taking.isOn()) return;
            const it = X.resourceOf(a[1]);
            u.moves(a[0], .copy, "GenerateMips", &.{}, it, it);
        }

        // Drawing

        const stages = X.stages;
        const slots = X.slots;

        /// All of a stage's.
        const every = [_]gpu.bytecode.Binding{.{ .kind = .shader, .first = 0, .last = slots - 1 }};

        /// What a draw is with, asked for each time, as much can change it. With references.
        const Bound = struct {
            shaders: [stages.len]?*X.IObject = @splat(null),
            programs: [stages.len]?*Program = @splat(null),

            fn of(d: *Recorder, context: *IContext, comptime computes: bool) Bound {
                var b: Bound = .{};
                inline for (stages, &b.shaders, &b.programs) |stage, *shader, *program| if (comptime (stage[0] == .compute) == computes) {
                    shader.* = X.getShader(context, stage[1]);
                    if (shader.*) |x| program.* = d.programs.see(x, stage[0]);
                };
                return b;
            }

            fn drop(b: *const Bound) void {
                for (b.shaders) |s| if (s) |x| {
                    _ = x.Release();
                };
            }

            fn has(b: *const Bound, handle: u64) bool {
                for (b.shaders) |s| if (s) |x| if (@intFromPtr(x) == handle) return true;
                return false;
            }

            /// Gives `to` each texture its shaders read or write, which can be there twice.
            fn eachTexture(b: *const Bound, d: *Recorder, context: *IContext, comptime computes: bool, to: anytype) !void {
                inline for (stages, b.programs) |stage, program| if (comptime (stage[0] == .compute) == computes) if (program) |p| {
                    const its = if (p.stages[0].code) |c| c.bindings else null;
                    for (its orelse &every) |x| {
                        if (x.first >= slots) continue;
                        const count = @min(x.last, slots - 1) - x.first + 1;
                        switch (x.kind) {
                            .shader => {
                                var views: [slots]?*X.IView = @splat(null);
                                @field(IContext, stage[1] ++ "GetShaderResources")(context, x.first, count, @ptrCast(&views));
                                try giveEach(d, views[0..count], stage[0], x.first, to);
                            },
                            .unordered => if (!X.is_10) {
                                var views: [slots]?*D.ID3D11UnorderedAccessView = @splat(null);
                                if (computes) context.CSGetUnorderedAccessViews(x.first, count, @ptrCast(&views)) else context.OMGetRenderTargetsAndUnorderedAccessViews(0, null, null, x.first, count, @ptrCast(&views));
                                try giveEach(d, views[0..count], stage[0], x.first, to);
                            },
                            else => {},
                        }
                    }
                };
            }

            fn giveEach(d: *Recorder, views: anytype, stage: W.ShaderStage, first: u32, to: anytype) !void {
                defer for (views) |one| if (one) |view| {
                    _ = view.Release();
                };
                for (views, 0..) |one, i| if (one) |view| if (d.seeView(view)) |handle| try to.add(handle, stage, first + @as(u32, @intCast(i)), view);
            }
        };

        /// Every texture a draw has.
        const Handles = struct {
            all: [stages.len * slots]u64 = undefined,
            len: usize = 0,

            fn add(h: *Handles, handle: u64, _: W.ShaderStage, _: u32, _: anytype) !void {
                if (h.len == h.all.len) return;
                h.all[h.len] = handle;
                h.len += 1;
            }
        };

        const Noting = struct {
            f: *Frame,

            fn add(n: Noting, handle: u64, stage: W.ShaderStage, register: u32, view: anytype) !void {
                try n.f.textures.append(n.f.arena.allocator(), .{ .handle = handle, .stage = .from(stage), .register = register, .level = levelOf(view), .written = @TypeOf(view) != *X.IView });
            }
        };

        fn drawn(u: *Self, original: anytype, a: anytype, comptime name: []const u8) void {
            const computes = comptime std.mem.startsWith(u8, name, "Dispatch");
            const context: *IContext = @ptrCast(a[0]);
            _ = (if (computes) &u.dispatches else &u.draws).fetchAdd(1, .monotonic);
            // A context's first is done by calling itself again
            _ = root.ours.enter();
            defer _ = root.ours.leave();
            const marked = root.getMarked();
            const is_counted = root.counting.load(.monotonic);
            const looks = is_counted or Textures.matching.load(.monotonic) or (marked != null and marked.?.what == .texture);
            if (!looks and marked == null and !u.taking.isOn()) return @call(.auto, original, a);
            const d = u.of();
            const b: Bound = .of(d, context, computes);
            defer b.drop();
            if (is_counted) d.programs.drew(&b.programs);
            var textures: Handles = .{};
            if (looks) {
                b.eachTexture(d, context, computes, &textures) catch |err| switch (err) {};
                d.seen.drewWith(textures.all[0..textures.len]);
            }
            const m: ?root.Marked = if (marked) |m| if (switch (m.what) {
                .pipeline => b.has(m.handle),
                .texture => std.mem.findScalar(u64, textures.all[0..textures.len], m.handle) != null,
            }) m else null else null;
            const is_hidden = m != null and m.?.how == .hide;
            if (u.taking.isOn()) {
                var is_done = is_hidden;
                u.noteDrawn(context, &b, computes, countOf(a, name), Again(@TypeOf(original), @TypeOf(a)){ .original = original, .a = a, .is_done = &is_done });
                if (is_done) return;
            }
            if (is_hidden) return;
            if (m == null or computes) return @call(.auto, original, a);
            const flat = u.flat.take(context) orelse return @call(.auto, original, a);
            defer flat.drop();
            if (m.?.what == .texture) {
                var views: Marks.Views = .of(context);
                defer views.drop();
                if (views.show(d, context, m.?.handle, flat.view)) {
                    defer views.putBack(context);
                    return @call(.auto, original, a);
                }
            }
            // Something only another stage reads, or that ours can't be in place of
            var theirs: Marks.Pixel = .of(context);
            defer theirs.drop();
            Marks.setPixel(context, flat.shader);
            defer theirs.putBack(context);
            @call(.auto, original, a);
        }

        fn countOf(a: anytype, comptime name: []const u8) W.DrawnCommand {
            const computes = comptime std.mem.startsWith(u8, name, "Dispatch");
            var it: W.DrawnCommand = .{ .kind = if (computes) .dispatch else .draw, .name = .from(name) };
            if (comptime std.mem.endsWith(u8, name, "Indirect") or std.mem.eql(u8, name, "DrawAuto")) return it;
            if (computes) {
                it.count = a[1] *| a[2] *| a[3];
            } else {
                it.count = a[1];
                it.instances = if (comptime std.mem.endsWith(u8, name, "Instanced")) a[2] else 1;
            }
            return it;
        }

        /// Draws it once more.
        fn Again(comptime Original: type, comptime Args: type) type {
            return struct {
                original: Original,
                a: Args,

                /// The game's own has been drawn, or is hidden.
                is_done: *bool,

                pub fn run(x: @This()) void {
                    @call(.auto, x.original, x.a);
                }
            };
        }

        fn Once(comptime Its: type) type {
            return struct {
                u: *Self,
                l: *List,
                context: *IContext,
                again: Its,

                pub fn run(x: @This()) void {
                    x.again.run();
                }

                /// As the game's own.
                pub fn instead(x: @This()) void {
                    if (x.again.is_done.*) return;
                    x.l.time(x.u, x.context);
                    x.again.run();
                    x.l.endRun(x.u, x.context);
                    x.again.is_done.* = true;
                }
            };
        }

        /// Whether what it draws goes into buffers too, which can only be once.
        fn fills(context: *IContext) bool {
            var buffers: [4]?*X.I("Buffer") = @splat(null);
            if (X.is_10) {
                var offsets: [4]u32 = undefined;
                context.SOGetTargets(buffers.len, @ptrCast(&buffers), @ptrCast(&offsets));
            } else context.SOGetTargets(buffers.len, @ptrCast(&buffers));
            var is_any = false;
            for (buffers) |one| if (one) |x| {
                _ = x.Release();
                is_any = true;
            };
            return is_any;
        }

        fn noteDrawn(u: *Self, context: *IContext, b: *const Bound, comptime computes: bool, it: W.DrawnCommand, again: anytype) void {
            u.taking.lock.lock();
            defer u.taking.lock.unlock();
            const l = u.listOf(context) orelse return;
            u.addDrawn(l, context, b, computes, it, again) catch l.lose();
        }

        fn addDrawn(u: *Self, l: *List, context: *IContext, b: *const Bound, comptime computes: bool, given: W.DrawnCommand, again: anytype) !void {
            const d = u.of();
            const f = l.frame.?;
            var it = given;
            var parts: [stages.len]*const Program = undefined;
            var n: usize = 0;
            for (b.programs) |p| if (p) |x| {
                parts[n] = x;
                n += 1;
            };
            if (b.programs[X.pixel] orelse (if (n != 0) parts[0] else null)) |p| it.pipeline = p.handle;
            const first = f.textures.items.len;
            try b.eachTexture(d, context, computes, Noting{ .f = f });
            var targets: [9]W.DrawnTarget = undefined;
            const c = try l.note(u, context, it, if (computes) &.{} else intoNow(d, context, &targets), first);
            c.program = try f.programOf(parts[0..n]);
            if (!computes) c.state = stateOf(context);
            if (!computes) if (u.taking.spots) |s| {
                // So it isn't in what the draws before it take
                l.endRun(u, context);
                c.spots = spotsOf(s, context, b, Once(@TypeOf(again)){ .u = u, .l = l, .context = context, .again = again });
            };
            if (!again.is_done.*) l.time(u, context);
        }

        /// Null's for what can't be told, as it's drawn in several places or fills buffers.
        fn spotsOf(s: *Spots, context: *IContext, b: *const Bound, again: anytype) Frame.Spots {
            var views: [16]X.S("VIEWPORT") = undefined;
            var count: u32 = views.len;
            context.RSGetViewports(&count, @ptrCast(&views));
            if (count != 1 or fills(context)) return .{};
            _ = root.ours.enter();
            defer _ = root.ours.leave();
            const outputs = if (b.programs[X.pixel]) |p| if (p.stages[0].code) |c| c.outputs else null else null;
            const it = s.add(context, outputs, again) catch |err| {
                if (err != error.Unsupported) log.debug("can't tell where a draw writes: {t}", .{err});
                return .{};
            };
            const v = &views[0];
            var view: root.Point.Viewport = undefined;
            // D3D10's are whole numbers
            inline for (.{ "x", "y", "width", "height" }, .{ v.TopLeftX, v.TopLeftY, v.Width, v.Height }) |name, n| @field(view, name) = if (X.is_10) @floatFromInt(n) else n;
            return .{ .draw = it.draw, .size = .{ it.width, it.height }, .view = view };
        }

        fn stateOf(context: *IContext) W.DrawState {
            // As D3D11 has it for what isn't set
            var s: W.DrawState = .{ .cull = .back, .depth = .from(.less), .writesDepth = true };
            var blend: ?*X.I("BlendState") = null;
            context.OMGetBlendState(@ptrCast(&blend), null, null);
            if (blend) |x| {
                defer _ = x.Release();
                var desc: X.S("BLEND_DESC") = .{};
                x.GetDesc(&desc);
                if (X.is_10) for (desc.BlendEnable) |on| if (os.sys.ok(on)) {
                    s.blends = true;
                };
                // Only the first says for all of them, unless they're apart
                if (!X.is_10) for (desc.RenderTarget[0..if (os.sys.ok(desc.IndependentBlendEnable)) desc.RenderTarget.len else 1]) |t| if (os.sys.ok(t.BlendEnable)) {
                    s.blends = true;
                };
            }
            var raster: ?*X.I("RasterizerState") = null;
            context.RSGetState(@ptrCast(&raster));
            if (raster) |x| {
                defer _ = x.Release();
                var desc: X.S("RASTERIZER_DESC") = .{};
                x.GetDesc(&desc);
                s.cull = if (X.is(desc.CullMode, "CULL_FRONT")) .front else if (X.is(desc.CullMode, "CULL_BACK")) .back else .none;
                s.wireframe = X.is(desc.FillMode, "FILL_WIREFRAME");
            }
            var depth: ?*X.I("DepthStencilState") = null;
            context.OMGetDepthStencilState(@ptrCast(&depth), null);
            if (depth) |x| {
                defer _ = x.Release();
                var desc: X.S("DEPTH_STENCIL_DESC") = .{};
                x.GetDesc(&desc);
                const tests = os.sys.ok(desc.DepthEnable);
                s.depth = if (tests) .from(Program.comparisonOf(@backingInt(desc.DepthFunc))) else .none;
                s.writesDepth = tests and X.is(desc.DepthWriteMask, "DEPTH_WRITE_MASK_ALL");
                s.stencil = os.sys.ok(desc.StencilEnable);
            }
            return s;
        }
    };
}
