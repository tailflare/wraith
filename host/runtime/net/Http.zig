//! `Wraith.Http`, over `lib_http`, for one plugin.

const std = @import("std");
const http = @import("lib_http");
const os = @import("lib_os");
const usage = @import("lib_usage");
const wraith = @import("wraith");
const rt = @import("skry_rt_zig");
const Files = @import("../files/Files.zig");
const jobs = @import("../jobs.zig");
const Tasks = @import("../Tasks.zig");
const W = wraith.Wraith;
const Skry = wraith.Skry;
const skry = wraith.skry;

const Http = @This();
const Allocator = std.mem.Allocator;
const Error = W.HttpError.Error;
const Answered = skry.Result(W.HttpError, W.HttpAnswer);
const gpa = usage.heap.named("http");

tasks: *Tasks,
files: *Files,

lock: os.sync.Mutex = .{},

/// Opened by the first request.
session: ?http.Session = null,

/// Once its tasks are done.
pub fn deinit(h: *Http) void {
    if (h.session) |*s| s.close();
}

pub fn fetch(h: *Http, request: W.HttpRequest) Error!W.HttpAnswer {
    return jobs.wait(h.tasks, Error, h.fetchAsync(request));
}

pub fn fetchAsync(h: *Http, request: W.HttpRequest) Skry.Promise(Answered) {
    return jobs.stoppable(h.tasks, Answered, null, .{ h, request }, struct {
        fn run(x: *Http, given: W.HttpRequest, held: Allocator) Answered {
            return .from(x.ask(given, null, held));
        }
    }.run);
}

pub fn download(h: *Http, request: W.HttpRequest, to: W.FilesFrom, path: []const u8, progress: W.Progress) Error!W.HttpAnswer {
    return jobs.wait(h.tasks, Error, h.downloadAsync(request, to, path, progress));
}

pub fn downloadAsync(h: *Http, request: W.HttpRequest, to: W.FilesFrom, path: []const u8, progress: W.Progress) Skry.Promise(Answered) {
    return jobs.stoppable(h.tasks, Answered, null, .{ h, request, Into{ .from = to, .path = path, .progress = progress } }, struct {
        fn run(x: *Http, given: W.HttpRequest, into: Into, held: Allocator) Answered {
            return .from(x.ask(given, into, held));
        }
    }.run);
}

const Into = struct { from: W.FilesFrom, path: []const u8, progress: W.Progress };

fn opened(h: *Http) error{Failed}!*const http.Session {
    h.lock.lock();
    defer h.lock.unlock();
    if (h.session == null) h.session = try .open();
    return &h.session.?;
}

/// What the answer points at is in `held`.
fn ask(h: *Http, request: W.HttpRequest, into: ?Into, held: Allocator) Error!W.HttpAnswer {
    const r = h.tasks.runtime;
    const session = h.opened() catch return rt.explain(r, error.Failed, "WinHTTP can't be started", .{});
    var arena: std.heap.ArenaAllocator = .init(gpa);
    defer arena.deinit();
    const a = arena.allocator();
    var call: http.Call = .init(session, h.tasks.fibers.io(), a, asked(a, request) catch return rt.explain(r, error.Failed, "out of memory", .{}));
    defer call.deinit();
    call.open() catch |err| return h.explained(&call, err);
    if (into) |x| try h.save(&call, x);
    return answer(&call, if (into == null) held else null, held) catch |err| h.explained(&call, err);
}

fn asked(a: Allocator, r: W.HttpRequest) error{OutOfMemory}!http.Request {
    const given = r.headers.slice();
    const headers = try a.alloc(http.Header, given.len + 1);
    var has_agent = false;
    for (given, headers[0..given.len]) |h, *to| {
        to.* = .{ .name = h.name.slice(), .value = h.value.slice() };
        has_agent = has_agent or std.ascii.eqlIgnoreCase(to.name, "User-Agent");
    }
    // Some sites turn away what doesn't say
    headers[given.len] = .{ .name = "User-Agent", .value = "Wraith" };
    return .{
        .url = r.url.slice(),
        .method = r.method.slice(),
        .headers = headers[0 .. given.len + @intFromBool(!has_agent)],
        .body = r.body.slice(),
        .timeout = r.timeout,
    };
}

