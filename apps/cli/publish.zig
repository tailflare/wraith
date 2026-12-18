//! `wraith publish`'s uploads to the site. So far only from GitHub Actions, by trusted publishing: the workflow's
//! OIDC token says which repo and workflow it is, and the site publishes for the account they're added to.

const std = @import("std");
const os = @import("lib_os");
const Sdk = @import("sdk.zig");

/// Where it uploads unless `--site` says.
pub const site = "https://wraith.io";

/// What GitHub's token has to be for, whichever site it goes to.
const audience = "https%3A%2F%2Fwraith.io";

pub const Uploads = struct {
    s: Sdk,
    site: []const u8,
    client: std.http.Client,

    /// Null if it can't, having said why.
    pub fn init(s: Sdk, to: []const u8) !?Uploads {
        if (try os.process.envAlloc(s.a, "ACTIONS_ID_TOKEN_REQUEST_URL") == null) {
            try s.wrong.writeAll("wraith publish only works in GitHub Actions so far, in a job with id-token: write\n");
            return null;
        }
        return .{ .s = s, .site = to, .client = .{ .allocator = s.a, .io = s.io } };
    }

    pub fn deinit(u: *Uploads) void {
        u.client.deinit();
    }

    /// Its `.wrp`, then its symbols. One the site has already is left as it is. False if either failed, having said why.
    pub fn upload(u: *Uploads, p: Sdk.Packed) !bool {
        const Done = struct { id: []const u8 = "", version: []const u8 = "", status: []const u8 = "", warnings: []const []const u8 = &.{}, already: bool = false, @"error": ?[]const u8 = null };
        const done = try u.post(Done, "/api/publish", p.wrp) orelse return false;
        const status = if (std.mem.eql(u8, done.status, "published")) "published" else "waiting for review";
        try u.s.out.print("{s} {s} is {s}{s}\n", .{ done.id, done.version, if (done.already) "already " else "", status });
        for (done.warnings) |w| try u.s.out.print("warning: {s}\n", .{w});
        if (done.already) return true;
        const symbols = p.symbols orelse return true;
        const path = try std.fmt.allocPrint(u.s.a, "/api/publish/symbols?plugin={s}&version={s}", .{ p.id, p.version });
        _ = try u.post(struct { @"error": ?[]const u8 = null }, path, symbols) orelse return false;
        try u.s.out.print("{s} {s}'s symbols are uploaded\n", .{ p.id, p.version });
        return true;
    }

    /// The site's answer, or null if it refused, having said why. Each gets a new token, as they only last minutes.
    fn post(u: *Uploads, comptime T: type, path: []const u8, body: []const u8) !?T {
        const key = try u.token() orelse return null;
        const url = try std.mem.concat(u.s.a, u8, &.{ u.site, path });
        var answer: std.Io.Writer.Allocating = .init(u.s.a);
        const result = u.client.fetch(.{
            .location = .{ .url = url },
            .method = .POST,
            .payload = body,
            .headers = .{ .content_type = .{ .override = "application/octet-stream" } },
            .extra_headers = &.{.{ .name = "Authorization", .value = try std.fmt.allocPrint(u.s.a, "Bearer {s}", .{key}) }},
            .response_writer = &answer.writer,
        }) catch |err| {
            try u.s.wrong.print("can't reach {s}: {t}\n", .{ url, err });
            return null;
        };
        const said = std.json.parseFromSliceLeaky(T, u.s.a, answer.written(), .{ .ignore_unknown_fields = true }) catch {
            try u.s.wrong.print("{s} answered {d}: {s}\n", .{ url, @backingInt(result.status), answer.written() });
            return null;
        };
        if (result.status != .ok) {
            try u.s.wrong.print("{s} answered {d}: {s}\n", .{ url, @backingInt(result.status), said.@"error" orelse answer.written() });
            return null;
        }
        return said;
    }

    /// GitHub's OIDC token for the running job. Null if it can't be had, having said why.
    fn token(u: *Uploads) !?[]const u8 {
        const a = u.s.a;
        const from = try os.process.envAlloc(a, "ACTIONS_ID_TOKEN_REQUEST_URL") orelse unreachable;
        const key = try os.process.envAlloc(a, "ACTIONS_ID_TOKEN_REQUEST_TOKEN") orelse {
            try u.s.wrong.writeAll("GitHub gave no ACTIONS_ID_TOKEN_REQUEST_TOKEN. The job needs id-token: write\n");
            return null;
        };
        var answer: std.Io.Writer.Allocating = .init(a);
        const result = u.client.fetch(.{
            .location = .{ .url = try std.fmt.allocPrint(a, "{s}&audience={s}", .{ from, audience }) },
            .extra_headers = &.{.{ .name = "Authorization", .value = try std.fmt.allocPrint(a, "bearer {s}", .{key}) }},
            .response_writer = &answer.writer,
        }) catch |err| {
            try u.s.wrong.print("can't get a token from GitHub: {t}\n", .{err});
            return null;
        };
        if (result.status != .ok) {
            try u.s.wrong.print("GitHub answered {d} for a token: {s}\n", .{ @backingInt(result.status), answer.written() });
            return null;
        }
        const said = std.json.parseFromSliceLeaky(struct { value: []const u8 }, a, answer.written(), .{ .ignore_unknown_fields = true }) catch {
            try u.s.wrong.print("GitHub's token isn't as expected: {s}\n", .{answer.written()});
            return null;
        };
        return said.value;
    }
};
