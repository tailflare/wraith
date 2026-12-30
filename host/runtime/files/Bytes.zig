//! `Wraith.Bytes`, and what readers and writers of ours are made of.

const std = @import("std");
const os = @import("lib_os");
const compression = @import("lib_compression");
const usage = @import("lib_usage");
const wraith = @import("wraith");
const rt = @import("skry_rt_zig");
const jobs = @import("../jobs.zig");
const Things = @import("../Things.zig");
const W = wraith.Wraith;
const Skry = wraith.Skry;
const skry = wraith.skry;

const Allocator = std.mem.Allocator;
pub const Error = W.BytesError.Error;
const Read = skry.Result(W.BytesError, Skry.Blob);
const gpa = usage.heap.named("bytes");

/// How much is read at a time where nobody says.
const step = 1 << 20;

/// How much a stream reads for smaller reads.
const ahead = 64 << 10;

pub const Api = opaque {
    fn thingsOf(b: *Api) *Things {
        return @ptrCast(@alignCast(b));
    }

    pub fn reader(b: *Api, data: Skry.Blob) Error!W.ByteReader {
        const things = b.thingsOf();
        const blob = things.tasks.runtime.share(data);
        if (blob.owner.table == null) return explained(things, error.OutOfMemory);
        return Reader(OfBlob).create(things, .{ .blob = blob });
    }

    pub fn buffer(b: *Api) Error!W.ByteBuffer {
        return Buffer.create(b.thingsOf()) catch |err| explained(b.thingsOf(), err);
    }

    pub fn part(b: *Api, from: W.ByteReader, offset: u64, size: u64) Error!W.ByteReader {
        const len = if (from.size()) |n| @min(size, n -| offset) else size;
        return Reader(OfPart).create(b.thingsOf(), .{ .from = from, .start = offset, .len = len });
    }

    pub fn stream(b: *Api, from: W.ByteReader) Error!W.ByteStream {
        return Stream.create(b.thingsOf(), from) catch |err| {
            from.drop();
            return explained(b.thingsOf(), err);
        };
    }

    pub fn readAll(b: *Api, from: W.ByteReader) Error!Skry.Blob {
        return all(b.thingsOf(), from);
    }

    pub fn readAllAsync(b: *Api, from: W.ByteReader) Skry.Promise(Read) {
        return jobs.later(b.thingsOf().tasks, Read, null, .{ b, from }, struct {
            fn run(x: *Api, given: W.ByteReader, _: Allocator) Read {
                return .from(x.readAll(given));
            }
        }.run);
    }

    const Copied = skry.Result(W.BytesError, u64);

    pub fn copy(_: *Api, from: W.ByteReader, to: W.ByteWriter) Error!u64 {
        var at: u64 = 0;
        while (true) {
            const blob = try from.read(at, step);
            defer dropBlob(blob);
            const some = blob.bytes.slice();
            if (some.len > 0) try to.write(some);
            at += some.len;
            if (some.len < step) return at;
        }
    }

    pub fn copyAsync(b: *Api, from: W.ByteReader, to: W.ByteWriter) Skry.Promise(Copied) {
        return jobs.later(b.thingsOf().tasks, Copied, null, .{ b, from, to }, struct {
            fn run(x: *Api, given: W.ByteReader, into: W.ByteWriter, _: Allocator) Copied {
                return .from(x.copy(given, into));
            }
        }.run);
    }
};

/// All of a plugin's reader.
pub fn all(things: *Things, from: W.ByteReader) Error!Skry.Blob {
    if (from.size()) |size| {
        const blob = try from.read(0, size);
        if (blob.bytes.slice().len == size) return blob;
        dropBlob(blob);
    }
    var out: std.ArrayList(u8) = .empty;
    defer out.deinit(gpa);
    while (true) {
        // Some only know their size once they're read
        const left = if (from.size()) |size| size -| out.items.len else 0;
        const blob = try from.read(out.items.len, @max(step, left));
        defer dropBlob(blob);
        const some = blob.bytes.slice();
        out.appendSlice(gpa, some) catch |err| return explained(things, err);
        if (some.len < @max(step, left)) return blobOf(things, out.items);
    }
}

