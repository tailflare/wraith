//! A WebView2 filling one of our windows, on its thread. Pages send text with `chrome.webview.postMessage` and get `post`'s as `message` events.

const View = @This();

const std = @import("std");
const os = @import("lib_os");
const window = @import("lib_window");
const webview2 = @import("webview2");
const root = @import("root.zig");

const sys = os.sys;
const F = sys.Win32.Foundation;
const Com = sys.Win32.System.Com;
const Threading = sys.Win32.System.Threading;
const WV = webview2.WebView2;
const Guid = webview2.Skry.Guid;
const Token = sys.Win32.System.WinRT.EventRegistrationToken;

pub const Options = struct {
    /// Its profile folder, for cookies, cache and storage. Created if needed, and must be writable.
    data_dir: []const u8,

    /// Where `files` are served, as `https://<host>/`: a name that never resolves, like `app.example`.
    host: ?[]const u8 = null,
    files: Files = .none,

    /// The page to open, like `https://app.example/index.html` or a dev server. Folders have no index, so name the page.
    url: []const u8,

    /// F12 and the default right-click menu.
    dev_tools: bool = false,

    /// Shown until the page draws, as 0xRRGGBB, so it doesn't flash white.
    background: u24 = 0xFFFFFF,
};

pub const Files = union(enum) {
    none,

    /// A folder on disk, like a dev build's.
    folder: []const u8,

    /// Files in the exe, which must outlive the view.
    embedded: []const File,
};

/// One embedded file, by its path under the host, like `assets/app.js`.
pub const File = struct { path: []const u8, data: []const u8 };

/// Hears each message the page posts, on the window's thread.
pub const Receiver = struct {
    ctx: *anyopaque,
    func: *const fn (ctx: *anyopaque, message: []const u8) void,
};

pub const Error = error{ OutOfMemory, NoRuntime, Stopped, WebViewFailed };

allocator: std.mem.Allocator,
on: *window.Window,
receiver: Receiver,
dev_tools: bool,
background: u24,
data_dir: [:0]u16,
host: ?[:0]u16,
folder: ?[:0]u16,
embedded: []const File,
url: [:0]u16,

/// Set once it's made or has failed, for `create`'s caller.
done: F.HANDLE,

/// Why it failed, if it did.
failure: F.HRESULT = ok,

// Its thread's
env_done: EnvDone,
controller_done: ControllerDone,
message_heard: MessageHeard,
resource_asked: ResourceAsked,
env: ?*WV.ICoreWebView2Environment = null,
controller: ?*WV.ICoreWebView2Controller = null,
webview: ?*WV.ICoreWebView2 = null,
message_token: Token = .{},
resource_token: Token = .{},

/// A view filling `owned`, loading its page. Waits until it's made, so don't call it on `owned`'s thread.
pub fn create(allocator: std.mem.Allocator, on: *window.Window, options: Options, receiver: Receiver) Error!*View {
    std.debug.assert(!on.thread.isCurrent());
    const dll = try root.runtimeDll(allocator) orelse return error.NoRuntime;
    defer allocator.free(dll);
    const v = try allocator.create(View);
    errdefer allocator.destroy(v);
    const wide = std.unicode.utf8ToUtf16LeAllocZ;
    v.* = .{
        .allocator = allocator,
        .on = on,
        .receiver = receiver,
        .dev_tools = options.dev_tools,
        .background = options.background,
        .data_dir = wide(allocator, options.data_dir) catch return error.OutOfMemory,
        .host = if (options.host) |h| wide(allocator, h) catch return error.OutOfMemory else null,
        .folder = if (options.files == .folder) wide(allocator, options.files.folder) catch return error.OutOfMemory else null,
        .embedded = if (options.files == .embedded) options.files.embedded else &.{},
        .url = wide(allocator, options.url) catch return error.OutOfMemory,
        .done = sys.opt(Threading.CreateEventW(null, sys.of(true), sys.of(false), null)) orelse return error.OutOfMemory,
        .env_done = .{ .view = v },
        .controller_done = .{ .view = v },
        .message_heard = .{ .view = v },
        .resource_asked = .{ .view = v },
    };
    errdefer v.free();
    const dll_w = std.unicode.utf8ToUtf16LeAllocZ(allocator, dll) catch return error.OutOfMemory;
    defer allocator.free(dll_w);
    const Start = struct {
        v: *View,
        dll: [:0]const u16,

        fn go(s: *@This()) void {
            s.v.start(s.dll);
        }
    };
    var start_call: Start = .{ .v = v, .dll = dll_w };
    try on.thread.run(&start_call, Start.go);
    // The rest comes as its thread pumps
    _ = Threading.WaitForSingleObject(v.done, Threading.INFINITE);
    if (failed(v.failure) or v.webview == null) {
        on.thread.run(v, teardown) catch {};
        return error.WebViewFailed;
    }
    return v;
}

