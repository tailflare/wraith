//! Helpers for COM objects from skry-libs: checking results, getting other interfaces and reference counting.
const sys = @import("sys.zig");
const HRESULT = sys.Win32.Foundation.HRESULT;
const IUnknown = sys.Win32.System.Com.IUnknown;

pub fn ok(hr: HRESULT) bool {
    return @backingInt(hr) >= 0;
}

/// As `0x887a0001`, for messages.
pub fn code(hr: HRESULT) u32 {
    return @bitCast(@backingInt(hr));
}

/// `object` as a `T`, with a new reference, or null if it isn't one.
pub fn query(comptime T: type, object: *anyopaque) ?*T {
    var out: *anyopaque = undefined;
    return if (ok(unknown(object).QueryInterface(@constCast(&T.IID), &out))) @ptrCast(@alignCast(out)) else null;
}

/// Whether `object` is a `T` too.
pub fn is(comptime T: type, object: *anyopaque) bool {
    release(query(T, object) orelse return false);
    return true;
}

pub fn addRef(object: *anyopaque) void {
    _ = unknown(object).AddRef();
}

pub fn release(object: *anyopaque) void {
    _ = unknown(object).Release();
}

pub fn unknown(object: *anyopaque) *IUnknown {
    return @ptrCast(@alignCast(object));
}

const tests = struct {
    const std = @import("std");

    test "one interface from another" {
        const Dxgi = sys.Win32.Graphics.Dxgi;
        const create = @import("module.zig").lazy("dxgi.dll", "CreateDXGIFactory1", Dxgi.CreateDXGIFactory1_fn) orelse return error.SkipZigTest;
        var out: *anyopaque = undefined;
        const hr = create(@constCast(&Dxgi.IDXGIFactory1.IID), &out);
        try std.testing.expect(ok(hr));
        try std.testing.expectEqual(0, code(hr));
        defer release(out);
        const factory = query(Dxgi.IDXGIFactory, out).?;
        defer release(factory);
        try std.testing.expect(!is(Dxgi.IDXGISwapChain, factory));
    }
};

test {
    _ = tests;
}
