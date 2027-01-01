//! Setup's entry point. Runs on any x64 processor, to say if it's too old.

const std = @import("std");
const Win32 = @import("win32").Win32;

const Threading = Win32.System.Threading;
const M = Win32.UI.WindowsAndMessaging;
const text = std.unicode.utf8ToUtf16LeStringLiteral;

extern fn mainCRTStartup() callconv(.c) c_int;

export fn wraithStart() callconv(.c) c_int {
    // Processors with AVX2 have the other features too
    if (@backingInt(Threading.IsProcessorFeaturePresent(.PF_AVX2_INSTRUCTIONS_AVAILABLE)) != 0) return mainCRTStartup();
    _ = M.MessageBoxW(@fromBackingInt(0), text("Wraith needs a processor with AVX2, like Intel's from 2013 or AMD's from 2015 on."), text("Wraith setup"), .{ .MB_ICONHAND = true });
    Threading.ExitProcess(1);
    unreachable;
}
