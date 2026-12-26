//! What's recorded of OpenGL contexts of our own, as if they were a game's.

const std = @import("std");
const hook = @import("host_hook");
const os = @import("lib_os");
const devices = @import("lib_devices");
const gpu = @import("lib_gpu");
const O = @import("opengl").OpenGL;
const root = @import("../root.zig");
const left = @import("../left.zig").left;
const expectSpots = @import("../left.zig").expectSpots;
const Bindings = @import("Bindings.zig");
const Programs = @import("Programs.zig");
const Observer = root.Observer;
const Replaced = root.Replaced;
const W = @import("wraith").Wraith;

const testing = std.testing;
const integer = gpu.opengl.calls.integer;

const color = [4]u8{ 0x10, 0x20, 0x30, 255 };
const other = [4]u8{ 0x40, 0x50, 0x60, 255 };
const magenta = [3]u8{ 255, 0, 255 };
const cleared = [3]u8{ 0, 255, 0 };

/// The driver's.
fn gl(comptime name: [:0]const u8) gpu.opengl.calls.FnOf(name) {
    return gpu.opengl.calls.procOf(name).?;
}

/// A triangle over all of the frame, whose pixels are its texture's.
const Game = struct {
    c: devices.opengl.Context,
    observer: *Observer,
    arena: std.heap.ArenaAllocator,
    texture: u32 = 0,

    const corners = [_]f32{ -1, -1, 3, -1, -1, 3 };

    fn init() !Game {
        const c: devices.opengl.Context = try .create();
        errdefer c.destroy();
        var g: Game = .{ .c = c, .observer = try .create(testing.allocator), .arena = .init(testing.allocator) };
        g.step();
        O.glGenTextures(1, &g.texture);
        O.glBindTexture(O.GL_TEXTURE_2D, g.texture);
        O.glTexParameteri(O.GL_TEXTURE_2D, O.GL_TEXTURE_MIN_FILTER, O.GL_NEAREST);
        O.glTexImage2D(O.GL_TEXTURE_2D, 0, O.GL_RGBA8, 1, 1, 0, O.GL_RGBA, O.GL_UNSIGNED_BYTE, @constCast(&color));
        O.glEnable(O.GL_TEXTURE_2D);
        O.glTexEnvi(O.GL_TEXTURE_ENV, O.GL_TEXTURE_ENV_MODE, O.GL_REPLACE);
        O.glEnableClientState(O.GL_VERTEX_ARRAY);
        O.glVertexPointer(2, O.GL_FLOAT, 0, @constCast(&corners));
        return g;
    }

    fn deinit(g: *Game) void {
        root.mark(null);
        root.counting.store(false, .monotonic);
        // None of it was an error of the game's
        testing.expectEqual(0, O.glGetError()) catch @panic("the game would see an error");
        if (!g.observer.destroy() or !hook.deinit()) @panic("a call never left a hook");
        g.c.destroy();
        g.arena.deinit();
    }

    /// Windows' own OpenGL has no shaders.
    fn needDriver(g: *Game) !void {
        if (!g.c.hasDriver()) return error.SkipZigTest;
    }

    fn step(g: *Game) void {
        g.observer.opengl.step(g.c.handles().context);
    }

    fn seen(g: *Game, handle: u64) !W.SeenTexture {
        for (try g.observer.opengl.seen.list(g.arena.allocator())) |t| if (t.handle == handle) return t;
        return error.NotSeen;
    }

    fn shader(g: *Game, handle: u64) !W.SeenShader {
        for (try g.observer.opengl.listShaders(g.arena.allocator())) |s| if (s.handle == handle) return s;
        return error.NotSeen;
    }

    fn draw(listed: bool) void {
        if (!listed) return O.glDrawArrays(O.GL_TRIANGLES, 0, 3);
        O.glBegin(O.GL_TRIANGLES);
        for (0..3) |i| O.glVertex2f(corners[i * 2], corners[i * 2 + 1]);
        O.glEnd();
    }

    /// A pixel of a frame of it alone.
    fn drawn(g: *Game, listed: bool) ![3]u8 {
        try g.c.paint(.{ 0, 1, 0, 1 });
        draw(listed);
        const shot = try g.c.read(testing.allocator);
        defer testing.allocator.free(shot);
        // What it needed is back
        try testing.expectEqual(0, O.glIsEnabled(O.GL_COLOR_LOGIC_OP));
        var mask: [4]u8 = undefined;
        O.glGetBooleanv(O.GL_COLOR_WRITEMASK, &mask[0]);
        try testing.expectEqualSlices(u8, &.{ 1, 1, 1, 1 }, &mask);
        var depth: u8 = 0;
        O.glGetBooleanv(O.GL_DEPTH_WRITEMASK, &depth);
        try testing.expectEqual(1, depth);
        try testing.expectEqual(g.texture, integer(O.GL_TEXTURE_BINDING_2D));
        return shot[4..7].*;
    }

    fn replace(g: *Game, one: *?*Replaced.One, on: bool) !void {
        if (on == (one.* != null)) return;
        const replaced = &g.observer.opengl.seen.replaced;
        if (one.*) |x| replaced.remove(x);
        one.* = null;
        if (!on) return;
        const source: *Replaced.Source = try .create(testing.allocator, .{ .format = .r8g8b8a8_unorm, .width = 1, .height = 1, .levels = 1, .bytes = try testing.allocator.dupe(u8, &other) });
        defer source.release();
        one.* = try replaced.add(g.texture, source);
    }

    /// Of `vertex` and `pixel`.
    fn program(vertex: [*:0]const u8, pixel: [*:0]const u8) u32 {
        const p = gl("glCreateProgram")();
        for ([_]u32{ O.GL_VERTEX_SHADER, O.GL_FRAGMENT_SHADER }, [_][*:0]const u8{ vertex, pixel }) |kind, source| {
            const s = gl("glCreateShader")(kind);
            var text: ?*const u8 = @ptrCast(source);
            gl("glShaderSource")(s, 1, @ptrCast(&text), null);
            gl("glCompileShader")(s);
            gl("glAttachShader")(p, s);
            gl("glDeleteShader")(s);
        }
        gl("glLinkProgram")(p);
        return p;
    }
};

