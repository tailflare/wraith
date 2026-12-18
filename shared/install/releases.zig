//! Wraith's releases, as `pack` lays them out and repo.wraith.io has them:
//!
//! - `latest.json`: the newest's version. Unsigned, so it only says which to read.
//! - `<version>/release.json`: a `Release`, signed by `release.json.sig`.
//! - `<version>/`: its files.

const std = @import("std");
const build_info = @import("build_info");
const current = @import("current.zig");
const keys = @import("keys.zig");
const Why = @import("Why.zig");

const Sha256 = std.crypto.hash.sha2.Sha256;

pub const Error = Why.Error;

/// Where they are, and who signs them.
pub const Source = struct {
    /// A folder works too, as tests use.
    url: []const u8 = build_info.releases,

    /// Public.
    key: []const u8 = build_info.releases_key,
};

pub const Latest = struct { version: []const u8 };

pub const Release = struct {
    version: []const u8,

    /// What an install has in `versions\<version>`.
    framework: File,

    /// Its `.pdb` files, at the same paths.
    symbols: File,

    /// The docs the site shows.
    docs: File,

    /// What plugins build against, which `wraith sdk` gets for another version than the install's.
    sdk: File,

    /// The ids of the plugins it comes with, sorted, which the site keeps from anyone else's. Each one's `plugin.json` is in `plugins/<id>.json` beside it.
    builtins: []const []const u8,

    /// Its `api_level`, the only one whose plugins it loads. 0 in releases from before it was said.
    apiLevel: u32 = 0,
};

/// Beside its `release.json`.
pub const File = struct {
    name: []const u8,

    /// In hex.
    sha256: []const u8,
    size: u64,
};

pub const latest_name = "latest.json";
pub const release_name = "release.json";
pub const signature_name = "release.json.sig";

/// Called as a download goes on, in bytes.
pub const Progress = struct {
    ctx: ?*anyopaque = null,
    func: *const fn (ctx: ?*anyopaque, done: u64, total: u64) void = ignore,

    fn ignore(_: ?*anyopaque, _: u64, _: u64) void {}
};

/// The newest's version. `a` is an arena, here and below.
pub fn latest(a: std.mem.Allocator, io: std.Io, source: Source, why: *Why) Error![]const u8 {
    const url = try join(a, &.{ source.url, latest_name });
    const version = (try parse(Latest, a, try text(a, io, url, why), url, why)).version;
    if (!current.isVersion(version)) return why.fail("{s} has a bad version, {s}", .{ url, version });
    return version;
}

/// Fails unless it's signed by the source's key.
pub fn release(a: std.mem.Allocator, io: std.Io, source: Source, version: []const u8, why: *Why) Error!Release {
    const url = try join(a, &.{ source.url, version, release_name });
    const said = try text(a, io, url, why);
    const signature = try text(a, io, try join(a, &.{ source.url, version, signature_name }), why);
    keys.verify(said, signature, source.key) catch return why.fail("Wraith {s} isn't signed by Wraith's key", .{version});
    const r = try parse(Release, a, said, url, why);
    // Else an old one could be passed off as new
    if (!std.mem.eql(u8, r.version, version)) return why.fail("Wraith {s}'s release says it's {s}", .{ version, r.version });
    return r;
}

/// `file` of `version` into `to`, which is deleted if it isn't what the release says.
pub fn download(a: std.mem.Allocator, io: std.Io, source: Source, version: []const u8, file: File, to: []const u8, progress: Progress, why: *Why) Error!void {
    const url = try join(a, &.{ source.url, version, file.name });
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
        progress.func(progress.ctx, done, file.size);
        const n = body.reader.readSliceShort(chunk) catch return why.fail("{s} stopped downloading", .{url});
        if (n == 0) break;
        done += n;
        if (done > file.size) break;
        sha.update(chunk[0..n]);
        out.writeStreamingAll(io, chunk[0..n]) catch |err| return why.fail("can't write {s}: {t}", .{ to, err });
    }
    if (done != file.size or !std.ascii.eqlIgnoreCase(&std.fmt.bytesToHex(sha.finalResult(), .lower), file.sha256)) return why.fail("{s} isn't what its release says", .{url});
}

fn parse(comptime T: type, a: std.mem.Allocator, said: []const u8, url: []const u8, why: *Why) Error!T {
    return std.json.parseFromSliceLeaky(T, a, said, .{ .ignore_unknown_fields = true }) catch |err| if (err == error.OutOfMemory) error.OutOfMemory else why.fail("can't read {s}: {t}", .{ url, err });
}

fn text(a: std.mem.Allocator, io: std.Io, url: []const u8, why: *Why) Error![]const u8 {
    var body: Body = undefined;
    try body.open(a, io, url, why);
    defer body.close();
    return body.reader.allocRemaining(a, .limited(1 << 20)) catch |err| if (err == error.OutOfMemory) error.OutOfMemory else why.fail("{s} stopped downloading", .{url});
}

fn join(a: std.mem.Allocator, parts: []const []const u8) error{OutOfMemory}![]const u8 {
    return std.mem.join(a, "/", parts);
}

/// What's at a URL, or in a file. Don't move it once it's open.
const Body = struct {
    from: union(enum) { web: Web, file: struct { file: std.Io.File, reader: std.Io.File.Reader } },
    reader: *std.Io.Reader,
    io: std.Io,
    buf: [16 << 10]u8,

    const Web = struct { client: std.http.Client, request: std.http.Client.Request, response: std.http.Client.Response, redirects: [8 << 10]u8 };

    fn open(b: *Body, a: std.mem.Allocator, io: std.Io, url: []const u8, why: *Why) Error!void {
        b.io = io;
        if (!std.mem.startsWith(u8, url, "https://")) {
            const file = std.Io.Dir.cwd().openFile(io, url, .{}) catch |err| return why.fail("can't read {s}: {t}", .{ url, err });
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
