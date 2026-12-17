//! Reads Graphine's Granite texture files for game plugins. Hooks and draws nothing.

const std = @import("std");
const rt = @import("skry_rt_zig");
const wraith = @import("wraith");
const Api = @import("granite").Granite;
const Set = @import("Set.zig");
const W = wraith.Wraith;
const Skry = wraith.Skry;
const skry = wraith.skry;

const Plugin = struct {
    wraith: W.Api = .none,
    provided: Skry.Owned = .none,

    pub fn apiLevel(_: *Plugin) u32 {
        return W.api_level;
    }

    pub fn start(p: *Plugin, given: W.Api) Skry.Promise(W.StartError) {
        p.wraith = given;
        heap = given.heap();
        p.provided = given.plugins().provide(Api.TileSets, .from(p));
        return rt.settled(given.runtime(), Skry.Promise(W.StartError), .from(@as(W.StartError.Error!void, {}))) catch .none;
    }

    pub fn stop(p: *Plugin) Skry.Done {
        if (p.provided.table != null) p.provided.drop();
        return rt.settled(p.wraith.runtime(), Skry.Done, {}) catch .none;
    }

    /// For `Granite`.
    pub fn open(p: *Plugin, read: Read) skry.Result(Api.TileError, Api.TileSet) {
        return .from(Tiles.create(p.wraith, read) catch |err| p.fail(err));
    }

    fn fail(p: *const Plugin, err: Set.Error) Api.TileError.Error {
        return explained(p.wraith, err);
    }
};

const Read = @typeInfo(@TypeOf(Api.TileSets.open)).@"fn".param_types[1].?;

/// A `TileSet`.
const Tiles = struct {
    wraith: W.Api,
    read: Read,
    set: Set,
    arena: std.heap.ArenaAllocator,

    // What its lists give
    its_textures: []const Api.TileTexture = &.{},
    its_layers: []const W.PixelFormat = &.{},
    its_files: []const skry.String = &.{},

    /// Takes over `read`, even if it fails.
    fn create(given: W.Api, read: Read) Set.Error!Api.TileSet {
        const t = allocator.create(Tiles) catch |err| {
            read.drop();
            return err;
        };
        t.* = .{ .wraith = given, .read = read, .set = undefined, .arena = .init(allocator) };
        errdefer {
            t.arena.deinit();
            t.read.drop();
            allocator.destroy(t);
        }
        t.set = try .open(allocator, .{ .context = t, .run = readSome });
        errdefer t.set.deinit();
        const a = t.arena.allocator();
        const all = try a.alloc(Api.TileTexture, t.set.textures.len);
        for (all, t.set.textures) |*to, x| to.* = .{ .name = .from(x.name), .size = .{ .width = x.width, .height = x.height } };
        const formats = try a.alloc(W.PixelFormat, t.set.layers.len);
        for (formats, t.set.layers) |*to, x| to.* = formatOf(x);
        const names = try a.alloc(skry.String, t.set.files.len);
        for (names, t.set.files) |*to, x| to.* = .from(x);
        t.its_textures = all;
        t.its_layers = formats;
        t.its_files = names;
        return .from(t);
    }

    pub fn drop(t: *Tiles) void {
        t.set.deinit();
        t.arena.deinit();
        t.read.drop();
        allocator.destroy(t);
    }

    fn readSome(context: *anyopaque, file: []const u8, offset: u64, into: []u8) Set.Error!usize {
        const t: *Tiles = @ptrCast(@alignCast(context));
        return @intCast(@min(into.len, t.read.call(.{ skry.String.from(file), offset, skry.Slice(u8).from(into) }).get() catch |err| return switch (err) {
            error.Unexpected => error.Failed,
            else => |e| e,
        }));
    }

    pub fn textures(t: *Tiles) skry.ConstSlice(Api.TileTexture) {
        return .from(t.its_textures);
    }

    pub fn layers(t: *Tiles) skry.ConstSlice(W.PixelFormat) {
        return .from(t.its_layers);
    }

    pub fn files(t: *Tiles) skry.ConstSlice(skry.String) {
        return .from(t.its_files);
    }

    pub fn findIn(t: *Tiles, file: u32, into: skry.Slice(bool)) Api.TileError {
        return .from(t.find(file, into.slice()));
    }

    fn find(t: *Tiles, file: u32, into: []bool) Api.TileError.Error!void {
        const found = t.set.texturesIn(allocator, file) catch |err| return explained(t.wraith, err);
        defer allocator.free(found);
        @memset(into, false);
        for (found) |i| if (i < into.len) {
            into[i] = true;
        };
    }

    pub fn open(t: *Tiles, texture: u32, layer: u32) skry.Result(Api.TileError, W.Image) {
        return .from(t.make(texture, layer));
    }

    fn make(t: *Tiles, texture: u32, layer: u32) Api.TileError.Error!W.Image {
        const x = t.set.picture(allocator, texture, layer) catch |err| return explained(t.wraith, err);
        defer allocator.free(x.bytes);
        const made = t.wraith.images().make(.{ .size = .{ .width = x.width, .height = x.height }, .format = formatOf(x.format), .levels = x.levels }, .from(x.bytes));
        const runtime = t.wraith.runtime();
        return made.get() catch |err| rt.explain(runtime, error.Failed, "{s}", .{rt.explanation(runtime, err)});
    }
};

fn formatOf(f: Set.Format) W.PixelFormat {
    return switch (f) {
        .bc3 => .bc3,
        .bc3_srgb => .bc3Srgb,
        .bc5 => .bc5,
        .bc7 => .bc7,
        .bc7_srgb => .bc7Srgb,
    };
}

/// Includes the reader's error, if that's what failed.
fn explained(given: W.Api, err: Set.Error) Api.TileError.Error {
    const runtime = given.runtime();
    const said = rt.explanation(runtime, err);
    const as: Api.TileError.Error = switch (err) {
        error.OutOfMemory => error.Failed,
        else => |e| e,
    };
    const usual = switch (err) {
        error.OutOfMemory => "out of memory",
        error.Unreadable => "not a valid Granite file, or cut short",
        error.Unsupported => "unsupported Granite version or compression",
        error.NotFound => "not in this tile set",
        error.Failed => "can't read it",
    };
    return rt.explain(runtime, as, "{s}", .{if (said.len > 0) said else usual});
}

/// The plugin's heap, as Zig has one.
const allocator: std.mem.Allocator = .{ .ptr = undefined, .vtable = &.{ .alloc = alloc, .resize = std.mem.Allocator.noResize, .remap = std.mem.Allocator.noRemap, .free = free } };
var heap: W.Heap = .none;

fn alloc(_: *anyopaque, len: usize, alignment: std.mem.Alignment, _: usize) ?[*]u8 {
    return @ptrCast(heap.alloc(len, alignment.toByteUnits()) orelse return null);
}

fn free(_: *anyopaque, memory: []u8, alignment: std.mem.Alignment, _: usize) void {
    heap.free(memory.ptr, memory.len, alignment.toByteUnits());
}

var plugin: Plugin = .{};

export fn wraith_plugin() callconv(.c) W.PluginMain {
    return .from(&plugin);
}

comptime {
    const entry: W.Entry = &wraith_plugin;
    _ = entry;
}

test {
    _ = Set;
}