const plain_vertex = "void main() { gl_Position = gl_Vertex; }";
const blue_pixel = "void main() { gl_FragColor = vec4(0.0, 0.0, 1.0, 1.0); }";

/// Reads unit 1's.
const sampled_pixel = "uniform sampler2D one; void main() { gl_FragColor = texture2D(one, vec2(0.5)); }";

test "OpenGL's textures are listed until they're deleted, with how often draws have them" {
    var g: Game = try .init();
    defer g.deinit();
    const r = &g.observer.opengl;
    var t: u32 = 0;
    O.glGenTextures(1, &t);
    O.glBindTexture(O.GL_TEXTURE_2D, t);
    const pixels: [16 * 8 * 4]u8 = @splat(255);
    // The smaller first
    O.glTexImage2D(O.GL_TEXTURE_2D, 1, O.GL_RGBA8, 8, 4, 0, O.GL_RGBA, O.GL_UNSIGNED_BYTE, @constCast(&pixels));
    O.glTexImage2D(O.GL_TEXTURE_2D, 0, O.GL_RGBA8, 16, 8, 0, O.GL_RGBA, O.GL_UNSIGNED_BYTE, @constCast(&pixels));
    const made = try g.seen(t);
    try testing.expectEqual([4]u32{ 16, 8, 2, 2 }, [4]u32{ made.size.width, made.size.height, made.levels, made.writes });
    try testing.expectEqualStrings("RGBA8", made.format.slice());

    root.counting.store(true, .monotonic);
    g.step();
    O.glTexSubImage2D(O.GL_TEXTURE_2D, 0, 0, 0, 1, 1, O.GL_RGBA, O.GL_UNSIGNED_BYTE, @constCast(&pixels));
    O.glBindTexture(O.GL_TEXTURE_2D, g.texture);
    Game.draw(false);
    Game.draw(true);
    g.step();
    try testing.expectEqual(2, r.uses.last_draws.load(.monotonic));
    try testing.expectEqual(3, (try g.seen(t)).writes);
    try testing.expectEqual(0, (try g.seen(t)).uses);
    const used = try g.seen(g.texture);
    try testing.expectEqual([2]u32{ 2, 2 }, [2]u32{ used.uses, used.draws.get().? });
    // It's bound, but not read
    O.glDisable(O.GL_TEXTURE_2D);
    Game.draw(false);
    g.step();
    try testing.expectEqual(0, (try g.seen(g.texture)).draws.get());
    O.glDeleteTextures(1, &t);
    try testing.expectError(error.NotSeen, g.seen(t));

    // Nor are they counted once they needn't be
    O.glEnable(O.GL_TEXTURE_2D);
    root.counting.store(false, .monotonic);
    g.step();
    Game.draw(false);
    try testing.expectEqual(2, (try g.seen(g.texture)).uses);
}

test "OpenGL programs are listed by their stages, count the textures they sample, and stay while they're current" {
    var g: Game = try .init();
    defer g.deinit();
    try g.needDriver();
    const r = &g.observer.opengl;
    const p = Game.program(plain_vertex, sampled_pixel);
    var hash: u64 = 0;
    for (try r.listShaders(g.arena.allocator())) |s| if (s.handle == p and s.stage.get() == .pixel) {
        hash = s.hash;
    };
    const code = r.findCode(hash).?;
    try testing.expectEqualStrings(sampled_pixel, code.bytes);
    code.drop();

    root.counting.store(true, .monotonic);
    g.step();
    var second: u32 = 0;
    O.glGenTextures(1, &second);
    defer O.glDeleteTextures(1, &second);
    gl("glActiveTexture")(O.GL_TEXTURE1);
    O.glBindTexture(O.GL_TEXTURE_2D, second);
    O.glTexImage2D(O.GL_TEXTURE_2D, 0, O.GL_RGBA8, 1, 1, 0, O.GL_RGBA, O.GL_UNSIGNED_BYTE, @constCast(&other));
    gl("glActiveTexture")(O.GL_TEXTURE0);
    gl("glUseProgram")(p);
    gl("glUniform1i")(gl("glGetUniformLocation")(p, "one"), 1);
    Game.draw(false);
    g.step();
    try testing.expectEqual(1, (try g.seen(second)).draws.get());
    try testing.expectEqual(0, (try g.seen(g.texture)).draws.get());
    try testing.expectEqual(1, (try g.shader(p)).draws.get());

    gl("glDeleteProgram")(p);
    g.step();
    _ = try g.shader(p);
    gl("glUseProgram")(0);
    g.step();
    try testing.expectError(error.NotSeen, g.shader(p));
}

