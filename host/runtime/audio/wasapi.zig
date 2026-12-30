//! Windows' audio: the default speakers, a stream on them, and where its methods are.

const std = @import("std");
const os = @import("lib_os");
const audio = @import("lib_audio");

const sys = os.sys;
const com = os.com;
const A = sys.Win32.Media.Audio;
const Com = sys.Win32.System.Com;
const PROPVARIANT = Com.StructuredStorage.PROPVARIANT;
const Threading = sys.Win32.System.Threading;

pub const Error = error{NoAudio};

const all: Com.CLSCTX = .{ .CLSCTX_INPROC_SERVER = true, .CLSCTX_INPROC_HANDLER = true, .CLSCTX_LOCAL_SERVER = true, .CLSCTX_REMOTE_SERVER = true };

/// In the 100 nanoseconds it counts in.
const second = 10_000_000;

/// Sets up COM on our own thread.
pub fn begin() bool {
    return com.ok(Com.CoInitializeEx(null, 0));
}

pub fn end() void {
    Com.CoUninitialize();
}

fn check(hr: sys.Win32.Foundation.HRESULT) Error!void {
    if (!com.ok(hr)) return error.NoAudio;
}

fn speakers() Error!*A.IMMDevice {
    var class = A.CLSID_MMDeviceEnumerator;
    var out: *anyopaque = undefined;
    try check(Com.CoCreateInstance(&class, null, all, @constCast(&A.IMMDeviceEnumerator.IID), &out));
    const devices: *A.IMMDeviceEnumerator = @ptrCast(@alignCast(out));
    defer com.release(devices);
    var device: *A.IMMDevice = undefined;
    try check(devices.GetDefaultAudioEndpoint(.eRender, .eConsole, &device));
    return device;
}

fn activate(comptime T: type, device: *A.IMMDevice) Error!*T {
    var out: *anyopaque = undefined;
    try check(device.Activate(@constCast(&T.IID), all, null, &out));
    return @ptrCast(@alignCast(out));
}

fn renderOf(client: *A.IAudioClient) Error!*A.IAudioRenderClient {
    var out: *anyopaque = undefined;
    try check(client.GetService(@constCast(&A.IAudioRenderClient.IID), &out));
    return @ptrCast(@alignCast(out));
}

/// Floats, which Windows converts to what the speakers take.
fn formatOf(channels: u16, rate: u32, mask: u32) A.WAVEFORMATEXTENSIBLE {
    const frame = channels * @sizeOf(f32);
    return .{
        .Format = .{ .wFormatTag = 0xFFFE, .nChannels = channels, .nSamplesPerSec = rate, .nAvgBytesPerSec = rate *% frame, .nBlockAlign = frame, .wBitsPerSample = 32, .cbSize = @sizeOf(A.WAVEFORMATEXTENSIBLE) - @sizeOf(A.WAVEFORMATEX) },
        .Samples = .{ .wValidBitsPerSample = 32 },
        .dwChannelMask = maskOf(channels, mask),
        // KSDATAFORMAT_SUBTYPE_IEEE_FLOAT
        .SubFormat = .{ .data1 = 3, .data2 = 0, .data3 = 0x10, .data4 = .{ 0x80, 0, 0, 0xAA, 0, 0x38, 0x9B, 0x71 } },
    };
}

/// `mask`, or the usual speakers for as many channels if it's 0.
fn maskOf(channels: u16, mask: u32) u32 {
    return if (mask != 0) mask else switch (channels) {
        1 => 0x4,
        2 => 0x3,
        4 => 0x33,
        6 => 0x3F,
        8 => 0x63F,
        else => 0,
    };
}

const converting = A.AUDCLNT_STREAMFLAGS_AUTOCONVERTPCM | A.AUDCLNT_STREAMFLAGS_SRC_DEFAULT_QUALITY;

/// A sound on its way to the speakers. Windows mixes it with the rest.
pub const Stream = struct {
    client: *A.IAudioClient,
    render: *A.IAudioRenderClient,

    /// What's written has as many.
    channels: u16,

    /// Set if the sound has to be fitted to two speakers first.
    stereo: ?audio.Stereo,

    /// How many frames it holds, a fifth of a second.
    room: u32,

    is_started: bool = false,

    pub fn open(info: audio.Info) Error!Stream {
        const device = try speakers();
        defer com.release(device);
        const client = try activate(A.IAudioClient, device);
        errdefer com.release(client);
        const stereo = if (try channelsOf(client) == 2) audio.Stereo.of(info.channels, maskOf(info.channels, info.speakers)) else null;
        const channels: u16 = if (stereo != null) 2 else info.channels;
        var format = formatOf(channels, info.rate, if (stereo != null) 0 else info.speakers);
        try check(client.Initialize(.AUDCLNT_SHAREMODE_SHARED, converting, second / 5, 0, @ptrCast(&format), null));
        var room: u32 = 0;
        try check(client.GetBufferSize(&room));
        return .{ .client = client, .render = try renderOf(client), .channels = channels, .stereo = stereo, .room = room };
    }

    /// The speakers'.
    fn channelsOf(client: *A.IAudioClient) Error!u16 {
        var format: *A.WAVEFORMATEX = undefined;
        try check(client.GetMixFormat(&format));
        defer Com.CoTaskMemFree(format);
        return format.nChannels;
    }

    pub fn close(s: *Stream) void {
        _ = s.client.Stop();
        com.release(s.render);
        com.release(s.client);
    }

    pub fn start(s: *Stream) Error!void {
        if (s.is_started) return;
        try check(s.client.Start());
        s.is_started = true;
    }

    /// What's written stays for `start`.
    pub fn pause(s: *Stream) Error!void {
        if (!s.is_started) return;
        try check(s.client.Stop());
        s.is_started = false;
    }

    /// Pauses it, with nothing written.
    pub fn empty(s: *Stream) Error!void {
        try s.pause();
        try check(s.client.Reset());
    }

    /// How many written frames haven't been heard.
    pub fn waiting(s: *Stream) Error!u32 {
        var n: u32 = 0;
        try check(s.client.GetCurrentPadding(&n));
        return n;
    }

    /// Where the next `n` frames go, no more than there's room for. `wrote` next.
    pub fn space(s: *Stream, n: u32) Error![]align(1) f32 {
        var to: *u8 = undefined;
        try check(s.render.GetBuffer(n, &to));
        const samples: [*]align(1) f32 = @ptrCast(to);
        return samples[0 .. n * @as(usize, s.channels)];
    }

    pub fn wrote(s: *Stream, n: u32) Error!void {
        try check(s.render.ReleaseBuffer(n, 0));
    }
};

