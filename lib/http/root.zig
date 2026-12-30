//! HTTP through WinHTTP, so with the player's proxy and Windows' certificates. It waits through a `std.Io`, so a task's thread is free meanwhile.

const std = @import("std");
const os = @import("lib_os");
const sys = os.sys;
const H = sys.Win32.Networking.WinHttp;

const Allocator = std.mem.Allocator;
const Event = std.Io.Event;

pub const Header = struct { name: []const u8, value: []const u8 };

pub const Request = struct {
    url: []const u8,
    method: []const u8 = "GET",
    headers: []const Header = &.{},
    body: []const u8 = "",

    /// How many ms nothing can arrive for.
    timeout: u32 = 30_000,
};

pub const Error = error{
    OutOfMemory,
    Canceled,
    InvalidUrl,
    InvalidMethod,
    InvalidHeader,
    NotFound,
    Unreachable,
    BadCertificate,
    TimedOut,

    /// It ended before all of it came.
    CutShort,

    Failed,
};

const Fns = struct {
    WinHttpOpen: H.WinHttpOpen_fn,
    WinHttpCloseHandle: H.WinHttpCloseHandle_fn,
    WinHttpCrackUrl: H.WinHttpCrackUrl_fn,
    WinHttpConnect: H.WinHttpConnect_fn,
    WinHttpOpenRequest: H.WinHttpOpenRequest_fn,
    WinHttpSetOption: H.WinHttpSetOption_fn,
    WinHttpSetTimeouts: H.WinHttpSetTimeouts_fn,
    WinHttpSetStatusCallback: H.WinHttpSetStatusCallback_fn,
    WinHttpAddRequestHeaders: H.WinHttpAddRequestHeaders_fn,
    WinHttpSendRequest: H.WinHttpSendRequest_fn,
    WinHttpWriteData: H.WinHttpWriteData_fn,
    WinHttpReceiveResponse: H.WinHttpReceiveResponse_fn,
    WinHttpQueryHeaders: H.WinHttpQueryHeaders_fn,
    WinHttpQueryOption: H.WinHttpQueryOption_fn,
    WinHttpReadData: H.WinHttpReadData_fn,
};

/// Shares connections between requests. Any thread.
pub const Session = struct {
    fns: Fns,
    handle: *anyopaque,

    pub fn open() error{Failed}!Session {
        // Mod loaders put one of their own beside the game
        const base = os.module.systemBase("winhttp.dll") catch return error.Failed;
        var fns: Fns = undefined;
        inline for (@typeInfo(Fns).@"struct".field_names) |name| {
            @field(fns, name) = @ptrFromInt(os.module.findExport(base, name) orelse return error.Failed);
        }
        const handle = fns.WinHttpOpen(null, .WINHTTP_ACCESS_TYPE_AUTOMATIC_PROXY, null, null, H.WINHTTP_FLAG_ASYNC) orelse return error.Failed;
        return .{ .fns = fns, .handle = handle };
    }

    /// After every request on it.
    pub fn close(s: *const Session) void {
        _ = s.fns.WinHttpCloseHandle(s.handle);
    }
};

