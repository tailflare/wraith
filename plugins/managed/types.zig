//! The types every backend shares, and the metadata flags and element types, which are the same in all of them.

const std = @import("std");

pub const Domain = opaque {};
pub const Assembly = opaque {};
pub const Image = opaque {};
pub const Class = opaque {};
pub const Field = opaque {};
pub const Method = opaque {};
pub const Type = opaque {};
pub const Object = opaque {};
pub const String = opaque {};
pub const Thread = opaque {};
pub const Name = ?[*:0]const u8;
pub const Iter = *?*anyopaque;

/// Where things are in objects, from their starts.
pub const Layout = struct {
    /// The size of the header before an object's fields, a string's length or a boxed value.
    header: u32,

    /// How many an array has, and the first of them.
    count: u32,
    first: u32,
};

const word = @sizeOf(usize);

/// Mono's and IL2CPP's: a class and a lock, and an array's bounds before its length.
pub const unity_layout: Layout = .{ .header = 2 * word, .count = 3 * word, .first = 4 * word };

/// The `i`th of array `o`, each `size` bytes.
pub fn itemAt(layout: Layout, o: *Object, i: usize, size: usize) *anyopaque {
    return @as([*]u8, @ptrCast(o)) + layout.first + i * size;
}

pub const field_static = 0x10;
pub const field_literal = 0x40;
pub const method_static = 0x10;
pub const method_virtual = 0x40;
pub const method_abstract = 0x400;

/// Of its implementation flags: `extern`, with its code in the engine.
pub const method_internal = 0x1000;

/// A thread static's offset: each thread has its own.
pub const thread_static = std.math.maxInt(u32);

/// What a type is, from `type_get_type`, the same in both.
pub const ElementType = enum(u8) {
    end = 0x00,
    void = 0x01,
    boolean = 0x02,
    char = 0x03,
    i1 = 0x04,
    u1 = 0x05,
    i2 = 0x06,
    u2 = 0x07,
    i4 = 0x08,
    u4 = 0x09,
    i8 = 0x0a,
    u8 = 0x0b,
    r4 = 0x0c,
    r8 = 0x0d,
    string = 0x0e,
    ptr = 0x0f,
    byref = 0x10,
    valuetype = 0x11,
    class = 0x12,
    @"var" = 0x13,
    array = 0x14,
    genericinst = 0x15,
    typedbyref = 0x16,
    i = 0x18,
    u = 0x19,
    fnptr = 0x1b,
    object = 0x1c,
    szarray = 0x1d,
    mvar = 0x1e,
    _,
};

pub fn span(n: Name) []const u8 {
    return std.mem.span(n orelse return "");
}

pub fn kindOf(raw: c_int) ElementType {
    return @fromBackingInt(@intCast(@as(u8, @truncate(@as(c_uint, @bitCast(raw))))));
}