/// The WASAPI functions that all audio in the process goes through. 0 if missing.
pub const Methods = struct {
    /// `IAudioRenderClient.ReleaseBuffer`, of a stream Windows converts and of one it doesn't.
    release: [2]usize = @splat(0),

    /// `ISpatialAudioObject.GetBuffer`.
    object_buffer: usize = 0,

    /// `ISpatialAudioObjectRenderStream.EndUpdatingAudioObjects`.
    end_updating: usize = 0,

    /// Found by opening streams on the default speakers and closing them.
    pub fn find() Error!Methods {
        const device = try speakers();
        defer com.release(device);
        var m: Methods = .{};
        m.release[0] = try releaseOf(device, false);
        m.release[1] = releaseOf(device, true) catch 0;
        m.findSpatial(device) catch {};
        return m;
    }

    fn releaseOf(device: *A.IMMDevice, convert: bool) Error!usize {
        const client = try activate(A.IAudioClient, device);
        defer com.release(client);
        if (convert) {
            var format = formatOf(2, 22050, 0);
            try check(client.Initialize(.AUDCLNT_SHAREMODE_SHARED, converting, second, 0, @ptrCast(&format), null));
        } else {
            var format: *A.WAVEFORMATEX = undefined;
            try check(client.GetMixFormat(&format));
            defer Com.CoTaskMemFree(format);
            try check(client.Initialize(.AUDCLNT_SHAREMODE_SHARED, 0, second, 0, format, null));
        }
        const render = try renderOf(client);
        defer com.release(render);
        return @intFromPtr(render.vtbl.ReleaseBuffer);
    }

    /// From a stream with a front pair, and one object of it.
    fn findSpatial(m: *Methods, device: *A.IMMDevice) Error!void {
        const client = try activate(A.ISpatialAudioClient, device);
        defer com.release(client);
        var formats: *A.IAudioFormatEnumerator = undefined;
        try check(client.GetSupportedAudioObjectFormatEnumerator(&formats));
        defer com.release(formats);
        var format: *A.WAVEFORMATEX = undefined;
        try check(formats.GetFormat(0, &format));
        const event = sys.opt(Threading.CreateEventW(null, sys.of(false), sys.of(false), null)) orelse return error.NoAudio;
        defer _ = sys.Win32.Foundation.CloseHandle(event);
        var params: A.SpatialAudioObjectRenderStreamActivationParams = .{ .ObjectFormat = format, .StaticObjectTypeMask = .{ .AudioObjectType_FrontLeft = true, .AudioObjectType_FrontRight = true }, .EventHandle = event };
        var given: PROPVARIANT = .{ .Anonymous = .{ .Anonymous = .{ .vt = .VT_BLOB, .Anonymous = .{ .blob = .{ .cbSize = @sizeOf(@TypeOf(params)), .pBlobData = @ptrCast(&params) } } } } };
        var out: *anyopaque = undefined;
        try check(client.ActivateSpatialAudioStream(&given, @constCast(&A.ISpatialAudioObjectRenderStream.IID), &out));
        const stream: *A.ISpatialAudioObjectRenderStream = @ptrCast(@alignCast(out));
        defer com.release(stream);
        // Objects are only made inside an update, when it's the stream's turn
        try check(stream.Start());
        defer _ = stream.Stop();
        _ = Threading.WaitForSingleObject(event, 200);
        var available: u32 = 0;
        var frames: u32 = 0;
        try check(stream.BeginUpdatingAudioObjects(&available, &frames));
        defer _ = stream.EndUpdatingAudioObjects();
        var object: *A.ISpatialAudioObject = undefined;
        try check(stream.ActivateSpatialAudioObject(.{ .AudioObjectType_FrontLeft = true }, &object));
        defer com.release(object);
        m.object_buffer = @intFromPtr(object.vtbl.GetBuffer);
        m.end_updating = @intFromPtr(stream.vtbl.EndUpdatingAudioObjects);
    }
};