/// A request and its answer, for one task at a time. It can't move once it's opened.
pub const Call = struct {
    /// It outlasts this.
    session: *const Session,

    io: std.Io,

    /// What's allocated is freed with it, so it's an arena.
    a: Allocator,

    asked: Request,
    connection: ?*anyopaque = null,
    request: ?*anyopaque = null,

    /// Set as the last thing asked of it is done.
    done: Event = .unset,

    /// Set as nothing more is heard of it.
    closed: Event = .unset,

    /// What the last thing gave, or why it failed.
    length: u32 = 0,
    code: u32 = 0,

    /// What's wrong with the certificate.
    problems: u32 = 0,

    host: []const u8 = "",
    status: u16 = 0,

    /// Where it came from, past any redirects.
    url: []const u8 = "",

    headers: []const Header = &.{},

    /// How long the body is, if that's known.
    size: ?u64 = null,

    /// How much of it has been read.
    got: u64 = 0,

    /// The biggest body WinHTTP takes whole.
    most_at_once: usize = std.math.maxInt(u32),

    pub fn init(session: *const Session, io: std.Io, a: Allocator, asked: Request) Call {
        return .{ .session = session, .io = io, .a = a, .asked = asked };
    }

    /// Always call it, even once something failed.
    pub fn deinit(c: *Call) void {
        const f = &c.session.fns;
        if (c.request) |r| {
            _ = f.WinHttpCloseHandle(r);
            // It can still write to what it was given till then
            c.closed.waitUncancelable(c.io);
        }
        if (c.connection) |x| _ = f.WinHttpCloseHandle(x);
    }

    /// Sends it and waits for the answer's headers.
    pub fn open(c: *Call) Error!void {
        const f = &c.session.fns;
        const at = try c.connect();
        const verb = try c.methodOf();
        c.request = f.WinHttpOpenRequest(c.connection.?, verb, at.path, null, null, null, .{
            .WINHTTP_FLAG_SECURE = at.is_secure,
            .WINHTTP_FLAG_ESCAPE_DISABLE = true,
            .WINHTTP_FLAG_ESCAPE_DISABLE_QUERY = true,
        }) orelse return c.lastError();
        // From here on it's told as the request closes
        var context = @intFromPtr(c);
        const heard: ?H.WINHTTP_STATUS_CALLBACK = f.WinHttpSetStatusCallback(c.request.?, hear, H.WINHTTP_CALLBACK_FLAG_ALL_NOTIFICATIONS, 0);
        if (@intFromPtr(heard) == std.math.maxInt(usize) or !sys.ok(f.WinHttpSetOption(c.request, H.WINHTTP_OPTION_CONTEXT_VALUE, &context, @sizeOf(usize)))) {
            const err = c.lastError();
            _ = f.WinHttpSetStatusCallback(c.request.?, null, 0, 0);
            _ = f.WinHttpCloseHandle(c.request.?);
            c.request = null;
            return err;
        }
        try c.setUp();
        const is_whole = c.asked.body.len <= c.most_at_once;
        const body: ?*anyopaque = if (is_whole and c.asked.body.len > 0) @constCast(c.asked.body.ptr) else null;
        const size: u32 = if (is_whole) @intCast(c.asked.body.len) else H.WINHTTP_IGNORE_REQUEST_TOTAL_LENGTH;
        if (!is_whole) try c.addHeader("Content-Length", try std.fmt.allocPrint(c.a, "{d}", .{c.asked.body.len}));
        while (true) {
            c.done.reset();
            _ = try c.wait(f.WinHttpSendRequest(c.request.?, null, 0, body, if (is_whole) size else 0, size, context));
            if (!is_whole) try c.writeAll(c.asked.body);
            c.done.reset();
            _ = c.wait(f.WinHttpReceiveResponse(c.request.?, null)) catch |err| {
                if (c.code == H.ERROR_WINHTTP_RESEND_REQUEST) continue;
                return err;
            };
            break;
        }
        try c.readHead();
    }

    fn writeAll(c: *Call, body: []const u8) Error!void {
        var left = body;
        while (left.len > 0) {
            c.done.reset();
            const part: u32 = @intCast(@min(left.len, c.most_at_once, 1 << 30));
            const n = try c.wait(c.session.fns.WinHttpWriteData(c.request.?, @constCast(left.ptr), part, null));
            if (n == 0) return error.CutShort;
            left = left[n..];
        }
    }

    /// The next of the body, 0 once it's over.
    pub fn read(c: *Call, into: []u8) Error!usize {
        c.done.reset();
        const n = try c.wait(c.session.fns.WinHttpReadData(c.request.?, into.ptr, @intCast(@min(into.len, 1 << 30)), null));
        c.got += n;
        if (n == 0) if (c.size) |size| if (c.got < size) return error.CutShort;
        return n;
    }

    /// The rest of the body, in `a`.
    pub fn readAll(c: *Call, a: Allocator) Error![]u8 {
        var out: std.ArrayList(u8) = .empty;
        errdefer out.deinit(a);
        if (c.size) |size| try out.ensureTotalCapacityPrecise(a, std.math.cast(usize, size - c.got) orelse return error.OutOfMemory);
        while (true) {
            // Once it's full, whether it's over
            var past: [1]u8 = undefined;
            const is_full = c.size != null and out.items.len == out.capacity;
            if (!is_full) try out.ensureUnusedCapacity(a, if (c.size == null) 64 << 10 else 1);
            const n = try c.read(if (is_full) &past else out.unusedCapacitySlice());
            if (n == 0) return out.toOwnedSlice(a);
            if (is_full) return error.Failed;
            out.items.len += n;
        }
    }

    /// Whether the site said it went well.
    pub fn isSuccess(c: *const Call) bool {
        return c.status / 100 == 2;
    }

    /// `err`, in words.
    pub fn explain(c: *const Call, err: Error) Explained {
        return .{ .of = c, .err = err };
    }

    pub const Explained = struct {
        of: *const Call,
        err: Error,

        pub fn format(x: Explained, w: *std.Io.Writer) std.Io.Writer.Error!void {
            const c = x.of;
            switch (x.err) {
                error.OutOfMemory => try w.writeAll("out of memory"),
                error.Canceled => try w.writeAll("cancelled"),
                error.InvalidUrl => try w.print("\"{s}\" isn't a whole http or https link", .{c.asked.url}),
                error.InvalidMethod => try w.print("\"{s}\" isn't a method", .{c.asked.method}),
                error.InvalidHeader => try w.writeAll("a header's name or value has what it can't, like a line break"),
                error.NotFound => try w.print("there's no site called {s}", .{c.host}),
                error.Unreachable => try w.print("can't connect to {s}", .{c.host}),
                error.BadCertificate => try w.print("{s}'s certificate {s}", .{ c.host, problem(c.problems) }),
                error.TimedOut => try w.print("nothing came from {s} for {d} ms", .{ c.host, c.asked.timeout }),
                error.CutShort => if (c.size) |size| try w.print("{s} stopped after {d} of {d} bytes", .{ c.host, c.got, size }) else try w.print("{s} stopped partway", .{c.host}),
                error.Failed => try w.print("WinHTTP's error {d}", .{c.code}),
            }
        }

        fn problem(p: u32) []const u8 {
            if (p & H.WINHTTP_CALLBACK_STATUS_FLAG_CERT_DATE_INVALID != 0) return "is out of date";
            if (p & H.WINHTTP_CALLBACK_STATUS_FLAG_CERT_CN_INVALID != 0) return "is for another site";
            if (p & H.WINHTTP_CALLBACK_STATUS_FLAG_CERT_REVOKED != 0) return "was revoked";
            if (p & H.WINHTTP_CALLBACK_STATUS_FLAG_INVALID_CA != 0) return "is from someone Windows doesn't trust";
            return "isn't good";
        }
    };

    const At = struct { path: [:0]const u16, is_secure: bool };

    fn connect(c: *Call) Error!At {
        const f = &c.session.fns;
        const url = try sys.wide(c.a, c.asked.url) orelse return error.InvalidUrl;
        var parts: H.URL_COMPONENTS = std.mem.zeroes(H.URL_COMPONENTS);
        parts.dwStructSize = @sizeOf(H.URL_COMPONENTS);
        // It points into the link for those with a length
        parts.dwHostNameLength = std.math.maxInt(u32);
        parts.dwUrlPathLength = std.math.maxInt(u32);
        parts.dwExtraInfoLength = std.math.maxInt(u32);
        if (std.mem.findScalar(u16, url, 0) != null or !sys.ok(f.WinHttpCrackUrl(url, 0, 0, &parts))) return error.InvalidUrl;
        const is_secure = parts.nScheme == .WINHTTP_INTERNET_SCHEME_HTTPS;
        if (parts.dwHostNameLength == 0 or (!is_secure and parts.nScheme != .WINHTTP_INTERNET_SCHEME_HTTP)) return error.InvalidUrl;
        const host = try c.a.dupeSentinel(u16, partOf(parts.lpszHostName, parts.dwHostNameLength), 0);
        c.host = try textOf(c.a, host);
        c.connection = f.WinHttpConnect(c.session.handle, host, parts.nPort, 0) orelse return c.lastError();
        const path = try textOf(c.a, partOf(parts.lpszUrlPath, parts.dwUrlPathLength));
        const rest = try textOf(c.a, partOf(parts.lpszExtraInfo, parts.dwExtraInfoLength));
        return .{ .path = (try sys.wide(c.a, try targetOf(c.a, path, rest))).?, .is_secure = is_secure };
    }

    fn methodOf(c: *Call) Error![:0]const u16 {
        if (!isToken(c.asked.method)) return error.InvalidMethod;
        return (try sys.wide(c.a, c.asked.method)).?;
    }

    fn setUp(c: *Call) Error!void {
        const f = &c.session.fns;
        const r = c.request.?;
        const ms = std.math.cast(i32, c.asked.timeout) orelse std.math.maxInt(i32);
        if (!sys.ok(f.WinHttpSetTimeouts(r, ms, ms, ms, ms))) return c.lastError();
        try c.set(H.WINHTTP_OPTION_RECEIVE_RESPONSE_TIMEOUT, @intCast(ms));
        try c.set(H.WINHTTP_OPTION_DECOMPRESSION, H.WINHTTP_DECOMPRESSION_FLAG_GZIP | H.WINHTTP_DECOMPRESSION_FLAG_DEFLATE);
        try c.set(H.WINHTTP_OPTION_ENABLE_HTTP_PROTOCOL, H.WINHTTP_PROTOCOL_FLAG_HTTP2);
        // Whoever asks says which, as they're for everyone on the session
        try c.set(H.WINHTTP_OPTION_DISABLE_FEATURE, H.WINHTTP_DISABLE_COOKIES);
        for (c.asked.headers) |h| try c.addHeader(h.name, h.value);
    }

    fn addHeader(c: *Call, name: []const u8, value: []const u8) Error!void {
        if (!isToken(name)) return error.InvalidHeader;
        for (value) |b| if (b == '\r' or b == '\n' or b == 0) return error.InvalidHeader;
        const line = try sys.wide(c.a, try std.fmt.allocPrint(c.a, "{s}: {s}", .{ name, value })) orelse return error.InvalidHeader;
        if (!sys.ok(c.session.fns.WinHttpAddRequestHeaders(c.request.?, line, @intCast(line.len), H.WINHTTP_ADDREQ_FLAG_ADD))) return c.lastError();
    }

    fn set(c: *Call, option: u32, value: u32) Error!void {
        var v = value;
        if (!sys.ok(c.session.fns.WinHttpSetOption(c.request, option, &v, @sizeOf(u32)))) return c.lastError();
    }

    fn readHead(c: *Call) Error!void {
        const f = &c.session.fns;
        const r = c.request.?;
        var status: u32 = 0;
        var size: u32 = @sizeOf(u32);
        if (!sys.ok(f.WinHttpQueryHeaders(r, H.WINHTTP_QUERY_STATUS_CODE | H.WINHTTP_QUERY_FLAG_NUMBER, null, &status, &size, null))) return c.lastError();
        c.status = std.math.cast(u16, status) orelse return error.Failed;

        size = 0;
        _ = f.WinHttpQueryOption(r, H.WINHTTP_OPTION_URL, null, &size);
        const url = try c.a.alloc(u16, size / 2 + 1);
        size = @intCast(url.len * 2);
        if (!sys.ok(f.WinHttpQueryOption(r, H.WINHTTP_OPTION_URL, url.ptr, &size))) return c.lastError();
        c.url = try textOf(c.a, std.mem.sliceTo(url, 0));

        size = 0;
        _ = f.WinHttpQueryHeaders(r, H.WINHTTP_QUERY_RAW_HEADERS_CRLF, null, null, &size, null);
        const raw = try c.a.alloc(u16, size / 2 + 1);
        size = @intCast(raw.len * 2);
        if (!sys.ok(f.WinHttpQueryHeaders(r, H.WINHTTP_QUERY_RAW_HEADERS_CRLF, null, raw.ptr, &size, null))) return c.lastError();
        c.headers = try headersOf(c.a, try textOf(c.a, raw[0 .. size / 2]));
        if (!c.isSuccess() or std.mem.eql(u8, c.asked.method, "HEAD")) return;
        for (c.headers) |h| if (std.ascii.eqlIgnoreCase(h.name, "Content-Encoding")) return;
        for (c.headers) |h| if (std.ascii.eqlIgnoreCase(h.name, "Content-Length")) {
            c.size = std.fmt.parseInt(u64, h.value, 10) catch null;
        };
    }

    /// For what was just asked of it, if that `began`.
    fn wait(c: *Call, began: sys.Win32.Foundation.BOOL) Error!u32 {
        if (!sys.ok(began)) return c.lastError();
        try c.done.wait(c.io);
        return if (c.code != 0) c.errorOf() else c.length;
    }

    fn lastError(c: *Call) Error {
        c.code = @backingInt(sys.Win32.Foundation.GetLastError());
        return c.errorOf();
    }

    fn errorOf(c: *const Call) Error {
        return switch (c.code) {
            H.ERROR_WINHTTP_TIMEOUT => error.TimedOut,
            H.ERROR_WINHTTP_INVALID_URL, H.ERROR_WINHTTP_UNRECOGNIZED_SCHEME => error.InvalidUrl,
            H.ERROR_WINHTTP_NAME_NOT_RESOLVED => error.NotFound,
            H.ERROR_WINHTTP_CANNOT_CONNECT => error.Unreachable,
            H.ERROR_WINHTTP_CONNECTION_ERROR => error.CutShort,
            H.ERROR_WINHTTP_SECURE_FAILURE => error.BadCertificate,
            else => error.Failed,
        };
    }

    /// On WinHTTP's threads, so it only notes what's come and wakes who waits.
    fn hear(_: *anyopaque, context: usize, status: u32, info: ?*anyopaque, length: u32) callconv(.winapi) void {
        // As it's opened
        if (context == 0) return;
        const c: *Call = @ptrFromInt(context);
        const io = c.io;
        switch (status) {
            H.WINHTTP_CALLBACK_STATUS_SENDREQUEST_COMPLETE, H.WINHTTP_CALLBACK_STATUS_HEADERS_AVAILABLE => c.finish(0, 0),
            H.WINHTTP_CALLBACK_STATUS_READ_COMPLETE => c.finish(0, length),
            H.WINHTTP_CALLBACK_STATUS_WRITE_COMPLETE => c.finish(0, @as(*align(1) const u32, @ptrCast(info.?)).*),
            H.WINHTTP_CALLBACK_STATUS_REQUEST_ERROR => c.finish(@as(*const H.WINHTTP_ASYNC_RESULT, @ptrCast(@alignCast(info.?))).dwError, 0),
            H.WINHTTP_CALLBACK_STATUS_SECURE_FAILURE => c.problems = @as(*align(1) const u32, @ptrCast(info.?)).*,
            // It can be gone right after
            H.WINHTTP_CALLBACK_STATUS_HANDLE_CLOSING => c.closed.set(io),
            else => {},
        }
    }

    fn finish(c: *Call, code: u32, length: u32) void {
        c.code = code;
        c.length = length;
        c.done.set(c.io);
    }
};

