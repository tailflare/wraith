//! The pipelines and root signatures a game's D3D12 device makes, until they're freed.

const std = @import("std");
const os = @import("lib_os");
const hook = @import("host_hook");
const gpu = @import("lib_gpu");
const root = @import("../root.zig");
const Desc = @import("Desc.zig");
const notices = @import("../Notice.zig");
const Notice = notices.Notice;
const Program = @import("../Program.zig");
const RootSignature = @import("RootSignature.zig");
const Shaders = @import("../Shaders.zig");
const W = @import("wraith").Wraith;

const com = os.com;
const D = os.sys.Win32.Graphics.Direct3D12;
const HRESULT = os.sys.Win32.Foundation.HRESULT;
const IDevice = D.ID3D12Device;
const Guid = @TypeOf(D.ID3D12PipelineState.IID);
const Counter = os.atomic.Value(u32);
const Pipelines = @This();

/// The game's pipeline holds the root signature and ours by these.
const root_key: Guid = .{ .data1 = 0x5b0de3a1, .data2 = 0x92c7, .data3 = 0x4f0e, .data4 = .{ 0xa6, 0x3d, 0x18, 0xe9, 0x70, 0xcb, 0x25, 0x4f } };
const flat_key: Guid = .{ .data1 = 0x5b0de3a2, .data2 = 0x92c7, .data3 = 0x4f0e, .data4 = .{ 0xa6, 0x3d, 0x18, 0xe9, 0x70, 0xcb, 0x25, 0x4f } };
const spot_key: Guid = .{ .data1 = 0x5b0de3a3, .data2 = 0x92c7, .data3 = 0x4f0e, .data4 = .{ 0xa6, 0x3d, 0x18, 0xe9, 0x70, 0xcb, 0x25, 0x4f } };

a: std.mem.Allocator,
shaders: Shaders,
makes: Makes = .{},

/// For `all` and `roots`.
lock: os.sync.RwLock = .{},

all: std.hash_map.Auto(usize, *Pipeline) = .empty,
roots: std.hash_map.Auto(usize, *RootSignature) = .empty,

/// How many of both there are.
watching: Counter = .init(0),

clearing: notices.Clearing = .{},

/// Frames shown.
frame: Counter = .init(1),

const Makes = hook.Group(*Pipelines, root.hooking, .{
    .CreateRootSignature = Of(IDevice, "CreateRootSignature", madeRoot),
    .CreateGraphicsPipelineState = Of(IDevice, "CreateGraphicsPipelineState", madeDescribed),
    .CreateComputePipelineState = Of(IDevice, "CreateComputePipelineState", madeDescribed),
    .CreatePipelineState = Of(D.ID3D12Device2, "CreatePipelineState", madeDescribed),
    .CreateStateObject = Of(D.ID3D12Device5, "CreateStateObject", madeStateObject),
    .LoadGraphicsPipeline = Of(D.ID3D12PipelineLibrary, "LoadGraphicsPipeline", madeLoaded),
    .LoadComputePipeline = Of(D.ID3D12PipelineLibrary, "LoadComputePipeline", madeLoaded),
    .LoadPipeline = Of(D.ID3D12PipelineLibrary1, "LoadPipeline", madeLoaded),
});

fn Of(comptime I: type, comptime name: []const u8, comptime heard: anytype) type {
    return hook.Heard("render " ++ @typeName(I) ++ name, *Pipelines, @typeInfo(@FieldType(I.VTable, name)).pointer.child, heard);
}

const no_desc = {};

const Stage = Program.Stage;