test "OpenGL's from before are listed once they're drawn with" {
    var g: Game = try .init();
    defer g.deinit();
    Observer.setOn(false);
    var before: u32 = 0;
    O.glGenTextures(1, &before);
    defer O.glDeleteTextures(1, &before);
    const pixels: [8 * 4 * 4]u8 = @splat(255);
    O.glBindTexture(O.GL_TEXTURE_2D, before);
    O.glTexImage2D(O.GL_TEXTURE_2D, 0, O.GL_RGB8, 8, 4, 0, O.GL_RGBA, O.GL_UNSIGNED_BYTE, @constCast(&pixels));
    O.glTexImage2D(O.GL_TEXTURE_2D, 1, O.GL_RGB8, 4, 2, 0, O.GL_RGBA, O.GL_UNSIGNED_BYTE, @constCast(&pixels));
    const p = if (g.c.hasDriver()) Game.program(plain_vertex, sampled_pixel) else 0;
    try testing.expectError(error.NotSeen, g.seen(g.texture));
    Observer.setOn(true);
    try testing.expectError(error.NotSeen, g.seen(before));
    root.counting.store(true, .monotonic);
    g.step();
    Game.draw(false);
    const what = try g.seen(before);
    try testing.expectEqual([4]u32{ 8, 4, 2, 1 }, [4]u32{ what.size.width, what.size.height, what.levels, what.uses });
    if (p == 0) return;
    gl("glUseProgram")(p);
    Game.draw(false);
    gl("glUseProgram")(0);
    try testing.expect((try g.shader(p)).hash != 0);
    gl("glDeleteProgram")(p);
}

test "OpenGL's assembly programs are listed, and count the textures they name" {
    var g: Game = try .init();
    defer g.deinit();
    try g.needDriver();
    var p: u32 = 0;
    gl("glGenProgramsARB")(1, &p);
    gl("glBindProgramARB")(O.GL_FRAGMENT_PROGRAM_ARB, p);
    const text = "!!ARBfp1.0\nTEX result.color, fragment.texcoord[0], texture[0], 2D;\nEND";
    gl("glProgramStringARB")(O.GL_FRAGMENT_PROGRAM_ARB, O.GL_PROGRAM_FORMAT_ASCII_ARB, text.len, @constCast(text.ptr));
    O.glEnable(O.GL_FRAGMENT_PROGRAM_ARB);
    root.counting.store(true, .monotonic);
    g.step();
    Game.draw(false);
    g.step();
    const it = try g.shader(Programs.assembly + @as(u64, p));
    try testing.expectEqual(.pixel, it.stage.get());
    try testing.expectEqual(1, it.draws.get());
    try testing.expectEqual(1, (try g.seen(g.texture)).draws.get());
    root.mark(.{ .handle = it.handle, .how = .highlight });
    g.step();
    try testing.expectEqual(magenta, try g.drawn(false));
    O.glDisable(O.GL_FRAGMENT_PROGRAM_ARB);
    gl("glDeleteProgramsARB")(1, &p);
    try testing.expectError(error.NotSeen, g.shader(it.handle));
}

