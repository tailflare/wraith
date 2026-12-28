//! What Wraith does on a game's graphics device, with the same calls for each API.

const std = @import("std");
const builtin = @import("builtin");
const os = @import("lib_os");
const texzel = @import("texzel");
const Vk = @import("vulkan").Vulkan;

pub const bytecode = @import("bytecode.zig");
pub const d3d8 = @import("d3d8/root.zig");
pub const d3d9 = @import("d3d9/root.zig");
pub const d3d10 = @import("d3d10/root.zig");
pub const d3d11 = @import("d3d11/root.zig");
pub const d3d12 = @import("d3d12/root.zig");
pub const drawing = @import("drawing.zig");
pub const dxgi = @import("dxgi.zig");
pub const Image = @import("Image.zig");
pub const opengl = @import("opengl/root.zig");
pub const Shared = @import("Shared.zig");
pub const Lists = @import("Lists.zig");
pub const Views = @import("Views.zig");
pub const Cube = @import("Cube.zig");
pub const vulkan = @import("vulkan/root.zig");

/// Windows only has it for x86.
pub const has_d3d8 = builtin.cpu.arch == .x86;

/// Ours, compiled for each API.
pub const shaders = @import("compiled_shaders");

/// What pixels are.
pub const Format = texzel.core.Format;

/// What pixels are, as Direct3D numbers them.
pub const Dxgi = os.sys.Win32.Graphics.Dxgi.Common.DXGI_FORMAT;

/// A typeless one as its plain one, as engines like Unity make them so a view can be sRGB or not.
pub fn fromDxgi(f: Dxgi) ?Format {
    return .fromDxgi(@fromBackingInt(@intCast(@backingInt(f))));
}

pub fn toDxgi(f: Format) ?Dxgi {
    return @fromBackingInt(@intCast(@backingInt(f.toDxgi() orelse return null)));
}

/// The sRGB one of `f` or its plain one, with the same bits. `f` itself where there's none.
pub fn withSrgb(f: Format, srgb: bool) Format {
    const name = std.enums.tagName(Format, f) orelse return f;
    const from, const to = if (srgb) .{ "_unorm", "_srgb" } else .{ "_srgb", "_unorm" };
    if (!std.mem.endsWith(u8, name, from)) return f;
    var room: [64]u8 = undefined;
    const other = std.fmt.bufPrint(&room, "{s}{s}", .{ name[0 .. name.len - from.len], to }) catch return f;
    return std.meta.stringToEnum(Format, other) orelse f;
}

pub fn isCompressed(f: Format) bool {
    const block = f.block() orelse return false;
    return block.width > 1;
}

test withSrgb {
    try std.testing.expectEqual(.bc1_rgba_srgb, withSrgb(.bc1_rgba_unorm, true));
    try std.testing.expectEqual(.r8g8b8a8_unorm, withSrgb(.r8g8b8a8_srgb, false));
    try std.testing.expectEqual(.bc5_unorm, withSrgb(.bc5_unorm, true));
}

pub const Failure = error{
    OutOfMemory,

    /// The GPU is gone or its driver restarted. Remake everything on a new device.
    DeviceLost,

    Failed,
};

pub const Error = Failure || error{Unsupported};