pub const Pipeline = struct {
    notice: Notice,
    of: *Pipelines,

    /// The notice's, and any that hold it.
    has: Counter = .init(1),

    arena: std.heap.ArenaAllocator,
    it: Program,
    copy: ?Copy = null,
    flat: Like = .{},
    spot: Like = .{},

    const Copy = union(enum) { graphics: D.D3D12_GRAPHICS_PIPELINE_STATE_DESC, stream: []align(@alignOf(*anyopaque)) u8 };

    pub fn drop(p: *Pipeline) void {
        if (p.has.fetchSub(1, .acq_rel) != 1) return;
        const of = p.of;
        p.it.dropCode();
        p.arena.deinit();
        of.a.destroy(p);
        _ = of.watching.fetchSub(1, .acq_rel);
    }

    /// A list has it from here.
    pub fn used(p: *Pipeline) void {
        p.it.used(p.of.frame.load(.monotonic));
    }

    /// How it draws, and what makes another like it.
    fn describe(p: *Pipeline, desc: anytype, object: *D.ID3D12Object) void {
        if (@TypeOf(desc) == *D.D3D12_COMPUTE_PIPELINE_STATE_DESC) return;
        if (!p.it.hasStage(.vertex) and !p.it.hasStage(.mesh)) return;
        var c: Describing = .{ .x = p, .object = object };
        const is_whole = p.copyDesc(desc, &c) catch return;
        p.it.state = c.state;
        if (!is_whole) p.copy = null;
    }

    /// False if it isn't all known.
    fn copyDesc(p: *Pipeline, desc: anytype, c: *Describing) !bool {
        errdefer p.copy = null;
        if (@TypeOf(desc) == *D.D3D12_GRAPHICS_PIPELINE_STATE_DESC) {
            p.copy = .{ .graphics = desc.* };
            return Desc.walk(&p.copy.?.graphics, c, Describing.piece);
        }
        const start: [*]const u8 = @ptrCast(desc.pPipelineStateSubobjectStream orelse return false);
        const bytes = try p.arena.allocator().alignedAlloc(u8, .of(*anyopaque), desc.SizeInBytes);
        @memcpy(bytes, start[0..desc.SizeInBytes]);
        p.copy = .{ .stream = bytes };
        return Desc.walkStream(@intFromPtr(bytes.ptr), bytes.len, c, Describing.piece);
    }

    /// One like it that's all magenta, for as long as the game's.
    pub fn flatOn(p: *Pipeline, device: *IDevice) ?*D.ID3D12PipelineState {
        return p.flat.on(p, device, &flat_key, .{ .pixel = p.flatCode() orelse return null });
    }

    /// One like it that only draws 0 into the first target its pixel shader writes, of `Spots.format`, and writes no depth.
    pub fn spotOn(p: *Pipeline, device: *IDevice) ?*D.ID3D12PipelineState {
        const pixel = if (p.it.hasStage(.pixel)) null else p.flatCode() orelse return null;
        return p.spot.on(p, device, &spot_key, .{ .pixel = pixel, .place = p.firstOutput() });
    }

    /// A bit for each target its pixel shader writes. Null if that isn't known, or there's none.
    pub fn outputs(p: *const Pipeline) ?u8 {
        for (p.it.stages) |s| if (s.stage == .pixel) return (s.code orelse return null).outputs;
        return null;
    }

    pub fn firstOutput(p: *const Pipeline) u3 {
        const all = p.outputs() orelse return 0;
        return if (all == 0) 0 else @intCast(@ctz(all));
    }

    fn flatCode(p: *const Pipeline) ?D.D3D12_SHADER_BYTECODE {
        const is_dxil = for (p.it.stages) |s| {
            if (s.stage == .vertex or s.stage == .mesh) break gpu.bytecode.isDxil((s.code orelse return null).bytes);
        } else return null;
        const code = if (is_dxil) gpu.shaders.dxil.psFlat else gpu.shaders.dxbc.psFlat;
        return .{ .pShaderBytecode = @constCast(code.ptr), .BytecodeLength = code.len };
    }

    /// One like it, made as it's first needed and freed with the game's.
    const Like = struct {
        lock: os.sync.Mutex = .{},
        tried: bool = false,
        it: ?*D.ID3D12PipelineState = null,

        fn on(l: *Like, p: *Pipeline, device: *IDevice, key: *const Guid, change: Change) ?*D.ID3D12PipelineState {
            l.lock.lock();
            defer l.lock.unlock();
            if (l.tried) return l.it;
            l.tried = true;
            const it = (p.with(device, change) catch null) orelse return null;
            defer _ = it.Release();
            const theirs: *D.ID3D12PipelineState = @ptrFromInt(p.notice.handle);
            if (com.ok(theirs.SetPrivateDataInterface(@constCast(key), com.unknown(it)))) l.it = it;
            return l.it;
        }
    };

    /// One like it with `change`. The caller's.
    fn with(p: *Pipeline, device: *IDevice, change: Change) error{OutOfMemory}!?*D.ID3D12PipelineState {
        _ = root.ours.enter();
        defer _ = root.ours.leave();
        var out: *anyopaque = undefined;
        switch (p.copy orelse return null) {
            .graphics => |desc| {
                var d = desc;
                change.pieces(&d);
                if (!com.ok(device.CreateGraphicsPipelineState(&d, @constCast(&D.ID3D12PipelineState.IID), &out))) return null;
            },
            .stream => |bytes| {
                const newer = com.query(D.ID3D12Device2, device) orelse return null;
                defer _ = newer.Release();
                const stream = try change.streamOf(p.of.a, bytes);
                defer p.of.a.free(stream.bytes);
                var d: D.D3D12_PIPELINE_STATE_STREAM_DESC = .{ .SizeInBytes = stream.len, .pPipelineStateSubobjectStream = stream.bytes.ptr };
                if (!com.ok(newer.CreatePipelineState(&d, @constCast(&D.ID3D12PipelineState.IID), &out))) return null;
            },
        }
        return @ptrCast(@alignCast(out));
    }

    fn gone(n: *Notice) callconv(.c) void {
        const p: *Pipeline = @alignCast(@fieldParentPtr("notice", n));
        if (!p.of.clearing.isHere()) {
            p.of.lock.lock();
            defer p.of.lock.unlock();
            // Another can be at its address by now
            if (p.of.all.get(n.handle) == p) _ = p.of.all.remove(n.handle);
        }
        p.drop();
    }
};

