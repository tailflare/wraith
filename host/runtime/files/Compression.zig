//! `Wraith.Compression`, over `lib_compression`.

const std = @import("std");
const atomic = @import("lib_atomic");
const compression = @import("lib_compression");
const usage = @import("lib_usage");
const wraith = @import("wraith");
const rt = @import("skry_rt_zig");
const Bytes = @import("Bytes.zig");
const jobs = @import("../jobs.zig");
const Things = @import("../Things.zig");
const W = wraith.Wraith;
const Skry = wraith.Skry;
const skry = wraith.skry;
const zip = compression.zip;

const Allocator = std.mem.Allocator;
const Error = W.BytesError.Error;
const gpa = usage.heap.named("compression");

pub const Api = opaque {
    fn thingsOf(c: *Api) *Things {
        return @ptrCast(@alignCast(c));
    }

    fn runtime(c: *Api) rt.Runtime {
        return c.thingsOf().tasks.runtime;
    }

    pub fn decompress(c: *Api, format: W.CompressionFormat, data: []const u8, into: []u8) Error!u64 {
        return compression.decompress(gpa, try c.formatOf(format), data, into) catch |err| Bytes.explained(c.thingsOf(), err);
    }

    pub fn decompressAll(c: *Api, format: W.CompressionFormat, data: []const u8) Error!Skry.Blob {
        const all = compression.decompressAll(gpa, try c.formatOf(format), data) catch |err| return Bytes.explained(c.thingsOf(), err);
        defer gpa.free(all);
        return Bytes.blobOf(c.thingsOf(), all);
    }

    pub fn sizeOf(c: *Api, format: W.CompressionFormat, data: []const u8) ?u64 {
        return compression.sizeOf(c.formatOf(format) catch return null, data);
    }

    pub fn compress(c: *Api, format: W.CompressionFormat, data: []const u8, level: W.CompressionLevel) Error!Skry.Blob {
        const small = compression.compress(gpa, try c.formatOf(format), data, levelOf(level)) catch |err| return c.uncompressed(err);
        defer gpa.free(small);
        return Bytes.blobOf(c.thingsOf(), small);
    }

    fn formatOf(c: *Api, format: W.CompressionFormat) Error!compression.Format {
        return switch (format) {
            .lz4 => .lz4,
            .lz4Frame => .lz4_frame,
            .deflate => .deflate,
            .zlib => .zlib,
            .gzip => .gzip,
            .zstd => .zstd,
            else => rt.explain(c.runtime(), error.Unsupported, "unknown format", .{}),
        };
    }

    /// Why it can't be compressed.
    fn uncompressed(c: *Api, err: anyerror) Error {
        return if (err == error.Unsupported) rt.explain(c.runtime(), error.Unsupported, "zstd can only be decompressed", .{}) else Bytes.explained(c.thingsOf(), err);
    }

    pub fn reader(c: *Api, format: W.CompressionFormat, source: W.ByteReader) Error!W.ByteReader {
        const as = c.formatOf(format) catch |err| {
            source.drop();
            return err;
        };
        return Bytes.Reader(Unpacked).create(c.thingsOf(), .{ .input = .{ .from = source }, .unpacker = .{ .a = gpa, .source = undefined, .format = as } });
    }

    pub fn writer(c: *Api, format: W.CompressionFormat, to: W.ByteWriter, level: W.CompressionLevel) Error!W.ByteWriter {
        const p = c.startPacking(format, to, level) catch |err| {
            to.drop();
            return err;
        };
        return Bytes.Writer(Packed).create(c.thingsOf(), .{ .state = p });
    }

    fn startPacking(c: *Api, format: W.CompressionFormat, to: W.ByteWriter, level: W.CompressionLevel) Error!*Packed.State {
        const as = try c.formatOf(format);
        const p = gpa.create(Packed.State) catch |err| return Bytes.explained(c.thingsOf(), err);
        errdefer gpa.destroy(p);
        p.output.init(to, &p.buffer);
        p.encoder.init(gpa, as, &p.output.writer, levelOf(level)) catch |err| return c.uncompressed(err);
        return p;
    }

    const Opened = skry.Result(W.BytesError, W.Zip);

    pub fn openZip(c: *Api, source: W.ByteReader) Error!W.Zip {
        return Zip.create(c.thingsOf(), source);
    }

    pub fn openZipAsync(c: *Api, source: W.ByteReader) Skry.Promise(Opened) {
        return jobs.later(c.thingsOf().tasks, Opened, null, .{ c, source }, struct {
            fn run(x: *Api, from: W.ByteReader, _: Allocator) Opened {
                return .from(x.openZip(from));
            }
        }.run);
    }

    pub fn makeZip(c: *Api, to: W.ByteWriter) Error!W.ZipWriter {
        return ZipWriter.create(c.thingsOf(), to) catch |err| {
            to.drop();
            return Bytes.explained(c.thingsOf(), err);
        };
    }
};