/// Closes it, on its thread. The window stays.
pub fn destroy(v: *View) void {
    v.on.thread.run(v, teardown) catch {};
    v.free();
    v.allocator.destroy(v);
}

/// `message` to the page, from any thread. Dropped if the view's gone.
pub fn post(v: *View, message: []const u8) error{OutOfMemory}!void {
    const Job = struct {
        v: *View,
        text: [:0]u16,

        fn go(j: *@This()) void {
            defer j.v.allocator.destroy(j);
            defer j.v.allocator.free(j.text);
            const w = j.v.webview orelse return;
            _ = w.PostWebMessageAsString(str(j.text));
        }
    };
    const job = try v.allocator.create(Job);
    errdefer v.allocator.destroy(job);
    job.* = .{ .v = v, .text = std.unicode.utf8ToUtf16LeAllocZ(v.allocator, message) catch return error.OutOfMemory };
    v.on.thread.post(job, Job.go) catch {
        v.allocator.free(job.text);
        v.allocator.destroy(job);
    };
}

/// Sized to its window's client area again, after it changes. From any thread.
pub fn fit(v: *View) void {
    if (v.on.thread.isCurrent()) return v.fitNow();
    v.on.thread.post(v, fitNow) catch {};
}

/// Keyboard focus into the page, as its window gets it. From any thread.
pub fn focus(v: *View) void {
    const go = struct {
        fn f(view: *View) void {
            const c = view.controller orelse return;
            _ = c.MoveFocus(.COREWEBVIEW2_MOVE_FOCUS_REASON_PROGRAMMATIC);
        }
    }.f;
    if (v.on.thread.isCurrent()) return go(v);
    v.on.thread.post(v, go) catch {};
}

pub fn openDevTools(v: *View) void {
    const go = struct {
        fn f(view: *View) void {
            const w = view.webview orelse return;
            _ = w.OpenDevToolsWindow();
        }
    }.f;
    v.on.thread.post(v, go) catch {};
}

fn free(v: *View) void {
    const a = v.allocator;
    a.free(v.data_dir);
    if (v.host) |h| a.free(h);
    if (v.folder) |f| a.free(f);
    a.free(v.url);
    _ = F.CloseHandle(v.done);
}

fn finish(v: *View, hr: F.HRESULT) void {
    v.failure = hr;
    _ = Threading.SetEvent(v.done);
}

// Its thread

const ok: F.HRESULT = @fromBackingInt(0);
const e_fail: F.HRESULT = @fromBackingInt(@bitCast(@as(u32, 0x80004005)));
const e_no_interface: F.HRESULT = @fromBackingInt(@bitCast(@as(u32, 0x80004002)));
const e_out_of_memory: F.HRESULT = @fromBackingInt(@bitCast(@as(u32, 0x8007000E)));

fn failed(hr: F.HRESULT) bool {
    return @backingInt(hr) < 0;
}

/// A string as the generated interfaces take one.
fn str(text: [:0]const u16) ?*u16 {
    return @ptrCast(@constCast(text.ptr));
}