pub fn enter(p: *Pipelines) void {
    p.makes.enter(p);
}

/// Until `enter`, and forgets what it knows.
pub fn leave(p: *Pipelines) void {
    _ = p.makes.leave();
    p.forget();
}

/// False if a call never left.
pub fn close(p: *Pipelines) bool {
    if (!p.makes.close()) return false;
    p.forget();
    if (!notices.waitFor(&p.watching, "pipelines and root signatures")) return false;
    p.all.deinit(p.a);
    p.roots.deinit(p.a);
    p.shaders.deinit();
    return true;
}

/// Takes the notices off, which frees each one's here.
fn forget(p: *Pipelines) void {
    p.lock.lock();
    defer p.lock.unlock();
    p.clearing.begin();
    defer p.clearing.end();
    inline for (.{ &p.all, &p.roots }) |map| {
        var it = map.keyIterator();
        while (it.next()) |handle| p.clearing.clear(@as(*D.ID3D12Object, @ptrFromInt(handle.*)));
        map.clearRetainingCapacity();
    }
}

pub fn watch(p: *Pipelines, device: *IDevice) void {
    p.findIn(IDevice, device, .{ "CreateRootSignature", "CreateGraphicsPipelineState", "CreateComputePipelineState" });
    p.findIn(D.ID3D12Device2, device, .{"CreatePipelineState"});
    p.findIn(D.ID3D12Device5, device, .{"CreateStateObject"});
    p.findLibrary(device);
}

fn findIn(p: *Pipelines, comptime I: type, object: *anyopaque, comptime names: anytype) void {
    const newer = com.query(I, object) orelse return;
    defer _ = newer.Release();
    inline for (names) |name| p.makes.find(p, name, @intFromPtr(@field(newer.vtbl, name)));
}

/// Where pipelines are loaded from a library, which an empty one of ours tells.
fn findLibrary(p: *Pipelines, device: *IDevice) void {
    const newer = com.query(D.ID3D12Device1, device) orelse return;
    defer _ = newer.Release();
    var nothing: u8 = 0;
    var out: *anyopaque = undefined;
    if (!com.ok(newer.CreatePipelineLibrary(&nothing, 0, @constCast(&D.ID3D12PipelineLibrary.IID), &out))) return;
    defer com.release(out);
    p.findIn(D.ID3D12PipelineLibrary, out, .{ "LoadGraphicsPipeline", "LoadComputePipeline" });
    p.findIn(D.ID3D12PipelineLibrary1, out, .{"LoadPipeline"});
}

