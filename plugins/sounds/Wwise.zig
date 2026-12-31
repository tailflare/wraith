//! Opens Wwise's `.wem`s, and those in its banks and packages.

const std = @import("std");
const builtin = @import("shared_builtin");
const wraith = @import("wraith");
const rt = @import("skry_rt_zig");
const Opener = @import("Opener.zig");
const Loose = @import("Loose.zig");
const Bank = @import("wwise/Bank.zig");
const Package = @import("wwise/Package.zig");
const Names = @import("wwise/Names.zig");
const reading = @import("reading.zig");
const W = wraith.Wraith;
const Skry = wraith.Skry;

const Wwise = @This();

o: Opener,
loose: *Loose,
handlers: [3]Skry.Owned = @splat(.none),

const Error = Opener.Error;

pub fn start(w: *Wwise) void {
    w.handlers = .{
        w.o.handle("wem", .{ .sound = .init(w, wemSound) }),
        w.o.handle("bnk", .{ .sound = .init(w, In(bankPart).sound), .items = .init(w, bankItems), .read = .init(w, In(bankPart).read) }),
        w.o.handle("pck", .{ .sound = .init(w, In(packagePart).sound), .items = .init(w, packageItems), .read = .init(w, In(packagePart).read) }),
    };
}

/// Waits for what's being opened.
pub fn stop(w: *Wwise) void {
    for (w.handlers) |h| h.drop();
}

/// Where a sound is in what holds it.
const Part = struct { sound: u64, at: u64, size: u64 };

/// What opens an item, as `partOf` finds it.
fn In(comptime partOf: fn (*Wwise, W.ByteReader, u64) reading.Error!?Part) type {
    return struct {
        fn sound(w: *Wwise, asset: W.Asset, data: W.ByteReader, item: u64) Error!W.Sound {
            const blob = try @This().read(w, asset, data, item);
            defer blob.owner.drop();
            return w.o.open(blob, .wem, .{});
        }

        fn read(w: *Wwise, asset: W.Asset, data: W.ByteReader, item: u64) Error!Skry.Blob {
            const part = partOf(w, data, item) catch |err| return w.o.explained(err);
            const p = part orelse return w.o.fail(error.NotFound, "there's no such sound in it", .{});
            return w.whole(asset, data, p);
        }
    };
}

fn wemSound(w: *Wwise, _: W.Asset, data: W.ByteReader, _: u64) Error!W.Sound {
    const blob = try w.o.readAll(data);
    defer blob.owner.drop();
    return w.o.open(blob, .wem, .{});
}

fn bankPart(w: *Wwise, data: W.ByteReader, item: u64) reading.Error!?Part {
    return w.partOfBank(data, 0, reading.sizeOf(data), item);
}

fn partOfBank(w: *Wwise, data: W.ByteReader, at: u64, size: u64, sound: u64) reading.Error!?Part {
    var bank: Bank = try .read(w.o.a, data, at, size);
    defer bank.deinit(w.o.a);
    for (bank.sounds) |s| if (s.id == sound) return .{ .sound = s.id, .at = s.at, .size = s.size };
    return null;
}

fn bankItems(w: *Wwise, _: W.Asset, data: W.ByteReader, into: W.AssetItems) Error!void {
    var bank: Bank = Bank.read(w.o.a, data, 0, reading.sizeOf(data)) catch |err| return w.o.explained(err);
    defer bank.deinit(w.o.a);
    for (bank.sounds) |s| try w.add(into, .{ .item = s.id, .sound = s.id, .size = s.size });
}

/// A package's sounds are numbered as they come, and then those in its banks, by bank and id.
const inside = 32;

fn packagePart(w: *Wwise, data: W.ByteReader, item: u64) reading.Error!?Part {
    var package: Package = try .read(w.o.a, data);
    defer package.deinit(w.o.a);
    const bank = item >> inside;
    if (bank > package.banks.len) return null;
    if (bank > 0) {
        const b = package.banks[@intCast(bank - 1)];
        return w.partOfBank(data, b.at, b.size, @as(u32, @truncate(item)));
    }
    if (item >= package.sounds.len) return null;
    const s = package.sounds[@intCast(item)];
    return .{ .sound = s.id, .at = s.at, .size = s.size };
}

fn packageItems(w: *Wwise, _: W.Asset, data: W.ByteReader, into: W.AssetItems) Error!void {
    var package: Package = Package.read(w.o.a, data) catch |err| return w.o.explained(err);
    defer package.deinit(w.o.a);
    for (package.sounds, 0..) |s, i| try w.add(into, .{ .item = i, .sound = s.id, .size = s.size, .language = package.languageOf(s) });
    for (package.banks, 1..) |b, i| {
        var bank: Bank = Bank.read(w.o.a, data, b.at, b.size) catch |err| return w.o.explained(err);
        defer bank.deinit(w.o.a);
        for (bank.sounds) |s| try w.add(into, .{ .item = (@as(u64, i) << inside) | s.id, .sound = s.id, .size = s.size, .language = package.languageOf(b) });
    }
}

const Item = struct { item: u64, sound: u64, size: u64, language: ?[]const u8 = null };

fn add(w: *Wwise, into: W.AssetItems, i: Item) Error!void {
    const name = w.nameOf(i) catch return w.o.explained(error.OutOfMemory);
    defer w.o.a.free(name);
    Opener.add(into, i.item, name, i.size);
}

fn nameOf(w: *Wwise, i: Item) error{OutOfMemory}![]const u8 {
    var number: [20]u8 = undefined;
    const name = w.loose.nameOf(i.sound) orelse (std.fmt.bufPrint(&number, "{d}", .{i.sound}) catch unreachable);
    return if (i.language) |l| std.fmt.allocPrint(w.o.a, "{s} ({s})", .{ name, l }) else w.o.a.dupe(u8, name);
}

/// All of a sound, from another file if this one only has its start. Drop its owner.
fn whole(w: *Wwise, asset: W.Asset, data: W.ByteReader, p: Part) Error!Skry.Blob {
    const blob = data.read(p.at, p.size) catch |err| return w.o.failed(err);
    if (!Bank.isCut(blob.bytes.slice())) return blob;
    defer blob.owner.drop();
    if (w.loose.read(p.sound, Opener.pathOf(&asset)) catch |err| return w.o.failed(err)) |found| return found;
    if (try w.inAssets(p.sound)) |found| return found;
    return w.o.fail(error.NotFound, "only its start is here, and the file with all of it, {d}.wem, can't be found", .{p.sound});
}

/// A sound's `.wem` in the game's archives.
fn inAssets(w: *Wwise, sound: u64) Error!?Skry.Blob {
    const file = std.fmt.allocPrint(w.o.a, "{d}.wem", .{sound}) catch return w.o.explained(error.OutOfMemory);
    defer w.o.a.free(file);
    const assets = w.o.api.assets();
    const found = rt.await(builtin.io, assets.find(.{ .folder = .empty, .text = .from(file), .without = .empty })) catch return null;
    for (assets.get(found)) |one| for (one.ids.slice()) |id| {
        if (id.kind != .path or !std.ascii.eqlIgnoreCase(std.fs.path.basenamePosix(id.text.slice()), file)) continue;
        return assets.read(one.number) catch |err| return w.o.failed(err);
    };
    return null;
}

test {
    _ = Bank;
    _ = Package;
    _ = Names;
}