fn levelOf(level: W.CompressionLevel) compression.Level {
    return switch (level) {
        .fastest => .fastest,
        .smallest => .smallest,
        else => .normal,
    };
}

/// A reader's data, decompressed.
const Unpacked = struct {
    input: Bytes.Input,
    unpacker: compression.Unpacker,

    pub fn size(_: *const Unpacked) ?u64 {
        return null;
    }

    pub fn close(u: *Unpacked, _: *Things) void {
        u.unpacker.deinit();
        u.input.from.drop();
    }

    pub fn readInto(u: *Unpacked, things: *Things, offset: u64, into: []u8) Error!usize {
        // It's where it stays by now
        if (u.unpacker.state == null) u.unpacker.source = u.input.source();
        return u.unpacker.read(offset, into) catch |err| u.input.explain(things, err);
    }
};

/// Compresses into a writer.
const Packed = struct {
    state: *State,

    const State = struct {
        output: Bytes.Output,
        encoder: compression.Encoder,
        buffer: [64 << 10]u8,
    };

    pub fn write(p: *Packed, things: *Things, data: []const u8) Error!void {
        p.state.encoder.write(data) catch |err| return p.state.output.explain(things, err);
    }

    pub fn finish(p: *Packed, things: *Things) Error!void {
        const s = p.state;
        s.encoder.finish() catch |err| return s.output.explain(things, err);
        s.output.writer.flush() catch |err| return s.output.explain(things, err);
        return s.output.to.finish();
    }

    pub fn close(p: *Packed, _: *Things) void {
        p.state.encoder.deinit();
        p.state.output.to.drop();
        gpa.destroy(p.state);
    }
};

/// What a zip and the files open in it read from.
const Shared = struct {
    from: W.ByteReader,
    refs: atomic.Value(u32) = .init(1),

    fn ref(s: *Shared) *Shared {
        _ = s.refs.fetchAdd(1, .monotonic);
        return s;
    }

    fn unref(s: *Shared) void {
        if (s.refs.fetchSub(1, .acq_rel) != 1) return;
        s.from.drop();
        gpa.destroy(s);
    }
};