/// Submits our work on a game's queue, on the thread it presents on. D3D10's is `d3d11`.
pub const Device = union(enum) {
    d3d8: if (has_d3d8) *d3d8.Device else noreturn,
    d3d9: *d3d9.Device,
    d3d11: *d3d11.Device,
    d3d12: *d3d12.Device,
    opengl: *opengl.Device,
    vulkan: *vulkan.Device,

    /// `on` is a union of each API's handles.
    pub fn create(a: std.mem.Allocator, on: anytype) Failure!Device {
        return switch (on) {
            .d3d8 => |handles| if (has_d3d8) .{ .d3d8 = try .create(a, @ptrFromInt(handles.device)) } else error.Failed,
            .d3d9 => |handles| .{ .d3d9 = try .create(a, @ptrFromInt(handles.device)) },
            .d3d10 => |handles| {
                const as = try d3d10.under(handles);
                return .{ .d3d11 = try .create(a, @ptrFromInt(as.device), @ptrFromInt(as.context), .d3d10) };
            },
            .d3d11 => |handles| .{ .d3d11 = try .create(a, @ptrFromInt(handles.device), @ptrFromInt(handles.context), .d3d11) },
            .d3d12 => |handles| .{ .d3d12 = try .create(a, @ptrFromInt(handles.device), @ptrFromInt(handles.queue)) },
            .opengl => |handles| .{ .opengl = try .create(a, handles.context) },
            .vulkan => |handles| .{ .vulkan = try .create(a, handles) },
        };
    }

    /// Before the game's device goes.
    pub fn release(d: Device) void {
        switch (d) {
            inline else => |x| x.release(),
        }
    }

    pub fn isOf(d: Device, on: anytype) bool {
        return switch (on) {
            .d3d8 => |handles| if (!has_d3d8) false else d == .d3d8 and d.d3d8.isOf(@ptrFromInt(handles.device)),
            .d3d9 => |handles| d == .d3d9 and d.d3d9.isOf(@ptrFromInt(handles.device)),
            .d3d10 => |handles| {
                if (d != .d3d11) return false;
                const as = d3d10.under(handles) catch return false;
                return d.d3d11.isOf(@ptrFromInt(as.device), @ptrFromInt(as.context));
            },
            .d3d11 => |handles| d == .d3d11 and d.d3d11.isOf(@ptrFromInt(handles.device), @ptrFromInt(handles.context)),
            .d3d12 => |handles| d == .d3d12 and d.d3d12.isOf(@ptrFromInt(handles.device), @ptrFromInt(handles.queue)),
            .opengl => |handles| d == .opengl and d.opengl.isOf(handles.context),
            .vulkan => |handles| d == .vulkan and d.vulkan.isOf(handles),
        };
    }

    /// Call once a frame. What the GPU's done with gets there in it.
    pub fn step(d: Device) Failure!void {
        switch (d) {
            inline else => |x| try x.step(),
        }
    }

    /// Copies a part of a texture. It's ready once a later `send`'s mark is reached.
    pub fn share(d: Device, texture: Texture, part: Shared.Part, why: *Unsupported) Error!*Shared {
        return switch (d) {
            inline .d3d8, .d3d9, .opengl => |x| x.share(texture, part, why),
            .d3d11 => |x| x.share(x.context, texture, part, why),
            inline .d3d12, .vulkan => |x| x.share(null, texture, part, null, why),
        };
    }

    /// As `share`, of the frame about to be shown.
    pub fn shareFrame(d: Device, on: anytype, shown: Shown, why: *Unsupported) Error!*Shared {
        return switch (on) {
            .d3d8 => if (!has_d3d8) error.Failed else if (d == .d3d8) d.d3d8.shareFrame(why) else error.Failed,
            .d3d9 => |handles| if (d == .d3d9) d.d3d9.shareFrame(@ptrFromInt(handles.swapChain), why) else error.Failed,
            inline .d3d10, .d3d11 => |handles| if (d == .d3d11) d.d3d11.shareFrame(@ptrFromInt(handles.swapChain), why) else error.Failed,
            .d3d12 => |handles| if (d == .d3d12) d.d3d12.shareFrame(@ptrFromInt(handles.swapChain), why) else error.Failed,
            .opengl => if (d == .opengl) d.opengl.shareFrame(shown.size, why) else error.Failed,
            .vulkan => |handles| if (d == .vulkan) d.vulkan.shareFrame(handles, shown.size, why) else error.Failed,
        };
    }

    /// Has the GPU start on what's been shared, and gives the mark after it. `waits` are as in `Shown`.
    pub fn send(d: Device, waits: []const u64) Failure!u64 {
        return switch (d) {
            .vulkan => |x| x.send(waits),
            inline else => |x| x.send(),
        };
    }

    /// `x`'s commands are with the GPU by mark `at`.
    pub fn sent(d: Device, x: *const Shared, at: u64) void {
        switch (d) {
            inline else => |of| of.shares.sent(x, at),
        }
    }
};

pub const Reading = @import("Reading.zig");

