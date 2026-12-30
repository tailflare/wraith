//! The C and C++ libraries we build from source: Zydis, Lua, QuickJS, stb_vorbis and Dear ImGui.

const std = @import("std");
const Translator = @import("translate_c").Translator;
const T = @import("common.zig").T;

/// A C header as Zig, its structs' fields zero unless given.
fn translate(t: T, header: std.Build.LazyPath) Translator {
    return .init(t.b, t.b.dependency("translate_c", .{}), .{ .c_source_file = header, .target = t.target, .optimize = t.optimize, .default_init = true });
}

/// Zydis and Zycore from source, every feature on like CMake's defaults.
pub fn zydis(t: T) *std.Build.Module {
    const b = t.b;
    const zydis_dep = b.dependency("zydis", .{});
    const zycore_dep = b.dependency("zycore", .{});
    // translate-c overflows on Zydis' static asserts, but the C build still checks them
    const header = b.addWriteFiles().add("zydis_api.h",
        \\#include <Zycore/Defines.h>
        \\#undef ZYAN_STATIC_ASSERT
        \\#define ZYAN_STATIC_ASSERT(x) _Static_assert(1, "")
        \\#include <Zydis/Zydis.h>
        \\
    );
    const tc = translate(t, header);
    tc.addIncludePath(zydis_dep.path("include"));
    tc.addIncludePath(zycore_dep.path("include"));
    tc.defineCMacro("ZYDIS_STATIC_BUILD", null);
    tc.defineCMacro("ZYCORE_STATIC_BUILD", null);

    const defines: []const []const u8 = &.{ "-DZYDIS_STATIC_BUILD", "-DZYCORE_STATIC_BUILD" };
    const lib = b.addLibrary(.{ .name = "zydis", .linkage = .static, .root_module = t.cModule() });
    for ([_]std.Build.LazyPath{ zydis_dep.path("include"), zydis_dep.path("src"), zycore_dep.path("include") }) |dir| lib.root_module.addIncludePath(dir);
    lib.root_module.addCSourceFiles(.{
        .root = zycore_dep.path("src"),
        .files = &.{ "API/Memory.c", "API/Process.c", "API/Synchronization.c", "API/Terminal.c", "API/Thread.c", "Allocator.c", "ArgParse.c", "Bitset.c", "Format.c", "List.c", "String.c", "Vector.c", "Zycore.c" },
        .flags = defines,
    });
    lib.root_module.addCSourceFiles(.{
        .root = zydis_dep.path("src"),
        .files = &.{ "MetaInfo.c", "Mnemonic.c", "Register.c", "SharedData.c", "String.c", "Utils.c", "Zydis.c", "Decoder.c", "DecoderData.c", "Encoder.c", "EncoderData.c", "Disassembler.c", "Formatter.c", "FormatterBuffer.c", "FormatterATT.c", "FormatterBase.c", "FormatterIntel.c", "Segment.c" },
        .flags = defines,
    });

    tc.mod.linkLibrary(lib);
    return tc.mod;
}

/// Lua 5.5's core and libraries, without lua.c, luac.c, onelua.c or linit.c, so the runtime opens only what it wants.
pub fn lua(t: T) *std.Build.Module {
    const b = t.b;
    const src = b.dependency("lua", .{});
    const header = b.addWriteFiles().add("lua_api.h",
        \\#include "lua.h"
        \\#include "lauxlib.h"
        \\#include "lualib.h"
        \\
    );
    const tc = translate(t, header);
    tc.addIncludePath(src.path("."));
    const lib = b.addLibrary(.{ .name = "lua", .linkage = .static, .root_module = t.cModule() });
    lib.root_module.addIncludePath(src.path("."));
    lib.root_module.addCSourceFiles(.{
        .root = src.path("."),
        .files = &.{
            "lapi.c",     "lcode.c",   "lctype.c",  "ldebug.c",   "ldo.c",      "ldump.c",    "lfunc.c",    "lgc.c",
            "llex.c",     "lmem.c",    "lobject.c", "lopcodes.c", "lparser.c",  "lstate.c",   "lstring.c",  "ltable.c",
            "ltm.c",      "lundump.c", "lvm.c",     "lzio.c",     "lauxlib.c",  "lbaselib.c", "lcorolib.c", "ldblib.c",
            "lmathlib.c", "loslib.c",  "lstrlib.c", "ltablib.c",  "lutf8lib.c",
        },
        // It leans on wrapping integer maths in places
        .flags = &.{ "-std=gnu99", "-fno-sanitize=undefined", "-D_CRT_SECURE_NO_WARNINGS" },
    });
    tc.mod.linkLibrary(lib);
    return tc.mod;
}