/// The caller's to drop.
pub fn find(p: *Pipelines, handle: usize) ?*Pipeline {
    p.lock.lockShared();
    defer p.lock.unlockShared();
    const x = p.all.get(handle) orelse return null;
    _ = x.has.fetchAdd(1, .monotonic);
    return x;
}

/// As `find`, noting one that was made before Wraith came.
pub fn findOld(p: *Pipelines, object: anytype) ?*Pipeline {
    if (p.find(@intFromPtr(object))) |x| return x;
    p.add(@ptrCast(object), &.{.{ .stage = null, .code = null }}, no_desc) catch return null;
    return p.find(@intFromPtr(object));
}

/// The caller's to drop.
pub fn findRoot(p: *Pipelines, handle: usize) ?*RootSignature {
    p.lock.lockShared();
    defer p.lock.unlockShared();
    const x = p.roots.get(handle) orelse return null;
    _ = x.has.fetchAdd(1, .monotonic);
    return x;
}

/// The game's frame is over.
pub fn endFrame(p: *Pipelines) void {
    _ = p.frame.fetchAdd(1, .monotonic);
    if (!root.counting.load(.monotonic)) return;
    p.lock.lockShared();
    defer p.lock.unlockShared();
    Program.endFrames(&p.all);
}

/// Each stage of each, in `a`. Any thread.
pub fn list(p: *Pipelines, a: std.mem.Allocator) error{OutOfMemory}![]W.SeenShader {
    p.lock.lockShared();
    defer p.lock.unlockShared();
    return Program.listAll(&p.all, a, p.frame.load(.monotonic));
}

/// Records `object`. The stages' code is its own from here, and dropped if it fails.
fn add(p: *Pipelines, object: *D.ID3D12Object, stages: []const Stage, desc: anytype) error{OutOfMemory}!void {
    const x = p.make(object, stages) catch |err| {
        for (stages) |s| if (s.code) |c| c.drop();
        return err;
    };
    if (@TypeOf(desc) != @TypeOf(no_desc)) x.describe(desc, object);
    defer _ = x.notice.Release();
    {
        p.lock.lock();
        defer p.lock.unlock();
        const entry = try p.all.getOrPut(p.a, @intFromPtr(object));
        // The same as another is that one
        if (entry.found_existing and entry.value_ptr.*.it.isKnown()) return;
        entry.value_ptr.* = x;
    }
    // It isn't known if it can't be told when it's freed
    _ = x.notice.put(object);
}

fn make(p: *Pipelines, object: *D.ID3D12Object, stages: []const Stage) error{OutOfMemory}!*Pipeline {
    const x = try p.a.create(Pipeline);
    errdefer p.a.destroy(x);
    x.* = .{ .notice = .{ .handle = @intFromPtr(object), .gone = Pipeline.gone }, .of = p, .arena = .init(p.a), .it = .{ .handle = @intFromPtr(object) } };
    x.it.stages = try x.arena.allocator().dupe(Stage, stages);
    _ = p.watching.fetchAdd(1, .acq_rel);
    return x;
}

// What it's made from

/// Every stage a pipeline can have, with its code.
const Parts = struct {
    of: *Pipelines,
    all: [std.enums.values(W.ShaderStage).len]Stage = undefined,
    len: usize = 0,

    fn add(x: *Parts, comptime piece: Desc.Piece, it: anytype) error{OutOfMemory}!void {
        if (piece != .shader) return;
        const start = it.pShaderBytecode orelse return;
        if (it.BytecodeLength == 0 or x.len == x.all.len) return;
        x.all[x.len] = .{ .stage = piece.shader, .code = try x.of.shaders.take(@as([*]const u8, @ptrCast(start))[0..it.BytecodeLength]) };
        x.len += 1;
    }
};