fn start(v: *View, dll: [:0]const u16) void {
    // Fine if already initialised, but not with another threading model
    if (failed(Com.CoInitializeEx(null, @bitCast(Com.COINIT{ .COINIT_APARTMENTTHREADED = true })))) return v.finish(e_fail);
    const module = sys.opt(sys.Win32.System.LibraryLoader.LoadLibraryW(dll)) orelse return v.finish(e_fail);
    const runtime: WV.Runtime.Dll = .load(module);
    if (!runtime.has(.CreateWebViewEnvironmentWithOptionsInternal)) return v.finish(e_fail);
    // Checks for a browser process already on this profile, on the installed runtime
    const hr = runtime.CreateWebViewEnvironmentWithOptionsInternal(sys.of(true), 0, str(v.data_dir), @ptrCast(@constCast(&env_options)), @ptrCast(&v.env_done));
    if (failed(hr)) v.finish(hr);
}

/// The base of our callbacks. They live as long as their view, so the reference count isn't used.
fn Unknown(comptime Self: type, comptime iid: Guid) type {
    return struct {
        pub fn QueryInterface(self: *Self, wanted: *Guid, out: **anyopaque) F.HRESULT {
            if (!std.meta.eql(wanted.*, Com.IUnknown.IID) and !std.meta.eql(wanted.*, iid)) return e_no_interface;
            out.* = self;
            return ok;
        }

        pub fn AddRef(_: *Self) u32 {
            return 1;
        }

        pub fn Release(_: *Self) u32 {
            return 1;
        }
    };
}

const EnvDone = extern struct {
    base: I = .{ .vtbl = &I.Impl(EnvDone).vtable },
    view: *View,

    const I = WV.ICoreWebView2CreateCoreWebView2EnvironmentCompletedHandler;
    pub const QueryInterface = Unknown(EnvDone, I.IID).QueryInterface;
    pub const AddRef = Unknown(EnvDone, I.IID).AddRef;
    pub const Release = Unknown(EnvDone, I.IID).Release;

    pub fn Invoke(self: *EnvDone, hr: F.HRESULT, env: ?*WV.ICoreWebView2Environment) F.HRESULT {
        const v = self.view;
        const e = env orelse return v.finishedWith(if (failed(hr)) hr else e_fail);
        if (failed(hr)) return v.finishedWith(hr);
        _ = e.AddRef();
        v.env = e;
        const made = e.CreateCoreWebView2Controller(v.on.handle, @ptrCast(&v.controller_done));
        if (failed(made)) v.finish(made);
        return ok;
    }
};

const ControllerDone = extern struct {
    base: I = .{ .vtbl = &I.Impl(ControllerDone).vtable },
    view: *View,

    const I = WV.ICoreWebView2CreateCoreWebView2ControllerCompletedHandler;
    pub const QueryInterface = Unknown(ControllerDone, I.IID).QueryInterface;
    pub const AddRef = Unknown(ControllerDone, I.IID).AddRef;
    pub const Release = Unknown(ControllerDone, I.IID).Release;

    pub fn Invoke(self: *ControllerDone, hr: F.HRESULT, controller: ?*WV.ICoreWebView2Controller) F.HRESULT {
        const v = self.view;
        const c = controller orelse return v.finishedWith(if (failed(hr)) hr else e_fail);
        if (failed(hr)) return v.finishedWith(hr);
        _ = c.AddRef();
        v.controller = c;
        var webview: ?*WV.ICoreWebView2 = null;
        const got = c.get_CoreWebView2(&webview);
        const w = webview orelse return v.finishedWith(if (failed(got)) got else e_fail);
        v.configure(c, w);
        v.webview = w;
        return v.finishedWith(ok);
    }
};