/// With all of the body, in `body`, unless it's gone elsewhere.
fn answer(call: *http.Call, body: ?Allocator, held: Allocator) http.Error!W.HttpAnswer {
    const headers = try held.alloc(W.HttpHeader, call.headers.len);
    for (call.headers, headers) |h, *to| to.* = .{ .name = .from(try held.dupe(u8, h.name)), .value = .from(try held.dupe(u8, h.value)) };
    return .{
        .status = call.status,
        .url = .from(try held.dupe(u8, call.url)),
        .headers = .from(headers),
        .body = .from(if (body) |a| try all(call, a) else ""),
    };
}

fn all(call: *http.Call, held: Allocator) http.Error![]const u8 {
    if (call.size != null) return call.readAll(held);
    // It grows, and what's outgrown would stay
    const whole = try call.readAll(gpa);
    defer gpa.free(whole);
    return held.dupe(u8, whole);
}

fn save(h: *Http, call: *http.Call, into: Into) Error!void {
    const r = h.tasks.runtime;
    if (!call.isSuccess()) return rt.explain(r, error.NoFile, "{s} answered {d}", .{ call.host, call.status });
    const file = h.files.create(into.from, into.path) catch |err| return h.unwritten(err);
    defer file.drop();
    const part = gpa.alloc(u8, 256 << 10) catch return rt.explain(r, error.Failed, "out of memory", .{});
    defer gpa.free(part);
    while (true) {
        if (into.progress.table != null) into.progress.set(call.got, call.size);
        const n = call.read(part) catch |err| return h.explained(call, err);
        if (n == 0) break;
        file.write(part[0..n]) catch |err| return h.unwritten(err);
    }
    file.finish() catch |err| return h.unwritten(err);
}

/// As what `Files` said of `err`.
fn unwritten(h: *Http, err: anyerror) Error {
    const r = h.tasks.runtime;
    // It's gone once another's said
    const why = gpa.dupe(u8, rt.explanation(r, err)) catch return error.CantWrite;
    defer gpa.free(why);
    return if (why.len > 0) rt.explain(r, error.CantWrite, "{s}", .{why}) else rt.explain(r, error.CantWrite, "{t}", .{err});
}

fn explained(h: *Http, call: *const http.Call, err: http.Error) Error {
    const as: Error = switch (err) {
        error.InvalidUrl, error.InvalidMethod, error.InvalidHeader => error.InvalidRequest,
        error.NotFound, error.Unreachable, error.BadCertificate => error.Unreachable,
        error.TimedOut => error.TimedOut,
        error.OutOfMemory, error.Canceled, error.CutShort, error.Failed => error.Failed,
    };
    return rt.explain(h.tasks.runtime, as, "{f}", .{call.explain(err)});
}

