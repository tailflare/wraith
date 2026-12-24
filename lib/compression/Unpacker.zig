//! Decompresses part of a `Source`, from any offset. Going back starts it again.

const std = @import("std");
const compression = @import("root.zig");
const Source = @import("Source.zig");

const Allocator = std.mem.Allocator;
const Unpacker = @This();

pub const Error = compression.Error || Source.Error;

/// What a zip says a file is.
pub const Expected = struct { size: u64, crc: u32 };

/// A zstd block has to fit.
const input_size = 256 << 10;

a: Allocator,
source: Source,
from: u64 = 0,
end: ?u64 = null,
format: compression.Format,
expected: ?Expected = null,

/// Once it's started.
state: ?*State = null,

const State = struct {
    input: [input_size]u8,
    part: Source.Part,
    decoder: compression.Decoder,
    at: u64 = 0,
    crc: std.hash.Crc32 = .init(),
};

pub fn deinit(u: *Unpacker) void {
    const s = u.state orelse return;
    s.decoder.deinit();
    u.a.destroy(s);
    u.state = null;
}

/// How much it read, less than `into` only at the end.
pub fn read(u: *Unpacker, offset: u64, into: []u8) Error!usize {
    // What's left of it isn't at any offset
    errdefer u.deinit();
    if (u.state) |s| if (offset < s.at) u.deinit();
    const s = u.state orelse try u.start();
    while (s.at < offset) {
        const some = try u.next(s) orelse return 0;
        u.took(s, some[0..@intCast(@min(some.len, offset - s.at))]);
    }
    var done: usize = 0;
    while (done < into.len) {
        const some = try u.next(s) orelse break;
        const n = @min(some.len, into.len - done);
        @memcpy(into[done..][0..n], some[0..n]);
        u.took(s, some[0..n]);
        done += n;
    }
    return done;
}

fn start(u: *Unpacker) Error!*State {
    const s = try u.a.create(State);
    errdefer u.a.destroy(s);
    s.part = .init(u.source, u.from, u.end, &s.input);
    s.at = 0;
    s.crc = .init();
    s.decoder.init(u.a, u.format, &s.part.reader) catch |err| return if (s.part.has_failed) error.ReadFailed else err;
    u.state = s;
    return s;
}

/// Some of what's next, or null at the end.
fn next(u: *Unpacker, s: *State) Error!?[]const u8 {
    const some = s.decoder.reader().peekGreedy(1) catch |err| switch (err) {
        error.EndOfStream => {
            const e = u.expected orelse return null;
            return if (s.at == e.size and s.crc.final() == e.crc) null else error.Corrupt;
        },
        error.ReadFailed => return if (s.part.has_failed) error.ReadFailed else s.decoder.failure(),
    };
    if (u.expected) |e| if (some.len > e.size - s.at) return error.Corrupt;
    return some;
}

fn took(u: *Unpacker, s: *State, some: []const u8) void {
    if (u.expected != null) s.crc.update(some);
    s.at += some.len;
    s.decoder.reader().toss(some.len);
}