/// `Wraith.Zip`.
const Zip = struct {
    thing: Things.Thing,
    from: *Shared,

    /// Has the entries.
    arena: std.heap.ArenaAllocator,

    all: []const zip.Entry,
    listed: []const W.ZipEntry,

    fn create(things: *Things, source: W.ByteReader) Error!W.Zip {
        const from = gpa.create(Shared) catch |err| {
            source.drop();
            return Bytes.explained(things, err);
        };
        from.* = .{ .from = source };
        errdefer from.unref();
        var arena: std.heap.ArenaAllocator = .init(gpa);
        errdefer arena.deinit();
        var input: Bytes.Input = .{ .from = source };
        if (source.size() == null) return rt.explain(things.tasks.runtime, error.Unsupported, "a zip's size must be known", .{});
        const all = zip.list(arena.allocator(), input.source()) catch |err| return input.explain(things, err);
        const listed = arena.allocator().alloc(W.ZipEntry, all.len) catch |err| return Bytes.explained(things, err);
        for (all, listed) |e, *to| to.* = .{ .path = .from(e.path), .size = e.size, .compressedSize = e.compressed };
        const z = gpa.create(Zip) catch |err| return Bytes.explained(things, err);
        errdefer gpa.destroy(z);
        z.* = .{ .thing = .{ .things = things, .end = end, .destroy = destroy }, .from = from, .arena = arena, .all = all, .listed = listed };
        things.add(&z.thing) catch |err| return Bytes.explained(things, err);
        return .from(z);
    }

    /// Its list stays until none of its plugin's code runs, as it may be in use.
    fn end(t: *Things.Thing) void {
        const z = t.as(Zip);
        z.from.unref();
    }

    fn destroy(t: *Things.Thing) void {
        const z = t.as(Zip);
        z.arena.deinit();
        gpa.destroy(z);
    }

    // `Wraith.Zip`

    pub fn drop(z: *Zip) void {
        z.thing.drop();
    }

    pub fn entries(z: *Zip) skry.ConstSlice(W.ZipEntry) {
        return .from(z.listed);
    }

    const Read = skry.Result(W.BytesError, Skry.Blob);

    pub fn read(z: *Zip, index: u32) Error!Skry.Blob {
        const things = z.thing.things;
        const e = try z.entry(index);
        const from = z.from.ref();
        defer from.unref();
        const blob = try Bytes.emptyBlob(things, zip.sizeOf(e) catch |err| return Bytes.explained(things, err));
        errdefer blob.owner.drop();
        var input: Bytes.Input = .{ .from = from.from };
        zip.readInto(gpa, input.source(), e, @constCast(blob.bytes.slice())) catch |err| return input.explain(things, err);
        return blob;
    }

    pub fn readAsync(z: *Zip, index: u32) Skry.Promise(Read) {
        return jobs.later(z.thing.things.tasks, Read, &z.thing, .{ z, index }, struct {
            fn run(x: *Zip, i: u32, _: Allocator) Read {
                return .from(x.read(i));
            }
        }.run);
    }

    pub fn open(z: *Zip, index: u32) Error!W.ByteReader {
        const e = try z.entry(index);
        return Bytes.Reader(OfEntry).create(z.thing.things, .{ .from = z.from.ref(), .input = .{ .from = z.from.from }, .entry = e.* });
    }

    fn entry(z: *Zip, index: u32) Error!*const zip.Entry {
        const r = z.thing.things.tasks.runtime;
        if (index >= z.all.len) return rt.explain(r, error.Failed, "it has {d} files, not one at {d}", .{ z.all.len, index });
        const e = &z.all[index];
        if (zip.kindOf(e) != .unsupported) return e;
        if (e.isEncrypted()) return rt.explain(r, error.Unsupported, "{s} is encrypted", .{e.path});
        return rt.explain(r, error.Unsupported, "{s} is compressed with method {d}", .{ e.path, e.method });
    }
};

/// One file in a zip.
const OfEntry = struct {
    from: *Shared,
    input: Bytes.Input,

    /// Its path is the zip's, so not for here.
    entry: zip.Entry,

    /// Where its data starts, once it's known.
    at: ?u64 = null,

    unpacker: ?compression.Unpacker = null,

    pub fn size(o: *const OfEntry) ?u64 {
        return o.entry.size;
    }

    pub fn close(o: *OfEntry, _: *Things) void {
        if (o.unpacker) |*u| u.deinit();
        o.from.unref();
    }

    pub fn readInto(o: *OfEntry, things: *Things, offset: u64, into: []u8) Error!usize {
        return o.reads(offset, into) catch |err| o.input.explain(things, err);
    }

    fn reads(o: *OfEntry, offset: u64, into: []u8) !usize {
        const source = o.input.source();
        const at = o.at orelse try zip.dataAt(source, &o.entry);
        o.at = at;
        const e = &o.entry;
        switch (zip.kindOf(e)) {
            .stored => {
                if (e.size != e.compressed or !try source.fill(at + offset, into)) return error.Corrupt;
                return into.len;
            },
            .compressed => |format| {
                if (o.unpacker == null) o.unpacker = .{ .a = gpa, .source = source, .from = at, .end = at + e.compressed, .format = format, .expected = .{ .size = e.size, .crc = e.crc } };
                return o.unpacker.?.read(offset, into);
            },
            .unsupported => return error.Unsupported,
        }
    }
};

