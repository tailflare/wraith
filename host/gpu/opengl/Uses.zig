//! What an OpenGL game does, while it's counted, marked or taken.

const std = @import("std");
const Gl = @import("opengl").OpenGL;
const os = @import("lib_os");
const hook = @import("host_hook");
const gpu = @import("lib_gpu");
const root = @import("../root.zig");
const Bindings = @import("Bindings.zig");
const Frame = @import("../Frame.zig");
const Marks = @import("Marks.zig");
const Point = @import("../Point.zig");
const Programs = @import("Programs.zig");
const Recorder = @import("Recorder.zig");
const Taking = @import("../Taking.zig").Taking(Clock, gpu.opengl.Device, gpu.opengl.Spots);
const Textures = @import("../Textures.zig");
const W = @import("wraith").Wraith;

const Uses = @This();
const Spots = gpu.opengl.Spots;
const Clock = gpu.opengl.Clock;
const Counter = os.atomic.Value(u32);
const calls = gpu.opengl.calls;
const FnOf = calls.FnOf;
const integer = calls.integer;
const none = Frame.none;
const sliceOf = Recorder.sliceOf;
const targetOf = Bindings.targetOf;
const sys = os.sys.Win32;

pub const names = Calls.names;

a: std.mem.Allocator,
calls_in: Calls = .{},

/// Of the context the game shows frames with.
bindings: Bindings,

/// This frame's, then the last one's.
draws: Counter = .init(0),

dispatches: Counter = .init(0),
last_draws: Counter = .init(0),
last_dispatches: Counter = .init(0),

/// What's marked is drawn with this.
flat: Marks.Flat = .{},

/// The draw it's at, by its place in the frame, if its pixels are told.
spotting: ?usize = null,

/// What to put back at `glEnd`.
open: ?union(enum) { texture: u64, output: Marks.Output } = null,

/// Something's in place of the game's until `glEnd`.
is_replaced: bool = false,

/// What a draw has, for as long as it's looked at.
textures: std.ArrayList(W.DrawnTexture) = .empty,

handles: std.ArrayList(u64) = .empty,

/// The window's own, as the frame that's being taken has it.
back: struct { size: @FieldType(W.DrawnTarget, "size") = .{ .width = 0, .height = 0 }, color: Name = .empty, depth: Name = .empty } = .{},

/// Its lock is for what follows too.
taking: Taking,

/// Its context's.
direct: Direct = .{},

const Direct = @import("../Direct.zig").Direct(Uses, Taking, void);
const Place = @import("../Direct.zig").Place;
const Name = @FieldType(W.DrawnTarget, "format");

const log = std.log.scoped(.graphics);

const With = @import("../Taking.zig").With;

