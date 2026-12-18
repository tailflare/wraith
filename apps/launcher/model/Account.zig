//! Who's signed in on this PC, which the daemon knows. Signing in goes through the browser, which comes back with a
//! `wraith://connect?code=` link for the daemon.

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
watching: bool = false,

/// Guards `picture`, which the window's thread draws.
lock: os.sync.Mutex = .{},

/// Their picture, made from `now`'s when it changes.
picture: ?*Image = null,

/// What `picture` was made from.
picture_data: std.ArrayList(u8) = .empty,

/// A code a link brought that the daemon hasn't been given yet.
code: std.ArrayList(u8) = .empty,

/// What the player asked for, from the window's thread.
sign_in_wanted: os.atomic.Value(bool) = .init(false),
sign_out_wanted: os.atomic.Value(bool) = .init(false),

pub fn deinit(acc: *Account) void {
    acc.now.clear();
    acc.code.deinit(acc.m.a);
    if (acc.picture) |p| p.release();
    acc.picture_data.deinit(acc.m.a);
}

pub fn joined(acc: *Account) void {
    acc.watching = false;
    acc.watch();
    acc.giveCode();
}

/// The daemon's last answer.
pub fn info(acc: *const Account) ?*const C.Account {
    return if (acc.now.items.len == 1) &acc.now.items[0] else null;
}

fn watch(acc: *Account) void {
    const d = acc.m.daemon orelse return;
    if (acc.watching) return;
    acc.watching = true;
    acc.m.calls.askQuietly(d.account(if (acc.info()) |x| x.change else 0), acc, heard);
}

fn heard(acc: *Account, answer: ?C.Account) void {
    acc.watching = false;
    // Not again till it's back
    const x = answer orelse return;
    acc.now.set(acc.m.a, acc.m.unit, &.{x});
    acc.see(if (x.picture.get()) |p| p.data.slice() else "");
    acc.m.changed();
    acc.watch();
}

/// Makes `picture` from `data`, unless it's what it was made from. Empty for none.
fn see(acc: *Account, data: []const u8) void {
    if (std.mem.eql(u8, data, acc.picture_data.items)) return;
    acc.m.write(&acc.picture_data, data);
    // Drawn at most 96 points, on any display
    const next = if (data.len > 0) Image.read(acc.m.a, data, .{ .width = 256, .height = 256 }) catch null else null;
    acc.lock.lock();
    const old = acc.picture;
    acc.picture = next;
    acc.lock.unlock();
    if (old) |p| p.release();
}

/// Their picture, or null, from any thread. The caller releases it.
pub fn look(acc: *Account) ?*Image {
    acc.lock.lock();
    defer acc.lock.unlock();
    if (acc.picture) |p| p.retain();
    return acc.picture;
}

/// The code in a `wraith://connect?code=` link, or null if it isn't one.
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

/// Gives the daemon the code `link` has. False if it isn't a `wraith://connect` link.
pub fn follow(acc: *Account, link: []const u8) bool {
    const code = codeOf(link) orelse return false;
    acc.m.write(&acc.code, code);
    acc.giveCode();
    return true;
}

fn giveCode(acc: *Account) void {
    const d = acc.m.daemon orelse return;
    if (acc.code.items.len == 0) return;
    _ = acc.m.calls.ask(d.connect(.from(acc.code.items)), acc, done);
    acc.code.clearRetainingCapacity();
}

/// From any thread.
pub fn wantSignIn(acc: *Account) void {
    acc.sign_in_wanted.store(true, .release);
    Model.bell.set();
}

/// From any thread.
pub fn wantSignOut(acc: *Account) void {
    acc.sign_out_wanted.store(true, .release);
    Model.bell.set();
}

/// On each of the model's steps while the daemon's there.
pub fn step(acc: *Account) void {
    const d = acc.m.daemon orelse return;
    if (acc.sign_in_wanted.swap(false, .acq_rel)) _ = acc.m.calls.ask(d.signIn(), acc, done);
    if (acc.sign_out_wanted.swap(false, .acq_rel)) _ = acc.m.calls.ask(d.signOut(), acc, done);
}

/// What it did comes as it's watched.
fn done(acc: *Account, _: ?void) void {
    acc.m.changed();
}

test "a link's code" {
    try std.testing.expectEqualStrings("ab12", codeOf("wraith://connect?code=ab12").?);
    try std.testing.expectEqualStrings("ab12", codeOf("WRAITH:connect/?code=ab12&x=1").?);
    try std.testing.expectEqual(null, codeOf("wraith://connect?code="));
    try std.testing.expectEqual(null, codeOf("wraith://connect?code=a%20b"));
    try std.testing.expectEqual(null, codeOf("wraith://install/tools"));
}