const MessageHeard = extern struct {
    base: I = .{ .vtbl = &I.Impl(MessageHeard).vtable },
    view: *View,

    const I = WV.ICoreWebView2WebMessageReceivedEventHandler;
    pub const QueryInterface = Unknown(MessageHeard, I.IID).QueryInterface;
    pub const AddRef = Unknown(MessageHeard, I.IID).AddRef;
    pub const Release = Unknown(MessageHeard, I.IID).Release;

    pub fn Invoke(self: *MessageHeard, _: ?*WV.ICoreWebView2, args: ?*WV.ICoreWebView2WebMessageReceivedEventArgs) F.HRESULT {
        const v = self.view;
        const a = args orelse return ok;
        var text: ?*u16 = null;
        // Fails for anything but a string, which is all we take
        if (failed(a.TryGetWebMessageAsString(&text))) return ok;
        const t: [*:0]u16 = @ptrCast(text orelse return ok);
        defer Com.CoTaskMemFree(t);
        const utf8 = std.unicode.utf16LeToUtf8Alloc(v.allocator, std.mem.span(t)) catch return ok;
        defer v.allocator.free(utf8);
        v.receiver.func(v.receiver.ctx, utf8);
        return ok;
    }
};

/// An embedded file for a request under the host, or a 404.
const ResourceAsked = extern struct {
    base: I = .{ .vtbl = &I.Impl(ResourceAsked).vtable },
    view: *View,

    const I = WV.ICoreWebView2WebResourceRequestedEventHandler;
    pub const QueryInterface = Unknown(ResourceAsked, I.IID).QueryInterface;
    pub const AddRef = Unknown(ResourceAsked, I.IID).AddRef;
    pub const Release = Unknown(ResourceAsked, I.IID).Release;

    pub fn Invoke(self: *ResourceAsked, _: ?*WV.ICoreWebView2, args: ?*WV.ICoreWebView2WebResourceRequestedEventArgs) F.HRESULT {
        const v = self.view;
        const a = args orelse return ok;
        const env = v.env orelse return ok;
        var request: ?*WV.ICoreWebView2WebResourceRequest = null;
        _ = a.get_Request(&request);
        const r = request orelse return ok;
        defer _ = r.Release();
        var uri: ?*u16 = null;
        _ = r.get_Uri(&uri);
        const u: [*:0]u16 = @ptrCast(uri orelse return ok);
        defer Com.CoTaskMemFree(u);
        const path = pathOf(v.allocator, std.mem.span(u)) catch return ok;
        defer v.allocator.free(path);
        const file = find(v.embedded, path);
        var stream: ?*Com.IStream = null;
        defer if (stream) |st| {
            _ = st.Release();
        };
        var headers: [96:0]u16 = undefined;
        const status: i32, const reason = if (file) |f| found: {
            stream = sys.Win32.UI.Shell.SHCreateMemStream(@ptrCast(@constCast(f.data.ptr)), @intCast(f.data.len));
            break :found .{ 200, std.unicode.utf8ToUtf16LeStringLiteral("OK") };
        } else .{ 404, std.unicode.utf8ToUtf16LeStringLiteral("Not Found") };
        var buf: [96]u8 = undefined;
        const head = std.fmt.bufPrint(&buf, "Content-Type: {s}", .{if (file) |f| mimeOf(f.path) else "text/plain"}) catch unreachable;
        const n = std.unicode.utf8ToUtf16Le(&headers, head) catch unreachable;
        headers[n] = 0;
        var response: ?*WV.ICoreWebView2WebResourceResponse = null;
        if (failed(env.CreateWebResourceResponse(stream, status, str(reason), str(headers[0..n :0]), &response))) return ok;
        const resp = response orelse return ok;
        defer _ = resp.Release();
        _ = a.put_Response(resp);
        return ok;
    }
};

fn finishedWith(v: *View, hr: F.HRESULT) F.HRESULT {
    v.finish(hr);
    return ok;
}

