//! .NET's CoreCLR: attaches to a running one or starts one, loads assemblies and gets their `[UnmanagedCallersOnly]` methods. Uses hostfxr or Unity's own API.

const std = @import("std");
const os = @import("lib_os");
const dotnet = @import("dotnet.zig");
pub const fxr = @import("fxr.zig");

const Allocator = std.mem.Allocator;

pub const Error = error{
    OutOfMemory,
    Unexpected,

    /// None's running here.
    NotRunning,

    /// One's running, started by something other than hostfxr that gives no way in.
    NoWayIn,

    /// There's no .NET in that folder.
    NoDotnet,

    /// hostfxr wouldn't, as `Why` says, like for a newer .NET than is running.
    Refused,

    /// It couldn't load or find that.
    NotFound,
};

/// What hostfxr had to say about an error.
pub const Why = struct {
    a: Allocator,
    status: i32 = 0,
    said: std.ArrayList(u8) = .empty,

    pub fn init(a: Allocator) Why {
        return .{ .a = a };
    }

    pub fn deinit(w: *Why) void {
        w.said.deinit(w.a);
    }

    /// For another go.
    pub fn clear(w: *Why) void {
        w.status = 0;
        w.said.clearRetainingCapacity();
    }

    pub fn message(w: *const Why) []const u8 {
        return std.mem.trim(u8, w.said.items, " \r\n");
    }

    /// The running or installed .NET is older than the one requested.
    pub fn isTooOld(w: *const Why) bool {
        return w.status == fxr.status.incompatible or w.status == fxr.status.framework_missing;
    }
};

get: fxr.GetFunctionPointer,
load_bytes: fxr.LoadAssemblyBytes,

const Clr = @This();

/// Uses the one that's running. `config` is the full path of a `.runtimeconfig.json`, which has the .NET needed.
pub fn join(a: Allocator, config: []const u8, why: *Why) Error!Clr {
    if (!isRunning()) return error.NotRunning;
    const lib = try loaded(a, fxr.library_name) orelse return joinUnity(a);
    return open(a, lib, config, null, true, why);
}

/// Starts the .NET in the folder `root`, the version `config` says.
pub fn start(a: Allocator, io: std.Io, config: []const u8, root: []const u8, why: *Why) Error!Clr {
    const path = try dotnet.hostfxr(a, io, root) orelse return error.NoDotnet;
    defer a.free(path);
    const lib = os.Library.open(a, path) catch return error.NoDotnet;
    return open(a, lib, config, root, false, why);
}

/// Whether one is in this process, or about to be.
pub fn isRunning() bool {
    return os.module.findBase(fxr.coreclr_name) != null;
}

fn open(a: Allocator, lib: os.Library, config: []const u8, root: ?[]const u8, joining: bool, why: *Why) Error!Clr {
    var api: fxr.Api = undefined;
    const info = @typeInfo(fxr.Api).@"struct";
    inline for (info.field_names, info.field_types) |name, T| @field(api, name) = lib.find(T, "hostfxr_" ++ name) orelse return error.NoWayIn;

    const config_w = try wide(a, config);
    defer a.free(config_w);
    const root_w = if (root) |r| try wide(a, r) else null;
    defer if (root_w) |r| a.free(r);

    hearing = why;
    const before = api.set_error_writer(hear);
    defer {
        _ = api.set_error_writer(before);
        hearing = null;
    }
    var handle: ?fxr.Handle = null;
    why.status = api.initialize_for_runtime_config(config_w, &.{ .dotnet_root = if (root_w) |r| r.ptr else null }, &handle);
    if (!fxr.status.ok(why.status)) return error.Refused;
    const h = handle orelse return error.Refused;
    // What it gives outlives it
    defer _ = api.close(h);
    // It'd start one itself, before the game does
    if (joining and why.status == 0) return error.NotRunning;
    return .{
        .get = @ptrCast(try delegate(&api, h, .get_function_pointer, why)),
        .load_bytes = @ptrCast(try delegate(&api, h, .load_assembly_bytes, why)),
    };
}

fn delegate(api: *const fxr.Api, handle: fxr.Handle, kind: fxr.DelegateType, why: *Why) Error!*const anyopaque {
    var out: ?*const anyopaque = null;
    why.status = api.get_runtime_delegate(handle, kind, &out);
    return if (fxr.status.ok(why.status)) out orelse error.Refused else error.Refused;
}

fn loaded(a: Allocator, name: []const u8) Error!?os.Library {
    return os.Library.loaded(a, name) catch |err| if (err == error.OutOfMemory) error.OutOfMemory else error.Unexpected;
}

/// What hostfxr's delegates come from, through what Unity's player gives to make one.
fn joinUnity(a: Allocator) Error!Clr {
    const lib = try loaded(a, fxr.coreclr_name) orelse return error.NotRunning;
    const Create = *const fn ([*:0]const u8, [*:0]const u8, [*:0]const u8) callconv(.c) ?*const anyopaque;
    const create = lib.find(Create, "unity_coreclr_create_delegate") orelse return error.NoWayIn;
    const assembly = "System.Private.CoreLib";
    const activator = "Internal.Runtime.InteropServices.ComponentActivator";
    return .{
        .get = @ptrCast(create(assembly, activator, "GetFunctionPointer") orelse return error.NoWayIn),
        .load_bytes = @ptrCast(create(assembly, activator, "LoadAssemblyBytes") orelse return error.NoWayIn),
    };
}

/// Loads the assembly in `bytes` next to the app's. Only one with the same name can be loaded.
pub fn load(c: Clr, bytes: []const u8) Error!void {
    if (!fxr.status.ok(c.load_bytes(bytes.ptr, bytes.len, null, 0, null, null))) return error.NotFound;
}

/// A static `[UnmanagedCallersOnly]` method on a type like `Game.Exports, Game`. `F` is its function pointer type.
pub fn function(c: Clr, comptime F: type, comptime type_name: []const u8, comptime method: []const u8) Error!F {
    const literal = std.unicode.utf8ToUtf16LeStringLiteral;
    var out: ?*const anyopaque = null;
    if (!fxr.status.ok(c.get(literal(type_name), literal(method), fxr.unmanaged_callers_only, null, null, &out))) return error.NotFound;
    return @ptrCast(out orelse return error.NotFound);
}

fn wide(a: Allocator, text: []const u8) Error![:0]u16 {
    return std.unicode.wtf8ToWtf16LeAllocZ(a, text) catch |err| if (err == error.OutOfMemory) error.OutOfMemory else error.Unexpected;
}

/// Who's asking on this thread, as hostfxr's writer is one a thread and takes nothing.
threadlocal var hearing: ?*Why = null;

fn hear(message: fxr.Str) callconv(.c) void {
    const w = hearing orelse return;
    const line = std.unicode.wtf16LeToWtf8Alloc(w.a, std.mem.span(message)) catch return;
    defer w.a.free(line);
    w.said.print(w.a, "{s}\n", .{line}) catch {};
}

test {
    _ = dotnet;
}

test "there's none to join" {
    var why: Why = .init(std.testing.allocator);
    defer why.deinit();
    try std.testing.expectError(error.NotRunning, join(std.testing.allocator, "C:\\none.json", &why));
}