const Calls = hook.Group(*Uses, root.hooking, calls: {
    @setEvalBranchQuota(1_000_000);
    break :calls .{
        .glBindTexture = Heard("glBindTexture", bound),
        .glBindTextureUnit = Heard("glBindTextureUnit", boundUnit),
        .glBindMultiTextureEXT = Heard("glBindMultiTextureEXT", boundMulti),
        .glBindTextures = Heard("glBindTextures", boundSeveral),
        .glTexSubImage1D = Heard("glTexSubImage1D", filled),
        .glTexSubImage2D = Heard("glTexSubImage2D", filled),
        .glTexSubImage3D = Heard("glTexSubImage3D", filled),
        .glCompressedTexSubImage1D = Heard("glCompressedTexSubImage1D", filled),
        .glCompressedTexSubImage2D = Heard("glCompressedTexSubImage2D", filled),
        .glCompressedTexSubImage3D = Heard("glCompressedTexSubImage3D", filled),
        .glTextureSubImage1D = Heard("glTextureSubImage1D", filledNamed),
        .glTextureSubImage2D = Heard("glTextureSubImage2D", filledNamed),
        .glTextureSubImage3D = Heard("glTextureSubImage3D", filledNamed),
        .glCompressedTextureSubImage1D = Heard("glCompressedTextureSubImage1D", filledNamed),
        .glCompressedTextureSubImage2D = Heard("glCompressedTextureSubImage2D", filledNamed),
        .glCompressedTextureSubImage3D = Heard("glCompressedTextureSubImage3D", filledNamed),
        .glCopyTexImage1D = Before("glCopyTexImage1D", copiesFrame),
        .glCopyTexImage2D = Before("glCopyTexImage2D", copiesFrame),
        .glCopyTexSubImage1D = Before("glCopyTexSubImage1D", copiesFrame),
        .glCopyTexSubImage2D = Before("glCopyTexSubImage2D", copiesFrame),
        .glCopyTexSubImage3D = Before("glCopyTexSubImage3D", copiesFrame),
        .glCopyTextureSubImage1D = Before("glCopyTextureSubImage1D", copiesFrameNamed),
        .glCopyTextureSubImage2D = Before("glCopyTextureSubImage2D", copiesFrameNamed),
        .glCopyTextureSubImage3D = Before("glCopyTextureSubImage3D", copiesFrameNamed),
        .glCopyImageSubData = Before("glCopyImageSubData", copies),
        .glGenerateMipmap = Before("glGenerateMipmap", generates),
        .glGenerateTextureMipmap = Before("glGenerateTextureMipmap", generatesNamed),
        .glBlitFramebuffer = Before("glBlitFramebuffer", blits),
        .glBlitNamedFramebuffer = Before("glBlitNamedFramebuffer", blitsNamed),
        .glClear = Before("glClear", clears),
        .glClearBufferfv = Before("glClearBufferfv", clearsBuffer),
        .glClearBufferiv = Before("glClearBufferiv", clearsBuffer),
        .glClearBufferuiv = Before("glClearBufferuiv", clearsBuffer),
        .glClearBufferfi = Before("glClearBufferfi", clearsBuffer),
        .glClearNamedFramebufferfv = Before("glClearNamedFramebufferfv", clearsNamed),
        .glClearNamedFramebufferiv = Before("glClearNamedFramebufferiv", clearsNamed),
        .glClearNamedFramebufferuiv = Before("glClearNamedFramebufferuiv", clearsNamed),
        .glClearNamedFramebufferfi = Before("glClearNamedFramebufferfi", clearsNamed),
        .glClearTexImage = Before("glClearTexImage", clearsTexture),
        .glClearTexSubImage = Before("glClearTexSubImage", clearsTexture),
        .glPushDebugGroup = Before("glPushDebugGroup", pushes(3, 2)),
        .glPopDebugGroup = Before("glPopDebugGroup", pops),
        .glPushGroupMarkerEXT = Before("glPushGroupMarkerEXT", pushes(1, 0)),
        .glPopGroupMarkerEXT = Before("glPopGroupMarkerEXT", pops),
        .glBegin = Around("glBegin", begin),
        .glEnd = Around("glEnd", end),
        .glDrawPixels = Drawn("glDrawPixels"),
        .glBitmap = Drawn("glBitmap"),
        .glDrawArrays = Drawn("glDrawArrays"),
        .glDrawElements = Drawn("glDrawElements"),
        .glDrawRangeElements = Drawn("glDrawRangeElements"),
        .glMultiDrawArrays = Drawn("glMultiDrawArrays"),
        .glMultiDrawElements = Drawn("glMultiDrawElements"),
        .glDrawArraysInstanced = Drawn("glDrawArraysInstanced"),
        .glDrawElementsInstanced = Drawn("glDrawElementsInstanced"),
        .glDrawElementsBaseVertex = Drawn("glDrawElementsBaseVertex"),
        .glDrawRangeElementsBaseVertex = Drawn("glDrawRangeElementsBaseVertex"),
        .glDrawElementsInstancedBaseVertex = Drawn("glDrawElementsInstancedBaseVertex"),
        .glMultiDrawElementsBaseVertex = Drawn("glMultiDrawElementsBaseVertex"),
        .glDrawArraysIndirect = Drawn("glDrawArraysIndirect"),
        .glDrawElementsIndirect = Drawn("glDrawElementsIndirect"),
        .glDrawArraysInstancedBaseInstance = Drawn("glDrawArraysInstancedBaseInstance"),
        .glDrawElementsInstancedBaseInstance = Drawn("glDrawElementsInstancedBaseInstance"),
        .glDrawElementsInstancedBaseVertexBaseInstance = Drawn("glDrawElementsInstancedBaseVertexBaseInstance"),
        .glMultiDrawArraysIndirect = Drawn("glMultiDrawArraysIndirect"),
        .glMultiDrawElementsIndirect = Drawn("glMultiDrawElementsIndirect"),
        .glMultiDrawArraysIndirectCount = Drawn("glMultiDrawArraysIndirectCount"),
        .glMultiDrawElementsIndirectCount = Drawn("glMultiDrawElementsIndirectCount"),
        .glDrawTransformFeedback = Drawn("glDrawTransformFeedback"),
        .glDrawTransformFeedbackStream = Drawn("glDrawTransformFeedbackStream"),
        .glDrawTransformFeedbackInstanced = Drawn("glDrawTransformFeedbackInstanced"),
        .glDrawTransformFeedbackStreamInstanced = Drawn("glDrawTransformFeedbackStreamInstanced"),
        .glDrawMeshTasksEXT = Drawn("glDrawMeshTasksEXT"),
        .glDrawMeshTasksNV = Drawn("glDrawMeshTasksNV"),
        .glNewList = Heard("glNewList", startedList),
        .glEndList = Heard("glEndList", endedList),
        .glCallList = Heard("glCallList", calledList("glCallList")),
        .glCallLists = Heard("glCallLists", calledList("glCallLists")),
        .glPopAttrib = Heard("glPopAttrib", changed),
        .glDispatchCompute = Around("glDispatchCompute", dispatch("glDispatchCompute")),
        .glDispatchComputeIndirect = Around("glDispatchComputeIndirect", dispatch("glDispatchComputeIndirect")),
    };
});

pub fn has(comptime name: []const u8) bool {
    return Calls.has(name);
}

/// Hears of the game's calls, after each.
fn Heard(comptime name: []const u8, comptime heard: anytype) type {
    return hook.Heard("uses " ++ name, *Uses, @typeInfo(FnOf(name)).pointer.child, struct {
        fn call(u: *Uses, a: anytype, _: void) void {
            if (root.isOurs()) return;
            _ = root.ours.enter();
            defer _ = root.ours.leave();
            heard(u, a);
        }
    }.call);
}

/// As `Heard`, before each.
fn Before(comptime name: []const u8, comptime heard: anytype) type {
    return Around(name, struct {
        fn call(u: *Uses, original: anytype, a: anytype) void {
            {
                _ = root.ours.enter();
                defer _ = root.ours.leave();
                heard(u, a, name);
            }
            return @call(.auto, original, a);
        }
    }.call);
}

