//! What's at a URL or in a file, whole or downloaded to a file and checked.

const std = @import("std");
const Why = @import("Why.zig");

const Sha256 = std.crypto.hash.sha2.Sha256;

pub const Error = Why.Error;

/// Called as a download goes on, in bytes.
pub const Progress = struct {
    ctx: ?*anyopaque = null,
    func: *const fn (ctx: ?*anyopaque, done: u64, total: u64) void = ignore,

    pub fn ignore(_: ?*anyopaque, _: u64, _: u64) void {}
};

/// All of what's at `url`, in `a`.
pub fn text(a: std.mem.Allocator, io: std.Io, url: []const u8, why: *Why) Error![]const u8 {
    var body: Body = undefined;
    try body.open(a, io, url, why);
    defer body.close();
    return body.reader.allocRemaining(a, .unlimited) catch |err| if (err == error.OutOfMemory) error.OutOfMemory else why.fail("{s} stopped downloading", .{url});
}

/// As `text`, or null if there's nothing there.
pub fn textIfAny(a: std.mem.Allocator, io: std.Io, url: []const u8, why: *Why) Error!?[]const u8 {
    var body: Body = undefined;
    body.open(a, io, url, why) catch |err| return if (err == error.Failed and body.is_missing) null else err;
    defer body.close();
    return body.reader.allocRemaining(a, .unlimited) catch |err| if (err == error.OutOfMemory) error.OutOfMemory else why.fail("{s} stopped downloading", .{url});
}

/// What a site answered a `post` with.
pub const Answer = struct { status: u16, text: []const u8 };

/// Sends `json` to `url`, with `token` as a bearer token if there's one, and gives what it answered, whatever its
/// status, in `a`.
pub fn post(a: std.mem.Allocator, io: std.Io, url: []const u8, json: []const u8, token: ?[]const u8, why: *Why) Error!Answer {
    var client: std.http.Client = .{ .allocator = a, .io = io };
    defer client.deinit();
    const uri = std.Uri.parse(url) catch return why.fail("{s} isn't a URL", .{url});
    const bearer = if (token) |t| try std.fmt.allocPrint(a, "Bearer {s}", .{t}) else null;
    var request = client.request(.POST, uri, .{ .headers = .{
        .content_type = .{ .override = "application/json" },
        .authorization = if (bearer) |b| .{ .override = b } else .default,
        .accept_encoding = .{ .override = "identity" },
    } }) catch |err| return Body.unreached(url, err, why);
    defer request.deinit();
    request.sendBodyComplete(try a.dupe(u8, json)) catch |err| return Body.unreached(url, err, why);
    var redirects: [8 << 10]u8 = undefined;
    var response = request.receiveHead(&redirects) catch |err| return Body.unreached(url, err, why);
    var buf: [16 << 10]u8 = undefined;
    const said = response.reader(&buf).allocRemaining(a, .unlimited) catch |err| return if (err == error.OutOfMemory) error.OutOfMemory else why.fail("{s} stopped answering", .{url});
    return .{ .status = @backingInt(response.head.status), .text = said };
}

/// What's at `url` into `to`, which is deleted unless it's `size` bytes with this `sha256`, in hex.
pub fn download(a: std.mem.Allocator, io: std.Io, url: []const u8, size: u64, sha256: []const u8, to: []const u8, progress: Progress, why: *Why) Error!void {
    const cwd = std.Io.Dir.cwd();
    const out = cwd.createFile(io, to, .{}) catch |err| return why.fail("can't write {s}: {t}", .{ to, err });
    errdefer cwd.deleteFile(io, to) catch {};
    defer out.close(io);
    var body: Body = undefined;
    try body.open(a, io, url, why);
    defer body.close();
    var sha: Sha256 = .init(.{});
    var done: u64 = 0;
    const chunk = try a.alloc(u8, 256 << 10);
    defer a.free(chunk);
    while (true) {
        progress.func(progress.ctx, done, size);
        const n = body.reader.readSliceShort(chunk) catch return why.fail("{s} stopped downloading", .{url});
        if (n == 0) break;
        done += n;
        if (done > size) break;
        sha.update(chunk[0..n]);
        out.writeStreamingAll(io, chunk[0..n]) catch |err| return why.fail("can't write {s}: {t}", .{ to, err });
    }
    if (done != size or !std.ascii.eqlIgnoreCase(&std.fmt.bytesToHex(sha.finalResult(), .lower), sha256)) return why.fail("{s} isn't the size and SHA-256 it should be", .{url});
}

/// What's at a URL, or in a file. Don't move it once it's open.
const Body = struct {
    from: union(enum) { web: Web, file: struct { file: std.Io.File, reader: std.Io.File.Reader } },
    reader: *std.Io.Reader,
    io: std.Io,
    buf: [16 << 10]u8,

    /// Whether opening it failed as there's nothing there.
    is_missing: bool,

    const Web = struct { client: std.http.Client, request: std.http.Client.Request, response: std.http.Client.Response, redirects: [8 << 10]u8 };

    fn open(b: *Body, a: std.mem.Allocator, io: std.Io, url: []const u8, why: *Why) Error!void {
        b.io = io;
        b.is_missing = false;
        if (!std.mem.startsWith(u8, url, "https://")) {
            const file = std.Io.Dir.cwd().openFile(io, url, .{}) catch |err| {
                b.is_missing = err == error.FileNotFound;
                return why.fail("can't read {s}: {t}", .{ url, err });
            };
            b.from = .{ .file = .{ .file = file, .reader = file.reader(io, &b.buf) } };
            b.reader = &b.from.file.reader.interface;
            return;
        }
        b.from = .{ .web = undefined };
        const w = &b.from.web;
        w.client = .{ .allocator = a, .io = io };
        errdefer w.client.deinit();
        const uri = std.Uri.parse(url) catch return why.fail("{s} isn't a URL", .{url});
        // As it's stored, so its size is the release's
        w.request = w.client.request(.GET, uri, .{ .headers = .{ .accept_encoding = .{ .override = "identity" } } }) catch |err| return unreached(url, err, why);
        errdefer w.request.deinit();
        w.request.sendBodiless() catch |err| return unreached(url, err, why);
        w.response = w.request.receiveHead(&w.redirects) catch |err| return unreached(url, err, why);
        b.is_missing = w.response.head.status == .not_found;
        if (w.response.head.status != .ok) return why.fail("{s} answered {d}", .{ url, @backingInt(w.response.head.status) });
        b.reader = w.response.reader(&b.buf);
    }

    fn unreached(url: []const u8, err: anyerror, why: *Why) Error {
        return if (err == error.OutOfMemory) error.OutOfMemory else why.fail("can't reach {s}: {t}", .{ url, err });
    }

    fn close(b: *Body) void {
        switch (b.from) {
            .web => |*w| {
                w.request.deinit();
                w.client.deinit();
            },
            .file => |f| f.file.close(b.io),
        }
    }
};