/// `Wraith.ZipWriter`.
const ZipWriter = struct {
    thing: Things.Thing,
    gate: Bytes.Gate = .{},
    output: Bytes.Output,
    zip: zip.Writer,
    buffer: [64 << 10]u8,

    fn create(things: *Things, to: W.ByteWriter) !W.ZipWriter {
        const w = try gpa.create(ZipWriter);
        errdefer gpa.destroy(w);
        w.thing = .{ .things = things, .end = end, .destroy = destroy };
        w.gate = .{};
        w.output.init(to, &w.buffer);
        w.zip = .{ .a = gpa, .to = &w.output.writer };
        try things.add(&w.thing);
        return .from(w);
    }

    fn end(t: *Things.Thing) void {
        const w = t.as(ZipWriter);
        w.gate.close(t);
        defer w.gate.lock.unlock(Bytes.ioOf(t.things));
        w.zip.deinit();
        w.output.to.drop();
    }

    fn destroy(t: *Things.Thing) void {
        gpa.destroy(t.as(ZipWriter));
    }

    // `Wraith.ZipWriter`

    pub fn drop(w: *ZipWriter) void {
        w.thing.drop();
    }

    pub fn add(w: *ZipWriter, path: []const u8, data: []const u8, level: ?W.CompressionLevel) Error!void {
        try w.gate.enter(&w.thing);
        defer w.gate.leave(&w.thing);
        try w.checkPath(path);
        errdefer w.gate.state = .failed;
        w.zip.add(path, data, if (level) |l| levelOf(l) else null) catch |err| return w.output.explain(w.thing.things, err);
    }

    pub fn addAsync(w: *ZipWriter, path: []const u8, data: []const u8, level: ?W.CompressionLevel) Skry.Promise(W.BytesError) {
        return jobs.later(w.thing.things.tasks, W.BytesError, &w.thing, .{ w, path, data, level }, struct {
            fn run(x: *ZipWriter, to: []const u8, given: []const u8, l: ?W.CompressionLevel, _: Allocator) W.BytesError {
                return .from(x.add(to, given, l));
            }
        }.run);
    }

    pub fn addFrom(w: *ZipWriter, path: []const u8, data: W.ByteReader, level: ?W.CompressionLevel) Error!void {
        const things = w.thing.things;
        try w.gate.enter(&w.thing);
        defer w.gate.leave(&w.thing);
        try w.checkPath(path);
        errdefer w.gate.state = .failed;
        const buffer = gpa.alloc(u8, 256 << 10) catch |err| return Bytes.explained(things, err);
        defer gpa.free(buffer);
        var input: Bytes.Input = .{ .from = data };
        const source = input.source();
        var from: compression.Source.Part = .init(source, 0, null, buffer);
        w.zip.addFrom(path, &from.reader, source.size, if (level) |l| levelOf(l) else null) catch |err| return if (err == error.ReadFailed) input.explain(things, err) else w.output.explain(things, err);
    }

    pub fn addFromAsync(w: *ZipWriter, path: []const u8, data: W.ByteReader, level: ?W.CompressionLevel) Skry.Promise(W.BytesError) {
        return jobs.later(w.thing.things.tasks, W.BytesError, &w.thing, .{ w, path, data, level }, struct {
            fn run(x: *ZipWriter, to: []const u8, given: W.ByteReader, l: ?W.CompressionLevel, _: Allocator) W.BytesError {
                return .from(x.addFrom(to, given, l));
            }
        }.run);
    }

    pub fn finish(w: *ZipWriter) Error!void {
        const things = w.thing.things;
        try w.gate.enter(&w.thing);
        defer w.gate.leave(&w.thing);
        errdefer w.gate.state = .failed;
        w.zip.finish() catch |err| return w.output.explain(things, err);
        w.output.writer.flush() catch |err| return w.output.explain(things, err);
        try w.output.to.finish();
        w.gate.state = .finished;
    }

    pub fn finishAsync(w: *ZipWriter) Skry.Promise(W.BytesError) {
        return jobs.later(w.thing.things.tasks, W.BytesError, &w.thing, .{w}, struct {
            fn run(x: *ZipWriter, _: Allocator) W.BytesError {
                return .from(x.finish());
            }
        }.run);
    }

    fn checkPath(w: *ZipWriter, path: []const u8) Error!void {
        if (path.len == 0 or path.len > std.math.maxInt(u16)) return rt.explain(w.thing.things.tasks.runtime, error.Failed, "a path has to be from 1 to 65535 bytes", .{});
    }
};