/// `call` decides whether the game's happens.
fn Around(comptime name: []const u8, comptime call: anytype) type {
    return hook.Around("uses " ++ name, *Uses, @typeInfo(FnOf(name)).pointer.child, struct {
        fn around(u: *Uses, original: anytype, a: anytype) void {
            return if (root.isOurs()) @call(.auto, original, a) else call(u, original, a);
        }
    }.around);
}

fn Drawn(comptime name: []const u8) type {
    return Around(name, struct {
        fn call(u: *Uses, original: anytype, a: anytype) void {
            u.draw(original, a, countOf(a, name));
        }
    }.call);
}

pub fn init(a: std.mem.Allocator) Uses {
    return .{ .a = a, .bindings = .{ .a = a }, .taking = .{ .a = a } };
}

pub fn of(u: *Uses) *Recorder {
    return @alignCast(@fieldParentPtr("uses", u));
}

pub fn find(u: *Uses, comptime name: []const u8, at: usize) void {
    u.calls_in.find(u, name, at);
}

/// False if a call never left.
pub fn close(u: *Uses) bool {
    if (!u.calls_in.close()) return false;
    u.taking.stop();
    u.forget();
    if (u.bindings.isCurrent()) u.flat.drop();
    u.bindings.deinit();
    u.textures.deinit(u.a);
    u.handles.deinit(u.a);
    return true;
}

/// The game shows frames with `context` now, current here. Ours went with the last one.
pub fn moved(u: *Uses, context: usize) void {
    u.taking.stop();
    u.flat = .{};
    u.open = null;
    u.is_replaced = false;
    u.bindings.moved(context);
    if (u.calls_in.in) u.bindings.look();
}

/// Each frame, on the thread that shows it, as ours.
pub fn step(u: *Uses) void {
    u.last_draws.store(u.draws.swap(0, .monotonic), .monotonic);
    u.last_dispatches.store(u.dispatches.swap(0, .monotonic), .monotonic);
    {
        u.taking.lock.lock();
        defer u.taking.lock.unlock();
        if (u.directOf()) |l| {
            l.endRun(u, {});
            l.copyAfter(u, {}, 0);
        }
    }
    u.taking.endFrame();
    if (!u.taking.isOn()) {
        u.forget();
    }
    const is_marked = root.getMarked() != null;
    if (!is_marked) u.flat.drop();
    if (is_marked or root.counting.load(.monotonic) or Textures.matching.load(.monotonic) or root.previewed.load(.monotonic) != 0 or u.taking.isOn() or u.of().seen.replaced.isAny()) u.follow() else _ = u.calls_in.leave();
}

fn follow(u: *Uses) void {
    if (u.calls_in.in) return;
    u.bindings.in_list = false;
    u.bindings.look();
    u.calls_in.enter(u);
}

// Taking a frame

/// As `Taking.start`.
pub fn take(u: *Uses, clock: ?*Clock, device: ?*gpu.opengl.Device, with: With) gpu.Failure!bool {
    if (u.taking.isAny()) return false;
    u.forget();
    const its = if (clock) |c| (if (c.begin()) |_| c else |_| null) else null;
    var wanted = with;
    if (!u.bindings.isCurrent()) wanted.spots = false;
    if (!try u.taking.start(its, device, wanted)) return false;
    // Not on the last one's context, if it's gone since
    if (!u.bindings.isCurrent()) return true;
    _ = root.ours.enter();
    defer _ = root.ours.leave();
    u.look();
    u.follow();
    return true;
}

/// How the window's own is.
fn look(u: *Uses) void {
    const dc = (calls.wgl("wglGetCurrentDC") orelse return)();
    var format: sys.Graphics.OpenGL.PIXELFORMATDESCRIPTOR = .{};
    if (sys.Graphics.OpenGL.DescribePixelFormat(dc, sys.Graphics.OpenGL.GetPixelFormat(dc), @sizeOf(@TypeOf(format)), &format) == 0) return;
    var room: sys.Foundation.RECT = .{};
    _ = sys.UI.WindowsAndMessaging.GetClientRect(sys.Graphics.Gdi.WindowFromDC(dc), &room);
    const r = u.of();
    var buf: [64]u8 = undefined;
    u.back = .{
        .size = .{ .width = @intCast(@max(room.right - room.left, 0)), .height = @intCast(@max(room.bottom - room.top, 0)) },
        .color = r.intern(std.fmt.bufPrint(&buf, "R{d}G{d}B{d}A{d}", .{ format.cRedBits, format.cGreenBits, format.cBlueBits, format.cAlphaBits }) catch unreachable),
    };
    if (format.cDepthBits != 0) u.back.depth = r.intern(std.fmt.bufPrint(&buf, "D{d}S{d}", .{ format.cDepthBits, format.cStencilBits }) catch unreachable);
}

/// Nothing uses the clock or the device it's given from here.
pub fn dropClock(u: *Uses) void {
    u.taking.stop();
    _ = u.calls_in.leave();
    u.forget();
}

/// What's been noted for a frame that isn't taken now.
fn forget(u: *Uses) void {
    u.taking.lock.lock();
    defer u.taking.lock.unlock();
    u.direct.clear(u.a);
}

/// The frame that's being taken, if it's of this thread's context. Under `taking.lock`.
fn directOf(u: *Uses) ?*Direct {
    if (!u.taking.isOn() or !u.follows()) return null;
    u.direct.frame = u.taking.frame orelse return null;
    return &u.direct;
}

/// Whether it's a call of the context we know, that's done now.
fn follows(u: *const Uses) bool {
    return u.bindings.isCurrent() and !u.bindings.in_list;
}

