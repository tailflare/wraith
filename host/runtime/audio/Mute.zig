//! Mutes the game by hooking WASAPI, which every audio API ends in. Marks buffers as silent, and zeroes spatial sound.

const std = @import("std");
const os = @import("lib_os");
const hook = @import("host_hook");
const wasapi = @import("wasapi.zig");

const Mute = @This();

const A = os.sys.Win32.Media.Audio;
const HRESULT = os.sys.Win32.Foundation.HRESULT;

const silent: u32 = @intCast(@backingInt(A._AUDCLNT_BUFFERFLAGS.AUDCLNT_BUFFERFLAGS_SILENT));

const Release = hook.Method(onRelease);
const ObjectBuffer = hook.Method(onObjectBuffer);
const EndUpdating = hook.Method(onEndUpdating);

a: std.mem.Allocator,

/// How many things have it muted.
holds: os.atomic.Value(u32) = .init(0),

/// The thread that plays ours, which is never silenced.
ours: os.atomic.Value(u32) = .init(0),

hooked: bool = false,

/// For `handed`.
lock: os.sync.Mutex = .{},

/// Spatial buffers given out in each thread's update.
handed: std.ArrayList(Handed) = .empty,

const Handed = struct { thread: u32, buffer: []u8 };

pub fn isOn(m: *const Mute) bool {
    return m.holds.load(.acquire) > 0;
}

/// On a thread with COM.
pub fn install(m: *Mute) !void {
    const at = try wasapi.Methods.find();
    // Sound threads can't wait for a task
    const options: hook.Hook.Options = .{ .direct = true, .by = .{ .name = "Wraith" } };
    for (at.release) |address| if (address != 0) {
        _ = try Release.add(m, address, options);
    };
    if (at.object_buffer != 0) {
        _ = try EndUpdating.add(m, at.end_updating, options);
        _ = try ObjectBuffer.add(m, at.object_buffer, options);
    }
    m.hooked = true;
}

/// False if a call never left a hook, and then it stays.
pub fn deinit(m: *Mute) bool {
    m.holds.store(0, .release);
    var clear = true;
    inline for (.{ Release, ObjectBuffer, EndUpdating }) |Of| {
        if (!Of.remove()) clear = false;
    }
    if (clear) m.handed.deinit(m.a);
    return clear;
}

fn silences(m: *const Mute) bool {
    return m.isOn() and m.ours.load(.monotonic) != std.os.windows.GetCurrentThreadId();
}

fn onRelease(m: *Mute, original: @FieldType(A.IAudioRenderClient.VTable, "ReleaseBuffer"), client: *A.IAudioRenderClient, frames: u32, flags: u32) HRESULT {
    return original(client, frames, if (m.silences()) flags | silent else flags);
}

fn onObjectBuffer(m: *Mute, original: @FieldType(A.ISpatialAudioObject.VTable, "GetBuffer"), object: *A.ISpatialAudioObject, buffer: **u8, len: *u32) HRESULT {
    const hr = original(object, buffer, len);
    if (os.com.ok(hr) and m.silences()) {
        m.lock.lock();
        defer m.lock.unlock();
        m.handed.append(m.a, .{ .thread = std.os.windows.GetCurrentThreadId(), .buffer = @as([*]u8, @ptrCast(buffer.*))[0..len.*] }) catch {};
    }
    return hr;
}

fn onEndUpdating(m: *Mute, original: @FieldType(A.ISpatialAudioObjectRenderStream.VTable, "EndUpdatingAudioObjects"), stream: *A.ISpatialAudioObjectRenderStream) HRESULT {
    {
        m.lock.lock();
        defer m.lock.unlock();
        const thread = std.os.windows.GetCurrentThreadId();
        var i = m.handed.items.len;
        while (i > 0) {
            i -= 1;
            if (m.handed.items[i].thread == thread) @memset(m.handed.swapRemove(i).buffer, 0);
        }
    }
    return original(stream);
}

const tests = struct {
    const testing = std.testing;

    /// Stands in for Windows'.
    const Fake = struct {
        var flags: u32 = 0;
        var bytes: [8]u8 = @splat(7);

        fn release(_: *A.IAudioRenderClient, _: u32, with: u32) callconv(.winapi) HRESULT {
            flags = with;
            return @fromBackingInt(0);
        }

        fn getBuffer(_: *A.ISpatialAudioObject, to: **u8, len: *u32) callconv(.winapi) HRESULT {
            to.* = &bytes[0];
            len.* = bytes.len;
            return @fromBackingInt(0);
        }

        fn endUpdating(_: *A.ISpatialAudioObjectRenderStream) callconv(.winapi) HRESULT {
            return @fromBackingInt(0);
        }
    };

    test "the game's buffers are silenced while it's on, and ours aren't" {
        var m: Mute = .{ .a = testing.allocator };
        defer m.handed.deinit(testing.allocator);
        // None of them use the object they're called on
        var object: usize = 0;
        _ = onRelease(&m, &Fake.release, @ptrCast(&object), 1, 1);
        try testing.expectEqual(1, Fake.flags);
        m.holds.store(1, .release);
        _ = onRelease(&m, &Fake.release, @ptrCast(&object), 1, 1);
        try testing.expectEqual(1 | silent, Fake.flags);

        var to: *u8 = undefined;
        var len: u32 = 0;
        _ = onObjectBuffer(&m, &Fake.getBuffer, @ptrCast(&object), &to, &len);
        try testing.expectEqual(7, Fake.bytes[0]);
        _ = onEndUpdating(&m, &Fake.endUpdating, @ptrCast(&object));
        try testing.expectEqual(@as([8]u8, @splat(0)), Fake.bytes);
        try testing.expectEqual(0, m.handed.items.len);

        m.ours.store(std.os.windows.GetCurrentThreadId(), .monotonic);
        _ = onRelease(&m, &Fake.release, @ptrCast(&object), 1, 0);
        try testing.expectEqual(0, Fake.flags);
    }
};

test {
    _ = tests;
}
