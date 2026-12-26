//! Our state on a game's context, swapped for the game's while we draw. A D3D10 device allows D3D11 calls no other way.

const os = @import("lib_os");
const root = @import("../root.zig");
const dxgi = @import("../dxgi.zig");

const com = os.com;
const D = os.sys.Win32.Graphics.Direct3D11;
const Failure = root.Failure;
const State = @This();

context: *D.ID3D11DeviceContext1,
state: *D.ID3DDeviceContextState,

/// Null where the game only draws on one thread. D3D10's can on any.
lock: ?*D.ID3D11Multithread,

pub fn init(device: *D.ID3D11Device, context: *D.ID3D11DeviceContext) Failure!State {
    // Windows 7's, without what keeps its state
    const newer = com.query(D.ID3D11Device1, device) orelse return error.Failed;
    defer com.release(newer);
    const of = com.query(D.ID3D11DeviceContext1, context) orelse return error.Failed;
    errdefer com.release(of);
    var level = device.GetFeatureLevel();
    const single: u32 = @intCast(@backingInt(D.D3D11_1_CREATE_DEVICE_CONTEXT_STATE_FLAG.D3D11_1_CREATE_DEVICE_CONTEXT_STATE_SINGLETHREADED));
    const is_single = device.GetCreationFlags() & @as(u32, @bitCast(D.D3D11_CREATE_DEVICE_FLAG{ .D3D11_CREATE_DEVICE_SINGLETHREADED = true })) != 0;
    var state: *D.ID3DDeviceContextState = undefined;
    try dxgi.check(newer.CreateDeviceContextState(if (is_single) single else 0, &level, 1, D.D3D11_SDK_VERSION, @constCast(&D.ID3D11Device.IID), null, &state));
    return .{ .context = of, .state = state, .lock = com.query(D.ID3D11Multithread, context) };
}

pub fn deinit(s: *const State) void {
    if (s.lock) |l| com.release(l);
    com.release(s.state);
    com.release(s.context);
}

/// Gives the game's, for `leave`.
pub fn enter(s: *const State) *D.ID3DDeviceContextState {
    if (s.lock) |l| l.Enter();
    var theirs: *D.ID3DDeviceContextState = undefined;
    s.context.SwapDeviceContextState(s.state, &theirs);
    return theirs;
}

pub fn leave(s: *const State, theirs: *D.ID3DDeviceContextState) void {
    // Ours would hold its buffers
    s.context.ClearState();
    s.context.SwapDeviceContextState(theirs, null);
    com.release(theirs);
    if (s.lock) |l| l.Leave();
}
