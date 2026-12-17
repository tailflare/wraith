//! Edits a project type in its own file, with undo. Tool thread only.

const std = @import("std");
const wraith = @import("wraith");
const Shared = @import("../../Shared.zig");
const W = wraith.Wraith;
const skry = wraith.skry;
const Text = @import("lib_view").Text;

const Building = @This();

/// Something in a type, or the type itself.
pub const Of = struct {
    /// Its file in the project, and its name in full.
    file: []const u8,
    type: []const u8,
    name: []const u8 = "",
    /// Null for after the last.
    offset: ?u32 = null,

    /// Where the field after it is, which stays there.
    next_at: ?u32 = null,
};

shared: *Shared,

/// Why the last change failed, if it did.
wrong: Text = .{},

/// How much a new struct has, for its fields to be found in.
pub const new_size = 0x40;

pub fn deinit(x: *Building) void {
    x.wrong.deinit();
}

pub fn addField(x: *Building, of: Of, is: []const u8) !void {
    try x.change(of, .addField, .{fieldAt(of, is)});
    x.step("Add", of.name);
}

fn fieldAt(of: Of, is: []const u8) W.SyntaxField {
    return .{ .name = .from(of.name), .type = .from(is), .offset = .from(of.offset) };
}

pub fn retype(x: *Building, of: Of, to: []const u8) !void {
    try x.change(of, .setFieldType, .{ str(of.name), str(to), skry.Opt(u32).from(of.next_at) });
    x.step("Change the type of", of.name);
}

pub fn rename(x: *Building, of: Of, to: []const u8) !void {
    try x.change(of, .rename, .{ str(of.name), str(to) });
    x.step("Rename", of.name);
}

/// A step once all that go are gone, with `step`.
pub fn remove(x: *Building, of: Of) !void {
    try x.change(of, .remove, .{ str(of.name), skry.Opt(u32).from(of.next_at) });
}

/// Empty, `value` is one past the last's.
pub fn addMember(x: *Building, of: Of, value: []const u8) !void {
    try x.change(of, .addMember, .{ str(of.name), str(value) });
    x.step("Add", of.name);
}

/// Empty for one past the last.
pub fn setMember(x: *Building, of: Of, value: []const u8) !void {
    try x.change(of, .setMember, .{ str(of.name), str(value) });
    x.step("Change", of.name);
}

pub fn setSize(x: *Building, of: Of, typed: []const u8) !void {
    try x.change(of, .setSize, .{try bytesIn(typed)});
    x.step("Resize", of.type);
}

/// Like `0x40`.
pub fn bytesIn(typed: []const u8) error{NotASize}!u32 {
    return std.fmt.parseInt(u32, std.mem.trim(u8, typed, " "), 0) catch error.NotASize;
}

/// Why a change failed.
pub fn why(x: *const Building, err: anyerror) []const u8 {
    return if (err == error.Wrong) x.wrong.get() else x.shared.why(err);
}

/// Adds a struct `name` beside the type and makes the field a pointer to it. `adds` makes a new field instead.
pub fn newStruct(x: *Building, of: Of, name: []const u8, adds: bool) !void {
    const a = x.shared.a;
    const before = try x.read(of.file);
    defer a.free(before);
    const with = try x.edited(before, of, .addStruct, .{ str(name), @as(u32, new_size) });
    defer a.free(with);
    const pointer = try std.fmt.allocPrint(a, "*{s}", .{name});
    defer a.free(pointer);
    const after = try if (adds) x.edited(with, of, .addField, .{fieldAt(of, pointer)}) else x.edited(with, of, .setFieldType, .{ str(of.name), str(pointer), skry.Opt(u32).from(of.next_at) });
    defer a.free(after);
    try x.write(of.file, before, after);
    x.step("Add", name);
}

/// Everything changed since the last call is one undo step, like `Delete health`.
pub fn step(x: *Building, what: []const u8, name: []const u8) void {
    const a = x.shared.a;
    const title = std.mem.concat(a, u8, &.{ what, if (name.len > 0) " " else "", name }) catch return;
    defer a.free(title);
    x.shared.api.history().step(.from(title));
}

fn str(text: []const u8) skry.String {
    return .from(text);
}

fn read(x: *Building, file: []const u8) ![]u8 {
    return x.shared.a.dupe(u8, (try x.shared.api.project().read(.from(file)).get()).slice());
}

fn change(x: *Building, of: Of, comptime how: std.meta.DeclEnum(W.Syntax), args: anytype) !void {
    const before = try x.read(of.file);
    defer x.shared.a.free(before);
    const after = try x.edited(before, of, how, args);
    defer x.shared.a.free(after);
    try x.write(of.file, before, after);
}

fn edited(x: *Building, text: []const u8, of: Of, comptime how: std.meta.DeclEnum(W.Syntax), args: anytype) ![]u8 {
    const e = try @call(.auto, @field(W.Syntax, @tagName(how)), .{ x.shared.api.syntax(), str(text), str(of.type) } ++ args).get();
    return std.mem.concat(x.shared.a, u8, &.{ text[0..e.start], e.text.slice(), text[e.end..] });
}

/// Refuses a change that would break the file, unless it's already broken.
fn check(x: *Building, file: []const u8, before: []const u8, after: []const u8) !void {
    const project = x.shared.api.project();
    const found = (try project.check(str(file), str(after)).get()).slice();
    if (found.len == 0) return;
    // Valid until the next call
    try x.wrong.set(x.shared.a, found[0].message.slice());
    if ((try project.check(str(file), str(before)).get()).len == 0) return error.Wrong;
}

fn write(x: *Building, file: []const u8, before: []const u8, after: []const u8) !void {
    if (std.mem.eql(u8, before, after)) return;
    try x.check(file, before, after);
    try x.shared.api.project().write(str(file), .from(after)).check();
    x.shared.rewrites.note(x.shared, file, before, after);
}
