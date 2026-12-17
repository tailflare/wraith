//! FastLZ, its level 1, which is what Granite's tiles are packed with.

const std = @import("std");

pub const Error = error{ Corrupt, Unsupported };

/// Unpacks `bytes` into `into`, and returns the length.
pub fn unpack(bytes: []const u8, into: []u8) Error!usize {
    if (bytes.len == 0) return 0;
    if (bytes[0] >> 5 != 0) return error.Unsupported;
    var from: usize = 1;
    var to: usize = 0;
    var control: usize = bytes[0] & 31;
    while (true) {
        if (control < 32) {
            const n = control + 1;
            if (n > bytes.len - from or n > into.len - to) return error.Corrupt;
            @memcpy(into[to..][0..n], bytes[from..][0..n]);
            from += n;
            to += n;
        } else {
            var n = (control >> 5) + 2;
            if (n == 9) {
                if (from >= bytes.len) return error.Corrupt;
                n += bytes[from];
                from += 1;
            }
            if (from >= bytes.len) return error.Corrupt;
            const back = ((control & 31) << 8) | bytes[from];
            from += 1;
            if (back >= to or n > into.len - to) return error.Corrupt;
            // It can overlap what it's writing
            for (into[to..][0..n], to - back - 1..) |*b, i| b.* = into[i];
            to += n;
        }
        if (from >= bytes.len) return to;
        control = bytes[from];
        from += 1;
    }
}

test unpack {
    var into: [32]u8 = undefined;
    // Three literal bytes, the last one repeated, then a copy from the start
    const there = [_]u8{ 2, 'a', 'b', 'c', 2 << 5, 0, 1 << 5, 6 };
    try std.testing.expectEqualStrings("abcccccabc", into[0..try unpack(&there, &into)]);
    try std.testing.expectError(error.Corrupt, unpack(there[0..3], &into));
    try std.testing.expectError(error.Corrupt, unpack(&there, into[0..4]));
    try std.testing.expectError(error.Corrupt, unpack(&.{ 0, 'a', 1 << 5, 1 }, &into));
    try std.testing.expectError(error.Unsupported, unpack(&.{1 << 5}, &into));
}