/// Tells when a game's GPU got to marks in what it runs.
pub const Clock = union(enum) {
    d3d9: *d3d9.Clock,
    d3d11: *d3d11.Clock,
    d3d12: *d3d12.Clock,
    opengl: *opengl.Clock,
    vulkan: *vulkan.Clock,

    pub fn create(d: Device) Error!Clock {
        return switch (d) {
            // It has no timestamps
            .d3d8 => error.Unsupported,
            .d3d9 => |x| .{ .d3d9 = try .create(x) },
            .d3d11 => |x| .{ .d3d11 = try .create(x) },
            .d3d12 => |x| .{ .d3d12 = try .create(x) },
            .opengl => |x| .{ .opengl = try .create(x) },
            .vulkan => |x| .{ .vulkan = try .create(x) },
        };
    }

    /// Before its device is released.
    pub fn destroy(c: Clock) void {
        switch (c) {
            inline else => |x| x.destroy(),
        }
    }

    /// Reads those `marked`, in order, which have been submitted. On the thread the game presents on.
    pub fn read(c: Clock, marked: []const u32) Error!Times {
        return switch (c) {
            .d3d9 => |x| .{ .d3d9 = try x.read(marked) },
            .d3d11 => |x| .{ .d3d11 = try x.read(marked) },
            .d3d12 => |x| .{ .d3d12 = try x.read(marked) },
            .opengl => |x| .{ .opengl = try x.read(marked) },
            .vulkan => |x| .{ .vulkan = try x.read(marked) },
        };
    }
};

/// A `Clock`'s, on their way. Any thread, one at a time.
pub const Times = union(enum) {
    d3d9: *d3d9.Times,
    d3d11: *d3d11.Times,
    d3d12: d3d12.Times,
    opengl: *opengl.Times,
    vulkan: vulkan.Times,

    /// False if they aren't there after `ms`.
    pub fn wait(t: *const Times, ms: u32) bool {
        return switch (t.*) {
            inline else => |x| x.wait(ms),
        };
    }

    /// By their numbers. Once they're there, allocated with `a`.
    pub fn get(t: *const Times, a: std.mem.Allocator) Error![]u64 {
        return switch (t.*) {
            inline else => |x| x.get(a),
        };
    }

    pub fn drop(t: *const Times) void {
        switch (t.*) {
            inline else => |x| x.drop(),
        }
    }
};

/// The frame about to be shown.
pub const Shown = struct {
    /// In pixels.
    size: [2]u32,

    /// The semaphores a Vulkan present waits on. Ours waits for them too, then signals them again.
    waits: []const u64 = &.{},
};

/// Draws on a game's swap chain right before each present. On its render thread.
pub const Painter = union(enum) {
    d3d8: if (has_d3d8) d3d8.Painter else noreturn,
    d3d9: d3d9.Painter,
    d3d11: d3d11.Painter,
    d3d12: d3d12.Painter,
    opengl: opengl.Painter,
    vulkan: vulkan.Painter,

    /// `on` is a union of each API's handles.
    pub fn init(a: std.mem.Allocator, on: anytype) Failure!Painter {
        return switch (on) {
            .d3d8 => |handles| if (has_d3d8) .{ .d3d8 = try .init(a, handles) } else error.Failed,
            .d3d9 => |handles| .{ .d3d9 = try .init(a, handles) },
            .d3d10 => |handles| .{ .d3d11 = try .init(a, try d3d10.under(handles)) },
            .d3d11 => |handles| .{ .d3d11 = try .init(a, handles) },
            .d3d12 => |handles| .{ .d3d12 = try .init(a, handles) },
            .opengl => |handles| .{ .opengl = try .init(a, handles) },
            .vulkan => |handles| .{ .vulkan = try .init(a, handles) },
        };
    }

    /// After its textures are destroyed.
    pub fn deinit(p: *Painter) void {
        switch (p.*) {
            inline else => |*x| x.deinit(),
        }
        p.* = undefined;
    }

    /// Of the game's buffers, before they're resized.
    pub fn letGo(p: *Painter) void {
        switch (p.*) {
            inline else => |*x| x.letGo(),
        }
    }

    /// From full size on, each level half the last.
    pub fn create(p: *Painter, levels: []const drawing.Pixels) Failure!drawing.Texture {
        return switch (p.*) {
            inline else => |*x| x.create(levels),
        };
    }

    /// `pixels` is `at`'s top left, each row `pitch` bytes after the last.
    pub fn update(p: *Painter, texture: drawing.Texture, at: drawing.Region, pixels: [*]const u8, pitch: u32) Failure!void {
        return switch (p.*) {
            inline else => |*x| x.update(texture, at, pixels, pitch),
        };
    }

    pub fn destroy(p: *Painter, texture: drawing.Texture) void {
        if (texture != 0) switch (p.*) {
            inline else => |*x| x.destroy(texture),
        };
    }

    /// Over the frame about to be shown. `on` is this frame's state, and `waits` are as in `Shown`.
    pub fn draw(p: *Painter, on: anytype, waits: []const u64, f: drawing.Frame) Failure!void {
        if (f.isEmpty()) return;
        switch (on) {
            .d3d8 => if (has_d3d8) if (p.* == .d3d8) try p.d3d8.draw(f),
            .d3d9 => |handles| if (p.* == .d3d9) try p.d3d9.draw(handles, f),
            inline .d3d10, .d3d11 => |handles| if (p.* == .d3d11) try p.d3d11.draw(handles, f),
            .d3d12 => |handles| if (p.* == .d3d12) try p.d3d12.draw(handles, f),
            .opengl => |handles| if (p.* == .opengl) try p.opengl.draw(handles, f),
            .vulkan => |handles| if (p.* == .vulkan) try p.vulkan.draw(handles, waits, f),
        }
    }
};