pub fn copyOf(u: *const Uses, s: *Taking.Saving, _: void, t: *const W.DrawnTarget, why: *gpu.Unsupported) gpu.Error!*gpu.Shared {
    // It's only for that one
    if (os.thread.currentId() != s.thread) return error.Failed;
    _ = root.ours.enter();
    defer _ = root.ours.leave();
    if (t.handle == Bindings.back or t.handle == Bindings.back + 1) return s.device.shareTarget(.{ .back = .{ .size = .{ u.back.size.width, u.back.size.height }, .is_depth = t.depth } }, why);
    if (t.handle >= Bindings.renderbuffer) {
        const about = u.bindings.aboutBuffer(t.handle) orelse return error.Failed;
        return s.device.shareTarget(.{ .buffer = .{ .name = @intCast(t.handle - Bindings.renderbuffer), .size = about[0..2].*, .format = about[2] } }, why);
    }
    return s.device.shareTarget(.{ .texture = .{ .name = @intCast(t.handle), .level = t.level, .layer = t.layer } }, why);
}

// The game's names

/// With its text at `at`, as long as what's at `len` says, unless that's nothing.
fn pushes(comptime at: usize, comptime len: usize) fn (*Uses, anytype, comptime []const u8) void {
    return struct {
        fn heard(u: *Uses, a: anytype, comptime _: []const u8) void {
            if (!u.taking.isOn() or !u.follows()) return;
            const text = a[at] orelse "";
            u.push(if (a[len] > 0) text[0..@intCast(a[len])] else std.mem.span(text));
        }
    }.heard;
}

fn push(u: *Uses, text: []const u8) void {
    u.taking.lock.lock();
    defer u.taking.lock.unlock();
    const l = u.directOf() orelse return;
    l.push(u.a, text) catch l.lose();
}

fn pops(u: *Uses, _: anytype, comptime _: []const u8) void {
    if (!u.taking.isOn() or !u.follows()) return;
    u.taking.lock.lock();
    defer u.taking.lock.unlock();
    u.direct.pop(u.a);
}

// Textures

fn bound(u: *Uses, a: anytype) void {
    const b = &u.bindings;
    if (b.isCurrent()) b.bind(b.activeUnit(), a[0], a[1]);
}

fn boundMulti(u: *Uses, a: anytype) void {
    if (u.bindings.isCurrent()) u.bindings.bind(a[0] -% Gl.GL_TEXTURE0, a[1], a[2]);
}

fn boundUnit(u: *Uses, a: anytype) void {
    if (u.follows()) u.bindings.bindUnit(a[0], a[1]);
}

/// No list unbinds them all.
fn boundSeveral(u: *Uses, a: anytype) void {
    if (!u.follows()) return;
    const its = sliceOf(a[2], a[1]);
    for (0..@intCast(@max(a[1], 0))) |i| u.bindings.bindUnit(a[0] + @as(u32, @intCast(i)), if (its.len == 0) 0 else its[i]);
}

fn filled(u: *Uses, a: anytype) void {
    if (targetOf(a[0])) |t| u.wrote(integer(t.binding));
}

fn filledNamed(u: *Uses, a: anytype) void {
    u.wrote(a[0]);
}

fn wrote(u: *Uses, texture: u32) void {
    const r = u.of();
    if (r.see(texture)) r.seen.wrote(texture);
}

fn startedList(u: *Uses, _: anytype) void {
    if (u.bindings.isCurrent()) u.bindings.in_list = true;
}

fn endedList(u: *Uses, _: anytype) void {
    if (!u.bindings.isCurrent()) return;
    u.bindings.in_list = false;
    u.bindings.is_stale = true;
}

/// What's in it isn't known, and it can have bound others.
fn calledList(comptime name: []const u8) fn (*Uses, anytype) void {
    return struct {
        fn heard(u: *Uses, a: anytype) void {
            u.changed(a);
            u.moves(.{ .kind = .unknown, .name = .from(name) }, &.{}, null, null);
        }
    }.heard;
}

fn changed(u: *Uses, _: anytype) void {
    if (u.bindings.isCurrent()) u.bindings.is_stale = true;
}

// What's drawn into

const Targets = [Bindings.most_colors + 1]W.DrawnTarget;

fn targetAt(u: *Uses, at: Place, is_depth: bool) ?W.DrawnTarget {
    const r = u.of();
    if (at.handle >= Bindings.renderbuffer) {
        const size, const height, const format = u.bindings.aboutBuffer(at.handle) orelse return null;
        return .{ .handle = at.handle, .size = .{ .width = size, .height = height }, .format = r.nameOf(format), .depth = is_depth };
    }
    if (!r.see(@intCast(at.handle))) return null;
    r.seen.isTarget(at.handle);
    const what, _ = r.seen.describe(at.handle) orelse return null;
    const by: u5 = @intCast(@min(at.level, 31));
    return .{
        .handle = at.handle,
        .size = .{ .width = @max(what.size.width >> by, 1), .height = @max(what.size.height >> by, 1) },
        .level = at.level,
        .layer = at.layer,
        .format = what.format,
        .depth = is_depth,
    };
}