fn configure(v: *View, c: *WV.ICoreWebView2Controller, w: *WV.ICoreWebView2) void {
    var settings: ?*WV.ICoreWebView2Settings = null;
    _ = w.get_Settings(&settings);
    if (settings) |s| {
        defer _ = s.Release();
        _ = s.put_IsStatusBarEnabled(sys.of(false));
        _ = s.put_AreDevToolsEnabled(sys.of(v.dev_tools));
        _ = s.put_AreDefaultContextMenusEnabled(sys.of(v.dev_tools));
        _ = s.put_AreHostObjectsAllowed(sys.of(false));
        _ = s.put_IsZoomControlEnabled(sys.of(false));
    }
    if (query(WV.ICoreWebView2Controller2, c)) |c2| {
        defer _ = c2.Release();
        _ = c2.put_DefaultBackgroundColor(.{ .A = 255, .R = @truncate(v.background >> 16), .G = @truncate(v.background >> 8), .B = @truncate(v.background) });
    }
    if (v.host != null and v.folder != null) if (query(WV.ICoreWebView2_3, w)) |w3| {
        defer _ = w3.Release();
        // Allowed: its pages may fetch from it like any other origin
        _ = w3.SetVirtualHostNameToFolderMapping(str(v.host.?), str(v.folder.?), .COREWEBVIEW2_HOST_RESOURCE_ACCESS_KIND_ALLOW);
    };
    if (v.host != null and v.embedded.len > 0) {
        const filter = std.mem.concatWithSentinel(v.allocator, u16, &.{ std.unicode.utf8ToUtf16LeStringLiteral("https://"), v.host.?, std.unicode.utf8ToUtf16LeStringLiteral("/*") }, 0) catch return;
        defer v.allocator.free(filter);
        _ = w.AddWebResourceRequestedFilter(str(filter), .COREWEBVIEW2_WEB_RESOURCE_CONTEXT_ALL);
        _ = w.add_WebResourceRequested(@ptrCast(&v.resource_asked), &v.resource_token);
    }
    _ = w.add_WebMessageReceived(@ptrCast(&v.message_heard), &v.message_token);
    v.fitNow();
    _ = c.put_IsVisible(sys.of(true));
    _ = w.Navigate(str(v.url));
}

/// `object` as interface `I`, if it is one.
fn query(comptime I: type, object: anytype) ?*I {
    var iid = I.IID;
    var out: *anyopaque = undefined;
    if (failed(object.QueryInterface(&iid, &out))) return null;
    return @ptrCast(@alignCast(out));
}

/// `https://host/a/b.js?x#y` as `a/b.js`, `%XX`s decoded. Empty is `index.html`.
fn pathOf(a: std.mem.Allocator, uri: []const u16) error{OutOfMemory}![]u8 {
    var out: std.ArrayList(u8) = .empty;
    errdefer out.deinit(a);
    var slashes: usize = 0;
    var i: usize = 0;
    // Past the third slash, the one after the host
    while (i < uri.len and slashes < 3) : (i += 1) {
        if (uri[i] == '/') slashes += 1;
    }
    while (i < uri.len) : (i += 1) {
        const c = uri[i];
        if (c == '?' or c == '#') break;
        if (c == '%' and i + 2 < uri.len) {
            const hex = [2]u8{ @truncate(uri[i + 1]), @truncate(uri[i + 2]) };
            if (std.fmt.parseInt(u8, &hex, 16)) |b| {
                try out.append(a, b);
                i += 2;
                continue;
            } else |_| {}
        }
        try out.append(a, if (c < 0x80) @intCast(c) else '?');
    }
    if (out.items.len == 0 or out.items[out.items.len - 1] == '/') {
        out.clearRetainingCapacity();
        try out.appendSlice(a, "index.html");
    }
    return out.toOwnedSlice(a);
}

fn find(files: []const File, path: []const u8) ?File {
    for (files) |f| if (std.mem.eql(u8, f.path, path)) return f;
    return null;
}

