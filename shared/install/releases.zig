//! Wraith's releases, as `pack` lays them out and repo.wraith.io has them:
//!
//! - `latest.json`: the newest's version. Unsigned, so it only says which to read.
//! - `<version>/release.json`: a `Release`, signed by `release.json.sig`.
//! - `<version>/`: its files.

const std = @import("std");
const build_info = @import("build_info");
const current = @import("current.zig");
const keys = @import("keys.zig");
const fetch = @import("fetch.zig");
const Why = @import("Why.zig");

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

pub const Progress = fetch.Progress;

/// The newest's version. `a` is an arena, here and below.
pub fn latest(a: std.mem.Allocator, io: std.Io, source: Source, why: *Why) Error![]const u8 {
    const url = try join(a, &.{ source.url, latest_name });
    const version = (try parse(Latest, a, try fetch.text(a, io, url, why), url, why)).version;
    if (!current.isVersion(version)) return why.fail("{s} has a bad version, {s}", .{ url, version });
    return version;
}

/// Fails unless it's signed by the source's key.
pub fn release(a: std.mem.Allocator, io: std.Io, source: Source, version: []const u8, why: *Why) Error!Release {
    const url = try join(a, &.{ source.url, version, release_name });
    const said = try fetch.text(a, io, url, why);
    const signature = try fetch.text(a, io, try join(a, &.{ source.url, version, signature_name }), why);
    keys.verify(said, signature, source.key) catch return why.fail("Wraith {s} isn't signed by Wraith's key", .{version});
    const r = try parse(Release, a, said, url, why);
    // Else an old one could be passed off as new
    if (!std.mem.eql(u8, r.version, version)) return why.fail("Wraith {s}'s release says it's {s}", .{ version, r.version });
    return r;
}

/// `file` of `version` into `to`, which is deleted if it isn't what the release says.
pub fn download(a: std.mem.Allocator, io: std.Io, source: Source, version: []const u8, file: File, to: []const u8, progress: Progress, why: *Why) Error!void {
    try fetch.download(a, io, try join(a, &.{ source.url, version, file.name }), file.size, file.sha256, to, progress, why);
}

fn parse(comptime T: type, a: std.mem.Allocator, said: []const u8, url: []const u8, why: *Why) Error!T {
    return std.json.parseFromSliceLeaky(T, a, said, .{ .ignore_unknown_fields = true }) catch |err| if (err == error.OutOfMemory) error.OutOfMemory else why.fail("can't read {s}: {t}", .{ url, err });
}

fn join(a: std.mem.Allocator, parts: []const []const u8) error{OutOfMemory}![]const u8 {
    return std.mem.join(a, "/", parts);
}