/// A 2D texture's bytes, with every level after the last and no gaps.
pub const Picture = struct {
    /// Never an sRGB one, as whether it's that is up to how the game's is used.
    format: Format,

    width: u32,
    height: u32,
    levels: u32,
    bytes: []const u8,

    pub const Level = struct { width: u32, height: u32, row: u32, rows: u32, bytes: []const u8 };

    pub const Levels = struct {
        of: *const Picture,
        l: u32 = 0,
        at: usize = 0,

        pub fn next(x: *Levels) ?Level {
            if (x.l == x.of.levels) return null;
            const width = @max(x.of.width >> @intCast(x.l), 1);
            const height = @max(x.of.height >> @intCast(x.l), 1);
            const p = x.of.format.pitch(.{ .width = width, .height = height });
            defer x.l += 1;
            defer x.at += p.row * p.rows;
            return .{ .width = width, .height = height, .row = @intCast(p.row), .rows = @intCast(p.rows), .bytes = x.of.bytes[x.at..][0 .. p.row * p.rows] };
        }
    };

    pub fn each(p: *const Picture) Levels {
        return .{ .of = p };
    }
};

/// How the GPU has a texture, as its API numbers it.
pub const State = union(enum) {
    /// D3D12's `D3D12_RESOURCE_STATES`.
    access: u32,

    /// D3D12's `D3D12_BARRIER_LAYOUT`, or Vulkan's `VkImageLayout`.
    layout: i32,
};

/// Of each part of a texture: its levels, layers and planes, in the API's order.
pub const States = struct {
    all: State,

    /// The parts that are in another.
    others: []const Other = &.{},

    pub const Other = struct { index: u32, state: State };

    pub fn of(s: *const States, index: u32) State {
        for (s.others) |o| if (o.index == index) return o.state;
        return s.all;
    }
};

/// A texture of the game's.
pub const Texture = struct {
    handle: u64,
    states: States,

    /// What it is, where its API can't say, which is only Vulkan.
    what: ?What = null,

    /// `format` is as its API numbers it, and `family` the only queues that have it, if that's known.
    pub const What = struct { format: u32, width: u32, height: u32, levels: u32, layers: u32 = 1, samples: u32 = 1, depth: u32 = 1, is_2d: bool = true, is_sparse: bool = false, family: ?u32 = null };
};

/// The smallest level that isn't smaller than `side`.
pub fn levelFor(width: u32, height: u32, levels: u32, side: u32) u32 {
    var l: u32 = 0;
    while (l + 1 < @min(levels, 32) and @max(width, height) >> @intCast(l + 1) >= side) l += 1;
    return l;
}

/// The size of what's `width` by `height` in `side` by `side`, never bigger than it is.
pub fn fitted(width: u32, height: u32, side: u32) [2]u32 {
    const longest = @max(width, height);
    if (longest <= side) return .{ width, height };
    var out: [2]u32 = .{ width, height };
    for (&out) |*x| x.* = @max(1, @as(u32, @intCast(@as(u64, x.*) * side / longest)));
    return out;
}

test fitted {
    try std.testing.expectEqual([2]u32{ 64, 1 }, fitted(4096, 4, 64));
    try std.testing.expectEqual([2]u32{ 128, 72 }, fitted(3840, 2160, 128));
    try std.testing.expectEqual([2]u32{ 16, 8 }, fitted(16, 8, 64));
}