fn mimeOf(path: []const u8) []const u8 {
    const types = [_]struct { []const u8, []const u8 }{
        .{ ".html", "text/html; charset=utf-8" },
        .{ ".js", "text/javascript; charset=utf-8" },
        .{ ".mjs", "text/javascript; charset=utf-8" },
        .{ ".css", "text/css; charset=utf-8" },
        .{ ".json", "application/json" },
        .{ ".svg", "image/svg+xml" },
        .{ ".png", "image/png" },
        .{ ".jpg", "image/jpeg" },
        .{ ".webp", "image/webp" },
        .{ ".ico", "image/x-icon" },
        .{ ".woff2", "font/woff2" },
        .{ ".wasm", "application/wasm" },
    };
    for (types) |t| if (std.ascii.endsWithIgnoreCase(path, t[0])) return t[1];
    return "application/octet-stream";
}

fn fitNow(v: *View) void {
    const c = v.controller orelse return;
    var rect: F.RECT = .{};
    _ = sys.Win32.UI.WindowsAndMessaging.GetClientRect(v.on.handle, &rect);
    _ = c.put_Bounds(rect);
}

fn teardown(v: *View) void {
    if (v.webview) |w| {
        _ = w.remove_WebMessageReceived(v.message_token);
        if (v.resource_token.value != 0) _ = w.remove_WebResourceRequested(v.resource_token);
        _ = w.Release();
        v.webview = null;
    }
    if (v.controller) |c| {
        _ = c.Close();
        _ = c.Release();
        v.controller = null;
    }
    if (v.env) |e| {
        _ = e.Release();
        v.env = null;
    }
    // The runtime's DLL stays loaded: its browser processes outlive this view a moment
}

/// What the runtime reads as it starts: the SDK's defaults, and the oldest runtime this works with.
const EnvOptions = extern struct {
    base: I = .{ .vtbl = &I.Impl(EnvOptions).vtable },

    const I = WV.ICoreWebView2EnvironmentOptions;
    pub const QueryInterface = Unknown(EnvOptions, I.IID).QueryInterface;
    pub const AddRef = Unknown(EnvOptions, I.IID).AddRef;
    pub const Release = Unknown(EnvOptions, I.IID).Release;

    /// Controller2's background and WebView2_3's folder mapping came in 86.
    const target = std.unicode.utf8ToUtf16LeStringLiteral("86.0.616.0");

    pub fn get_AdditionalBrowserArguments(_: *EnvOptions, out: *?*u16) F.HRESULT {
        out.* = null;
        return ok;
    }

    pub fn put_AdditionalBrowserArguments(_: *EnvOptions, _: ?*u16) F.HRESULT {
        return ok;
    }

    pub fn get_Language(_: *EnvOptions, out: *?*u16) F.HRESULT {
        out.* = null;
        return ok;
    }

    pub fn put_Language(_: *EnvOptions, _: ?*u16) F.HRESULT {
        return ok;
    }

    pub fn get_TargetCompatibleBrowserVersion(_: *EnvOptions, out: *?*u16) F.HRESULT {
        const p: [*]u16 = @ptrCast(@alignCast(Com.CoTaskMemAlloc((target.len + 1) * 2) orelse return e_out_of_memory));
        @memcpy(p[0 .. target.len + 1], target[0 .. target.len + 1]);
        out.* = @ptrCast(p);
        return ok;
    }

    pub fn put_TargetCompatibleBrowserVersion(_: *EnvOptions, _: ?*u16) F.HRESULT {
        return ok;
    }

    pub fn get_AllowSingleSignOnUsingOSPrimaryAccount(_: *EnvOptions, out: *F.BOOL) F.HRESULT {
        out.* = sys.of(false);
        return ok;
    }

    pub fn put_AllowSingleSignOnUsingOSPrimaryAccount(_: *EnvOptions, _: F.BOOL) F.HRESULT {
        return ok;
    }
};

const env_options: EnvOptions = .{};

const test_page =
    \\<script src="app.js"></script>
;
const test_script =
    \\chrome.webview.addEventListener('message', (e) => chrome.webview.postMessage('heard ' + e.data));
    \\chrome.webview.postMessage('loaded ' + location.host);