/// How one of ours differs from the game's.
const Change = struct {
    /// Null for its own.
    pixel: ?D.D3D12_SHADER_BYTECODE = null,

    /// The only target it draws into, as `spotOn` says. Null for all of them.
    place: ?u3 = null,

    fn pieces(c: Change, d: *D.D3D12_GRAPHICS_PIPELINE_STATE_DESC) void {
        if (c.pixel) |x| d.PS = x;
        const place = c.place orelse return;
        d.BlendState = c.blend(&d.BlendState);
        testsOnly(&d.DepthStencilState);
        const all = formats(place);
        d.RTVFormats = all.RTFormats;
        d.NumRenderTargets = all.NumRenderTargets;
    }

    /// A stream with it, whose rest is only room.
    fn streamOf(c: Change, a: std.mem.Allocator, theirs: []const u8) error{OutOfMemory}!struct { bytes: []align(@alignOf(*anyopaque)) u8, len: usize } {
        const most = Desc.room(D.D3D12_SHADER_BYTECODE) + Desc.room(D.D3D12_BLEND_DESC) + Desc.room(D.D3D12_DEPTH_STENCIL_DESC) + Desc.room(D.D3D12_RT_FORMAT_ARRAY);
        const bytes = try a.alignedAlloc(u8, .of(*anyopaque), theirs.len + most);
        @memcpy(bytes[0..theirs.len], theirs);
        var x: Changing = .{ .change = c };
        _ = Desc.walkStream(@intFromPtr(bytes.ptr), theirs.len, &x, Changing.piece) catch |err| switch (err) {};
        // What it left out is as D3D12 has it
        var len = theirs.len;
        if (c.pixel) |pixel| if (!x.has_pixel) Desc.add(bytes, &len, .D3D12_PIPELINE_STATE_SUBOBJECT_TYPE_PS, pixel);
        if (c.place) |place| {
            if (!x.has_blend) Desc.add(bytes, &len, .D3D12_PIPELINE_STATE_SUBOBJECT_TYPE_BLEND, c.blend(&.{}));
            if (!x.has_depth) Desc.add(bytes, &len, .D3D12_PIPELINE_STATE_SUBOBJECT_TYPE_DEPTH_STENCIL, D.D3D12_DEPTH_STENCIL_DESC{ .DepthEnable = os.sys.of(true), .DepthFunc = .D3D12_COMPARISON_FUNC_LESS, .FrontFace = face, .BackFace = face });
            if (!x.has_formats) Desc.add(bytes, &len, .D3D12_PIPELINE_STATE_SUBOBJECT_TYPE_RENDER_TARGET_FORMATS, formats(place));
        }
        return .{ .bytes = bytes, .len = len };
    }

    const face: D.D3D12_DEPTH_STENCILOP_DESC = .{ .StencilFailOp = .D3D12_STENCIL_OP_KEEP, .StencilDepthFailOp = .D3D12_STENCIL_OP_KEEP, .StencilPassOp = .D3D12_STENCIL_OP_KEEP, .StencilFunc = .D3D12_COMPARISON_FUNC_ALWAYS };

    fn formats(place: u3) D.D3D12_RT_FORMAT_ARRAY {
        var all: D.D3D12_RT_FORMAT_ARRAY = .{ .NumRenderTargets = @as(u32, place) + 1 };
        all.RTFormats[place] = gpu.d3d12.Spots.format;
        return all;
    }

    /// Whatever's written is 0, where the shader's alpha says as in `theirs`.
    fn blend(c: Change, theirs: *const D.D3D12_BLEND_DESC) D.D3D12_BLEND_DESC {
        var desc: D.D3D12_BLEND_DESC = .{ .AlphaToCoverageEnable = if (c.pixel == null) theirs.AlphaToCoverageEnable else os.sys.of(false) };
        desc.RenderTarget = @splat(.{
            .BlendEnable = os.sys.of(true),
            .SrcBlend = .D3D12_BLEND_ZERO,
            .DestBlend = .D3D12_BLEND_ZERO,
            .BlendOp = .D3D12_BLEND_OP_ADD,
            .SrcBlendAlpha = .D3D12_BLEND_ZERO,
            .DestBlendAlpha = .D3D12_BLEND_ZERO,
            .BlendOpAlpha = .D3D12_BLEND_OP_ADD,
            .LogicOp = .D3D12_LOGIC_OP_NOOP,
            .RenderTargetWriteMask = 0xF,
        });
        return desc;
    }

    /// Has a depth and stencil only tested against.
    fn testsOnly(it: anytype) void {
        it.DepthWriteMask = .D3D12_DEPTH_WRITE_MASK_ZERO;
        if (@hasField(@TypeOf(it.*), "StencilWriteMask")) it.StencilWriteMask = 0 else {
            it.FrontFace.StencilWriteMask = 0;
            it.BackFace.StencilWriteMask = 0;
        }
    }
};