/// Why something gave `Unsupported`, said as `it isn't a 2D texture`.
pub const Unsupported = union(enum) {
    not_2d,

    /// So it's no cube.
    not_square,

    /// Its samples.
    multisampled: u32,

    dxgi: Dxgi,

    /// D3D8's too, whose numbers are the same.
    d3d9: os.sys.Win32.Graphics.Direct3D9.D3DFORMAT,

    /// An internal format.
    opengl: u32,

    /// A `VkFormat`.
    vulkan: u32,

    /// The game didn't say it would be.
    not_copyable,

    /// Nothing's been put in it yet.
    empty,

    /// Only parts of it are in memory.
    sparse,

    /// Set up for a queue this isn't on.
    other_queue,

    /// The pass only tests against it, so what it's in can't be told there.
    only_tested,

    pub fn format(u: Unsupported, w: *std.Io.Writer) std.Io.Writer.Error!void {
        switch (u) {
            .not_2d => try w.writeAll("it isn't a 2D texture"),
            .not_square => try w.writeAll("a cube's sides are square and it isn't"),
            .multisampled => |n| try w.print("it's multisampled, with {d} samples", .{n}),
            inline .dxgi, .d3d9 => |f| if (std.enums.tagName(@TypeOf(f), f)) |name| try w.print("its format, {s}, can't be read", .{name}) else try w.print("its format, {d}, can't be read", .{@backingInt(f)}),
            .opengl => |f| try w.print("its format, OpenGL's 0x{X}, can't be read", .{f}),
            .vulkan => |f| if (std.enums.tagName(Vk.VkFormat, @fromBackingInt(@bitCast(f)))) |name| try w.print("its format, {s}, can't be read", .{name}) else try w.print("its format, {d}, can't be read", .{f}),
            .not_copyable => try w.writeAll("the game made it so it can't be copied"),
            .empty => try w.writeAll("the game hasn't put anything in it yet"),
            .sparse => try w.writeAll("the game only has parts of it in memory"),
            .other_queue => try w.writeAll("another of the game's queues has it"),
            .only_tested => try w.writeAll("this pass only tests against it, so look at one before it"),
        }
    }
};

pub fn unsupported(why: *Unsupported, given: Unsupported) error{Unsupported} {
    why.* = given;
    return error.Unsupported;
}

/// A texture read back in its own format, or a depth as R32 or R16.
pub const Read = struct {
    width: u32,
    height: u32,
    levels: u32,
    format: Format,

    /// The biggest level first, each from its top left with no gaps. All of a cube's side before the next side's.
    pixels: []u8,

    /// Six sides, each with its levels.
    is_cube: bool = false,

    /// Its last row is first.
    is_up: bool = false,

    /// Has its last row first, or says it is if it's compressed. Only for one level.
    pub fn turnOver(r: *Read) void {
        if (r.format.block().?.height != 1) {
            r.is_up = !r.is_up;
            return;
        }
        const rows: Rows = .of(r.format, r.width, r.height, 0);
        for (0..rows.count / 2) |y| {
            const other = r.pixels[(rows.count - 1 - y) * rows.row ..][0..rows.row];
            for (r.pixels[y * rows.row ..][0..rows.row], other) |*x, *o| std.mem.swap(u8, x, o);
        }
    }
};

/// The rows of blocks of a level, and how many bytes each is.
pub const Rows = struct {
    row: usize,
    count: usize,

    pub fn of(format: Format, width: u32, height: u32, level: u32) Rows {
        const block = format.block().?;
        const w: usize = @max(width >> @intCast(level), 1);
        const h: usize = @max(height >> @intCast(level), 1);
        return .{ .row = (w + block.width - 1) / block.width * block.bytes, .count = (h + block.height - 1) / block.height };
    }

    pub fn bytes(r: Rows) usize {
        return r.row * r.count;
    }
};

test {
    _ = bytecode;
    if (has_d3d8) _ = d3d8;
    _ = d3d9;
    _ = d3d11;
    _ = d3d12;
    _ = @import("d3d12/views_tests.zig");
    _ = drawing;
    _ = @import("inputs.zig");
    _ = d3d11.drawing.Screen;
    _ = d3d11.drawing.Picture;
    _ = Image;
    _ = Shared;
    _ = Cube;
    _ = @import("views_tests.zig");
    _ = @import("d3d9/views_tests.zig");
    _ = @import("vulkan/views_tests.zig");
    _ = @import("opengl/views_tests.zig");
    _ = opengl;
    _ = vulkan;
    _ = @import("tests.zig");
}