/// Why a call here failed.
pub fn explained(things: *Things, err: anyerror) Error {
    const r = things.tasks.runtime;
    return switch (err) {
        error.Corrupt, error.BadZip => rt.explain(r, error.Corrupt, "it's damaged, cut short or in another format", .{}),
        error.Unsupported => rt.explain(r, error.Unsupported, "it needs a dictionary", .{}),
        error.OutOfMemory => rt.explain(r, error.Failed, "out of memory", .{}),
        error.Closing => rt.explain(r, error.Failed, "the plugin's unloading", .{}),
        else => rt.explain(r, error.Failed, "{t}", .{err}),
    };
}

pub fn emptyBlob(things: *Things, size: u64) Error!Skry.Blob {
    const blob = things.tasks.runtime.blob(std.math.cast(usize, size) orelse return explained(things, error.OutOfMemory));
    return if (blob.owner.table == null) explained(things, error.OutOfMemory) else blob;
}

pub fn blobOf(things: *Things, bytes: []const u8) Error!Skry.Blob {
    const blob = try emptyBlob(things, bytes.len);
    @memcpy(@constCast(blob.bytes.slice()), bytes);
    return blob;
}

pub fn dropBlob(blob: Skry.Blob) void {
    blob.owner.drop();
}

pub fn ioOf(things: *Things) std.Io {
    return things.tasks.fibers.io();
}

/// A `Wraith.ByteReader` of `Impl`, for one task at a time. `Impl` has `size`, `close`, `readInto` or `readBlob`, and maybe `prepare`, which readies `size`.
pub fn Reader(comptime Impl: type) type {
    return struct {
        thing: Things.Thing,
        impl: Impl,
        lock: std.Io.Mutex = .init,
        is_over: bool = false,

        const Self = @This();

        /// Closes `impl` if it fails.
        pub fn create(things: *Things, impl: Impl) Error!W.ByteReader {
            var given = impl;
            const r = gpa.create(Self) catch |err| {
                given.close(things);
                return explained(things, err);
            };
            r.* = .{ .thing = .{ .things = things, .end = end, .destroy = destroy }, .impl = given };
            things.add(&r.thing) catch |err| {
                r.impl.close(things);
                gpa.destroy(r);
                return explained(things, err);
            };
            return .from(r);
        }

        /// Waits for a read that's running.
        fn end(t: *Things.Thing) void {
            const r = t.as(Self);
            const io = ioOf(t.things);
            r.lock.lockUncancelable(io);
            defer r.lock.unlock(io);
            r.is_over = true;
            r.impl.close(t.things);
        }

        fn destroy(t: *Things.Thing) void {
            gpa.destroy(t.as(Self));
        }

        // `Wraith.ByteReader`

        pub fn drop(r: *Self) void {
            r.thing.drop();
        }

        pub fn size(r: *Self) ?u64 {
            return r.impl.size();
        }

        pub fn read(r: *Self, offset: u64, count: u64) Error!Skry.Blob {
            const things = r.thing.things;
            const io = ioOf(things);
            r.thing.ref();
            defer r.thing.unref();
            r.lock.lockUncancelable(io);
            defer r.lock.unlock(io);
            if (r.is_over) return rt.explain(things.tasks.runtime, error.Failed, "the reader was dropped", .{});
            if (@hasDecl(Impl, "prepare")) try r.impl.prepare(things);
            const known = r.impl.size();
            const most = if (known) |n| @min(count, n -| offset) else count;
            if (@hasDecl(Impl, "readBlob")) return r.impl.readBlob(things, offset, most);
            // More than there may be, so it grows as it's read
            if (known == null and most > step) return r.readOn(offset, most);
            var blob = try emptyBlob(things, most);
            errdefer blob.owner.drop();
            const into = @constCast(blob.bytes.slice());
            blob.bytes = .from(into[0..try r.impl.readInto(things, offset, into)]);
            return blob;
        }

        fn readOn(r: *Self, offset: u64, most: u64) Error!Skry.Blob {
            const things = r.thing.things;
            var out: std.ArrayList(u8) = .empty;
            defer out.deinit(gpa);
            while (out.items.len < most) {
                const into = out.addManyAsSlice(gpa, @intCast(@min(step, most - out.items.len))) catch |err| return explained(things, err);
                const n = try r.impl.readInto(things, offset + out.items.len - into.len, into);
                out.items.len -= into.len - n;
                if (n < into.len) break;
            }
            return blobOf(things, out.items);
        }

        pub fn readAsync(r: *Self, offset: u64, count: u64) Skry.Promise(Read) {
            return jobs.later(r.thing.things.tasks, Read, &r.thing, .{ r, offset, count }, struct {
                fn run(x: *Self, from: u64, n: u64, _: Allocator) Read {
                    return .from(x.read(from, n));
                }
            }.run);
        }
    };
}

