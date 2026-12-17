//! hostfxr, .NET's host library, and its delegates, from hostfxr.h and coreclr_delegates.h.

const std = @import("std");
const builtin = @import("builtin");

pub const Str = [*:0]const u16;

/// How its delegates are called.
const delegate_cc: std.builtin.CallingConvention = if (builtin.cpu.arch == .x86) .{ .x86_stdcall = .{} } else .c;

pub const Handle = *opaque {};

pub const InitParameters = extern struct {
    size: usize = @sizeOf(InitParameters),
    host_path: ?Str = null,
    dotnet_root: ?Str = null,
};

pub const DelegateType = enum(c_int) {
    get_function_pointer = 6,
    load_assembly_bytes = 8,
};

pub const ErrorWriter = *const fn (message: Str) callconv(.c) void;

/// The `hostfxr_` exports, by name without it.
pub const Api = struct {
    initialize_for_runtime_config: *const fn (config: Str, params: ?*const InitParameters, handle: *?Handle) callconv(.c) i32,
    get_runtime_delegate: *const fn (handle: Handle, kind: DelegateType, delegate: *?*const anyopaque) callconv(.c) i32,
    close: *const fn (handle: Handle) callconv(.c) i32,
    set_error_writer: *const fn (writer: ?ErrorWriter) callconv(.c) ?ErrorWriter,
};

/// Passed as the delegate's type for an `[UnmanagedCallersOnly]` method.
pub const unmanaged_callers_only: *const anyopaque = @ptrFromInt(std.math.maxInt(usize));

pub const GetFunctionPointer = *const fn (type_name: Str, method: Str, delegate_type: ?*const anyopaque, load_context: ?*anyopaque, reserved: ?*anyopaque, out: *?*const anyopaque) callconv(delegate_cc) i32;
pub const LoadAssemblyBytes = *const fn (assembly: [*]const u8, len: usize, symbols: ?[*]const u8, symbols_len: usize, load_context: ?*anyopaque, reserved: ?*anyopaque) callconv(delegate_cc) i32;

/// Its status codes that mean more than that it failed, all of which have the top bit set.
pub const status = struct {
    /// The running runtime is older than the one requested.
    pub const incompatible: i32 = @bitCast(@as(u32, 0x800080a3));

    /// The requested framework isn't installed.
    pub const framework_missing: i32 = @bitCast(@as(u32, 0x80008096));

    pub fn ok(s: i32) bool {
        return s >= 0;
    }
};

pub const library_name = "hostfxr.dll";

/// The runtime's own library, loaded as one starts.
pub const coreclr_name = "coreclr.dll";
