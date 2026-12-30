//! What a D3D12 pipeline's made from: a struct, or a stream of pieces.

const std = @import("std");
const os = @import("lib_os");
const W = @import("wraith").Wraith;

const D = os.sys.Win32.Graphics.Direct3D12;
const Dxgi = os.sys.Win32.Graphics.Dxgi;

pub const Piece = union(enum) { shader: W.ShaderStage, root, output, layout, instances, serialized, cached, blend, raster, depth, formats, plain };

const T = D.D3D12_PIPELINE_STATE_SUBOBJECT_TYPE;

/// What each kind in a stream is.
const kinds = .{
    .{ T.D3D12_PIPELINE_STATE_SUBOBJECT_TYPE_VS, D.D3D12_SHADER_BYTECODE, Piece{ .shader = .vertex } },
    .{ T.D3D12_PIPELINE_STATE_SUBOBJECT_TYPE_PS, D.D3D12_SHADER_BYTECODE, Piece{ .shader = .pixel } },
    .{ T.D3D12_PIPELINE_STATE_SUBOBJECT_TYPE_DS, D.D3D12_SHADER_BYTECODE, Piece{ .shader = .domain } },
    .{ T.D3D12_PIPELINE_STATE_SUBOBJECT_TYPE_HS, D.D3D12_SHADER_BYTECODE, Piece{ .shader = .hull } },
    .{ T.D3D12_PIPELINE_STATE_SUBOBJECT_TYPE_GS, D.D3D12_SHADER_BYTECODE, Piece{ .shader = .geometry } },
    .{ T.D3D12_PIPELINE_STATE_SUBOBJECT_TYPE_CS, D.D3D12_SHADER_BYTECODE, Piece{ .shader = .compute } },
    .{ T.D3D12_PIPELINE_STATE_SUBOBJECT_TYPE_AS, D.D3D12_SHADER_BYTECODE, Piece{ .shader = .amplification } },
    .{ T.D3D12_PIPELINE_STATE_SUBOBJECT_TYPE_MS, D.D3D12_SHADER_BYTECODE, Piece{ .shader = .mesh } },
    .{ T.D3D12_PIPELINE_STATE_SUBOBJECT_TYPE_ROOT_SIGNATURE, ?*D.ID3D12RootSignature, Piece.root },
    .{ T.D3D12_PIPELINE_STATE_SUBOBJECT_TYPE_STREAM_OUTPUT, D.D3D12_STREAM_OUTPUT_DESC, Piece.output },
    .{ T.D3D12_PIPELINE_STATE_SUBOBJECT_TYPE_INPUT_LAYOUT, D.D3D12_INPUT_LAYOUT_DESC, Piece.layout },
    .{ T.D3D12_PIPELINE_STATE_SUBOBJECT_TYPE_VIEW_INSTANCING, D.D3D12_VIEW_INSTANCING_DESC, Piece.instances },
    .{ T.D3D12_PIPELINE_STATE_SUBOBJECT_TYPE_SERIALIZED_ROOT_SIGNATURE, D.D3D12_SERIALIZED_ROOT_SIGNATURE_DESC, Piece.serialized },
    .{ T.D3D12_PIPELINE_STATE_SUBOBJECT_TYPE_CACHED_PSO, D.D3D12_CACHED_PIPELINE_STATE, Piece.cached },
    .{ T.D3D12_PIPELINE_STATE_SUBOBJECT_TYPE_BLEND, D.D3D12_BLEND_DESC, Piece.blend },
    .{ T.D3D12_PIPELINE_STATE_SUBOBJECT_TYPE_RASTERIZER, D.D3D12_RASTERIZER_DESC, Piece.raster },
    .{ T.D3D12_PIPELINE_STATE_SUBOBJECT_TYPE_RASTERIZER1, D.D3D12_RASTERIZER_DESC1, Piece.raster },
    .{ T.D3D12_PIPELINE_STATE_SUBOBJECT_TYPE_RASTERIZER2, D.D3D12_RASTERIZER_DESC2, Piece.raster },
    .{ T.D3D12_PIPELINE_STATE_SUBOBJECT_TYPE_DEPTH_STENCIL, D.D3D12_DEPTH_STENCIL_DESC, Piece.depth },
    .{ T.D3D12_PIPELINE_STATE_SUBOBJECT_TYPE_DEPTH_STENCIL1, D.D3D12_DEPTH_STENCIL_DESC1, Piece.depth },
    .{ T.D3D12_PIPELINE_STATE_SUBOBJECT_TYPE_DEPTH_STENCIL2, D.D3D12_DEPTH_STENCIL_DESC2, Piece.depth },
    .{ T.D3D12_PIPELINE_STATE_SUBOBJECT_TYPE_RENDER_TARGET_FORMATS, D.D3D12_RT_FORMAT_ARRAY, Piece.formats },
    .{ T.D3D12_PIPELINE_STATE_SUBOBJECT_TYPE_SAMPLE_DESC, Dxgi.Common.DXGI_SAMPLE_DESC, Piece.plain },
    .{ T.D3D12_PIPELINE_STATE_SUBOBJECT_TYPE_SAMPLE_MASK, u32, Piece.plain },
    .{ T.D3D12_PIPELINE_STATE_SUBOBJECT_TYPE_IB_STRIP_CUT_VALUE, u32, Piece.plain },
    .{ T.D3D12_PIPELINE_STATE_SUBOBJECT_TYPE_PRIMITIVE_TOPOLOGY, u32, Piece.plain },
    .{ T.D3D12_PIPELINE_STATE_SUBOBJECT_TYPE_DEPTH_STENCIL_FORMAT, u32, Piece.plain },
    .{ T.D3D12_PIPELINE_STATE_SUBOBJECT_TYPE_NODE_MASK, u32, Piece.plain },
    .{ T.D3D12_PIPELINE_STATE_SUBOBJECT_TYPE_FLAGS, u32, Piece.plain },
};

