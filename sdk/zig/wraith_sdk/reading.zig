//! Reads parts of a file into memory that's there already.

const wraith = @import("wraith");
const W = wraith.Wraith;
const Skry = wraith.Skry;
const skry = wraith.skry;

pub const Error = error{
    /// It ends early.
    Unreadable,

    Failed,
};

/// Fills `into` from `at`.
pub fn into(from: W.ByteReader, at: u64, to: []u8) Error!void {
    const blob = from.read(at, to.len) catch return error.Failed;
    defer drop(blob);
    if (blob.bytes.slice().len != to.len) return error.Unreadable;
    @memcpy(to, blob.bytes.slice());
}

pub fn drop(blob: Skry.Blob) void {
    blob.owner.drop();
}

/// Reads from memory, for tests.
pub const OfBytes = struct {
    bytes: []const u8,

    pub fn drop(_: *OfBytes) void {}

    pub fn size(o: *OfBytes) ?u64 {
        return o.bytes.len;
    }

    pub fn read(o: *OfBytes, offset: u64, count: u64) W.BytesError.Error!Skry.Blob {
        const from: usize = @intCast(@min(offset, o.bytes.len));
        return .{ .bytes = .from(o.bytes[from..][0..@intCast(@min(count, o.bytes.len - from))]), .owner = .none };
    }

    pub fn readAsync(_: *OfBytes, _: u64, _: u64) Skry.Promise(skry.Result(W.BytesError, Skry.Blob)) {
        return .none;
    }
};
