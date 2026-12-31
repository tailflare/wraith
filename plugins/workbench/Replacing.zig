//! The game's textures shown as files the player picked, until they're put back or the workbench closes.

const std = @import("std");
const lib_view = @import("lib_view");
const rt = @import("skry_rt_zig");
const disk = @import("plugins_shared").disk;
const Facts = @import("plugins_shared").Facts;
const Shared = @import("Shared.zig");
const wraith = @import("wraith");
const W = wraith.Wraith;
const Skry = wraith.Skry;
const skry = wraith.skry;

const Replacing = @This();

const Picked = Skry.Promise(skry.Result(W.FilesError, skry.String));
const io = @import("shared_builtin").io;

/// The game may not be drawing.
const within: std.Io.Timeout = .{ .duration = .{ .raw = .fromMilliseconds(5000), .clock = .awake } };

a: std.mem.Allocator,
api: W.Api,
group: W.TaskGroup = .none,
all: std.ArrayList(*One) = .empty,

picking: Picked = .none,
picking_for: W.SeenTexture = undefined,

/// Shown since `takeShown`.
newest: ?W.SeenTexture = null,

const One = struct {
    r: *Replacing,
    what: W.SeenTexture,
    path: []const u8,

    /// It's put back once its task is done.
    is_over: bool = false,

    /// For what follows, which its task changes.
    lock: std.Io.Mutex = .init,

    is_working: bool = true,

    /// Not told to the panels yet.
    is_news: bool = false,

    /// Every one of the game's like it is replaced.
    id: ?W.TextureId = null,

    shown: Skry.Owned = .none,
    problem: ?anyerror = null,

    fn destroy(one: *One) void {
        const a = one.r.a;
        one.shown.drop();
        a.free(one.path);
        a.destroy(one);
    }

    fn work(one: *One) void {
        one.r.api.tasks().blocking(.init(one, run));
    }

    fn run(one: *One) void {
        const how = one.make();
        one.lock.lockUncancelable(io);
        defer one.lock.unlock(io);
        if (how) |shown| {
            one.shown = shown;
        } else |err| one.problem = err;
        one.is_working = false;
        one.is_news = true;
    }

    fn make(one: *One) !Skry.Owned {
        const api = one.r.api;
        const image = image: {
            const file = try disk.read(one.r.a, api.files(), one.path);
            defer one.r.a.free(file);
            break :image try one.laidOut(try api.images().decode(file, null));
        };
        defer image.drop();
        const graphics = api.graphics();
        // Its picture changes as the game draws into it
        if (one.what.target) return rt.awaitFor(io, graphics.replaceTexture(one.what.handle, image), within);
        const id = try rt.awaitFor(io, graphics.identifyTexture(one.what.handle), within);
        {
            one.lock.lockUncancelable(io);
            defer one.lock.unlock(io);
            one.id = id;
        }
        return rt.awaitFor(io, graphics.replaceTextures(id, image), within);
    }

    /// These files have their rows as the game does, as they're exported.
    fn laidOut(one: *One, image: W.Image) !W.Image {
        const extension = std.fs.path.extension(one.path);
        const is_exact = for ([_][]const u8{ ".dds", ".ktx2" }) |x| {
            if (std.ascii.eqlIgnoreCase(extension, x)) break true;
        } else false;
        if (!one.what.isFlipped or !is_exact) return image;
        defer image.drop();
        var info = image.info();
        info.isFlipped = true;
        return one.r.api.images().make(info, image.pixels());
    }

    fn isFor(one: *One, what: *const W.SeenTexture) bool {
        if (one.is_over) return false;
        one.lock.lockUncancelable(io);
        defer one.lock.unlock(io);
        // The same texture can be at another handle later
        if (one.id) |id| if (what.id.get()) |its| return std.meta.eql(id, its);
        return one.what.handle == what.handle;
    }
};

pub fn deinit(r: *Replacing) void {
    r.picking.drop();
    // Waits for running ones
    r.group.drop();
    for (r.all.items) |one| one.destroy();
    r.all.deinit(r.a);
}