/// A `Wraith.ByteWriter` of `Impl`, for one task at a time. `Impl` has `write`, `finish`, and `close`, which undoes it if unfinished.
pub fn Writer(comptime Impl: type) type {
    return struct {
        thing: Things.Thing,
        impl: Impl,
        gate: Gate = .{},

        const Self = @This();

        /// Closes `impl` if it fails.
        pub fn create(things: *Things, impl: Impl) Error!W.ByteWriter {
            var given = impl;
            const w = gpa.create(Self) catch |err| {
                given.close(things);
                return explained(things, err);
            };
            w.* = .{ .thing = .{ .things = things, .end = end, .destroy = destroy }, .impl = given };
            things.add(&w.thing) catch |err| {
                w.impl.close(things);
                gpa.destroy(w);
                return explained(things, err);
            };
            return .from(w);
        }

        fn end(t: *Things.Thing) void {
            const w = t.as(Self);
            w.gate.close(t);
            defer w.gate.lock.unlock(ioOf(t.things));
            w.impl.close(t.things);
        }

        fn destroy(t: *Things.Thing) void {
            gpa.destroy(t.as(Self));
        }

        // `Wraith.ByteWriter`

        pub fn drop(w: *Self) void {
            w.thing.drop();
        }

        pub fn write(w: *Self, data: []const u8) Error!void {
            try w.gate.enter(&w.thing);
            defer w.gate.leave(&w.thing);
            errdefer w.gate.state = .failed;
            return w.impl.write(w.thing.things, data);
        }

        pub fn writeAsync(w: *Self, data: []const u8) Skry.Promise(W.BytesError) {
            return jobs.later(w.thing.things.tasks, W.BytesError, &w.thing, .{ w, data }, struct {
                fn run(x: *Self, given: []const u8, _: Allocator) W.BytesError {
                    return .from(x.write(given));
                }
            }.run);
        }

        pub fn finish(w: *Self) Error!void {
            try w.gate.enter(&w.thing);
            defer w.gate.leave(&w.thing);
            errdefer w.gate.state = .failed;
            try w.impl.finish(w.thing.things);
            w.gate.state = .finished;
        }

        pub fn finishAsync(w: *Self) Skry.Promise(W.BytesError) {
            return jobs.later(w.thing.things.tasks, W.BytesError, &w.thing, .{w}, struct {
                fn run(x: *Self, _: Allocator) W.BytesError {
                    return .from(x.finish());
                }
            }.run);
        }
    };
}

/// What's written by one task at a time, until it's finished, fails or is dropped.
pub const Gate = struct {
    lock: std.Io.Mutex = .init,
    state: enum { open, finished, failed, dropped } = .open,

    /// `leave` after, unless it fails.
    pub fn enter(g: *Gate, t: *Things.Thing) Error!void {
        t.ref();
        g.lock.lockUncancelable(ioOf(t.things));
        if (g.state == .open) return;
        defer g.leave(t);
        return rt.explain(t.things.tasks.runtime, error.Failed, "{s}", .{switch (g.state) {
            .open => unreachable,
            .finished => "it's already finished",
            .failed => "an earlier write failed",
            .dropped => "the writer was dropped",
        }});
    }

    pub fn leave(g: *Gate, t: *Things.Thing) void {
        g.lock.unlock(ioOf(t.things));
        t.unref();
    }

    /// Waits for what's running, and lets nothing in after. The caller unlocks it.
    pub fn close(g: *Gate, t: *Things.Thing) void {
        g.lock.lockUncancelable(ioOf(t.things));
        g.state = .dropped;
    }
};

/// Takes its blob.
pub const OfBlob = struct {
    blob: Skry.Blob,

    pub fn size(o: *const OfBlob) ?u64 {
        return o.blob.bytes.slice().len;
    }

    pub fn close(o: *OfBlob, _: *Things) void {
        o.blob.owner.drop();
        o.blob = .{ .bytes = .empty, .owner = .none };
    }

    pub fn readBlob(o: *OfBlob, things: *Things, offset: u64, count: u64) Error!Skry.Blob {
        const bytes = o.blob.bytes.slice();
        const from: usize = @intCast(@min(offset, bytes.len));
        return things.tasks.runtime.share(.{ .bytes = .from(bytes[from..][0..@intCast(count)]), .owner = o.blob.owner });
    }
};