/// What's drawn into now, in `out`: its colors, only one of them, its depth, or both.
fn intoNow(u: *Uses, out: *Targets, colors: union(enum) { all, none, one: u32 }, depth: bool) []const W.DrawnTarget {
    const b = &u.bindings;
    var count: usize = 0;
    if (!b.hasTargets() or integer(Gl.GL_DRAW_FRAMEBUFFER_BINDING) == 0) {
        if (colors != .none) {
            out[count] = .{ .handle = Bindings.back, .size = u.back.size, .format = u.back.color };
            count += 1;
        }
        if (depth and u.back.depth.len != 0) {
            out[count] = .{ .handle = Bindings.back + 1, .size = u.back.size, .format = u.back.depth, .depth = true };
            count += 1;
        }
        return out[0..count];
    }
    if (colors != .none) for (0..@min(integer(Gl.GL_MAX_DRAW_BUFFERS), Bindings.most_colors)) |i| {
        if (colors == .one and colors.one != i) continue;
        const attachment = integer(Gl.GL_DRAW_BUFFER0 + @as(u32, @intCast(i)));
        if (attachment < Gl.GL_COLOR_ATTACHMENT0) continue;
        const at = b.attachedAt(Gl.GL_DRAW_FRAMEBUFFER, attachment) orelse continue;
        out[count] = u.targetAt(.{ .handle = at.handle, .level = at.level, .layer = at.layer }, false) orelse continue;
        count += 1;
    };
    if (depth) if (b.attachedAt(Gl.GL_DRAW_FRAMEBUFFER, Gl.GL_DEPTH_ATTACHMENT) orelse b.attachedAt(Gl.GL_DRAW_FRAMEBUFFER, Gl.GL_STENCIL_ATTACHMENT)) |at| {
        if (u.targetAt(.{ .handle = at.handle, .level = at.level, .layer = at.layer }, true)) |t| {
            out[count] = t;
            count += 1;
        }
    };
    return out[0..count];
}

/// What copies from a framebuffer read, or for `writes` what a blit writes first.
fn placeOf(u: *Uses, writes: bool, is_depth: bool) ?Place {
    const b = &u.bindings;
    const target: u32 = if (writes) Gl.GL_DRAW_FRAMEBUFFER else Gl.GL_READ_FRAMEBUFFER;
    if (!b.hasTargets() or integer(if (writes) Gl.GL_DRAW_FRAMEBUFFER_BINDING else Gl.GL_READ_FRAMEBUFFER_BINDING) == 0) return .{ .handle = Bindings.back + @as(u64, @intFromBool(is_depth)) };
    const attachment = if (is_depth) Gl.GL_DEPTH_ATTACHMENT else integer(if (writes) Gl.GL_DRAW_BUFFER0 else Gl.GL_READ_BUFFER);
    if (!is_depth and attachment < Gl.GL_COLOR_ATTACHMENT0) return null;
    const at = b.attachedAt(target, attachment) orelse return null;
    if (at.handle < Bindings.renderbuffer) _ = u.of().see(@intCast(at.handle));
    return .{ .handle = at.handle, .level = at.level, .layer = at.layer };
}

// What's done besides drawing

/// A command that isn't a draw.
fn moves(u: *Uses, it: W.DrawnCommand, into: []const W.DrawnTarget, read: ?Place, written: ?Place) void {
    u.taking.lock.lock();
    defer u.taking.lock.unlock();
    const l = u.directOf() orelse return;
    l.noteMove(u, {}, it, into, read, written) catch l.lose();
}

fn isTaken(u: *const Uses) bool {
    return u.taking.isOn() and u.follows();
}

fn clears(u: *Uses, a: anytype, comptime name: []const u8) void {
    if (!u.isTaken()) return;
    var targets: Targets = undefined;
    const into = u.intoNow(&targets, if (a[0] & Gl.GL_COLOR_BUFFER_BIT != 0) .all else .none, a[0] & (Gl.GL_DEPTH_BUFFER_BIT | Gl.GL_STENCIL_BUFFER_BIT) != 0);
    u.moves(.{ .kind = .clear, .name = .from(name) }, into, null, null);
}

fn clearsBuffer(u: *Uses, a: anytype, comptime name: []const u8) void {
    if (u.isTaken()) u.clearsOne(a[0], a[1], name);
}

fn clearsOne(u: *Uses, buffer: u32, number: i32, comptime name: []const u8) void {
    var targets: Targets = undefined;
    const is_color = buffer == Gl.GL_COLOR;
    const into = u.intoNow(&targets, if (is_color) .{ .one = @intCast(@max(number, 0)) } else .none, !is_color);
    u.moves(.{ .kind = .clear, .name = .from(name) }, into, null, null);
}

/// Of a framebuffer that needn't be bound.
fn clearsNamed(u: *Uses, a: anytype, comptime name: []const u8) void {
    if (!u.isTaken() or !u.bindings.hasTargets()) return;
    const at: Framebuffers = .bind(&u.bindings, null, a[0]);
    defer at.restore(&u.bindings);
    u.clearsOne(a[1], a[2], name);
}

fn clearsTexture(u: *Uses, a: anytype, comptime name: []const u8) void {
    u.wrote(a[0]);
    if (!u.isTaken()) return;
    const into = u.targetAt(.{ .handle = a[0], .level = @intCast(@max(a[1], 0)) }, false) orelse return;
    u.moves(.{ .kind = .clear, .name = .from(name) }, &.{into}, null, null);
}