test "a marked OpenGL texture or program is drawn flat, or not at all, and a replaced one as ours" {
    var g: Game = try .init();
    defer g.deinit();
    var one: ?*Replaced.One = null;
    const texture: root.Marked = .{ .what = .texture, .handle = g.texture, .how = .highlight };
    const hidden: root.Marked = .{ .what = .texture, .handle = g.texture, .how = .hide };
    for ([_]bool{ false, true }) |listed| for ([_]struct { ?root.Marked, [3]u8, bool }{
        .{ null, color[0..3].*, false },
        .{ .{ .what = .texture, .handle = 99, .how = .hide }, color[0..3].*, false },
        .{ texture, magenta, false },
        .{ hidden, cleared, false },
        .{ null, other[0..3].*, true },
        .{ texture, magenta, true },
        .{ hidden, cleared, true },
        .{ null, color[0..3].*, false },
    }) |x| {
        errdefer std.debug.print("marked as {any}, replaced {}, with glBegin: {}\n", .{ x[0], x[2], listed });
        root.mark(x[0]);
        try g.replace(&one, x[2]);
        g.step();
        try testing.expectEqual(x[1], try g.drawn(listed));
    };

    if (!g.c.hasDriver()) return;
    const p = Game.program(plain_vertex, blue_pixel);
    gl("glUseProgram")(p);
    defer {
        gl("glUseProgram")(0);
        gl("glDeleteProgram")(p);
    }
    const blue = [3]u8{ 0, 0, 255 };
    for ([_]struct { ?root.Marked, [3]u8, bool }{
        .{ null, blue, false },
        .{ .{ .handle = p, .how = .highlight }, magenta, false },
        .{ .{ .handle = p, .how = .hide }, cleared, false },
        .{ .{ .handle = p, .how = .hide }, cleared, true },
        // Which it doesn't read
        .{ texture, blue, false },
        .{ null, blue, true },
    }) |x| {
        errdefer std.debug.print("marked as {any}, with glBegin: {}\n", .{ x[0], x[2] });
        root.mark(x[0]);
        g.step();
        try testing.expectEqual(x[1], try g.drawn(x[2]));
    }

    // Compute can only be hidden
    const compute = gl("glCreateShaderProgramv")(O.GL_COMPUTE_SHADER, 1, @constCast(&@as(?[*:0]const u8, "#version 430\nlayout(local_size_x = 1) in; layout(std430, binding = 0) buffer B { uint n; }; void main() { n = n + 1u; }")));
    defer gl("glDeleteProgram")(compute);
    var buffer: u32 = 0;
    gl("glGenBuffers")(1, &buffer);
    defer gl("glDeleteBuffers")(1, &buffer);
    var n: u32 = 0;
    gl("glBindBufferBase")(O.GL_SHADER_STORAGE_BUFFER, 0, buffer);
    gl("glBufferData")(O.GL_SHADER_STORAGE_BUFFER, 4, &n, O.GL_DYNAMIC_COPY);
    gl("glUseProgram")(compute);
    root.counting.store(true, .monotonic);
    for ([_]?root.Marked{ null, .{ .handle = compute, .how = .hide } }) |m| {
        root.mark(m);
        g.step();
        gl("glDispatchCompute")(1, 1, 1);
        gl("glMemoryBarrier")(O.GL_BUFFER_UPDATE_BARRIER_BIT);
        gl("glGetBufferSubData")(O.GL_SHADER_STORAGE_BUFFER, 0, 4, &n);
        try testing.expectEqual(1, n);
    }
    g.step();
    try testing.expectEqual(1, g.observer.opengl.uses.last_dispatches.load(.monotonic));
}

test "an OpenGL context is known as it's made" {
    const observer: *Observer = try .create(testing.allocator);
    defer if (!observer.destroy() or !hook.deinit()) @panic("a call never left a hook");
    try testing.expect(!observer.opengl.seen.saw_device.load(.monotonic));
    const c: devices.opengl.Context = try .create();
    defer c.destroy();
    try testing.expect(observer.opengl.seen.saw_device.load(.monotonic));
}