fn partOf(at: ?*u16, len: u32) []const u16 {
    const first: [*]const u16 = @ptrCast(at orelse return &.{});
    return first[0..len];
}

fn textOf(a: Allocator, text: []const u16) error{OutOfMemory}![]const u8 {
    return std.unicode.wtf16LeToWtf8Alloc(a, text);
}

/// What's asked of the site, with what a link can't have in it escaped.
fn targetOf(a: Allocator, path: []const u8, rest: []const u8) error{OutOfMemory}![]const u8 {
    var out: std.ArrayList(u8) = .empty;
    if (!std.mem.startsWith(u8, path, "/")) try out.append(a, '/');
    const whole = try std.mem.concat(a, u8, &.{ path, rest });
    for (whole[0 .. std.mem.findScalar(u8, whole, '#') orelse whole.len]) |b| switch (b) {
        0...' ', '"', '<', '>', 0x7F...0xFF => try out.print(a, "%{X:0>2}", .{b}),
        else => try out.append(a, b),
    };
    return out.items;
}

fn isToken(text: []const u8) bool {
    if (text.len == 0) return false;
    for (text) |b| if (!std.ascii.isAlphanumeric(b) and std.mem.findScalar(u8, "!#$%&'*+-.^_`|~", b) == null) return false;
    return true;
}