/// The game's, with others bound in place of them.
const Framebuffers = struct {
    read: u32,
    drawn: u32,

    /// Null leaves it.
    fn bind(b: *const Bindings, read: ?u32, drawn: ?u32) Framebuffers {
        const f: Framebuffers = .{ .read = integer(Gl.GL_READ_FRAMEBUFFER_BINDING), .drawn = integer(Gl.GL_DRAW_FRAMEBUFFER_BINDING) };
        const go = b.does.glBindFramebuffer.?;
        if (read) |x| go(Gl.GL_READ_FRAMEBUFFER, x);
        if (drawn) |x| go(Gl.GL_DRAW_FRAMEBUFFER, x);
        return f;
    }

    fn restore(f: Framebuffers, b: *const Bindings) void {
        const go = b.does.glBindFramebuffer.?;
        go(Gl.GL_READ_FRAMEBUFFER, f.read);
        go(Gl.GL_DRAW_FRAMEBUFFER, f.drawn);
    }
};

fn copiesFrame(u: *Uses, a: anytype, comptime name: []const u8) void {
    const t = targetOf(a[0]) orelse return;
    u.copiesInto(integer(t.binding), a[1], name);
}

fn copiesFrameNamed(u: *Uses, a: anytype, comptime name: []const u8) void {
    u.copiesInto(a[0], a[1], name);
}

fn copiesInto(u: *Uses, texture: u32, level: i32, comptime name: []const u8) void {
    if (!u.follows()) return;
    u.wrote(texture);
    if (u.taking.isOn()) u.moves(.{ .kind = .copy, .name = .from(name) }, &.{}, u.placeOf(false, false), .{ .handle = texture, .level = @intCast(@max(level, 0)) });
}

fn copies(u: *Uses, a: anytype, comptime name: []const u8) void {
    if (!u.follows()) return;
    const at = struct {
        fn at(x: *Uses, handle: u32, target: u32, level: i32) Place {
            if (target == Gl.GL_RENDERBUFFER) return .{ .handle = Bindings.renderbuffer + @as(u64, handle) };
            _ = x.of().see(handle);
            return .{ .handle = handle, .level = @intCast(@max(level, 0)) };
        }
    }.at;
    const to = at(u, a[6], a[7], a[8]);
    if (to.handle < Bindings.renderbuffer) u.of().seen.wrote(to.handle);
    if (u.taking.isOn()) u.moves(.{ .kind = .copy, .name = .from(name) }, &.{}, at(u, a[0], a[1], a[2]), to);
}

fn generates(u: *Uses, a: anytype, comptime name: []const u8) void {
    if (targetOf(a[0])) |t| u.generatesOf(integer(t.binding), name);
}

fn generatesNamed(u: *Uses, a: anytype, comptime name: []const u8) void {
    u.generatesOf(a[0], name);
}

fn generatesOf(u: *Uses, texture: u32, comptime name: []const u8) void {
    if (!u.isTaken()) return;
    _ = u.of().see(texture);
    u.moves(.{ .kind = .copy, .name = .from(name) }, &.{}, .{ .handle = texture }, .{ .handle = texture });
}

fn blits(u: *Uses, a: anytype, comptime name: []const u8) void {
    if (u.follows() and u.bindings.hasTargets()) u.blitsNow(a[8], name);
}

fn blitsNamed(u: *Uses, a: anytype, comptime name: []const u8) void {
    if (!u.follows() or !u.bindings.hasTargets()) return;
    const at: Framebuffers = .bind(&u.bindings, a[0], a[1]);
    defer at.restore(&u.bindings);
    u.blitsNow(a[10], name);
}

fn blitsNow(u: *Uses, mask: u32, comptime name: []const u8) void {
    const is_depth = mask & Gl.GL_COLOR_BUFFER_BIT == 0;
    const to = u.placeOf(true, is_depth);
    if (to) |x| if (x.handle < Bindings.renderbuffer) u.of().seen.wrote(x.handle);
    if (!u.taking.isOn()) return;
    const drawn = integer(Gl.GL_SAMPLES);
    const read = blk: {
        // Only what's drawn into tells
        const at: Framebuffers = .bind(&u.bindings, null, integer(Gl.GL_READ_FRAMEBUFFER_BINDING));
        defer at.restore(&u.bindings);
        break :blk integer(Gl.GL_SAMPLES);
    };
    u.moves(.{ .kind = if (read > 1 and drawn <= 1) .resolve else .copy, .name = .from(name) }, &.{}, u.placeOf(false, is_depth), to);
}

// Drawing

/// Fills `textures` with what `set` reads, and answers whether it picks others itself.
fn lookAt(u: *Uses, set: *const Bindings.Set) !bool {
    const r = u.of();
    u.textures.clearRetainingCapacity();
    var picks = false;
    for (set, 0..) |h, i| {
        if (h == 0 or std.mem.findScalar(u64, set[0..i], h) != null) continue;
        if (try r.programs.eachSampler(h, Adding{ .u = u })) picks = true;
    }
    return picks;
}

const Adding = struct {
    u: *Uses,

    pub fn add(x: Adding, program: u64, s: *const Programs.Sampler) error{OutOfMemory}!void {
        if (x.u.bindings.read(program, s)) |t| try x.u.textures.append(x.u.a, t);
    }
};

/// Counts and notes a draw or dispatch, and shows marks on it. As ours.
fn have(u: *Uses, it: W.DrawnCommand) ?root.Marked {
    const b = &u.bindings;
    if (!u.follows()) return null;
    if (b.is_stale) b.lookAgain();
    const marked = root.getMarked();
    const is_counted = root.counting.load(.monotonic);
    const looks = is_counted or Textures.matching.load(.monotonic) or (marked != null and marked.?.what == .texture);
    const is_taken = u.taking.isOn();
    if (!looks and marked == null and !is_taken) return null;
    const set = if (it.kind == .dispatch) b.computeProgram() else b.programs();
    if (looks or is_taken) u.haveAll(&set, it, is_counted, is_taken) catch {
        u.taking.lock.lock();
        defer u.taking.lock.unlock();
        if (u.directOf()) |l| l.lose();
    };
    const m = marked orelse return null;
    const is_there = switch (m.what) {
        .pipeline => m.handle != 0 and std.mem.findScalar(u64, &set, m.handle) != null,
        .texture => std.mem.findScalar(u64, u.handles.items, m.handle) != null,
    };
    return if (is_there) m else null;
}