test "an OpenGL frame's commands" {
    var g: Game = try .init();
    defer g.deinit();
    const uses = &g.observer.opengl.uses;
    if (!g.c.hasDriver()) {
        try testing.expect(try uses.take(null, null, .{}));
        _ = try g.drawn(true);
        g.step();
        const f = uses.taking.taken().?;
        defer f.destroy();
        try f.finish(&.{});
        try testing.expectEqual(2, f.given.len);
        try testing.expectEqual(Bindings.back, f.passes[0].targets.slice()[0].handle);
        return;
    }
    var into: u32 = 0;
    O.glGenTextures(1, &into);
    defer O.glDeleteTextures(1, &into);
    O.glBindTexture(O.GL_TEXTURE_2D, into);
    O.glTexImage2D(O.GL_TEXTURE_2D, 0, O.GL_RGBA16F, 64, 32, 0, O.GL_RGBA, O.GL_FLOAT, null);
    O.glBindTexture(O.GL_TEXTURE_2D, g.texture);
    var depth: u32 = 0;
    gl("glGenRenderbuffers")(1, &depth);
    defer gl("glDeleteRenderbuffers")(1, &depth);
    gl("glBindRenderbuffer")(O.GL_RENDERBUFFER, depth);
    gl("glRenderbufferStorage")(O.GL_RENDERBUFFER, O.GL_DEPTH_COMPONENT24, 64, 32);
    var frame: u32 = 0;
    gl("glGenFramebuffers")(1, &frame);
    defer gl("glDeleteFramebuffers")(1, &frame);
    gl("glBindFramebuffer")(O.GL_FRAMEBUFFER, frame);
    gl("glFramebufferTexture2D")(O.GL_FRAMEBUFFER, O.GL_COLOR_ATTACHMENT0, O.GL_TEXTURE_2D, into, 0);
    gl("glFramebufferRenderbuffer")(O.GL_FRAMEBUFFER, O.GL_DEPTH_ATTACHMENT, O.GL_RENDERBUFFER, depth);
    try testing.expect((try g.seen(into)).target);
    const p = Game.program(plain_vertex, sampled_pixel);
    defer gl("glDeleteProgram")(p);

    const device = try gpu.Device.create(testing.allocator, @as(devices.Game.Handles, .{ .opengl = g.c.handles() }));
    defer device.release();
    const clock = try gpu.Clock.create(device);
    defer {
        uses.dropClock();
        clock.destroy();
    }
    O.glViewport(0, 0, 64, 32);
    try testing.expect(try uses.take(clock.opengl, null, .{}));
    gl("glPushDebugGroup")(O.GL_DEBUG_SOURCE_APPLICATION, 0, -1, "Scene");
    O.glClear(O.GL_COLOR_BUFFER_BIT | O.GL_DEPTH_BUFFER_BIT);
    gl("glUseProgram")(p);
    O.glEnable(O.GL_BLEND);
    O.glEnable(O.GL_DEPTH_TEST);
    Game.draw(false);
    O.glDisable(O.GL_DEPTH_TEST);
    O.glDisable(O.GL_BLEND);
    gl("glUseProgram")(0);
    gl("glPopDebugGroup")();
    gl("glBindFramebuffer")(O.GL_DRAW_FRAMEBUFFER, 0);
    gl("glBlitFramebuffer")(0, 0, 64, 32, 0, 0, 64, 32, O.GL_COLOR_BUFFER_BIT, O.GL_NEAREST);
    Game.draw(true);
    gl("glBindFramebuffer")(O.GL_FRAMEBUFFER, 0);
    g.step();

    const f = uses.taking.taken().?;
    defer f.destroy();
    const marks = try f.marks(testing.allocator);
    defer testing.allocator.free(marks);
    const times = try clock.read(marks);
    defer times.drop();
    for (0..5000) |_| {
        try device.opengl.step();
        if (times.opengl.isDone()) break;
        os.thread.sleepMs(1);
    }
    const told = try times.get(testing.allocator);
    defer testing.allocator.free(told);
    try f.finish(told);
    var kinds: [4]W.DrawnKind = undefined;
    try testing.expectEqual(kinds.len, f.given.len);
    for (&kinds, f.given) |*k, one| k.* = one.kind;
    try testing.expectEqualSlices(W.DrawnKind, &.{ .clear, .draw, .copy, .draw }, &kinds);
    try testing.expectEqual(3, f.passes.len);
    try testing.expectEqualStrings("Scene", f.passes[0].name.slice());
    const targets = f.passes[0].targets.slice();
    try testing.expectEqual([2]u64{ into, Bindings.renderbuffer + @as(u64, depth) }, [2]u64{ targets[0].handle, targets[1].handle });
    try testing.expectEqualStrings("RGBA16F", targets[0].format.slice());
    try testing.expectEqualStrings("DEPTH_COMPONENT24", targets[1].format.slice());
    try testing.expectEqual(64, targets[1].size.width);
    const command = &f.commands.items[1];
    try testing.expectEqual(3, f.given[1].count);
    try testing.expectEqual(p, f.given[1].pipeline);
    // What's between `glBegin` and `glEnd` can't be drawn in parts
    try testing.expectEqual(0, O.glIsEnabled(O.GL_SCISSOR_TEST));
    try testing.expectEqual(2, f.programs.items[command.program].shaders.len);
    try testing.expectEqual(1, command.textures.count);
    const read = f.textures.items[command.textures.first];
    try testing.expectEqual(g.texture, read.handle);
    try testing.expectEqual(W.DrawState{ .cull = .none, .depth = .from(.less), .writesDepth = true, .blends = true }, command.state.?);
    const copied = f.textures.items[f.commands.items[2].textures.first..][0..2];
    try testing.expectEqual([2]u64{ into, Bindings.back }, [2]u64{ copied[0].handle, copied[1].handle });
    try testing.expectEqual(0, f.given[3].pipeline);
    try testing.expectEqual(Bindings.back, f.passes[2].targets.slice()[0].handle);
    for (f.commands.items) |c| try testing.expect(c.begin != root.Frame.none and c.end != root.Frame.none);
}