/// Part of another. Takes it.
const OfPart = struct {
    from: W.ByteReader,
    start: u64,
    len: u64,

    pub fn size(o: *const OfPart) ?u64 {
        return o.len;
    }

    pub fn close(o: *OfPart, _: *Things) void {
        o.from.drop();
    }

    pub fn readBlob(o: *OfPart, _: *Things, offset: u64, count: u64) Error!Skry.Blob {
        return o.from.read(o.start +| offset, count);
    }
};

/// `Wraith.ByteStream`.
const Stream = struct {
    thing: Things.Thing,
    from: W.ByteReader,

    /// Over a read.
    lock: std.Io.Mutex = .init,

    is_over: bool = false,

    /// What was read last, from `start`.
    there: Skry.Blob = .{ .bytes = .empty, .owner = .none },
    start: u64 = 0,

    /// Over `at`.
    moving: os.sync.Mutex = .{},

    at: u64 = 0,

    /// Has `from` once made.
    fn create(things: *Things, from: W.ByteReader) !W.ByteStream {
        const s = try gpa.create(Stream);
        errdefer gpa.destroy(s);
        s.* = .{ .thing = .{ .things = things, .end = end, .destroy = destroy }, .from = from };
        try things.add(&s.thing);
        return .from(s);
    }

    /// Waits for a read that's running.
    fn end(t: *Things.Thing) void {
        const s = t.as(Stream);
        const io = ioOf(t.things);
        s.lock.lockUncancelable(io);
        defer s.lock.unlock(io);
        s.is_over = true;
        dropBlob(s.there);
        s.from.drop();
    }

    fn destroy(t: *Things.Thing) void {
        gpa.destroy(t.as(Stream));
    }

    // `Wraith.ByteStream`

    pub fn drop(s: *Stream) void {
        s.thing.drop();
    }

    pub fn size(s: *Stream) ?u64 {
        return s.from.size();
    }

    pub fn position(s: *Stream) u64 {
        s.moving.lock();
        defer s.moving.unlock();
        return s.at;
    }

    pub fn seek(s: *Stream, to: u64) void {
        s.moving.lock();
        defer s.moving.unlock();
        s.at = to;
    }

    pub fn read(s: *Stream, count: u64) Error!Skry.Blob {
        const things = s.thing.things;
        const io = ioOf(things);
        s.thing.ref();
        defer s.thing.unref();
        s.lock.lockUncancelable(io);
        defer s.lock.unlock(io);
        if (s.is_over) return rt.explain(things.tasks.runtime, error.Failed, "the stream was dropped", .{});
        const at = s.position();
        const blob = try s.readAt(at, count);
        s.seek(at +| blob.bytes.slice().len);
        return blob;
    }

    fn readAt(s: *Stream, at: u64, count: u64) Error!Skry.Blob {
        if (s.part(at, count)) |found| return found;
        if (count >= ahead) return s.from.read(at, count);
        const next = try s.from.read(at, ahead);
        dropBlob(s.there);
        s.there = next;
        s.start = at;
        const n = @min(count, next.bytes.slice().len);
        return s.part(at, n) orelse explained(s.thing.things, error.OutOfMemory);
    }

    /// Shares what's there already, if all of it is.
    fn part(s: *Stream, at: u64, count: u64) ?Skry.Blob {
        const bytes = s.there.bytes.slice();
        if (at < s.start or at - s.start > bytes.len or count > bytes.len - (at - s.start)) return null;
        const shared = s.thing.things.tasks.runtime.share(.{ .bytes = .from(bytes[@intCast(at - s.start)..][0..@intCast(count)]), .owner = s.there.owner });
        return if (shared.owner.table == null) null else shared;
    }

    pub fn readAsync(s: *Stream, count: u64) Skry.Promise(Read) {
        return jobs.later(s.thing.things.tasks, Read, &s.thing, .{ s, count }, struct {
            fn run(x: *Stream, n: u64, _: Allocator) Read {
                return .from(x.read(n));
            }
        }.run);
    }
};