const Changing = struct {
    change: Change,
    has_pixel: bool = false,
    has_blend: bool = false,
    has_depth: bool = false,
    has_formats: bool = false,

    fn piece(x: *Changing, comptime kind: Desc.Piece, it: anytype) error{}!void {
        const c = x.change;
        switch (kind) {
            .shader => |stage| if (stage == .pixel) {
                x.has_pixel = true;
                if (c.pixel) |code| it.* = code;
            },
            .blend => {
                x.has_blend = true;
                if (c.place != null) it.* = c.blend(it);
            },
            .depth => {
                x.has_depth = true;
                if (c.place != null) Change.testsOnly(it);
            },
            .formats => {
                x.has_formats = true;
                if (c.place) |place| it.* = Change.formats(place);
            },
            else => {},
        }
    }
};

const Describing = struct {
    x: *Pipeline,
    object: *D.ID3D12Object,

    /// As D3D12 has it for a stream that doesn't say.
    state: W.DrawState = .{ .cull = .back, .depth = .from(.less), .writesDepth = true },

    fn piece(c: *Describing, comptime kind: Desc.Piece, it: anytype) error{ OutOfMemory, NotHeld }!void {
        const a = c.x.arena.allocator();
        switch (kind) {
            .shader => |stage| for (c.x.it.stages) |s| if (s.stage == stage) {
                it.pShaderBytecode = @constCast(s.code.?.bytes.ptr);
            },
            .root => if (it.*) |theirs| {
                var key = root_key;
                if (!com.ok(c.object.SetPrivateDataInterface(&key, com.unknown(theirs)))) return error.NotHeld;
            },
            .output => {
                it.pSODeclaration = try copied(a, D.D3D12_SO_DECLARATION_ENTRY, it.pSODeclaration, it.NumEntries);
                it.pBufferStrides = try copied(a, u32, it.pBufferStrides, it.NumStrides);
            },
            .layout => it.pInputElementDescs = try copied(a, D.D3D12_INPUT_ELEMENT_DESC, it.pInputElementDescs, it.NumElements),
            .instances => it.pViewInstanceLocations = try copied(a, @typeInfo(@typeInfo(@TypeOf(it.pViewInstanceLocations)).optional.child).pointer.child, it.pViewInstanceLocations, it.ViewInstanceCount),
            .serialized => if (it.pSerializedBlob) |blob| {
                it.pSerializedBlob = (try a.dupe(u8, @as([*]const u8, @ptrCast(blob))[0..it.SerializedBlobSizeInBytes])).ptr;
            },
            // It's of the game's own shaders
            .cached => it.* = .{},
            .blend => {
                // Only the first says for all of them, unless they're apart
                const targets: usize = if (os.sys.ok(it.IndependentBlendEnable)) it.RenderTarget.len else 1;
                for (it.RenderTarget[0..targets]) |t| if (os.sys.ok(t.BlendEnable)) {
                    c.state.blends = true;
                };
            },
            .raster => {
                c.state.cull = switch (it.CullMode) {
                    .D3D12_CULL_MODE_FRONT => .front,
                    .D3D12_CULL_MODE_BACK => .back,
                    else => .none,
                };
                c.state.wireframe = it.FillMode == .D3D12_FILL_MODE_WIREFRAME;
            },
            .depth => {
                const tests = os.sys.ok(it.DepthEnable);
                c.state.depth = if (tests) .from(Program.comparisonOf(@backingInt(it.DepthFunc))) else .none;
                c.state.writesDepth = tests and it.DepthWriteMask == .D3D12_DEPTH_WRITE_MASK_ALL;
                c.state.stencil = os.sys.ok(it.StencilEnable);
            },
            .formats, .plain => {},
        }
    }
};