fn headersOf(a: Allocator, raw: []const u8) error{OutOfMemory}![]const Header {
    var out: std.ArrayList(Header) = .empty;
    var lines = std.mem.splitSequence(u8, raw, "\r\n");
    // The status
    _ = lines.next();
    while (lines.next()) |line| {
        const at = std.mem.findScalar(u8, line, ':') orelse continue;
        try out.append(a, .{ .name = line[0..at], .value = std.mem.trim(u8, line[at + 1 ..], " \t\x00") });
    }
    return out.toOwnedSlice(a);
}

pub const tests = struct {
    const testing = std.testing;

    /// Answers one connection at a time on this PC, by the path asked for.
    pub const TestSite = struct {
        server: std.Io.net.Server,
        io: std.Io,
        thread: os.thread.Thread = undefined,
        ending: os.atomic.Value(bool) = .init(false),

        /// All of the last request.
        last: std.ArrayList(u8) = .empty,

        /// Set by a test, for `/late`.
        go: Event = .unset,

        pub fn start(s: *TestSite, io: std.Io) !void {
            const at: std.Io.net.IpAddress = .{ .ip4 = .loopback(0) };
            s.* = .{ .server = try at.listen(io, .{}), .io = io };
            errdefer s.server.deinit(io);
            s.thread = try os.thread.spawn("test site", s, run);
        }

        pub fn stop(s: *TestSite) void {
            s.ending.store(true, .release);
            s.go.set(s.io);
            // Lets it out of its wait for another
            if (s.server.socket.address.connect(s.io, .{ .mode = .stream })) |x| x.close(s.io) else |_| {}
            s.thread.join();
            s.server.deinit(s.io);
            s.last.deinit(testing.allocator);
        }

        pub fn link(s: *const TestSite, a: Allocator, path: []const u8) ![]const u8 {
            return std.fmt.allocPrint(a, "http://127.0.0.1:{d}{s}", .{ s.server.socket.address.getPort(), path });
        }

        fn run(s: *TestSite) void {
            while (!s.ending.load(.acquire)) {
                const x = s.server.accept(s.io) catch return;
                defer x.close(s.io);
                if (s.ending.load(.acquire)) return;
                s.answer(x) catch {};
            }
        }

        fn answer(s: *TestSite, x: std.Io.net.Stream) !void {
            var in: [4096]u8 = undefined;
            var r = x.reader(s.io, &in);
            s.last.clearRetainingCapacity();
            while (std.mem.find(u8, s.last.items, "\r\n\r\n") == null) try s.last.append(testing.allocator, try r.interface.takeByte());
            var out: [4096]u8 = undefined;
            var w = x.writer(s.io, &out);
            try s.give(&r.interface, &w.interface);
            try w.interface.flush();
            try x.shutdown(s.io, .send);
        }

        fn give(s: *TestSite, r: *std.Io.Reader, w: *std.Io.Writer) !void {
            const asked = s.last.items;
            const start_of = std.mem.findScalar(u8, asked, ' ').? + 1;
            const path = asked[start_of..std.mem.findScalarPos(u8, asked, start_of, ' ').?];
            if (std.mem.find(u8, asked, "Content-Length: ")) |i| {
                const n = try std.fmt.parseInt(usize, std.mem.sliceTo(asked[i + "Content-Length: ".len ..], '\r'), 10);
                for (0..n) |_| try s.last.append(testing.allocator, try r.takeByte());
            }
            const close = "Connection: close\r\n";
            if (std.mem.eql(u8, path, "/moved")) return w.writeAll("HTTP/1.1 302 Found\r\n" ++ close ++ "Location: /hello\r\nContent-Length: 0\r\n\r\n");
            if (std.mem.eql(u8, path, "/none")) return w.writeAll("HTTP/1.1 404 Not Found\r\n" ++ close ++ "Content-Length: 7\r\n\r\nnothing");
            if (std.mem.eql(u8, path, "/short")) return w.writeAll("HTTP/1.1 200 OK\r\n" ++ close ++ "Content-Length: 100\r\n\r\nonly this");
            if (std.mem.eql(u8, path, "/late")) return s.go.wait(s.io);
            if (std.mem.eql(u8, path, "/big")) {
                try w.print("HTTP/1.1 200 OK\r\n" ++ close ++ "Content-Length: {d}\r\n\r\n", .{big});
                for (0..big) |i| try w.writeByte(@truncate(i));
                return;
            }
            try w.writeAll("HTTP/1.1 200 OK\r\n" ++ close ++ "X-One: 1\r\nContent-Length: 5\r\n\r\nhello");
        }

        pub const big = 300_000;
    };

    /// `asked` of `site`, all of it, or why not.
    fn tryCall(s: *const Session, a: Allocator, asked: Request) !struct { u16, []const u8, []const Header, []const u8 } {
        var c: Call = .init(s, testing.io, a, asked);
        defer c.deinit();
        try c.open();
        return .{ c.status, try c.readAll(a), c.headers, c.url };
    }

    test "what's sent gets there, and all of an answer comes back" {
        var arena: std.heap.ArenaAllocator = .init(testing.allocator);
        defer arena.deinit();
        const a = arena.allocator();
        var site: TestSite = undefined;
        try site.start(testing.io);
        defer site.stop();
        const s: Session = try .open();
        defer s.close();

        const status, const body, const headers, const url = try tryCall(&s, a, .{ .url = try site.link(a, "/moved") });
        try testing.expectEqual(200, status);
        try testing.expectEqualStrings("hello", body);
        try testing.expectEqualStrings(try site.link(a, "/hello"), url);
        for (headers) |h| {
            if (std.mem.eql(u8, h.name, "X-One")) break try testing.expectEqualStrings("1", h.value);
        } else return error.TestExpectedEqual;

        _ = try tryCall(&s, a, .{ .url = try site.link(a, "/a b/\u{e9}?q=%20<#part"), .method = "PUT", .headers = &.{ .{ .name = "X-Two", .value = "2" }, .{ .name = "Cookie", .value = "a=b" } }, .body = "sent" });
        try testing.expectStringStartsWith(site.last.items, "PUT /a%20b/%C3%A9?q=%20%3C HTTP/1.1\r\n");
        try testing.expect(std.mem.find(u8, site.last.items, "\r\nX-Two: 2\r\n") != null);
        try testing.expect(std.mem.find(u8, site.last.items, "\r\nCookie: a=b\r\n") != null);
        try testing.expectStringEndsWith(site.last.items, "\r\n\r\nsent");

        const missing = try tryCall(&s, a, .{ .url = try site.link(a, "/none") });
        try testing.expectEqual(404, missing[0]);
        try testing.expectEqualStrings("nothing", missing[1]);

        const big = try tryCall(&s, a, .{ .url = try site.link(a, "/big") });
        try testing.expectEqual(TestSite.big, big[1].len);
        for (big[1], 0..) |b, i| try testing.expectEqual(@as(u8, @truncate(i)), b);
    }

    test "a body too big to send whole goes in parts" {
        var arena: std.heap.ArenaAllocator = .init(testing.allocator);
        defer arena.deinit();
        const a = arena.allocator();
        var site: TestSite = undefined;
        try site.start(testing.io);
        defer site.stop();
        const s: Session = try .open();
        defer s.close();
        var c: Call = .init(&s, testing.io, a, .{ .url = try site.link(a, "/hello"), .method = "POST", .body = "a body in parts" });
        defer c.deinit();
        c.most_at_once = 4;
        try c.open();
        try testing.expectEqualStrings("hello", try c.readAll(a));
        try testing.expect(std.mem.find(u8, site.last.items, "\r\nContent-Length: 15\r\n") != null);
        try testing.expectStringEndsWith(site.last.items, "\r\n\r\na body in parts");
    }

    test "what can't be had says why" {
        var arena: std.heap.ArenaAllocator = .init(testing.allocator);
        defer arena.deinit();
        const a = arena.allocator();
        var site: TestSite = undefined;
        try site.start(testing.io);
        defer site.stop();
        const s: Session = try .open();
        defer s.close();
        for ([_][]const u8{ "", "example.com", "ftp://example.com/", "http://", "file:///C:/a.txt" }) |url| try testing.expectError(error.InvalidUrl, tryCall(&s, a, .{ .url = url }));
        const good = try site.link(a, "/hello");
        try testing.expectError(error.InvalidMethod, tryCall(&s, a, .{ .url = good, .method = "GET /" }));
        try testing.expectError(error.InvalidHeader, tryCall(&s, a, .{ .url = good, .headers = &.{.{ .name = "A", .value = "1\r\nB: 2" }} }));
        try testing.expectError(error.InvalidHeader, tryCall(&s, a, .{ .url = good, .headers = &.{.{ .name = "", .value = "1" }} }));
        try testing.expectError(error.CutShort, tryCall(&s, a, .{ .url = try site.link(a, "/short") }));

        var c: Call = .init(&s, testing.io, a, .{ .url = try site.link(a, "/late"), .timeout = 200 });
        {
            defer c.deinit();
            try testing.expectError(error.TimedOut, c.open());
        }
        const why = try std.fmt.allocPrint(a, "{f}", .{c.explain(error.TimedOut)});
        try testing.expectEqualStrings("nothing came from 127.0.0.1 for 200 ms", why);
    }

    test "one that's cancelled ends at once" {
        const io = testing.io;
        var arena: std.heap.ArenaAllocator = .init(testing.allocator);
        defer arena.deinit();
        const a = arena.allocator();
        var site: TestSite = undefined;
        try site.start(io);
        defer site.stop();
        const s: Session = try .open();
        defer s.close();
        var task = try io.concurrent(tryLate, .{ &s, a, try site.link(a, "/late") });
        os.thread.sleepMs(100);
        try testing.expectError(error.Canceled, task.cancel(io));
    }

    fn tryLate(s: *const Session, a: Allocator, url: []const u8) anyerror!void {
        _ = try tryCall(s, a, .{ .url = url });
    }
};

test {
    _ = tests;
}