/// `Wraith.ByteBuffer`.
const Buffer = struct {
    thing: Things.Thing,
    lock: std.Io.Mutex = .init,

    /// What was written last.
    blob_: Skry.Blob = .{ .bytes = .empty, .owner = .none },

    is_over: bool = false,

    fn create(things: *Things) !W.ByteBuffer {
        const b = try gpa.create(Buffer);
        errdefer gpa.destroy(b);
        b.* = .{ .thing = .{ .things = things, .end = end, .destroy = destroy } };
        try things.add(&b.thing);
        return .from(b);
    }

    fn end(t: *Things.Thing) void {
        const b = t.as(Buffer);
        b.set(.{ .bytes = .empty, .owner = .none }, true);
    }

    fn destroy(t: *Things.Thing) void {
        gpa.destroy(t.as(Buffer));
    }

    fn set(b: *Buffer, to: Skry.Blob, is_over: bool) void {
        const io = ioOf(b.thing.things);
        b.lock.lockUncancelable(io);
        // Nobody's left to have it
        const old = if (b.is_over) to else b.blob_;
        if (!b.is_over) b.blob_ = to;
        b.is_over = b.is_over or is_over;
        b.lock.unlock(io);
        dropBlob(old);
    }

    // `Wraith.ByteBuffer`

    pub fn drop(b: *Buffer) void {
        b.thing.drop();
    }

    pub fn writer(b: *Buffer) Error!W.ByteWriter {
        b.thing.ref();
        return Writer(Into).create(b.thing.things, .{ .buffer = b });
    }

    pub fn blob(b: *Buffer) Error!Skry.Blob {
        const things = b.thing.things;
        const io = ioOf(things);
        b.lock.lockUncancelable(io);
        defer b.lock.unlock(io);
        const got = things.tasks.runtime.share(b.blob_);
        return if (got.owner.table == null) explained(things, error.OutOfMemory) else got;
    }

    const Into = struct {
        buffer: *Buffer,
        data: std.ArrayList(u8) = .empty,

        pub fn write(i: *Into, things: *Things, data: []const u8) Error!void {
            i.data.appendSlice(gpa, data) catch |err| return explained(things, err);
        }

        pub fn finish(i: *Into, things: *Things) Error!void {
            i.buffer.set(try blobOf(things, i.data.items), false);
        }

        pub fn close(i: *Into, _: *Things) void {
            i.data.deinit(gpa);
            i.buffer.thing.unref();
        }
    };
};

/// A plugin's reader, as our libraries read. It can't be moved once `source` is asked for.
pub const Input = struct {
    from: W.ByteReader,

    /// Why it failed, if it did.
    failure: ?Error = null,

    pub fn source(i: *Input) compression.Source {
        return .{ .ctx = i, .size = i.from.size(), .read = read };
    }

    fn read(ctx: *anyopaque, offset: u64, into: []u8) compression.Source.Error!usize {
        const i: *Input = @ptrCast(@alignCast(ctx));
        const blob = i.from.read(offset, into.len) catch |err| {
            i.failure = err;
            return error.ReadFailed;
        };
        defer dropBlob(blob);
        const some = blob.bytes.slice();
        const n = @min(some.len, into.len);
        @memcpy(into[0..n], some[0..n]);
        return n;
    }

    /// `err`, or its own if that's why.
    pub fn explain(i: *Input, things: *Things, err: anyerror) Error {
        return if (err == error.ReadFailed) i.failure orelse explained(things, err) else explained(things, err);
    }
};

/// A plugin's writer, as our libraries write. It can't be moved.
pub const Output = struct {
    to: W.ByteWriter,

    /// Why it failed, if it did.
    failure: ?Error = null,

    writer: std.Io.Writer,

    /// `buffer` is what's gathered for each write.
    pub fn init(o: *Output, to: W.ByteWriter, buffer: []u8) void {
        o.* = .{ .to = to, .writer = .{ .vtable = &.{ .drain = drain }, .buffer = buffer } };
    }

    fn drain(w: *std.Io.Writer, data: []const []const u8, splat: usize) std.Io.Writer.Error!usize {
        const o: *Output = @alignCast(@fieldParentPtr("writer", w));
        try o.send(w.buffered());
        w.end = 0;
        var n: usize = 0;
        for (data, 1..) |x, i| for (0..if (i == data.len) splat else 1) |_| {
            try o.send(x);
            n += x.len;
        };
        return n;
    }

    fn send(o: *Output, data: []const u8) std.Io.Writer.Error!void {
        if (data.len == 0) return;
        o.to.write(data) catch |err| {
            o.failure = err;
            return error.WriteFailed;
        };
    }

    /// `err`, or its own if that's why.
    pub fn explain(o: *Output, things: *Things, err: anyerror) Error {
        return if (err == error.WriteFailed) o.failure orelse explained(things, err) else explained(things, err);
    }
};

