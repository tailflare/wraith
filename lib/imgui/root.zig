//! Dear ImGui through dear_bindings' C API, built with `imgui_config.h`: `ImGui::Button` is `c.ImGui_Button`, or `c.ImGui_ButtonEx` with every argument. Whoever owns the context handles the platform and rendering.

const std = @import("std");

pub const c = @import("imgui_c");

pub const Vec2f = c.ImVec2;
pub const Vec4f = c.ImVec4;

/// An `ImVector`'s items. Empty ones may have no buffer.
pub fn items(v: anytype) []std.meta.Child(@TypeOf(v.Data)) {
    const data = v.Data orelse return &.{};
    return data[0..@intCast(v.Size)];
}

/// Called on a failed `IM_ASSERT`. ImGui continues after.
pub const AssertHandler = *const fn (expr: [*:0]const u8, file: [*:0]const u8, line: c_int) void;

var assert_handler: ?AssertHandler = null;

/// Null drops them. Set before frames.
pub fn setAssertHandler(handler: ?AssertHandler) void {
    assert_handler = handler;
}

export fn wraith_imgui_assert_failed(expr: [*:0]const u8, file: [*:0]const u8, line: c_int) callconv(.c) void {
    if (assert_handler) |h| h(expr, file, line);
}

var heap: ?std.mem.Allocator = null;

/// ImGui's default allocator, from before the first `setAllocator`.
var malloc: struct { alloc: c.ImGuiMemAllocFunc = null, free: c.ImGuiMemFreeFunc = null, user: ?*anyopaque = null } = .{};

/// Makes ImGui allocate from `a`, or its default with null. Call before any context is made.
pub fn setAllocator(a: ?std.mem.Allocator) void {
    if (heap == null) c.ImGui_GetAllocatorFunctions(&malloc.alloc, &malloc.free, &malloc.user);
    heap = a;
    if (a == null) c.ImGui_SetAllocatorFunctions(malloc.alloc, malloc.free, malloc.user) else c.ImGui_SetAllocatorFunctions(alloc, free, null);
}

/// Before each piece, as ImGui frees without its size.
const header = 16;

fn alloc(size: usize, _: ?*anyopaque) callconv(.c) ?*anyopaque {
    const whole = heap.?.alignedAlloc(u8, .@"16", size + header) catch return null;
    std.mem.writeInt(usize, whole[0..@sizeOf(usize)], size, .little);
    return whole.ptr + header;
}

fn free(p: ?*anyopaque, _: ?*anyopaque) callconv(.c) void {
    const at: [*]align(16) u8 = @ptrCast(@alignCast(@as([*]u8, @ptrCast(p orelse return)) - header));
    heap.?.free(at[0 .. std.mem.readInt(usize, at[0..@sizeOf(usize)], .little) + header]);
}

const tests = struct {
    const testing = std.testing;

    test "ImGui's memory comes from the allocator it's given" {
        var counting: std.heap.DebugAllocator(.{ .enable_memory_limit = true }) = .init;
        setAllocator(counting.allocator());
        defer setAllocator(null);
        const ctx = c.ImGui_CreateContext(null);
        try testing.expect(counting.total_requested_bytes > 0);
        c.ImGui_DestroyContext(ctx);
        try testing.expectEqual(0, counting.total_requested_bytes);
        try testing.expect(counting.deinit() == .ok);
    }

    test "an empty ImVector has no items, though it has no buffer" {
        const empty: c.ImVector_ImTextureDataPtr = .{};
        try testing.expectEqual(0, items(empty).len);
    }

    test "a frame with no backend: a window, a button, and what to draw" {
        const ctx = c.ImGui_CreateContext(null);
        defer c.ImGui_DestroyContext(ctx);
        const io = c.ImGui_GetIO();
        io.*.DisplaySize = .{ .x = 800, .y = 600 };
        io.*.DeltaTime = 1.0 / 60.0;
        io.*.IniFilename = null;
        // As a renderer does, which makes the font atlas's textures as it asks
        io.*.BackendFlags |= c.ImGuiBackendFlags_RendererHasTextures;
        // A new window's hidden its first frame, while it's measured
        for (0..2) |_| {
            c.ImGui_NewFrame();
            _ = c.ImGui_Begin("Test", null, 0);
            try testing.expect(!c.ImGui_Button("Go"));
            c.ImGui_End();
            c.ImGui_Render();
        }
        const data = c.ImGui_GetDrawData();
        try testing.expect(data.*.CmdLists.Size > 0 and data.*.TotalVtxCount > 0);
        // As configured: gpu.draw's indices are 32-bit
        try testing.expectEqual(4, @sizeOf(c.ImDrawIdx));
    }

    test "each thread has its own current context" {
        const ctx = c.ImGui_CreateContext(null);
        defer c.ImGui_DestroyContext(ctx);
        const Other = struct {
            seen: ?*c.ImGuiContext = undefined,
            current: ?*c.ImGuiContext = undefined,
            fn run(o: *@This()) void {
                o.seen = c.ImGui_GetCurrentContext();
                const mine = c.ImGui_CreateContext(null);
                o.current = c.ImGui_GetCurrentContext();
                c.ImGui_DestroyContext(mine);
                if (o.current != mine) o.current = null;
            }
        };
        var other: Other = .{};
        const t = try std.Thread.spawn(.{}, Other.run, .{&other});
        t.join();
        try testing.expectEqual(null, other.seen);
        try testing.expect(other.current != null);
        try testing.expectEqual(ctx, c.ImGui_GetCurrentContext().?);
    }

    test "a failed assert goes to the handler, and ImGui carries on" {
        const Heard = struct {
            var count: u32 = 0;
            fn on(_: [*:0]const u8, _: [*:0]const u8, _: c_int) void {
                count += 1;
            }
        };
        setAssertHandler(Heard.on);
        defer setAssertHandler(null);
        const ctx = c.ImGui_CreateContext(null);
        defer c.ImGui_DestroyContext(ctx);
        const io = c.ImGui_GetIO();
        io.*.IniFilename = null;
        // A frame with no display size is one of its asserts
        io.*.DisplaySize = .{ .x = -1, .y = -1 };
        io.*.BackendFlags |= c.ImGuiBackendFlags_RendererHasTextures;
        c.ImGui_NewFrame();
        c.ImGui_EndFrame();
        try testing.expect(Heard.count > 0);
    }
};

test {
    _ = tests;
}