/// With the names in them.
fn copied(a: std.mem.Allocator, comptime E: type, first: ?*E, count: u32) error{OutOfMemory}!?*E {
    const p = first orelse return null;
    if (count == 0) return null;
    const out = try a.dupe(E, @as([*]const E, @ptrCast(p))[0..count]);
    if (comptime E != u32 and @hasField(E, "SemanticName")) for (out) |*one| {
        if (one.SemanticName) |name| one.SemanticName = (try a.dupeSentinel(u8, std.mem.span(name), 0)).ptr;
    };
    return &out[0];
}

// The game's calls

fn madeRoot(p: *Pipelines, a: anytype, hr: HRESULT) void {
    if (!com.ok(hr) or root.isOurs()) return;
    const bytes = @as([*]const u8, @ptrCast(a[2]))[0..a[3]];
    const it = com.query(D.ID3D12RootSignature, a[5].*) orelse return;
    defer _ = it.Release();
    p.addRoot(it, bytes) catch {};
}

fn addRoot(p: *Pipelines, it: *D.ID3D12RootSignature, bytes: []const u8) error{OutOfMemory}!void {
    // The same as another is that one
    if (p.findRoot(@intFromPtr(it))) |x| return x.drop();
    const x = try RootSignature.create(p, @intFromPtr(it), bytes) orelse return;
    defer _ = x.notice.Release();
    {
        p.lock.lock();
        defer p.lock.unlock();
        const entry = try p.roots.getOrPut(p.a, @intFromPtr(it));
        if (entry.found_existing) return;
        entry.value_ptr.* = x;
    }
    _ = x.notice.put(it);
}

/// The pipeline at `out`, whichever of its interfaces was asked for.
fn madePipeline(p: *Pipelines, desc: anytype, out: **anyopaque) void {
    if (root.isOurs()) return;
    const it = com.query(D.ID3D12PipelineState, out.*) orelse return;
    defer _ = it.Release();
    if (p.find(@intFromPtr(it))) |x| {
        defer x.drop();
        if (x.it.isKnown()) return;
    }
    var parts: Parts = .{ .of = p };
    _ = Desc.walk(desc, &parts, Parts.add) catch |err| switch (err) {
        error.OutOfMemory => {},
    };
    p.add(@ptrCast(it), parts.all[0..parts.len], desc) catch {};
}

fn madeDescribed(p: *Pipelines, a: anytype, hr: HRESULT) void {
    if (com.ok(hr)) p.madePipeline(a[1], a[3]);
}

fn madeLoaded(p: *Pipelines, a: anytype, hr: HRESULT) void {
    if (com.ok(hr)) p.madePipeline(a[2], a[4]);
}

/// For ray tracing. All its libraries count as one shader.
fn madeStateObject(p: *Pipelines, a: anytype, hr: HRESULT) void {
    if (!com.ok(hr) or root.isOurs()) return;
    const it = com.query(D.ID3D12StateObject, a[3].*) orelse return;
    defer _ = it.Release();
    p.addStateObject(it, a[1]) catch {};
}

fn addStateObject(p: *Pipelines, it: *D.ID3D12StateObject, desc: *const D.D3D12_STATE_OBJECT_DESC) error{OutOfMemory}!void {
    const all = @as([*]const D.D3D12_STATE_SUBOBJECT, @ptrCast(desc.pSubobjects orelse return))[0..desc.NumSubobjects];
    var bytes: std.ArrayList(u8) = .empty;
    defer bytes.deinit(p.a);
    for (all) |one| if (one.Type == .D3D12_STATE_SUBOBJECT_TYPE_DXIL_LIBRARY) {
        const library: *const D.D3D12_DXIL_LIBRARY_DESC = @ptrCast(@alignCast(one.pDesc orelse continue));
        const start = library.DXILLibrary.pShaderBytecode orelse continue;
        try bytes.appendSlice(p.a, @as([*]const u8, @ptrCast(start))[0..library.DXILLibrary.BytecodeLength]);
    };
    const code = if (bytes.items.len != 0) try p.shaders.take(bytes.items) else null;
    try p.add(@ptrCast(it), &.{.{ .stage = null, .code = code }}, no_desc);
}
