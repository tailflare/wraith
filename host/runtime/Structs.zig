//! Every plugin's structs that `any` fields can hold, so their values stay readable.

const std = @import("std");
const os = @import("lib_os");
const lang = @import("skry_lang");
const Checked = @import("PluginSkry.zig").Checked;
const Component = @import("scene/Component.zig");
const Unit = lang.Unit;
const Allocator = std.mem.Allocator;

const Structs = @This();

a: Allocator,
lock: os.sync.Mutex = .{},

/// By hash. The newest version is last.
all: std.array_hash_map.Auto(u64, Unit.Struct) = .empty,

/// Referenced until the end, as any value can use their types.
held: std.ArrayList(*const Checked) = .empty,

/// Call once nothing reads an `any`.
pub fn clear(s: *Structs) void {
    s.all.clearAndFree(s.a);
    for (s.held.items) |c| c.unref();
    s.held.clearAndFree(s.a);
}

pub fn finder(s: *Structs) Unit.Finder {
    return .{ .ctx = s, .find = find };
}

fn find(ctx: ?*anyopaque, _: *const Unit, _: usize, name: []const u8, hash: ?u64) ?Unit.Struct {
    const s: *Structs = @ptrCast(@alignCast(ctx));
    s.lock.lock();
    defer s.lock.unlock();
    if (hash) |h| return s.all.get(h);
    var i = s.all.count();
    while (i > 0) {
        i -= 1;
        const x = s.all.values()[i];
        if (std.mem.eql(u8, nameOf(x), name)) return x;
    }
    return null;
}

fn nameOf(x: Unit.Struct) []const u8 {
    return x.unit.decl(x.unit.resolved(x.type).decl).name;
}

/// Adds the structs in `u` that an `any` can hold, except ones with pointers. `checked` is null for the API's.
pub fn add(s: *Structs, u: *const Unit, variant: usize, checked: ?*const Checked) error{OutOfMemory}!void {
    var attributes: std.hash_map.Auto(Unit.DeclId, void) = .empty;
    defer attributes.deinit(s.a);
    for (u.decls) |*d| switch (d.kind) {
        .@"struct" => |x| for (x.fields) |*f| if (f.any) |attribute| try attributes.put(s.a, attribute, {}),
        else => {},
    };
    if (attributes.count() == 0) return;
    s.lock.lock();
    defer s.lock.unlock();
    var has_new = false;
    try s.held.ensureUnusedCapacity(s.a, 1);
    for (u.decls) |*d| {
        const t = d.type orelse continue;
        if (d.kind != .@"struct" or !d.only.contains(variant) or s.all.contains(d.hash)) continue;
        const is_held = for (d.attributes) |x| {
            if (attributes.contains(x.decl)) break true;
        } else false;
        if (!is_held or !Component.isWhole(u, t)) continue;
        try s.all.put(s.a, d.hash, .{ .unit = u, .variant = variant, .type = t });
        has_new = true;
    }
    if (!has_new) return;
    const c = checked orelse return;
    c.ref();
    s.held.appendAssumeCapacity(c);
}
