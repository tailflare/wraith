//! Wraith's releases, laid out by `pack` and served by repo.wraith.io:
//!
//! - `latest.json`: the newest version. Unsigned, like `current.json`, as they only say which to read.
//! - `current.json`: the version everyone gets, set by the site. A newer one is staged, for early access.
//! - `<version>/release.json`: a `Release`, signed by `release.json.sig`.
//! - `<version>/`: its files.

const std = @import("std");
const build_info = @import("build_info");
const current = @import("current.zig");
const keys = @import("keys.zig");
const fetch = @import("fetch.zig");
const Why = @import("Why.zig");

pub const Error = Why.Error;

pub const Source = struct {
    /// Or a folder, as in tests.
    url: []const u8 = build_info.releases,

    key: []const u8 = build_info.releases_key,

    /// Counts framework downloads, unless `url` is a folder.
    site: []const u8 = build_info.site,

    /// Who's downloading, which the site counts apart.
    by: By = .daemon,
};

pub const By = enum { daemon, setup };

/// `latest.json` or `current.json`.
pub const Pointer = struct { version: []const u8 };

pub const Which = enum {
    /// What everyone gets.
    current,

    /// Staged ones too, for early access.
    newest,
};

pub const Release = struct {
    version: []const u8,

    /// An install has it in `versions\<version>`.
    framework: File,

    /// Its `.pdb` files, at the same paths.
    symbols: File,

    /// The docs the site shows.
    docs: File,

    /// What plugins build against. `wraith sdk` downloads it for versions other than the install's.
    sdk: File,

    /// The sorted ids of built-in plugins, which the site reserves. Their `plugin.json`s are in `plugins/<id>.json`.
    builtins: []const []const u8,

    /// It only loads plugins for that level. 0 in old releases.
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
pub const current_name = "current.json";
pub const release_name = "release.json";
pub const signature_name = "release.json.sig";

pub const Progress = fetch.Progress;

/// `a` is an arena, here and below.
pub fn find(a: std.mem.Allocator, io: std.Io, source: Source, which: Which, why: *Why) Error![]const u8 {
    const url = try join(a, &.{ source.url, if (which == .current) current_name else latest_name });
    const version = (try parse(Pointer, a, try fetch.text(a, io, url, why), url, why)).version;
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

/// Deletes it if its size or hash is wrong.
pub fn download(a: std.mem.Allocator, io: std.Io, source: Source, version: []const u8, file: File, to: []const u8, progress: Progress, why: *Why) Error!void {
    try fetch.download(a, io, try join(a, &.{ source.url, version, file.name }), file.size, file.sha256, to, progress, why);
}

/// Like `download`, but through the site, so it's counted.
pub fn downloadFramework(a: std.mem.Allocator, io: std.Io, source: Source, r: Release, to: []const u8, progress: Progress, why: *Why) Error!void {
    const url = try frameworkUrl(a, source, r);
    try fetch.download(a, io, url, r.framework.size, r.framework.sha256, to, progress, why);
}

fn frameworkUrl(a: std.mem.Allocator, source: Source, r: Release) error{OutOfMemory}![]const u8 {
    if (!std.mem.startsWith(u8, source.url, "https://")) return join(a, &.{ source.url, r.version, r.framework.name });
    return std.fmt.allocPrint(a, "{s}/wraith/{s}/download?source={t}", .{ source.site, r.version, source.by });
}

fn parse(comptime T: type, a: std.mem.Allocator, said: []const u8, url: []const u8, why: *Why) Error!T {
    return std.json.parseFromSliceLeaky(T, a, said, .{ .ignore_unknown_fields = true }) catch |err| if (err == error.OutOfMemory) error.OutOfMemory else why.fail("can't read {s}: {t}", .{ url, err });
}

fn join(a: std.mem.Allocator, parts: []const []const u8) error{OutOfMemory}![]const u8 {
    return std.mem.join(a, "/", parts);
}

const tests = struct {
    test frameworkUrl {
        var arena: std.heap.ArenaAllocator = .init(std.testing.allocator);
        defer arena.deinit();
        const file: File = .{ .name = "framework-1.2.0.zip", .sha256 = "", .size = 0 };
        const r: Release = .{ .version = "1.2.0", .framework = file, .symbols = file, .docs = file, .sdk = file, .builtins = &.{} };
        const web: Source = .{ .url = "https://repo.example.com/wraith", .site = "https://example.com", .by = .setup };
        try std.testing.expectEqualStrings("https://example.com/wraith/1.2.0/download?source=setup", try frameworkUrl(arena.allocator(), web, r));
        try std.testing.expectEqualStrings("C:/site/1.2.0/framework-1.2.0.zip", try frameworkUrl(arena.allocator(), .{ .url = "C:/site" }, r));
    }
};

test {
    _ = tests;
}
