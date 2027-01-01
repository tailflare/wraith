const std = @import("std");

pub const Error = error{
    OutOfMemory,

    /// Another kind of file, or damaged.
    Unreadable,

    /// The task has the reason.
    Failed,
};

/// `file` is a `W.ByteReader` or bytes. In `a`.
pub fn read(a: std.mem.Allocator, file: anytype, at: u64, size: u64) Error![]u8 {
    if (at > sizeOf(file) or size > sizeOf(file) - at) return error.Unreadable;
    if (@TypeOf(file) == []const u8) return a.dupe(u8, file[@intCast(at)..][0..@intCast(size)]);
    const blob = file.read(at, size) catch return error.Failed;
    defer blob.owner.drop();
    if (blob.bytes.slice().len != size) return error.Unreadable;
    return a.dupe(u8, blob.bytes.slice());
}

pub fn sizeOf(file: anytype) u64 {
    if (@TypeOf(file) == []const u8) return file.len;
    if (file.size()) |size| return size;
    // An asset is opened, and its size known, at the first read
    if (file.read(0, 1)) |blob| blob.owner.drop() else |_| {}
    return file.size() orelse std.math.maxInt(u64);
}

pub fn int(T: type, bytes: []const u8, at: usize) T {
    return std.mem.readInt(T, bytes[at..][0..@sizeOf(T)], .little);
}