const tests = struct {
    const testing = std.testing;
    const Harness = @import("../Harness.zig");

    /// A plugin's, with a site on this PC and a folder.
    const Trial = struct {
        h: Harness,
        site: http.tests.TestSite,
        tmp: testing.TmpDir,
        folder: []const u8,
        files: Files,
        it: Http,
        arena: std.heap.ArenaAllocator,

        fn init(t: *Trial) !void {
            t.arena = .init(testing.allocator);
            errdefer t.arena.deinit();
            t.tmp = testing.tmpDir(.{});
            errdefer t.tmp.cleanup();
            t.folder = try t.tmp.dir.realPathFileAlloc(testing.io, ".", t.arena.allocator());
            try t.h.init(true);
            errdefer t.h.deinit();
            const p = &t.h.plugins[0];
            t.files = .{ .tasks = &p.tasks, .things = &p.things, .id = "test", .folder = t.folder, .about = null };
            t.it = .{ .tasks = &p.tasks, .files = &t.files };
            try t.site.start(testing.io);
        }

        fn deinit(t: *Trial) void {
            t.it.deinit();
            t.site.stop();
            t.h.deinit();
            t.tmp.cleanup();
            t.arena.deinit();
        }

        fn link(t: *Trial, path: []const u8) !skry.String {
            return .from(try t.site.link(t.arena.allocator(), path));
        }
    };

    test "a plugin fetches what's at a link, whatever its status" {
        var t: Trial = undefined;
        try t.init();
        defer t.deinit();
        const h: W.Http = .from(&t.it);
        const got = try h.fetch(.{ .url = try t.link("/moved") });
        try testing.expectEqual(200, got.status);
        try testing.expectEqualStrings("hello", got.body.slice());
        try testing.expectEqualStrings((try t.link("/hello")).slice(), got.url.slice());
        try testing.expect(std.mem.find(u8, t.site.last.items, "User-Agent: Wraith\r\n") != null);
        try testing.expectEqual(404, (try h.fetch(.{ .url = try t.link("/none") })).status);

        const headers = [_]W.HttpHeader{.{ .name = .from("user-agent"), .value = .from("Mine") }};
        _ = try h.fetch(.{ .url = try t.link("/hello"), .method = .from("POST"), .headers = .from(&headers), .body = .from("sent") });
        try testing.expect(std.mem.find(u8, t.site.last.items, "Wraith") == null);
        try testing.expectStringEndsWith(t.site.last.items, "\r\n\r\nsent");

        try testing.expectError(error.InvalidRequest, h.fetch(.{ .url = .from("example.com") }));
        try testing.expectEqualStrings("\"example.com\" isn't a whole http or https link", rt.explanation(t.it.tasks.runtime, error.InvalidRequest));
    }

    const Told = struct {
        done: u64 = 0,
        total: ?u64 = null,

        pub fn set(x: *Told, done: u64, total: ?u64) void {
            x.done = done;
            x.total = total;
        }

        pub fn drop(_: *Told) void {}
    };

    test "a download is a file once all of it has come, and none if it didn't" {
        var t: Trial = undefined;
        try t.init();
        defer t.deinit();
        const h: W.Http = .from(&t.it);
        var told: Told = .{};
        const got = try h.download(.{ .url = try t.link("/big") }, .plugin, "in/big.bin", .from(&told));
        try testing.expectEqual(200, got.status);
        try testing.expectEqual(http.tests.TestSite.big, told.done);
        try testing.expectEqual(http.tests.TestSite.big, told.total);
        try testing.expectEqual(http.tests.TestSite.big, (try t.files.info(.plugin, "in/big.bin")).size);

        try testing.expectError(error.NoFile, h.download(.{ .url = try t.link("/none") }, .plugin, "none.bin", .none));
        try testing.expectError(error.Failed, h.download(.{ .url = try t.link("/short") }, .plugin, "short.bin", .none));
        try testing.expectError(error.CantWrite, h.download(.{ .url = try t.link("/hello") }, .plugin, "../out.bin", .none));
        for ([_][]const u8{ "none.bin", "short.bin" }) |name| try testing.expectError(error.NotFound, t.files.info(.plugin, name));
    }

    test "one that's cancelled lets go of the site at once" {
        var t: Trial = undefined;
        try t.init();
        defer t.deinit();
        const h: W.Http = .from(&t.it);
        const p = h.fetchAsync(.{ .url = try t.link("/late"), .timeout = 60_000 });
        os.thread.sleepMs(100);
        const began = os.time.nanos();
        _ = p.cancel();
        t.it.tasks.wait();
        try testing.expect(os.time.nanos() - began < 10 * std.time.ns_per_s);
    }

    test "unloading a plugin ends what it asked for" {
        var t: Trial = undefined;
        try t.init();
        defer t.deinit();
        const h: W.Http = .from(&t.it);
        const p = h.fetchAsync(.{ .url = try t.link("/late"), .timeout = 60_000 });
        defer p.drop();
        os.thread.sleepMs(100);
        const began = os.time.nanos();
        t.it.tasks.cancel();
        t.it.tasks.wait();
        try testing.expect(os.time.nanos() - began < 10 * std.time.ns_per_s);
    }
};

test {
    _ = tests;
}