fn haveAll(u: *Uses, set: *const Bindings.Set, given: W.DrawnCommand, is_counted: bool, is_taken: bool) !void {
    const r = u.of();
    u.handles.clearRetainingCapacity();
    // Assembly ones are in this order
    for (set, 0..) |h, i| try r.seeProgram(h, if (i == 0) Gl.GL_VERTEX_PROGRAM_ARB else Gl.GL_FRAGMENT_PROGRAM_ARB);
    if (is_counted) r.programs.drew(set);
    var it = given;
    it.picks = try u.lookAt(set);
    if (it.kind == .draw and u.bindings.has_fixed and r.programs.isFixed(set)) try u.bindings.readFixed(u.a, &u.textures);
    for (u.textures.items) |t| {
        _ = r.see(@intCast(t.handle));
        try u.handles.append(u.a, t.handle);
        if (t.written) r.seen.wrote(t.handle);
    }
    r.seen.drewWith(u.handles.items);
    if (!is_taken) return;
    var targets: Targets = undefined;
    const into: []const W.DrawnTarget = if (it.kind == .draw) u.intoNow(&targets, .all, true) else &.{};
    u.taking.lock.lock();
    defer u.taking.lock.unlock();
    const l = u.directOf() orelse return;
    const f = l.frame.?;
    const program, it.pipeline = try r.programs.noteIn(f, set);
    const first = f.textures.items.len;
    try f.textures.appendSlice(f.arena.allocator(), u.textures.items);
    const c = try l.note(u, {}, it, into, first);
    c.program = program;
    if (it.kind == .draw) c.state = u.bindings.state();
    const is_whole = it.kind == .draw and !std.mem.eql(u8, given.name.slice(), "glBegin");
    if (is_whole and u.taking.spots != null) {
        // It's timed once it's been drawn an extra time
        l.endRun(u, {});
        c.spots.size = if (into.len != 0) .{ into[0].size.width, into[0].size.height } else .{ 0, 0 };
        u.spotting = f.commands.items.len - 1;
    } else l.time(u, {});
}

fn viewNow() Point.Viewport {
    var view: [4]i32 = @splat(0);
    Gl.glGetIntegerv(Gl.GL_VIEWPORT, &view[0]);
    return .{ .x = @floatFromInt(view[0]), .y = @floatFromInt(view[1]), .width = @floatFromInt(view[2]), .height = @floatFromInt(view[3]) };
}

/// None for what can't be told.
fn spotsOf(u: *Uses, s: *Spots, size: [2]u32, original: anytype, a: anytype) Frame.Spots {
    if (size[0] == 0 or size[1] == 0) return .{};
    const Again = struct {
        original: @TypeOf(original),
        a: @TypeOf(a),

        pub fn run(x: @This()) void {
            @call(.auto, x.original, x.a);
        }
    };
    const it = s.add(size, u.pixelProgram(), Again{ .original = original, .a = a }) catch |err| {
        if (err != error.Unsupported) log.debug("can't tell where a draw writes: {t}", .{err});
        return .{};
    };
    return .{ .draw = it.draw, .size = .{ it.width, it.height }, .view = viewNow(), .is_up = true };
}

/// The program with the next draw's pixel shader, 0 for OpenGL's own, or null for none.
fn pixelProgram(u: *Uses) ?u32 {
    const set = u.bindings.programs();
    if (u.of().programs.isFixed(&set)) return if (u.bindings.has_fixed) 0 else null;
    // A program for all of its stages is the first
    const program = if (set[set.len - 1] != 0) set[set.len - 1] else set[0];
    return std.math.cast(u32, program) orelse 0;
}

/// Draws it, and once more before if its pixels are to be told.
fn drawIt(u: *Uses, original: anytype, a: anytype) void {
    const i = u.spotting orelse return @call(.auto, original, a);
    u.spotting = null;
    _ = root.ours.enter();
    defer _ = root.ours.leave();
    const size = size: {
        u.taking.lock.lock();
        defer u.taking.lock.unlock();
        const l = u.directOf() orelse return @call(.auto, original, a);
        break :size l.frame.?.commands.items[i].spots.size;
    };
    const spots: Frame.Spots = if (u.taking.spots) |s| u.spotsOf(s, size, original, a) else .{};
    {
        u.taking.lock.lock();
        defer u.taking.lock.unlock();
        if (u.directOf()) |l| l.time(u, {});
    }
    @call(.auto, original, a);
    u.taking.lock.lock();
    defer u.taking.lock.unlock();
    const l = u.directOf() orelse return;
    l.frame.?.commands.items[i].spots = spots;
}

/// With what's in place of the game's textures. False if none are, else undo it with `putBack`.
fn replace(u: *Uses) bool {
    const replaced = &u.of().seen.replaced;
    if (!replaced.isAny() or !u.follows()) return false;
    _ = root.ours.enter();
    defer _ = root.ours.leave();
    return Marks.replace(&u.bindings, replaced);
}

fn putBack(u: *Uses) void {
    _ = root.ours.enter();
    defer _ = root.ours.leave();
    u.bindings.putBack();
}

