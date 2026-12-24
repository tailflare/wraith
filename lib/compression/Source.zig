//! Bytes read from anywhere in them, wherever they are.

const std = @import("std");

const Source = @This();

pub const Error = error{ReadFailed};

ctx: *anyopaque,

/// Null if it isn't known.
size: ?u64,

/// How much it read, less than `into` only at the end.
read: *const fn (ctx: *anyopaque, offset: u64, into: []u8) Error!usize,

/// `bytes` must stay where it is.
pub fn of(bytes: *const []const u8) Source {
    return .{ .ctx = @ptrCast(@constCast(bytes)), .size = bytes.len, .read = struct {
        fn read(ctx: *anyopaque, offset: u64, into: []u8) Error!usize {
            const all = @as(*const []const u8, @ptrCast(@alignCast(ctx))).*;
            if (offset >= all.len) return 0;
            const from = all[@intCast(offset)..];
            const n = @min(from.len, into.len);
            @memcpy(into[0..n], from[0..n]);
            return n;
        }
    }.read };
}

/// All of `into`, or false if it ends first.
pub fn fill(s: Source, offset: u64, into: []u8) Error!bool {
    return try s.read(s.ctx, offset, into) == into.len;
}

/// Part of one, in order.
pub const Part = struct {
    source: Source,
    at: u64,

    /// Null to go on to its end.
    end: ?u64,

    has_failed: bool = false,
    reader: std.Io.Reader,

    pub fn init(source: Source, at: u64, end: ?u64, buffer: []u8) Part {
        return .{ .source = source, .at = at, .end = end, .reader = .{ .vtable = &.{ .stream = stream }, .buffer = buffer, .seek = 0, .end = 0 } };
    }

    fn stream(r: *std.Io.Reader, w: *std.Io.Writer, limit: std.Io.Limit) std.Io.Reader.StreamError!usize {
        const p: *Part = @alignCast(@fieldParentPtr("reader", r));
        var into = limit.slice(try w.writableSliceGreedy(1));
        if (p.end) |end| into = into[0..@intCast(@min(into.len, end - p.at))];
        if (into.len == 0) return error.EndOfStream;
        const n = p.source.read(p.source.ctx, p.at, into) catch |err| {
            p.has_failed = true;
            return err;
        };
        if (n == 0) return error.EndOfStream;
        p.at += n;
        w.advance(n);
        return n;
    }
};
