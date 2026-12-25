//! Epic Games Store: the launcher's `.item` manifests, and `.egstore` beside each game. A game's id is its namespace, as
//! each of its builds has its own AppName.

const std = @import("std");
const os = @import("lib_os");
const stores = @import("root.zig");
const files = @import("files.zig");

pub fn discover(arena: std.mem.Allocator, io: std.Io, places: stores.Places, into: *std.ArrayList(stores.Found)) stores.Error!void {
    for (try items(arena, io, places)) |item| {
        if (!item.isGame() or item.bIsIncompleteInstall) continue;
        const dir = files.trimDir(item.InstallLocation);
        if (!files.exists(io, dir)) continue;
        const exe = if (item.LaunchExecutable.len > 0) try std.fs.path.join(arena, &.{ dir, item.LaunchExecutable }) else null;
        try into.append(arena, .{ .store = .epic, .key = item.CatalogNamespace, .start_key = item.AppName, .name = item.DisplayName, .dir = dir, .exe = exe });
    }
}

/// Finds the install by the launcher's records, the deepest if nested, or by `.egstore` for a moved copy.
pub fn identify(arena: std.mem.Allocator, io: std.Io, exe: []const u8, places: stores.Places) stores.Error!?stores.Found {
    const all = try items(arena, io, places);
    var installed: ?Item = null;
    for (all) |item| {
        if (!item.isGame() or !os.path.within(item.InstallLocation, exe)) continue;
        if (installed == null or item.InstallLocation.len > installed.?.InstallLocation.len) installed = item;
    }
    if (installed) |item| return .{ .store = .epic, .key = item.CatalogNamespace, .start_key = item.AppName, .name = item.DisplayName, .dir = files.trimDir(item.InstallLocation) };

    var dirs = os.path.ancestors(exe, files.max_depth);
    while (dirs.next()) |dir| {
        for (try files.list(arena, io, try std.fs.path.join(arena, &.{ dir, ".egstore" }), "", ".mancpn")) |path| {
            const text = try files.read(arena, io, path) orelse continue;
            const mancpn = std.json.parseFromSliceLeaky(struct { AppName: []const u8, CatalogNamespace: []const u8 }, arena, text, .{ .ignore_unknown_fields = true }) catch continue;
            if (mancpn.AppName.len == 0 or mancpn.CatalogNamespace.len == 0) continue;
            const name = for (all) |item| {
                if (std.mem.eql(u8, item.AppName, mancpn.AppName)) break item.DisplayName;
            } else null;
            return .{ .store = .epic, .key = mancpn.CatalogNamespace, .start_key = mancpn.AppName, .name = name, .dir = dir };
        }
    }
    return null;
}

/// A picture Epic has of a game. Its launcher only saves where it is.
pub const Art = struct {
    url: []const u8,

    /// In lowercase hex.
    md5: []const u8,
};

const Shape = @import("steam.zig").Shape;

/// The picture of the installed game `namespace`, from the launcher's saved catalog. Null if it has none.
pub fn art(arena: std.mem.Allocator, io: std.Io, places: stores.Places, namespace: []const u8, shape: Shape) stores.Error!?Art {
    const id = for (try items(arena, io, places)) |item| {
        if (item.isGame() and std.mem.eql(u8, item.CatalogNamespace, namespace)) break item.CatalogItemId;
    } else return null;
    const data = std.fs.path.dirname(places.epic.?) orelse return null;
    const text = std.Io.Dir.cwd().readFileAlloc(io, try std.fs.path.join(arena, &.{ data, "Catalog", "catcache.bin" }), arena, .unlimited) catch |err| return if (err == error.OutOfMemory) error.OutOfMemory else null;
    // JSON in base64
    const base64 = std.base64.standard.Decoder;
    const json = try arena.alloc(u8, base64.calcSizeForSlice(text) catch return null);
    base64.decode(json, text) catch return null;
    const Listed = struct {
        id: []const u8 = "",
        namespace: []const u8 = "",
        keyImages: []const struct { type: []const u8 = "", url: []const u8 = "", md5: []const u8 = "" } = &.{},
    };
    const listed = std.json.parseFromSliceLeaky([]const Listed, arena, json, .{ .ignore_unknown_fields = true }) catch |err| return if (err == error.OutOfMemory) error.OutOfMemory else null;
    const kinds: [2][]const u8 = if (shape == .tall) .{ "DieselGameBoxTall", "DieselGameBox" } else .{ "DieselGameBox", "DieselGameBoxTall" };
    for (listed) |x| {
        if (!std.mem.eql(u8, x.id, id) or !std.mem.eql(u8, x.namespace, namespace)) continue;
        for (kinds) |kind| for (x.keyImages) |i| {
            if (!std.mem.eql(u8, i.type, kind) or !std.mem.startsWith(u8, i.url, "https://") or !isMd5(i.md5)) continue;
            return .{ .url = i.url, .md5 = try std.ascii.allocLowerString(arena, i.md5) };
        };
    }
    return null;
}

fn isMd5(text: []const u8) bool {
    for (text) |c| if (!std.ascii.isHex(c)) return false;
    return text.len == 32;
}

const Item = struct {
    CatalogNamespace: []const u8 = "",
    CatalogItemId: []const u8 = "",
    AppName: []const u8 = "",
    DisplayName: ?[]const u8 = null,
    InstallLocation: []const u8 = "",

    /// Relative to `InstallLocation`.
    LaunchExecutable: []const u8 = "",

    bIsIncompleteInstall: bool = false,
    MainGameAppName: ?[]const u8 = null,
    bIsApplication: bool = true,

    /// Set for engine plugins, whose `InstallLocation` is the engine's.
    HostInstallationGuid: ?[]const u8 = null,

    fn isGame(i: Item) bool {
        if (i.CatalogNamespace.len == 0 or i.AppName.len == 0 or i.InstallLocation.len == 0 or !i.bIsApplication) return false;
        if (i.HostInstallationGuid) |host| if (host.len > 0) return false;
        const main = i.MainGameAppName orelse return true;
        return main.len == 0 or std.mem.eql(u8, main, i.AppName);
    }
};

fn items(arena: std.mem.Allocator, io: std.Io, places: stores.Places) stores.Error![]const Item {
    const dir = places.epic orelse return &.{};
    var out: std.ArrayList(Item) = .empty;
    for (try files.list(arena, io, dir, "", ".item")) |path| {
        const text = try files.read(arena, io, path) orelse continue;
        try out.append(arena, std.json.parseFromSliceLeaky(Item, arena, text, .{ .ignore_unknown_fields = true }) catch continue);
    }
    return out.items;
}
