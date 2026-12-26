//! DXIL and SPIR-V as text, by the DLLs that come with Slang.

const std = @import("std");
const os = @import("lib_os");
const com = os.com;
const Dxc = os.sys.Win32.Graphics.Direct3D.Dxc;
const Allocator = std.mem.Allocator;

pub const Error = error{ OutOfMemory, NotLoaded, Unknown, Broken };

const spirv_magic = "\x03\x02\x23\x07";

/// `folder` has the DLLs. The text is in `a`.
pub fn of(a: Allocator, folder: []const u8, bytecode: []const u8) Error![]const u8 {
    if (std.mem.startsWith(u8, bytecode, spirv_magic)) return ofSpirv(a, folder, bytecode);
    if (std.mem.startsWith(u8, bytecode, "DXBC")) return ofDxil(a, folder, bytecode);
    return error.Unknown;
}

fn load(a: Allocator, folder: []const u8, name: []const u8) Error!os.Library {
    const path = try std.fs.path.join(a, &.{ folder, name });
    defer a.free(path);
    return os.Library.open(a, path) catch |err| if (err == error.OutOfMemory) error.OutOfMemory else error.NotLoaded;
}

fn ofSpirv(a: Allocator, folder: []const u8, bytecode: []const u8) Error![]const u8 {
    const dll = try load(a, folder, "slang-glslang.dll");
    defer dll.close();
    const disassemble = dll.find(*const fn (words: [*]const u32, len: c_int, out: *?[*:0]u8) callconv(.c) bool, "glslang_disassembleSPIRVWithResult") orelse return error.NotLoaded;
    const free = dll.find(*const fn (text: [*:0]u8) callconv(.c) void, "glslang_freeDisassembly") orelse return error.NotLoaded;
    if (bytecode.len % 4 != 0) return error.Broken;
    const words = try a.alloc(u32, bytecode.len / 4);
    defer a.free(words);
    @memcpy(std.mem.sliceAsBytes(words), bytecode);
    var out: ?[*:0]u8 = null;
    if (!disassemble(words.ptr, @intCast(words.len), &out)) return error.Broken;
    const text = out orelse return error.Broken;
    defer free(text);
    return a.dupe(u8, std.mem.span(text));
}

fn ofDxil(a: Allocator, folder: []const u8, bytecode: []const u8) Error![]const u8 {
    const dll = try load(a, folder, "dxcompiler.dll");
    defer dll.close();
    const create = dll.find(Dxc.DxcCreateInstance_fn, "DxcCreateInstance") orelse return error.NotLoaded;
    var compiler: *Dxc.IDxcCompiler3 = undefined;
    if (!com.ok(create(@constCast(&Dxc.CLSID_DxcCompiler), @constCast(&Dxc.IDxcCompiler3.IID), @ptrCast(&compiler)))) return error.NotLoaded;
    defer com.release(compiler);
    var given: Dxc.DxcBuffer = .{ .Ptr = @ptrCast(@constCast(bytecode.ptr)), .Size = bytecode.len, .Encoding = 0 };
    var result: *Dxc.IDxcResult = undefined;
    if (!com.ok(compiler.Disassemble(&given, @constCast(&Dxc.IDxcResult.IID), @ptrCast(&result)))) return error.Broken;
    defer com.release(result);
    var text: ?*Dxc.IDxcBlobUtf8 = null;
    if (!com.ok(result.GetOutput(.DXC_OUT_DISASSEMBLY, @constCast(&Dxc.IDxcBlobUtf8.IID), @ptrCast(&text), null))) return error.Broken;
    const blob = text orelse return error.Broken;
    defer com.release(blob);
    const bytes = @as([*]const u8, @ptrCast(blob.GetBufferPointer() orelse return error.Broken))[0..blob.GetBufferSize()];
    return a.dupe(u8, std.mem.trimEnd(u8, bytes, "\x00"));
}
