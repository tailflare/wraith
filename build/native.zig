//! The C and C++ libraries we build from source: Zydis, Lua, QuickJS, libvorbis, libopus, vgmstream and Dear ImGui.

const std = @import("std");
const Translator = @import("translate_c").Translator;
const common = @import("common.zig");
const T = common.T;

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

/// vgmstream, for games' own sound formats, libvorbis, which it uses too, and libopus. Without what else it can use: FFmpeg, mpg123, CELT and Speex.
pub fn audio(t: T) *std.Build.Module {
    const b = t.b;
    const vgmstream = b.dependency("vgmstream", .{}).path("src");
    const vorbis = b.dependency("libvorbis", .{});
    const ogg = b.dependency("libogg", .{});
    const opus = b.dependency("libopus", .{});
    const header = b.addWriteFiles().add("audio_api.h",
        \\#define OV_EXCLUDE_STATIC_CALLBACKS
        \\#include <vorbis/vorbisfile.h>
        \\#include <opus_multistream.h>
        \\#include <libvgmstream.h>
        \\
    );
    const tc = translate(t, header);
    const lib = b.addLibrary(.{ .name = "audio", .linkage = .static, .root_module = t.cModule() });
    // Even in a debug build, where decoding ahead is too slow otherwise
    if (t.optimize == .debug) lib.root_module.optimize = .safe;
    for ([_]std.Build.LazyPath{ vgmstream, vorbis.path("include"), ogg.path("include") }) |dir| {
        tc.addIncludePath(dir);
        lib.root_module.addIncludePath(dir);
    }
    tc.addIncludePath(opus.path("include"));
    lib.root_module.addIncludePath(vorbis.path("lib"));
    // They lean on wrapping integer maths, and assert what a damaged file can say
    const flags = &[_][]const u8{ "-w", "-DNDEBUG", "-fno-sanitize=undefined" };
    lib.root_module.addCSourceFiles(.{ .root = ogg.path("src"), .files = &.{ "bitwise.c", "framing.c" }, .flags = flags });
    lib.root_module.addCSourceFiles(.{
        .root = vorbis.path("lib"),
        .files = &.{ "analysis.c", "bitrate.c", "block.c", "codebook.c", "envelope.c", "floor0.c", "floor1.c", "info.c", "lookup.c", "lpc.c", "lsp.c", "mapping0.c", "mdct.c", "psy.c", "registry.c", "res0.c", "sharedbook.c", "smallft.c", "synthesis.c", "vorbisfile.c", "window.c" },
        .flags = flags,
    });
    // On its own, as it has headers of the same names as libvorbis'
    const opus_lib = b.addLibrary(.{ .name = "opus", .linkage = .static, .root_module = t.cModule() });
    opus_lib.root_module.optimize = lib.root_module.optimize;
    for ([_][]const u8{ "include", "celt", "silk", "silk/float" }) |dir| opus_lib.root_module.addIncludePath(opus.path(dir));
    opus_lib.root_module.addCSourceFiles(.{ .root = opus.path("."), .files = opusFiles(b), .flags = flags ++ [_][]const u8{ "-DOPUS_BUILD", "-DUSE_ALLOCA" } });
    tc.mod.linkLibrary(opus_lib);
    const defines = flags ++ [_][]const u8{ "-DVGM_USE_VORBIS", "-DVGM_USE_ATRAC9" };
    lib.root_module.addCSourceFiles(.{ .root = vgmstream, .files = vgmstreamFiles(b), .flags = defines });
    lib.root_module.addCSourceFile(.{ .file = b.path("lib/audio/left_out.c"), .flags = defines });
    tc.mod.linkLibrary(lib);
    return tc.mod;
}

/// libopus' with floats, in plain C. Look at its `_sources.mk` files when it's updated.
fn opusFiles(b: *std.Build) []const []const u8 {
    var files: std.ArrayList([]const u8) = .empty;
    for ([_][]const u8{ "src", "celt", "silk", "silk/float" }) |dir| {
        for (common.filesUnder(b, b.dependency("libopus", .{}).package.root, dir, ".c")) |file| {
            // Those further in are for some processors, for fixed point, or tests
            if (std.mem.indexOfAny(u8, file, "/\\") != null or std.mem.endsWith(u8, file, "_demo.c") or std.mem.endsWith(u8, file, "_compare.c") or std.mem.eql(u8, file, "mini_kfft.c")) continue;
            files.append(b.allocator, b.pathJoin(&.{ dir, file })) catch @panic("out of memory");
        }
    }
    return files.items;
}

/// All of vgmstream's but the decoders whose licenses don't allow it. Look for new ones when it's updated.
fn vgmstreamFiles(b: *std.Build) []const []const u8 {
    var files: std.ArrayList([]const u8) = .empty;
    next: for (common.filesUnder(b, b.dependency("vgmstream", .{}).package.root, "src", ".c")) |file| {
        const name = std.fs.path.basename(file);
        for ([_][]const u8{ "relic_", "compresswave_", "mio_", "g719_", "g7221_" }) |start| if (std.mem.startsWith(u8, name, start)) continue :next;
        files.append(b.allocator, file) catch @panic("out of memory");
    }
    return files.items;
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