test "what a OpenGL texture has as each pass that draws into it ends" {
    var g: Game = try .init();
    defer g.deinit();
    if (!g.c.hasDriver()) return error.SkipZigTest;
    const uses = &g.observer.opengl.uses;
    const made = try gpu.Device.create(testing.allocator, @as(devices.Game.Handles, .{ .opengl = g.c.handles() }));
    defer made.release();
    const device = made.opengl;
    var into: u32 = 0;
    O.glGenTextures(1, &into);
    defer O.glDeleteTextures(1, &into);
    O.glBindTexture(O.GL_TEXTURE_2D, into);
    O.glTexImage2D(O.GL_TEXTURE_2D, 0, O.GL_RGBA8, 64, 32, 0, O.GL_RGBA, O.GL_UNSIGNED_BYTE, null);
    O.glBindTexture(O.GL_TEXTURE_2D, g.texture);
    var frame: u32 = 0;
    gl("glGenFramebuffers")(1, &frame);
    defer gl("glDeleteFramebuffers")(1, &frame);
    gl("glBindFramebuffer")(O.GL_FRAMEBUFFER, frame);
    gl("glFramebufferTexture2D")(O.GL_FRAMEBUFFER, O.GL_COLOR_ATTACHMENT0, O.GL_TEXTURE_2D, into, 0);
    try testing.expect((try g.seen(into)).target);

    // One it draws on that isn't a texture, and a depth that is
    var drawn: u32 = 0;
    gl("glGenRenderbuffers")(1, &drawn);
    defer gl("glDeleteRenderbuffers")(1, &drawn);
    gl("glBindRenderbuffer")(O.GL_RENDERBUFFER, drawn);
    gl("glRenderbufferStorage")(O.GL_RENDERBUFFER, O.GL_RGBA8, 64, 32);
    var depth: u32 = 0;
    O.glGenTextures(1, &depth);
    defer O.glDeleteTextures(1, &depth);
    O.glBindTexture(O.GL_TEXTURE_2D, depth);
    O.glTexImage2D(O.GL_TEXTURE_2D, 0, O.GL_DEPTH_COMPONENT32F, 64, 32, 0, O.GL_DEPTH_COMPONENT, O.GL_FLOAT, null);
    O.glBindTexture(O.GL_TEXTURE_2D, g.texture);
    var second: u32 = 0;
    gl("glGenFramebuffers")(1, &second);
    defer gl("glDeleteFramebuffers")(1, &second);
    gl("glBindFramebuffer")(O.GL_FRAMEBUFFER, second);
    gl("glFramebufferRenderbuffer")(O.GL_FRAMEBUFFER, O.GL_COLOR_ATTACHMENT0, O.GL_RENDERBUFFER, drawn);
    gl("glFramebufferTexture2D")(O.GL_FRAMEBUFFER, O.GL_DEPTH_ATTACHMENT, O.GL_TEXTURE_2D, depth, 0);

    try testing.expect(try uses.take(null, device, .{}));
    while (uses.taking.isOn()) {
        for ([_][3]f32{ .{ 1, 0, 0 }, .{ 0, 1, 0 }, .{ 0, 0, 1 } }, [_]u32{ frame, 0, frame }) |with, to| {
            gl("glBindFramebuffer")(O.GL_FRAMEBUFFER, to);
            O.glClearColor(with[0], with[1], with[2], 1);
            O.glClear(O.GL_COLOR_BUFFER_BIT);
        }
        // Its bottom half is another color
        O.glEnable(O.GL_SCISSOR_TEST);
        O.glScissor(0, 0, 64, 16);
        O.glClearColor(1, 1, 1, 1);
        O.glClear(O.GL_COLOR_BUFFER_BIT);
        O.glDisable(O.GL_SCISSOR_TEST);
        gl("glBindFramebuffer")(O.GL_FRAMEBUFFER, second);
        O.glClearColor(1, 0, 1, 1);
        O.glClearDepth(0.25);
        O.glClear(O.GL_COLOR_BUFFER_BIT | O.GL_DEPTH_BUFFER_BIT);
        gl("glBindFramebuffer")(O.GL_FRAMEBUFFER, 0);
        g.step();
        try testing.expectEqual(g.texture, integer(O.GL_TEXTURE_BINDING_2D));
    }
    const f = uses.taking.taken().?;
    defer f.destroy();
    try f.finish(&.{});
    try testing.expectEqual(4, f.passes.len);
    var copies = try uses.taking.copies(f);
    defer copies.deinit(testing.allocator);
    const has = [_]struct { u32, usize, u64 }{
        .{ 0xFF0000FF, 0, into },
        .{ 0xFF00FF00, 1, Bindings.back },
        .{ 0xFFFF0000, 2, into },
        .{ 0xFFFF00FF, 3, @as(u64, Bindings.renderbuffer) + drawn },
        .{ @bitCast(@as(f32, 0.25)), 3, depth },
    };
    for (has) |x| {
        errdefer std.debug.print("after pass {}\n", .{x[1]});
        try testing.expectEqual(x[0], try left(device, &copies, f, x[1], x[2]));
    }
}

test "what an OpenGL frame reads is copied as each draw finds it" {
    var g: Game = try .init();
    defer g.deinit();
    if (!g.c.hasDriver()) return error.SkipZigTest;
    const uses = &g.observer.opengl.uses;
    const made = try gpu.Device.create(testing.allocator, @as(devices.Game.Handles, .{ .opengl = g.c.handles() }));
    defer made.release();
    var drawn: u32 = 0;
    gl("glGenRenderbuffers")(1, &drawn);
    defer gl("glDeleteRenderbuffers")(1, &drawn);
    gl("glBindRenderbuffer")(O.GL_RENDERBUFFER, drawn);
    gl("glRenderbufferStorage")(O.GL_RENDERBUFFER, O.GL_RGBA8, 64, 32);
    var frame: u32 = 0;
    gl("glGenFramebuffers")(1, &frame);
    defer gl("glDeleteFramebuffers")(1, &frame);
    gl("glBindFramebuffer")(O.GL_FRAMEBUFFER, frame);
    gl("glFramebufferRenderbuffer")(O.GL_FRAMEBUFFER, O.GL_COLOR_ATTACHMENT0, O.GL_RENDERBUFFER, drawn);
    try testing.expect(try uses.take(null, made.opengl, .{}));
    while (uses.taking.isOn()) {
        for ([_][4]u8{ .{ 255, 0, 0, 255 }, .{ 0, 255, 0, 255 } }, [_]u32{ frame, 0 }) |pixel, to| {
            O.glTexSubImage2D(O.GL_TEXTURE_2D, 0, 0, 0, 1, 1, O.GL_RGBA, O.GL_UNSIGNED_BYTE, @constCast(&pixel));
            gl("glBindFramebuffer")(O.GL_FRAMEBUFFER, to);
            // The second finds it as it was
            for (0..2) |_| Game.draw(false);
        }
        g.step();
    }
    const f = uses.taking.taken().?;
    defer f.destroy();
    try f.finish(&.{});
    try testing.expectEqual(2, f.passes.len);
    for ([_]usize{ 1, 0, 1, 0 }, f.commands.items) |count, *c| try testing.expectEqual(count, c.before.len);
    var copies = try uses.taking.copies(f);
    defer copies.deinit(testing.allocator);
    for ([_]u32{ 0xFF0000FF, 0xFF00FF00 }, 0..) |x, pass| try testing.expectEqual(x, try left(made.opengl, &copies, f, pass, g.texture));
}

