//! A file or folder dialog on its own thread, as it's modal. Can outlive everything else.

const std = @import("std");
const os = @import("lib_os");
const window = @import("lib_window");

const Com = os.sys.Win32.System.Com;

const Picking = @This();

const alone = std.heap.page_allocator;

owner: ?window.Handle,
options: window.pick.Options,
bell: *os.sync.Signal,
refs: os.atomic.RefCount(u32) = .init(2),
done: os.atomic.Value(bool) = .init(false),

/// The chosen path, or null, once `done`.
path: ?[]u8 = null,

/// `options`, except its title, and `bell` must live forever.
pub fn start(owner: ?window.Handle, options: window.pick.Options, bell: *os.sync.Signal) !*Picking {
    const p = try alone.create(Picking);
    errdefer alone.destroy(p);
    p.* = .{ .owner = owner, .options = options, .bell = bell };
    p.options.title = try alone.dupe(u8, options.title);
    errdefer alone.free(p.options.title);
    (try os.thread.spawn("Wraith picker", p, run)).detach();
    return p;
}

fn run(p: *Picking) void {
    if (@backingInt(Com.CoInitializeEx(null, @bitCast(Com.COINIT{ .COINIT_APARTMENTTHREADED = true }))) >= 0) {
        defer Com.CoUninitialize();
        p.path = window.pick.pick(alone, p.owner, p.options) catch null;
    }
    p.done.store(true, .release);
    p.bell.set();
    p.letGo();
}

pub fn letGo(p: *Picking) void {
    if (!p.refs.release()) return;
    if (p.path) |path| alone.free(path);
    alone.free(p.options.title);
    alone.destroy(p);
}