/// Each frame. True if what's shown of them has changed.
pub fn follow(r: *Replacing) bool {
    var is_news = false;
    if (lib_view.answered(&r.picking)) |got| {
        is_news = true;
        if (got) |path| {
            if (path.len > 0) r.start(path) catch |err| std.log.err("can't replace a texture: {t}", .{err});
        } else |err| std.log.err("can't pick a file: {s}", .{Shared.whyFrom(r.api, err)});
    }
    var i: usize = 0;
    while (i < r.all.items.len) {
        const one = r.all.items[i];
        one.lock.lockUncancelable(io);
        if (one.is_news) is_news = true;
        if (one.is_news and one.problem == null) r.newest = one.what;
        one.is_news = false;
        const is_done = !one.is_working;
        one.lock.unlock(io);
        if (one.is_over and is_done) r.all.swapRemove(i).destroy() else i += 1;
    }
    return is_news;
}

/// One that's been replaced since the last call.
pub fn takeShown(r: *Replacing) ?W.SeenTexture {
    defer r.newest = null;
    return r.newest;
}

fn find(r: *Replacing, what: *const W.SeenTexture) ?*One {
    for (r.all.items) |one| if (one.isFor(what)) return one;
    return null;
}

pub fn has(r: *Replacing, what: *const W.SeenTexture) bool {
    return r.find(what) != null;
}

pub fn canReplace(what: *const W.SeenTexture) bool {
    return what.shape == .flat and what.layers == 1;
}

/// Asks for the file to show in its place.
pub fn pick(r: *Replacing, what: W.SeenTexture) void {
    if (r.picking.table != null) return;
    r.picking_for = what;
    r.picking = r.api.files().pickPathAsync(.{
        .title = .from("Replace texture"),
        .kinds = .from(&[_]W.FileKind{.{ .name = .from("Pictures"), .extensions = .from(&[_]skry.String{ .from("dds"), .from("png"), .from("ktx2"), .from("exr"), .from("tga"), .from("bmp") }) }}),
        .tag = .from("texture"),
    });
}

fn start(r: *Replacing, path: []const u8) !void {
    if (r.group.table == null) r.group = r.api.tasks().group();
    try r.all.ensureUnusedCapacity(r.a, 1);
    const one = try r.a.create(One);
    errdefer r.a.destroy(one);
    one.* = .{ .r = r, .what = r.picking_for, .path = try r.a.dupe(u8, path) };
    errdefer r.a.free(one.path);
    if (r.group.table == null or !r.group.start(.init(one, One.work))) return error.Closing;
    r.putBack(one.what);
    r.all.appendAssumeCapacity(one);
}

pub fn putBack(r: *Replacing, what: W.SeenTexture) void {
    if (r.find(&what)) |one| one.is_over = true;
}

/// What it's replaced with, in its details.
pub fn control(r: *Replacing, f: Facts, what: *const W.SeenTexture) !void {
    if (!canReplace(what)) return;
    const row = f.room("Replaced with");
    const again = try lib_view.handlers.press(f.a, pick, .{ r, what.* });
    const one = r.find(what) orelse return row.with(.{ .key = .from("replace"), .size = .small }).button("Pick a file...", again);
    one.lock.lockUncancelable(io);
    defer one.lock.unlock(io);
    const name = try f.a.dupe(u8, std.fs.path.basename(one.path));
    row.with(.{ .key = .from("file"), .grow = 1, .cut = true, .tone = if (one.problem != null) .danger else .plain, .tip = .from(try f.a.dupe(u8, one.path)) }).text(name);
    if (one.is_working) return row.with(.{ .tone = .quiet }).text("Opening...");
    row.with(.{ .key = .from("replace"), .size = .small }).button("Pick a file...", again);
    row.with(.{ .key = .from("back"), .size = .small }).button(if (one.problem != null) "Clear" else "Put back", try lib_view.handlers.press(f.a, putBack, .{ r, what.* }));
    if (one.problem) |err| f.note(.danger, try f.a.dupe(u8, Shared.of(f.common).why(err)));
}
