//! The signed in account, from the browser and a `wraith://connect` link.

const std = @import("std");
const os = @import("lib_os");
const Image = @import("lib_gpu").Image;
const C = @import("shared_commands").Commands;
const Model = @import("Model.zig");
const Cached = @import("cached.zig").Cached;

const Account = @This();

m: *Model,

/// The daemon's last answer, one at most.
now: Cached(C.Account, "Wraith.Commands.Account") = .{},

/// Guards `picture`, which the window thread draws.
lock: os.sync.Mutex = .{},

/// Remade when `now`'s changes.
picture: ?*Image = null,

/// What `picture` was made from.
picture_data: std.ArrayList(u8) = .empty,

/// From a link, not yet sent.
code: std.ArrayList(u8) = .empty,

/// From the window thread.
sign_in_wanted: os.atomic.Value(bool) = .init(false),
sign_out_wanted: os.atomic.Value(bool) = .init(false),

pub fn deinit(acc: *Account) void {
    acc.now.clear();
    acc.code.deinit(acc.m.a);
    if (acc.picture) |p| p.release();
    acc.picture_data.deinit(acc.m.a);
}

pub fn joined(acc: *Account) void {
    acc.giveCode();
}

pub fn info(acc: *const Account) ?*const C.Account {
    return if (acc.now.items.len == 1) &acc.now.items[0] else null;
}

pub fn ask(acc: *Account) void {
    const d = acc.m.daemon orelse return;
    acc.m.calls.askQuietly(d.account(), acc, heard);
}

fn heard(acc: *Account, answer: ?C.Account) void {
    const x = answer orelse return;
    acc.now.set(acc.m.a, acc.m.unit, &.{x});
    acc.see(if (x.picture.get()) |p| p.data.slice() else "");
    acc.m.changed();
}

/// Skips unchanged data. Empty clears it.
fn see(acc: *Account, data: []const u8) void {
    if (std.mem.eql(u8, data, acc.picture_data.items)) return;
    acc.m.write(&acc.picture_data, data);
    // Drawn at 96 points at most
    const next = if (data.len > 0) Image.read(acc.m.a, data, .{ .width = 256, .height = 256 }) catch null else null;
    acc.lock.lock();
    const old = acc.picture;
    acc.picture = next;
    acc.lock.unlock();
    if (old) |p| p.release();
}

/// Any thread. The caller releases it.
pub fn look(acc: *Account) ?*Image {
    acc.lock.lock();
    defer acc.lock.unlock();
    if (acc.picture) |p| p.retain();
    return acc.picture;
}

/// From a `wraith://connect?code=` link. Null for others.
pub fn codeOf(link: []const u8) ?[]const u8 {
    const scheme = "wraith:";
    if (!std.ascii.startsWithIgnoreCase(link, scheme)) return null;
    var rest = std.mem.trimStart(u8, link[scheme.len..], "/");
    const verb = "connect";
    if (!std.ascii.startsWithIgnoreCase(rest, verb)) return null;
    rest = std.mem.trimStart(u8, rest[verb.len..], "/");
    const key = "?code=";
    if (!std.mem.startsWith(u8, rest, key)) return null;
    const code = rest[key.len..];
    const end = std.mem.indexOfAny(u8, code, "&#/") orelse code.len;
    if (end == 0) return null;
    for (code[0..end]) |c| if (!std.ascii.isAlphanumeric(c)) return null;
    return code[0..end];
}

/// Sends the daemon the code. False for other links.
pub fn follow(acc: *Account, link: []const u8) bool {
    const code = codeOf(link) orelse return false;
    acc.m.write(&acc.code, code);
    acc.giveCode();
    return true;
}

fn giveCode(acc: *Account) void {
    const d = acc.m.daemon orelse return;
    if (acc.code.items.len == 0) return;
    _ = acc.m.calls.ask(d.connect(acc.code.items), acc, done);
    acc.code.clearRetainingCapacity();
}

/// Any thread.
pub fn wantSignIn(acc: *Account) void {
    acc.sign_in_wanted.store(true, .release);
    Model.bell.set();
}

/// Any thread.
pub fn wantSignOut(acc: *Account) void {
    acc.sign_out_wanted.store(true, .release);
    Model.bell.set();
}

/// Each model step. Does nothing without the daemon.
pub fn step(acc: *Account) void {
    const d = acc.m.daemon orelse return;
    if (acc.sign_in_wanted.swap(false, .acq_rel)) _ = acc.m.calls.ask(d.signIn(), acc, done);
    if (acc.sign_out_wanted.swap(false, .acq_rel)) _ = acc.m.calls.ask(d.signOut(), acc, done);
}

/// The account comes through `changes`.
fn done(acc: *Account, _: ?void) void {
    acc.m.changed();
}

const tests = struct {
    test "a link's code" {
        try std.testing.expectEqualStrings("ab12", codeOf("wraith://connect?code=ab12").?);
        try std.testing.expectEqualStrings("ab12", codeOf("WRAITH:connect/?code=ab12&x=1").?);
        try std.testing.expectEqual(null, codeOf("wraith://connect?code="));
        try std.testing.expectEqual(null, codeOf("wraith://connect?code=a%20b"));
        try std.testing.expectEqual(null, codeOf("wraith://install/tools"));
    }
};

test {
    _ = tests;
}