/// `have`, for one the game's just asked for.
fn counted(u: *Uses, it: W.DrawnCommand) ?root.Marked {
    _ = (if (it.kind == .dispatch) &u.dispatches else &u.draws).fetchAdd(1, .monotonic);
    _ = root.ours.enter();
    defer _ = root.ours.leave();
    return u.have(it);
}

fn draw(u: *Uses, original: anytype, a: anytype, it: W.DrawnCommand) void {
    const marked = u.counted(it);
    if (marked) |m| if (m.how == .hide) return;
    const is_replaced = u.replace();
    defer if (is_replaced) u.putBack();
    const m = marked orelse return u.drawIt(original, a);
    const b = &u.bindings;
    _ = root.ours.enter();
    defer _ = root.ours.leave();
    switch (m.what) {
        .texture => {
            b.swap(m.handle, u.flat.take(b));
            defer if (!is_replaced) b.swap(m.handle, m.handle);
            u.drawIt(original, a);
        },
        .pipeline => {
            const saved: Marks.Output = .take(b);
            defer saved.restore(b);
            // Magenta takes two, as every channel's set or cleared alike
            if (saved.clearGreen(b)) u.drawIt(original, a);
            saved.setOthers(b);
            u.drawIt(original, a);
        },
    }
}

/// What's changed for it is put back at its `glEnd`, as nothing can be between them.
fn begin(u: *Uses, original: anytype, a: anytype) void {
    const marked = u.counted(.{ .kind = .draw, .name = .from("glBegin"), .instances = 1 });
    if (u.replace()) u.is_replaced = true;
    if (marked) |m| {
        _ = root.ours.enter();
        defer _ = root.ours.leave();
        const b = &u.bindings;
        if (m.how == .highlight and m.what == .texture) {
            b.swap(m.handle, u.flat.take(b));
            u.open = .{ .texture = m.handle };
        } else {
            const saved: Marks.Output = .take(b);
            u.open = .{ .output = saved };
            if (m.how == .hide) saved.hide() else saved.setOthers(b);
        }
    }
    @call(.auto, original, a);
}

fn end(u: *Uses, original: anytype, a: anytype) void {
    @call(.auto, original, a);
    if (!u.follows()) return;
    defer if (u.is_replaced) {
        u.is_replaced = false;
        u.putBack();
    };
    const open = u.open orelse return;
    u.open = null;
    _ = root.ours.enter();
    defer _ = root.ours.leave();
    switch (open) {
        .texture => |t| u.bindings.swap(t, t),
        .output => |saved| saved.restore(&u.bindings),
    }
}

fn dispatch(comptime name: []const u8) fn (*Uses, anytype, anytype) void {
    return struct {
        fn call(u: *Uses, original: anytype, a: anytype) void {
            const count = if (a.len == 3) a[0] *| a[1] *| a[2] else 0;
            const marked = u.counted(.{ .kind = .dispatch, .name = .from(name), .count = count });
            if (marked) |m| if (m.how == .hide) return;
            @call(.auto, original, a);
        }
    }.call;
}

/// How much a draw draws, by its name. 0 is what only the graphics card knows.
fn countOf(a: anytype, comptime name: []const u8) W.DrawnCommand {
    var it: W.DrawnCommand = .{ .kind = .draw, .name = .from(name), .instances = 1 };
    const is = struct {
        fn is(comptime part: []const u8) bool {
            return std.mem.find(u8, name, part) != null;
        }
    }.is;
    if (comptime is("Indirect") or is("Pixels") or is("Bitmap")) {
        it.instances = 0;
    } else if (comptime is("TransformFeedback")) {
        if (comptime is("Instanced")) it.instances = positive(a[a.len - 1]);
    } else if (comptime is("MeshTasksEXT")) {
        it.count = a[0] *| a[1] *| a[2];
    } else if (comptime is("MeshTasksNV")) {
        it.count = a[1];
    } else if (comptime is("Multi")) {
        const is_indexed = comptime is("Elements");
        const each: [*]const i32 = @ptrCast(a[if (comptime is_indexed) 1 else 2] orelse return it);
        for (each[0..positive(a[if (comptime is_indexed) 4 else 3])]) |n| it.count +|= positive(n);
    } else if (comptime is("Arrays")) {
        it.count = positive(a[2]);
        if (comptime is("Instanced")) it.instances = positive(a[3]);
    } else {
        it.count = positive(a[if (comptime is("Range")) 3 else 1]);
        if (comptime is("Instanced")) it.instances = positive(a[4]);
    }
    return it;
}

fn positive(n: i32) u32 {
    return @intCast(@max(n, 0));
}

const tests = struct {
    const testing = std.testing;

    test countOf {
        const counts = [_]i32{ 3, 6, 9 };
        const many = countOf(.{ @as(u32, 4), @as(?*const i32, &counts[0]), @as(u32, 0), @as(?*u32, null), @as(i32, 3) }, "glMultiDrawElements");
        try testing.expectEqual(18, many.count);
        const some = countOf(.{ @as(u32, 4), @as(i32, 7), @as(i32, 30), @as(i32, 5) }, "glDrawArraysInstanced");
        try testing.expectEqual(30, some.count);
        try testing.expectEqual(5, some.instances);
        try testing.expectEqual(12, countOf(.{ @as(u32, 4), @as(u32, 0), @as(u32, 9), @as(i32, 12), @as(u32, 0) }, "glDrawRangeElements").count);
    }
};

test {
    _ = tests;
}