const tests = struct {
    const testing = std.testing;
    const Harness = @import("../Harness.zig");

    test "blobs are read and written, and copied from one to another" {
        var h: Harness = undefined;
        try h.init(true);
        defer h.deinit();
        const b: W.Bytes = .from(@as(*Api, @ptrCast(&h.plugins[0].things)));
        const text = "one two three";
        const r = try b.reader(.{ .bytes = .from(text), .owner = .none });
        defer r.drop();
        try testing.expectEqual(text.len, r.size().?);
        const part = try r.read(4, 3);
        defer part.owner.drop();
        try testing.expectEqualStrings("two", part.bytes.slice());
        const last = try rt.await(h.fibers.io(), r.readAsync(8, 100));
        defer last.owner.drop();
        try testing.expectEqualStrings("three", last.bytes.slice());
        const past = try r.read(100, 1);
        defer past.owner.drop();
        try testing.expectEqual(0, past.bytes.slice().len);

        const middle = try b.part(try b.reader(.{ .bytes = .from(text), .owner = .none }), 4, 5);
        defer middle.drop();
        try testing.expectEqual(5, middle.size().?);
        const two = try middle.read(1, 100);
        defer two.owner.drop();
        try testing.expectEqualStrings("wo t", two.bytes.slice());
        const none = try b.part(try b.reader(.{ .bytes = .from(text), .owner = .none }), 100, 5);
        defer none.drop();
        try testing.expectEqual(0, none.size().?);

        const buffer = try b.buffer();
        defer buffer.drop();
        const w = try buffer.writer();
        try testing.expectEqual(text.len, try b.copy(r, w));
        const before = try buffer.blob();
        defer before.owner.drop();
        try testing.expectEqual(0, before.bytes.slice().len);
        try w.finish();
        try testing.expectError(error.Failed, w.write("more"));
        w.drop();
        // Never finished
        const again = try buffer.writer();
        try again.write("other");
        again.drop();
        const blob = try buffer.blob();
        defer blob.owner.drop();
        try testing.expectEqualStrings(text, blob.bytes.slice());
        const whole = try b.readAll(r);
        defer whole.owner.drop();
        try testing.expectEqualStrings(text, whole.bytes.slice());
    }

    test "a stream reads on from where it was, and from memory what it's read ahead" {
        var h: Harness = undefined;
        try h.init(true);
        defer h.deinit();
        const things = &h.plugins[0].things;
        const b: W.Bytes = .from(@as(*Api, @ptrCast(things)));
        const Counted = struct {
            reads: *u32,

            const len = 3 * ahead;

            pub fn size(_: *const @This()) ?u64 {
                return len;
            }

            pub fn close(_: *@This(), _: *Things) void {}

            /// Each is its offset's low byte.
            pub fn readInto(c: *@This(), _: *Things, offset: u64, into: []u8) Error!usize {
                c.reads.* += 1;
                for (into, 0..) |*to, i| to.* = @truncate(offset + i);
                return into.len;
            }
        };
        var reads: u32 = 0;
        const s = try b.stream(try Reader(Counted).create(things, .{ .reads = &reads }));
        defer s.drop();
        try testing.expectEqual(Counted.len, s.size().?);
        for (0..100) |i| {
            const one = try s.read(3);
            defer one.owner.drop();
            const at: u8 = @truncate(i * 3);
            try testing.expectEqualSlices(u8, &.{ at, at +% 1, at +% 2 }, one.bytes.slice());
        }
        try testing.expectEqual(300, s.position());
        try testing.expectEqual(1, reads);
        // Back, then more than it reads ahead
        s.seek(1);
        const big = try rt.await(h.fibers.io(), s.readAsync(ahead + 1));
        defer big.owner.drop();
        try testing.expectEqual(ahead + 1, big.bytes.slice().len);
        try testing.expectEqual(1, big.bytes.slice()[0]);
        try testing.expectEqual(ahead + 2, s.position());
        // Up to the end, then past it
        s.seek(Counted.len - 2);
        const last = try s.read(5);
        defer last.owner.drop();
        try testing.expectEqual(2, last.bytes.slice().len);
        try testing.expectEqual(Counted.len, s.position());
        s.seek(Counted.len + 10);
        const none = try s.read(5);
        defer none.owner.drop();
        try testing.expectEqual(0, none.bytes.slice().len);
        try testing.expectEqual(Counted.len + 10, s.position());
    }
};

test {
    _ = tests;
}
