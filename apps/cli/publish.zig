//! `wraith publish`: checks and uploads to the site, as drafts of who's signed in, or from GitHub Actions by trusted publishing.

const std = @import("std");
const os = @import("lib_os");
const installing = @import("shared_install");
const Sdk = @import("sdk.zig");

/// Where it uploads unless `--site` says.
pub const site = "https://wraith.io";

/// What GitHub's token has to be for, whichever site it goes to.
const audience = "https%3A%2F%2Fwraith.io";

/// What's asked of the site before building.
pub const Plan = struct {
    id: []const u8,
    version: []const u8,
    author: ?[]const u8,
    apiLevel: u32,
};

pub const Checked = enum { new, already, refused };

/// Who it uploads as.
pub const As = union(enum) {
    /// No one: it builds and packs, but never talks to the site.
    simulate,

    /// The GitHub Actions job it's in.
    oidc,

    /// This PC's sign in, by its token.
    signed_in: []const u8,
};

pub const Uploads = struct {
    s: Sdk,
    site: []const u8,
    client: std.http.Client,

    as: As,

    /// Whether any's a draft, to be published on the site.
    drafted: bool = false,

    /// Null if it can't, having said why.
    pub fn init(s: Sdk, to: []const u8, how: enum { simulate, oidc, signed_in }) !?Uploads {
        const as: As = switch (how) {
            .simulate => .simulate,
            .oidc => as: {
                if (try os.process.envAlloc(s.a, "ACTIONS_ID_TOKEN_REQUEST_URL") != null) break :as .oidc;
                try s.wrong.writeAll("--oidc only works in GitHub Actions, in a job with id-token: write\n");
                return null;
            },
            .signed_in => .{ .signed_in = (try os.credentials.read(s.a, try installing.signInName(s.a, to)) orelse {
                try s.wrong.print("You aren't signed in to {s}. Sign in with wraith sign-in, or use --oidc in GitHub Actions\n", .{to});
                return null;
            }).secret },
        };
        return .{ .s = s, .site = to, .client = .{ .allocator = s.a, .io = s.io }, .as = as };
    }

    pub fn deinit(u: *Uploads) void {
        u.client.deinit();
    }

    /// Opens the page to publish drafts on, if there are any.
    pub fn finish(u: *Uploads) !void {
        if (!u.drafted) return;
        const page = try std.fmt.allocPrint(u.s.a, "{s}/publish", .{u.site});
        try u.s.out.print("Publish it on {s}\n", .{page});
        os.process.open(u.s.a, page) catch {};
    }

    /// Whether the site would take it, before it's built. Refused says why.
    pub fn check(u: *Uploads, p: Plan) !Checked {
        if (u.as == .simulate) {
            // What can be known without the site. Any version, so 0.0.0 examples can't go out but are packed
            if (p.author == null) {
                try u.s.wrong.print("{s}: it has no author. Set it to the account publishing it\n", .{p.id});
                return .refused;
            }
            return .new;
        }
        const Said = struct { already: bool = false, status: ?[]const u8 = null, @"error": ?[]const u8 = null };
        const body = try std.json.Stringify.valueAlloc(u.s.a, p, .{});
        const said = try u.post(Said, "/api/publish/check", body, "application/json") orelse return .refused;
        if (!said.already) return .new;
        try u.s.out.print("{s} {s} is already {s}\n", .{ p.id, p.version, statusText(said.status orelse "") });
        return .already;
    }

    /// Its `.wrp`. One the site has already is left as it is. False if it failed, having said why.
    pub fn upload(u: *Uploads, p: Sdk.Packed) !bool {
        if (u.as == .simulate) {
            try u.s.out.print("{s} {s} would be uploaded to {s}\n", .{ p.id, p.version, u.site });
            return true;
        }
        const Done = struct { id: []const u8 = "", version: []const u8 = "", status: []const u8 = "", warnings: []const []const u8 = &.{}, already: bool = false, @"error": ?[]const u8 = null };
        const done = try u.post(Done, "/api/publish", p.wrp, "application/octet-stream") orelse return false;
        try u.s.out.print("{s} {s} is {s}{s}\n", .{ done.id, done.version, if (done.already) "already " else "", statusText(done.status) });
        if (std.mem.eql(u8, done.status, "draft")) u.drafted = true;
        for (done.warnings) |w| try u.s.out.print("warning: {s}\n", .{w});
        return true;
    }

    fn statusText(status: []const u8) []const u8 {
        if (std.mem.eql(u8, status, "published")) return "published";
        return if (std.mem.eql(u8, status, "draft")) "uploaded as a draft" else "waiting for review";
    }

    /// The site's answer, or null if it refused, having said why. Each of a job's gets a new token, as they only last minutes.
    fn post(u: *Uploads, comptime T: type, path: []const u8, body: []const u8, content_type: []const u8) !?T {
        const key = switch (u.as) {
            .simulate => unreachable,
            .oidc => try u.token() orelse return null,
            .signed_in => |t| t,
        };
        const url = try std.mem.concat(u.s.a, u8, &.{ u.site, path });
        var answer: std.Io.Writer.Allocating = .init(u.s.a);
        const result = u.client.fetch(.{
            .location = .{ .url = url },
            .method = .POST,
            .payload = body,
            .headers = .{ .content_type = .{ .override = content_type } },
            .extra_headers = &.{.{ .name = "Authorization", .value = try std.fmt.allocPrint(u.s.a, "Bearer {s}", .{key}) }},
            .response_writer = &answer.writer,
            .keep_alive = false,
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
            .keep_alive = false,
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