/// QuickJS's engine, without its own libraries for files and the OS.
pub fn quickjs(t: T) *std.Build.Module {
    const b = t.b;
    const src = b.dependency("quickjs", .{});
    const tc = translate(t, src.path("quickjs.h"));
    tc.addIncludePath(src.path("."));
    const lib = b.addLibrary(.{ .name = "quickjs", .linkage = .static, .root_module = t.cModule() });
    lib.root_module.addIncludePath(src.path("."));
    // It does what UBSan hates, like tagged pointers and unaligned reads
    const flags: []const []const u8 = &.{ "-DQUICKJS_NG_BUILD", "-D_GNU_SOURCE", "-fno-sanitize=undefined", "-DWIN32_LEAN_AND_MEAN", "-D_WIN32_WINNT=0x0601", "-D_CRT_SECURE_NO_WARNINGS", "-D_CRT_NONSTDC_NO_DEPRECATE" };
    lib.root_module.addCSourceFiles(.{ .root = src.path("."), .files = &.{ "libregexp.c", "libunicode.c", "dtoa.c" }, .flags = flags });
    // It includes quickjs.c
    lib.root_module.addCSourceFile(.{ .file = b.path("plugins/js/frames.c"), .flags = flags });
    tc.mod.linkLibrary(lib);
    return tc.mod;
}

/// stb_vorbis, whose functions `lib/audio/Vorbis.zig` declares.
pub fn vorbis(t: T) *std.Build.Step.Compile {
    const lib = t.b.addLibrary(.{ .name = "stb_vorbis", .linkage = .static, .root_module = t.cModule() });
    // Even in a debug build, where decoding ahead is too slow otherwise
    if (t.optimize == .debug) lib.root_module.optimize = .safe;
    // Its asserts are on what a damaged file can say, and it leans on wrapping integer maths
    lib.root_module.addCSourceFile(.{ .file = t.b.dependency("stb", .{}).path("stb_vorbis.c"), .flags = &.{ "-DNDEBUG", "-fno-sanitize=undefined" } });
    return lib;
}

const imgui_flags: []const []const u8 = &.{ "-std=c++20", "-fno-exceptions", "-fno-rtti" };

/// Dear ImGui and dear_bindings' C API over it, built as `lib/imgui/imgui_config.h` says. No backends.
pub fn imgui(t: T) *std.Build.Module {
    const b = t.b;
    const src = b.dependency("imgui", .{});
    const bindings = b.dependency("dear_bindings", .{});
    const tc = translate(t, b.path("lib/imgui/c.h"));
    for ([_]std.Build.LazyPath{ b.path("lib/imgui"), src.path("."), bindings.path(".") }) |dir| tc.addIncludePath(dir);
    tc.defineCMacro("IMGUI_USER_CONFIG", "\"imgui_config.h\"");

    const lib = b.addLibrary(.{ .name = "imgui", .linkage = .static, .root_module = t.cModule() });
    const m = lib.root_module;
    // Even in a debug build, whose windows are too slow otherwise
    m.optimize = if (t.optimize == .debug) .safe else t.optimize;
    m.link_libcpp = t.libCpp();
    for ([_]std.Build.LazyPath{ b.path("lib/imgui"), src.path("."), bindings.path(".") }) |dir| m.addIncludePath(dir);
    m.addCMacro("IMGUI_USER_CONFIG", "\"imgui_config.h\"");
    // The demo too, which dcimgui wraps
    m.addCSourceFiles(.{ .root = src.path("."), .files = &.{ "imgui.cpp", "imgui_draw.cpp", "imgui_tables.cpp", "imgui_widgets.cpp", "imgui_demo.cpp" }, .flags = imgui_flags });
    m.addCSourceFiles(.{ .root = bindings.path("."), .files = &.{"dcimgui.cpp"}, .flags = imgui_flags });
    m.addCSourceFiles(.{ .root = b.path("lib/imgui"), .files = &.{"context.cpp"}, .flags = imgui_flags });
    // Its clipboard
    m.linkSystemLibrary("user32", .{});

    tc.mod.linkLibrary(lib);
    return tc.mod;
}