;

test "a page from a folder posts to us, and hears what we post back" {
    const io = std.testing.io;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    try tmp.dir.createDirPath(io, "site");
    try tmp.dir.writeFile(io, .{ .sub_path = "site/index.html", .data = test_page });
    try tmp.dir.writeFile(io, .{ .sub_path = "site/app.js", .data = test_script });
    const top = try tmp.dir.realPathFileAlloc(io, ".", std.testing.allocator);
    defer std.testing.allocator.free(top);
    const folder = try std.fs.path.join(std.testing.allocator, &.{ top, "site" });
    defer std.testing.allocator.free(folder);
    try roundTrip(top, .{ .folder = folder });
}

test "a page from embedded files posts to us, and hears what we post back" {
    const io = std.testing.io;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const top = try tmp.dir.realPathFileAlloc(io, ".", std.testing.allocator);
    defer std.testing.allocator.free(top);
    try roundTrip(top, .{ .embedded = &.{ .{ .path = "index.html", .data = test_page }, .{ .path = "app.js", .data = test_script } } });
}

test "request paths" {
    var arena: std.heap.ArenaAllocator = .init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const t = std.unicode.utf8ToUtf16LeStringLiteral;
    try std.testing.expectEqualStrings("index.html", try pathOf(a, t("https://app.example/")));
    try std.testing.expectEqualStrings("a/b c.js", try pathOf(a, t("https://app.example/a/b%20c.js?v=1#x")));
    try std.testing.expectEqualStrings("index.html", try pathOf(a, t("https://app.example")));
}

/// Opens the test page with `files`, its profile under `top`, and checks messages go both ways.
fn roundTrip(top: []const u8, files: Files) !void {
    const testing = std.testing;
    const gpa = testing.allocator;
    if (try root.runtimeDll(gpa)) |dll| gpa.free(dll) else return error.SkipZigTest;
    const data = try std.fs.path.join(gpa, &.{ top, "profile" });
    defer gpa.free(data);

    const Heard = struct {
        lock: os.sync.Mutex = .{},
        got: std.ArrayList([]u8) = .empty,
        signal: F.HANDLE,

        fn hear(ctx: *anyopaque, message: []const u8) void {
            const h: *@This() = @ptrCast(@alignCast(ctx));
            h.lock.lock();
            defer h.lock.unlock();
            h.got.append(gpa, gpa.dupe(u8, message) catch return) catch return;
            _ = Threading.SetEvent(h.signal);
        }

        fn wait(h: *@This(), n: usize) !void {
            for (0..200) |_| {
                {
                    h.lock.lock();
                    defer h.lock.unlock();
                    if (h.got.items.len >= n) return;
                }
                _ = Threading.WaitForSingleObject(h.signal, 100);
            }
            return error.Timeout;
        }
    };
    var heard: Heard = .{ .signal = Threading.CreateEventW(null, sys.of(false), sys.of(false), null) };
    defer {
        for (heard.got.items) |m| gpa.free(m);
        heard.got.deinit(gpa);
        _ = F.CloseHandle(heard.signal);
    }

    const thread = try window.Thread.start(gpa, .{});
    defer thread.stop();
    const on = try window.Window.create(gpa, thread, .{ .width = 320, .height = 240 }, .{ .ctx = undefined, .func = struct {
        fn f(_: *anyopaque, _: *window.Window, _: *const window.Message) ?isize {
            return null;
        }
    }.f });
    defer on.destroy();
    const v = try create(gpa, on, .{ .data_dir = data, .host = "app.example", .files = files, .url = "https://app.example/index.html" }, .{ .ctx = &heard, .func = Heard.hear });
    defer v.destroy();
    try heard.wait(1);
    try testing.expectEqualStrings("loaded app.example", heard.got.items[0]);
    try v.post("ping ✓");
    try heard.wait(2);
    try testing.expectEqualStrings("heard ping ✓", heard.got.items[1]);
}
