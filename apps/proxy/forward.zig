//! Exports everything a Windows DLL does and forwards it to the real one.

const std = @import("std");
const builtin = @import("builtin");
const sys = @import("lib_os").sys;
const Dll = @import("wraith_link").Wraith.Link.ProxyDll;
const F = sys.Win32.Foundation;
const Loader = sys.Win32.System.LibraryLoader;

pub const Export = struct {
    /// Ordinal-only exports get `proxy_ordinal_N`, which isn't exported.
    name: [:0]const u8,

    ordinal: u16,
    noname: bool,
};

pub fn fileName(comptime dll: Dll) []const u8 {
    return @tagName(dll) ++ ".dll";
}

/// From the `.def` for the target arch, which the build links too so the ordinals hold.
fn exportsOf(comptime dll: Dll) []const Export {
    const arch = if (builtin.cpu.arch == .x86) "x86" else "x64";
    return comptime parseDef(@embedFile(arch ++ "/" ++ @tagName(dll) ++ ".def"));
}

fn parseDef(comptime def: []const u8) []const Export {
    @setEvalBranchQuota(100_000);
    var list: []const Export = &.{};
    var lines = std.mem.tokenizeAny(u8, def, "\r\n");
    while (lines.next()) |line| {
        var words = std.mem.tokenizeAny(u8, line, " \t");
        const name = words.next() orelse continue;
        if (name[0] == ';' or std.mem.eql(u8, name, "EXPORTS")) continue;
        const at = words.next() orelse @compileError("no ordinal for " ++ name);
        if (at[0] != '@') @compileError("no ordinal for " ++ name);
        const ordinal = std.fmt.parseInt(u16, at[1..], 10) catch @compileError("bad ordinal for " ++ name);
        const noname = if (words.next()) |flag| std.mem.eql(u8, flag, "NONAME") else false;
        list = list ++ [_]Export{.{ .name = std.fmt.comptimePrint("{s}", .{name}), .ordinal = ordinal, .noname = noname }};
    }
    return list;
}

/// Exports `dll`'s functions. Each jumps to Windows' own once `load` has run.
pub fn Forwarder(comptime dll: Dll) type {
    const exports = exportsOf(dll);
    return struct {
        var slots: [exports.len]usize = @splat(0);

        comptime {
            for (exports, 0..) |e, i| @export(&Stub(i).entry, .{ .name = e.name });
        }

        fn Stub(comptime i: usize) type {
            return struct {

                // Args stay as the caller set them. `void`, as what it jumps to returns to the caller
                fn entry() callconv(.naked) void {
                    switch (builtin.cpu.arch) {
                        // r11 and eax are scratch on entry, not argument registers
                        .x86_64 => asm volatile (
                            \\.intel_syntax noprefix
                            \\jmp qword ptr [%[slot:V]]
                            \\.att_syntax prefix
                            :
                            : [slot] "{r11}" (&slots[i]),
                        ),
                        .x86 => asm volatile (
                            \\.intel_syntax noprefix
                            \\jmp dword ptr [%[slot:V]]
                            \\.att_syntax prefix
                            :
                            : [slot] "{eax}" (&slots[i]),
                        ),
                        else => @compileError("x86 and x64 only"),
                    }
                }
            };
        }

        /// Call from `DllMain`. Exports this Windows lacks trap if called.
        pub fn load() error{ LoadFailed, PathTooLong }!void {
            const base = try systemModule(fileName(dll));
            for (exports, &slots) |e, *slot| {
                const name: [*:0]const u8 = if (e.noname) @ptrFromInt(e.ordinal) else e.name.ptr;
                slot.* = if (Loader.GetProcAddress(base, name)) |f| @intFromPtr(f) else @intFromPtr(&unavailable);
            }
        }
    };
}

fn unavailable() callconv(.naked) noreturn {
    asm volatile ("ud2");
}

/// Windows' own `name`, by its full path, so never us.
fn systemModule(comptime name: []const u8) error{ LoadFailed, PathTooLong }!F.HMODULE {
    const wide_name = std.unicode.utf8ToUtf16LeStringLiteral("\\" ++ name);
    var path: [F.MAX_PATH:0]u16 = undefined;
    const n = sys.Win32.System.SystemInformation.GetSystemDirectoryW(&path[0], path.len);
    if (n == 0 or n + wide_name.len >= path.len) return error.PathTooLong;
    @memcpy(path[n..][0..wide_name.len], wide_name);
    path[n + wide_name.len] = 0;
    const full = path[0 .. n + wide_name.len :0];
    return sys.opt(Loader.GetModuleHandleW(full)) orelse sys.opt(Loader.LoadLibraryW(full)) orelse error.LoadFailed;
}

const tests = struct {
    /// winhttp's ordinals move between builds, but nobody imports it by ordinal.
    fn fixedOrdinals(dll: Dll) bool {
        return dll != .winhttp;
    }

    const testing = std.testing;

    test "forwarding reaches Windows" {
        const Version = Forwarder(.version);
        try Version.load();
        const index = comptime for (exportsOf(.version), 0..) |e, i| {
            if (std.mem.eql(u8, e.name, "GetFileVersionInfoSizeW")) break i;
        } else unreachable;
        const GetSize = fn (path: [*:0]const u16, handle: ?*u32) callconv(.winapi) u32;
        // Through a volatile so the optimizer can't see it's naked
        var stub: *const GetSize = @ptrCast(&Version.Stub(index).entry);
        const get_size = @as(*volatile *const GetSize, &stub).*;
        const real: *const GetSize = @ptrCast(Loader.GetProcAddress(try systemModule("version.dll"), "GetFileVersionInfoSizeW").?);

        const kernel32 = std.unicode.utf8ToUtf16LeStringLiteral("kernel32.dll");
        try testing.expect(get_size(kernel32, null) != 0);
        try testing.expectEqual(real(kernel32, null), get_size(kernel32, null));
    }

    test "each proxy's exports keep Windows' ordinals" {
        var wrong: usize = 0;
        inline for (comptime std.enums.values(Dll)) |dll| {
            const base = try systemModule(fileName(dll));
            const exports = exportsOf(dll);
            try testing.expect(exports.len > 0);
            for (exports) |e| {
                if (e.noname or !fixedOrdinals(dll)) continue;
                // Missing is fine, but anything present must keep its ordinal
                const by_name = Loader.GetProcAddress(base, e.name.ptr) orelse continue;
                if (Loader.GetProcAddress(base, @ptrFromInt(e.ordinal)) != by_name) {
                    std.debug.print("{s}: {s} isn't @{d} on this Windows\n", .{ fileName(dll), e.name, e.ordinal });
                    wrong += 1;
                }
            }
        }
        try testing.expectEqual(0, wrong);
    }
};

test {
    _ = tests;
}