const tests = struct {
    const testing = std.testing;
    const Harness = @import("../Harness.zig");

    test "a plugin compresses and decompresses" {
        var h: Harness = undefined;
        try h.init(true);
        defer h.deinit();
        const c: W.Compression = .from(@as(*Api, @ptrCast(&h.plugins[0].things)));
        const text = "the same words, the same words, the same words";
        const small = try c.compress(.lz4Frame, text, .normal);
        defer small.owner.drop();
        try testing.expectEqual(text.len, c.sizeOf(.lz4Frame, small.bytes.slice()).?);
        const all = try c.decompressAll(.lz4Frame, small.bytes.slice());
        defer all.owner.drop();
        try testing.expectEqualStrings(text, all.bytes.slice());
        var some: [8]u8 = undefined;
        try testing.expectEqual(8, try c.decompress(.lz4Frame, small.bytes.slice(), &some));
        try testing.expectEqualStrings("the same", &some);
        try testing.expectError(error.Unsupported, c.compress(.zstd, text, .normal));
        try testing.expectError(error.Corrupt, c.decompressAll(.zlib, "not zlib"));
    }

    test "data compressed, zipped and read back through readers and writers" {
        var h: Harness = undefined;
        try h.init(true);
        defer h.deinit();
        const things = &h.plugins[0].things;
        const c: W.Compression = .from(@as(*Api, @ptrCast(things)));
        const b: W.Bytes = .from(@as(*Bytes.Api, @ptrCast(things)));
        const text = try testing.allocator.alloc(u8, 3 << 20);
        defer testing.allocator.free(text);
        for (text, 0..) |*x, i| x.* = @truncate((i >> 7) ^ i);
        const plain = try b.reader(.{ .bytes = .from(text), .owner = .none });
        defer plain.drop();
        const buffer = try b.buffer();
        defer buffer.drop();

        const w = try c.writer(.gzip, try buffer.writer(), .fastest);
        try testing.expectEqual(text.len, try b.copy(plain, w));
        try w.finish();
        w.drop();
        const small = try buffer.blob();
        defer small.owner.drop();
        const r = try c.reader(.gzip, try b.reader(small));
        for ([_]u64{ 2 << 20, 5, 0 }) |at| {
            const some = try r.read(at, 1000);
            defer some.owner.drop();
            try testing.expectEqualSlices(u8, text[@intCast(at)..][0..1000], some.bytes.slice());
        }
        const all = try r.read(0, std.math.maxInt(u64));
        defer all.owner.drop();
        try testing.expectEqualSlices(u8, text, all.bytes.slice());
        r.drop();
        try testing.expectError(error.Unsupported, c.writer(.zstd, try buffer.writer(), .normal));

        const z = try c.makeZip(try buffer.writer());
        try z.add("a.txt", "one", null);
        try z.addFrom("in/b.bin", plain, .normal);
        try z.addFrom("in/c.bin", plain, null);
        try testing.expectError(error.Failed, z.add("", "one", null));
        try z.finish();
        z.drop();
        const zipped = try buffer.blob();
        defer zipped.owner.drop();
        const opened = try rt.await(h.fibers.io(), c.openZipAsync(try b.reader(zipped)));
        const entries = opened.entries();
        try testing.expectEqual(3, entries.len);
        try testing.expectEqualStrings("in/b.bin", entries[1].path.slice());
        try testing.expect(entries[1].compressedSize < entries[1].size);
        const one = try opened.read(0);
        defer one.owner.drop();
        try testing.expectEqualStrings("one", one.bytes.slice());
        try testing.expectError(error.Failed, opened.read(3));
        const files = [_]W.ByteReader{ try opened.open(1), try opened.open(2) };
        opened.drop();
        for (files) |f| {
            defer f.drop();
            const part = try f.read(2 << 20, 100);
            defer part.owner.drop();
            try testing.expectEqualSlices(u8, text[2 << 20 ..][0..100], part.bytes.slice());
            const whole = try b.readAll(f);
            defer whole.owner.drop();
            try testing.expectEqualSlices(u8, text, whole.bytes.slice());
        }
        try testing.expectError(error.Corrupt, c.openZip(try b.reader(.{ .bytes = .from("not a zip, though it's long enough"), .owner = .none })));
    }
};

test {
    _ = tests;
}