/// Of a frame that's just been taken: whether each of its draws wrote each of `at`.
fn expectDrawn(g: *Game, device: *gpu.opengl.Device, size: [2]u32, at: []const [2]u32, wanted: []const []const bool) !void {
    const uses = &g.observer.opengl.uses;
    const f = uses.taking.taken().?;
    defer f.destroy();
    try f.finish(&.{});
    const lists = uses.taking.takeLists().?;
    defer lists.release();
    try expectSpots(device, lists, f, size, at, wanted, null);
}

const newer = "#version 430 compatibility\n";

test "which pixels each OpenGL draw writes" {
    var g: Game = try .init();
    defer g.deinit();
    try g.needDriver();
    const uses = &g.observer.opengl.uses;
    const made = try gpu.Device.create(testing.allocator, @as(devices.Game.Handles, .{ .opengl = g.c.handles() }));
    defer made.release();
    const device = made.opengl;
    defer uses.dropClock();
    var programs: [4]u32 = undefined;
    for ([_][*:0]const u8{
        newer ++ "layout(location = 0) out vec4 o; void main() { o = vec4(1.0); }",
        newer ++ "layout(location = 1) out vec4 o; void main() { if (gl_FragCoord.x > 40.0) discard; o = vec4(0.0); }",
        newer ++ "void main() { if (gl_FragCoord.y > 2.0) discard; }",
        newer ++ "void main() {}",
    }, &programs) |code, *to| to.* = Game.program(newer ++ plain_vertex, code);
    defer for (programs) |one| gl("glDeleteProgram")(one);
    var buffer: u32 = 0;
    gl("glGenBuffers")(1, &buffer);
    defer gl("glDeleteBuffers")(1, &buffer);
    gl("glBindBuffer")(O.GL_SHADER_STORAGE_BUFFER, buffer);
    gl("glBufferData")(O.GL_SHADER_STORAGE_BUFFER, 1024, null, O.GL_DYNAMIC_DRAW);
    var sampler: u32 = 0;
    gl("glGenSamplers")(1, &sampler);
    defer gl("glDeleteSamplers")(1, &sampler);

    // 70 across takes two tiles
    for ([_]struct { u31, u32 }{ .{ 1, O.GL_DEPTH24_STENCIL8 }, .{ 1, O.GL_DEPTH_COMPONENT32F }, .{ 4, O.GL_DEPTH24_STENCIL8 } }) |how| {
        const samples, const format = how;
        errdefer std.debug.print("{d} samples, depth 0x{x}\n", .{ samples, format });
        const target: u32 = if (samples > 1) O.GL_TEXTURE_2D_MULTISAMPLE else O.GL_TEXTURE_2D;
        var textures: [3]u32 = undefined;
        O.glGenTextures(textures.len, &textures[0]);
        defer O.glDeleteTextures(textures.len, &textures[0]);
        for (textures, [_]u32{ O.GL_RGBA8, O.GL_RGBA8, format }) |texture, its| {
            O.glBindTexture(target, texture);
            if (samples > 1) gl("glTexStorage2DMultisample")(target, samples, its, 70, 6, 1) else gl("glTexStorage2D")(target, 1, its, 70, 6);
        }
        O.glBindTexture(O.GL_TEXTURE_2D, g.texture);
        var frame: u32 = 0;
        gl("glGenFramebuffers")(1, &frame);
        defer gl("glDeleteFramebuffers")(1, &frame);
        gl("glBindFramebuffer")(O.GL_FRAMEBUFFER, frame);
        for (textures, [_]u32{ O.GL_COLOR_ATTACHMENT0, O.GL_COLOR_ATTACHMENT1, if (format == O.GL_DEPTH24_STENCIL8) O.GL_DEPTH_STENCIL_ATTACHMENT else O.GL_DEPTH_ATTACHMENT }) |texture, at| gl("glFramebufferTexture2D")(O.GL_FRAMEBUFFER, at, target, texture, 0);
        const colors = [_]u32{ O.GL_COLOR_ATTACHMENT0, O.GL_COLOR_ATTACHMENT1 };
        gl("glDrawBuffers")(2, @constCast(&colors[0]));
        try testing.expectEqual(O.GL_FRAMEBUFFER_COMPLETE, gl("glCheckFramebufferStatus")(O.GL_FRAMEBUFFER));

        try testing.expect(try uses.take(null, device, .{ .pictures = false, .spots = true }));
        while (uses.taking.isOn()) {
            gl("glBindFramebuffer")(O.GL_FRAMEBUFFER, frame);
            O.glViewport(0, 0, 70, 6);
            O.glClearDepth(1);
            O.glClear(O.GL_DEPTH_BUFFER_BIT);
            O.glEnable(O.GL_DEPTH_TEST);
            O.glDepthFunc(O.GL_LESS);
            gl("glBindBufferRange")(O.GL_SHADER_STORAGE_BUFFER, 3, buffer, 256, 512);
            gl("glBindSampler")(1, sampler);
            // The depth of the top two rows, behind those, only the depth in front, then as near
            for ([_]u32{ programs[2], programs[1], programs[3], programs[0] }, [_]f64{ 0.5, 0.75, 0.25, 0.25 }) |program, depth| {
                O.glDepthRange(depth, depth);
                gl("glUseProgram")(program);
                Game.draw(false);
                try testing.expectEqual(program, integer(O.GL_CURRENT_PROGRAM));
                try testing.expectEqual(frame, integer(O.GL_DRAW_FRAMEBUFFER_BINDING));
                try testing.expectEqual(frame, integer(O.GL_READ_FRAMEBUFFER_BINDING));
                try testing.expectEqual(buffer, integer(O.GL_SHADER_STORAGE_BUFFER_BINDING));
                var start: i64 = 0;
                gl("glGetInteger64i_v")(O.GL_SHADER_STORAGE_BUFFER_START, 3, &start);
                try testing.expectEqual(256, start);
                try testing.expectEqual(O.GL_TEXTURE0, integer(O.GL_ACTIVE_TEXTURE));
                try testing.expectEqual(g.texture, integer(O.GL_TEXTURE_BINDING_2D));
                gl("glActiveTexture")(O.GL_TEXTURE1);
                try testing.expectEqual(sampler, integer(O.GL_SAMPLER_BINDING));
                gl("glActiveTexture")(O.GL_TEXTURE0);
            }
            gl("glUseProgram")(0);
            gl("glBindSampler")(1, 0);
            O.glDepthRange(0, 1);
            O.glDisable(O.GL_DEPTH_TEST);
            gl("glBindFramebuffer")(O.GL_FRAMEBUFFER, 0);
            g.step();
            try testing.expectEqual(0, O.glGetError());
        }
        try expectDrawn(&g, device, .{ 70, 6 }, &.{ .{ 0, 0 }, .{ 39, 1 }, .{ 39, 2 }, .{ 40, 5 }, .{ 69, 5 }, .{ 70, 0 }, .{ 0, 6 } }, &.{
            &.{ true, true, false, false, false, false, false },
            &.{ false, false, true, false, false, false, false },
            &.{ true, true, true, true, true, false, false },
            &.{ false, false, false, false, false, false, false },
        });
    }

    // On the window with OpenGL's own, whose depth can't be drawn with elsewhere
    const size = @import("lib_window").clientSize(g.c.window);
    const wide: i32 = @intCast(size.width);
    const high: i32 = @intCast(size.height);
    try testing.expect(try uses.take(null, device, .{ .pictures = false, .spots = true }));
    while (uses.taking.isOn()) {
        O.glViewport(0, 0, wide, high);
        O.glClear(O.GL_DEPTH_BUFFER_BIT | O.GL_COLOR_BUFFER_BIT);
        O.glEnable(O.GL_DEPTH_TEST);
        O.glEnable(O.GL_BLEND);
        O.glEnable(O.GL_SCISSOR_TEST);
        O.glScissor(0, 0, @divTrunc(wide, 2), high);
        O.glColorMask(1, 0, 1, 0);
        O.glStencilMask(0x55);
        O.glLogicOp(O.GL_XOR);
        O.glDepthRange(0.5, 0.5);
        Game.draw(false);
        O.glDisable(O.GL_SCISSOR_TEST);
        O.glDepthRange(0.75, 0.75);
        Game.draw(false);
        var mask: [4]u8 = undefined;
        O.glGetBooleanv(O.GL_COLOR_WRITEMASK, &mask[0]);
        try testing.expectEqualSlices(u8, &.{ 1, 0, 1, 0 }, &mask);
        O.glGetBooleanv(O.GL_DEPTH_WRITEMASK, &mask[0]);
        try testing.expectEqual(1, mask[0]);
        try testing.expectEqual(0x55, integer(O.GL_STENCIL_WRITEMASK));
        try testing.expectEqual(O.GL_XOR, integer(O.GL_LOGIC_OP_MODE));
        try testing.expectEqual(0, O.glIsEnabled(O.GL_COLOR_LOGIC_OP));
        O.glColorMask(1, 1, 1, 1);
        O.glStencilMask(0xFFFFFFFF);
        O.glDisable(O.GL_BLEND);
        O.glDisable(O.GL_DEPTH_TEST);
        g.step();
    }
    try expectDrawn(&g, device, .{ size.width, size.height }, &.{ .{ 1, 1 }, .{ size.width - 2, 1 } }, &.{ &.{ true, false }, &.{ false, true } });
}
