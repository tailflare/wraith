//! A plugin's object for each type its code uses, made on first use and freed when it stops.

const std = @import("std");
const os = @import("lib_os");
const lang = @import("skry_lang");
const wraith = @import("wraith");
const PluginSkry = @import("PluginSkry.zig");
const Things = @import("Things.zig");
const Seen = PluginSkry.Checked.Seen;
const Unit = lang.Unit;
const Skry = wraith.Skry;

pub const Error = error{ OutOfMemory, Failed };

/// One `X` per type, or pair of types. `X.make` makes it, or sets `why`.
pub fn ByType(comptime Of: type, comptime X: type) type {
    return struct {
        lock: os.sync.Mutex = .{},

        /// By `keyOf`. Null for failures, which are logged once.
        all: std.hash_map.Auto(u64, ?*X) = .empty,

        pub fn deinit(b: *@This(), a: std.mem.Allocator) void {
            var it = b.all.valueIterator();
            while (it.next()) |x| if (x.*) |made| a.destroy(made);
            b.all.deinit(a);
        }

        /// `T` is a type or two. Null if it can't be made. Any thread.
        pub fn get(b: *@This(), a: std.mem.Allocator, of: *Of, T: anytype) ?*X {
            const key = keyOf(T);
            b.lock.lock();
            defer b.lock.unlock();
            if (b.all.get(key)) |x| return x;
            var why: []const u8 = "out of memory";
            const made = b.make(a, of, T, &why) catch |err| {
                if (@TypeOf(T) == Skry.TypeId) of.say("can't get {s}: {s}", .{ T.name.slice(), why }) else of.say("can't get {s} with {s}: {s}", .{ T[0].name.slice(), T[1].name.slice(), why });
                // There may be memory for it later
                if (err == error.Failed) b.all.put(a, key, null) catch {};
                return null;
            };
            b.all.putAssumeCapacity(key, made);
            return made;
        }

        fn keyOf(T: anytype) u64 {
            return if (@TypeOf(T) == Skry.TypeId) T.hash else std.hash.Wyhash.hash(0, std.mem.asBytes(&[2]u64{ T[0].hash, T[1].hash }));
        }

        fn make(b: *@This(), a: std.mem.Allocator, of: *Of, T: anytype, why: *[]const u8) Error!*X {
            try b.all.ensureUnusedCapacity(a, 1);
            const x = try a.create(X);
            errdefer a.destroy(x);
            x.* = try X.make(of, T, why);
            return x;
        }
    };
}

/// In what the plugin sees.
pub fn typeIn(checked: ?Seen, T: Skry.TypeId, why: *[]const u8) Error!struct { Seen, Unit.TypeId } {
    const seen = checked orelse return failed(why, "the plugin has no Skry library");
    return .{ seen, try named(seen.unit, T, why) };
}

pub fn named(u: *const Unit, T: Skry.TypeId, why: *[]const u8) Error!Unit.TypeId {
    return u.decl(try declared(u, T, why)).type orelse failed(why, "it has no size");
}

/// The type can have no size.
pub fn declared(u: *const Unit, T: Skry.TypeId, why: *[]const u8) Error!Unit.DeclId {
    const d = u.find(T.name.slice()) orelse return failed(why, "the plugin's Skry library has no such type");
    if (u.decl(d).hash != T.hash) return failed(why, "the plugin was built with another version of it");
    return d;
}

/// The full name of `T`. Null if it lacks `attribute`, and logs it for `use`.
pub fn marked(things: *Things, T: Skry.TypeId, attribute: []const u8, without: []const u8, use: []const u8) ?[]const u8 {
    const name = T.name.slice();
    // None in tests
    const seen = things.phases.seen orelse return name;
    var why = without;
    if (declared(seen.unit, T, &why)) |d| {
        if (seen.unit.attribute(seen.unit.decl(d).attributes, attribute) != null) return name;
    } else |_| {}
    things.say("can't use {s} for {s}: {s}", .{ name, use, why });
    return null;
}

pub fn failed(why: *[]const u8, said: []const u8) error{Failed} {
    why.* = said;
    return error.Failed;
}