/// Gives each piece but the plain ones to `visit`, and a stream's formats. False at one newer than we know.
pub fn walk(desc: anytype, ctx: anytype, comptime visit: anytype) !bool {
    switch (@TypeOf(desc)) {
        *D.D3D12_GRAPHICS_PIPELINE_STATE_DESC => {
            try visit(ctx, .root, &desc.pRootSignature);
            try visit(ctx, .{ .shader = .vertex }, &desc.VS);
            try visit(ctx, .{ .shader = .hull }, &desc.HS);
            try visit(ctx, .{ .shader = .domain }, &desc.DS);
            try visit(ctx, .{ .shader = .geometry }, &desc.GS);
            try visit(ctx, .{ .shader = .pixel }, &desc.PS);
            try visit(ctx, .output, &desc.StreamOutput);
            try visit(ctx, .layout, &desc.InputLayout);
            try visit(ctx, .cached, &desc.CachedPSO);
            try visit(ctx, .blend, &desc.BlendState);
            try visit(ctx, .raster, &desc.RasterizerState);
            try visit(ctx, .depth, &desc.DepthStencilState);
        },
        *D.D3D12_COMPUTE_PIPELINE_STATE_DESC => try visit(ctx, .{ .shader = .compute }, &desc.CS),
        *D.D3D12_PIPELINE_STATE_STREAM_DESC => return walkStream(@intFromPtr(desc.pPipelineStateSubobjectStream orelse return true), desc.SizeInBytes, ctx, visit),
        else => comptime unreachable,
    }
    return true;
}

/// A stream's a list of a type and what it's of, each at a pointer's alignment.
pub fn walkStream(start: usize, size: usize, ctx: anytype, comptime visit: anytype) !bool {
    var at: usize = 0;
    next: while (at + @sizeOf(u32) <= size) {
        const kind: T = @fromBackingInt(@as(*const i32, @ptrFromInt(start + at)).*);
        inline for (kinds) |k| if (kind == k[0]) {
            const inner = std.mem.alignForward(usize, at + @sizeOf(u32), @alignOf(k[1]));
            if (inner + @sizeOf(k[1]) > size) return false;
            if (k[2] != .plain) try visit(ctx, k[2], @as(*k[1], @ptrFromInt(start + inner)));
            at = std.mem.alignForward(usize, inner + @sizeOf(k[1]), @alignOf(*anyopaque));
            continue :next;
        };
        return false;
    }
    return true;
}

/// The most that `add` takes for one.
pub fn room(comptime Value: type) usize {
    return @sizeOf(Value) + 3 * @alignOf(*anyopaque);
}

/// Adds a piece to a stream, moving its `end`. There has to be `room`.
pub fn add(stream: []align(@alignOf(*anyopaque)) u8, end: *usize, kind: T, value: anytype) void {
    const start = std.mem.alignForward(usize, end.*, @alignOf(*anyopaque));
    const inner = std.mem.alignForward(usize, start + @sizeOf(u32), @alignOf(@TypeOf(value)));
    @memset(stream[end.*..inner], 0);
    std.mem.writeInt(i32, stream[start..][0..4], @backingInt(kind), .little);
    @memcpy(stream[inner..][0..@sizeOf(@TypeOf(value))], std.mem.asBytes(&value));
    end.* = inner + @sizeOf(@TypeOf(value));
}

const tests = struct {
    test "a stream's pieces" {
        const Shader = extern struct { kind: T align(@alignOf(*anyopaque)), code: D.D3D12_SHADER_BYTECODE };
        const Mask = extern struct { kind: T align(@alignOf(*anyopaque)) = .D3D12_PIPELINE_STATE_SUBOBJECT_TYPE_SAMPLE_MASK, mask: u32 = 1 };
        const Blend = extern struct { kind: T align(@alignOf(*anyopaque)) = .D3D12_PIPELINE_STATE_SUBOBJECT_TYPE_BLEND, blend: D.D3D12_BLEND_DESC = .{} };
        const Stream = extern struct { mask: Mask = .{}, mesh: Shader, blend: Blend = .{}, pixel: Shader };
        var stream: Stream = .{
            .mesh = .{ .kind = .D3D12_PIPELINE_STATE_SUBOBJECT_TYPE_MS, .code = .{ .BytecodeLength = 3 } },
            .pixel = .{ .kind = .D3D12_PIPELINE_STATE_SUBOBJECT_TYPE_PS, .code = .{ .BytecodeLength = 5 } },
        };
        var desc: D.D3D12_PIPELINE_STATE_STREAM_DESC = .{ .SizeInBytes = @sizeOf(Stream), .pPipelineStateSubobjectStream = &stream };
        const Got = struct {
            mesh: usize = 0,
            pixel: usize = 0,
            blends: usize = 0,

            fn add(g: *@This(), comptime piece: Piece, x: anytype) error{}!void {
                if (piece == .blend) g.blends += 1;
                if (piece != .shader) return;
                if (piece.shader == .mesh) g.mesh = x.BytecodeLength;
                if (piece.shader == .pixel) g.pixel = x.BytecodeLength;
            }
        };
        var got: Got = .{};
        try std.testing.expect(try walk(&desc, &got, Got.add));
        try std.testing.expectEqual(Got{ .mesh = 3, .pixel = 5, .blends = 1 }, got);
    }
};

test {
    _ = tests;
}
