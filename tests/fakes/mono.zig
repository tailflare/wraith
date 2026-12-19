//! Enough of Mono for the tests, as `mono-2.0-bdwgc.dll`, with the game from `csharp.zig`.

const std = @import("std");
const cs = @import("csharp.zig");

const Name = cs.Name;
const Image = cs.Image;
const Type = cs.Type;
const Field = cs.Field;
const Method = cs.Method;
const Class = cs.Class;
const Object = cs.Object;
const String = cs.String;
const known = cs.known;
const next = cs.next;

const VTable = struct { class: *Class };

/// An object's first word is its vtable.
pub fn headOf(c: *Class) *const anyopaque {
    return vtableOf(c);
}

fn vtableOf(c: *Class) *const VTable {
    if (c.vtable) |v| return @ptrCast(@alignCast(v));
    const v = std.heap.page_allocator.create(VTable) catch unreachable;
    v.* = .{ .class = c };
    c.vtable = v;
    return v;
}

pub fn classOf(o: *Object) *Class {
    return @as(*const VTable, @ptrCast(@alignCast(o.head))).class;
}

// What Mono exports

var domain: u8 = 0;

export fn mono_get_corlib() ?*Image {
    return &cs.corlib;
}

export fn mono_get_root_domain() ?*u8 {
    return &domain;
}

export fn mono_domain_get() ?*u8 {
    return if (cs.here) &domain else null;
}

export fn mono_thread_attach(_: *u8) ?*anyopaque {
    cs.attach();
    return &domain;
}

export fn mono_thread_detach(_: *anyopaque) void {
    cs.detach();
}

export fn mono_assembly_foreach(each: *const fn (?*anyopaque, ?*anyopaque) callconv(.c) void, data: ?*anyopaque) void {
    known();
    each(&cs.corlib, data);
    each(&cs.game, data);
}

export fn mono_assembly_get_image(x: *Image) ?*Image {
    return x;
}

export fn mono_image_get_name(x: *Image) Name {
    return x.name;
}

export fn mono_image_get_table_rows(x: *Image, _: c_int) c_int {
    return @intCast(x.classes.len);
}

export fn mono_class_get(x: *Image, token: u32) ?*Class {
    known();
    return x.classes[(token & 0xffffff) - 1];
}

export fn mono_class_from_name(x: *Image, namespace: Name, name: Name) ?*Class {
    return cs.classNamed(x, namespace, name);
}

export fn mono_class_get_name(c: *Class) Name {
    return c.name;
}

export fn mono_class_get_namespace(c: *Class) Name {
    return c.namespace;
}

export fn mono_class_get_parent(c: *Class) ?*Class {
    return c.parent;
}

export fn mono_class_get_nesting_type(c: *Class) ?*Class {
    return c.outer;
}

export fn mono_class_is_assignable_from(to: *Class, c: *Class) i32 {
    return @intFromBool(cs.isAssignable(to, c));
}

export fn mono_class_get_image(c: *Class) ?*Image {
    return c.image;
}

export fn mono_class_get_nested_types(c: *Class, iter: *usize) ?*Class {
    return next(Class, c.nested, iter);
}

export fn mono_class_get_fields(c: *Class, iter: *usize) ?*Field {
    return next(Field, c.fields, iter);
}

export fn mono_class_get_methods(c: *Class, iter: *usize) ?*Method {
    return next(Method, c.methods, iter);
}

export fn mono_class_instance_size(c: *Class) i32 {
    return c.size;
}

export fn mono_class_is_valuetype(c: *Class) i32 {
    return @intFromBool(c.shape != .object);
}

export fn mono_class_is_enum(c: *Class) i32 {
    return @intFromBool(c.shape == .enumeration);
}

export fn mono_class_enum_basetype(c: *Class) ?*Type {
    return c.base;
}

export fn mono_class_from_mono_type(t: *Type) ?*Class {
    return t.class;
}

export fn mono_class_get_type(c: *Class) ?*Type {
    return c.type;
}

export fn mono_type_get_object(_: *anyopaque, ty: *Type) ?*Object {
    return cs.typeObject(ty);
}

export fn mono_class_get_element_class(c: *Class) ?*Class {
    return c.element;
}

export fn mono_class_vtable(_: *u8, c: *Class) ?*const VTable {
    known();
    return vtableOf(c);
}

export fn mono_vtable_get_static_field_data(v: *const VTable) ?*anyopaque {
    return v.class.statics;
}

export fn mono_field_get_name(f: *Field) Name {
    return f.name;
}

export fn mono_field_get_offset(f: *Field) u32 {
    return f.offset;
}

export fn mono_field_get_type(f: *Field) ?*Type {
    return f.type;
}

export fn mono_field_get_flags(f: *Field) u32 {
    return f.flags;
}

export fn mono_field_get_parent(f: *Field) ?*Class {
    return f.class;
}

export fn mono_field_static_get_value(_: *const VTable, f: *Field, out: [*]u8) void {
    const from = cs.staticBytes(f);
    @memcpy(out[0..from.len], from);
}

export fn mono_field_static_set_value(_: *const VTable, f: *Field, value: ?[*]u8) void {
    known();
    cs.put(cs.bytesOf(f.class.statics.?, f), f, value);
}

export fn mono_field_get_value(o: *Object, f: *Field, out: [*]u8) void {
    known();
    const from = cs.bytesOf(o, f);
    @memcpy(out[0..from.len], from);
}

export fn mono_field_set_value(o: *Object, f: *Field, value: ?[*]u8) void {
    known();
    cs.put(cs.bytesOf(o, f), f, value);
}

export fn mono_type_get_name(t: *Type) ?[*:0]u8 {
    return std.heap.c_allocator.dupeSentinel(u8, std.mem.span(t.name), 0) catch null;
}

export fn mono_free(p: ?[*:0]u8) void {
    std.heap.c_allocator.free(std.mem.span(p orelse return));
}

export fn mono_type_get_type(t: *Type) c_int {
    return t.kind;
}

export fn mono_type_is_byref(t: *Type) i32 {
    return @intFromBool(t.by_ref);
}

export fn mono_method_get_name(m: *Method) Name {
    return m.name;
}

export fn mono_method_get_class(m: *Method) ?*Class {
    return m.class;
}

export fn mono_method_get_flags(m: *Method, implementation: ?*u32) u32 {
    if (implementation) |x| x.* = if (m.internal) 0x1000 else 0;
    return m.flags;
}

export fn mono_method_get_param_names(m: *Method, out: [*]Name) void {
    @memcpy(out[0..m.names.len], m.names);
}

export fn mono_method_signature(m: *Method) ?*Method {
    known();
    return m;
}

export fn mono_signature_get_param_count(m: *Method) u32 {
    return @intCast(m.params.len);
}

export fn mono_signature_get_params(m: *Method, iter: *usize) ?*Type {
    return next(Type, m.params, iter);
}

export fn mono_signature_get_return_type(m: *Method) ?*Type {
    return m.gives;
}

export fn mono_compile_method(m: *Method) ?*const anyopaque {
    known();
    if (m.flags & cs.abstract != 0) @panic("it compiled what's abstract");
    return m.code;
}

export fn mono_lookup_internal_call(m: *Method) ?*const anyopaque {
    known();
    return if (m.internal) m.code else null;
}

export fn mono_object_get_class(o: *Object) ?*Class {
    return classOf(o);
}

export fn mono_object_unbox(o: *Object) ?*anyopaque {
    return cs.unbox(o);
}

export fn mono_object_get_virtual_method(o: *Object, m: *Method) ?*Method {
    return cs.overrideOf(classOf(o), m);
}

export fn mono_object_new(_: *u8, c: *Class) ?*Object {
    known();
    return cs.room(c, @intCast(c.size));
}

export fn mono_array_new(_: *u8, c: *Class, n: usize) ?*Object {
    return cs.arrayOf(c, n);
}

export fn mono_gc_wbarrier_set_arrayref(_: *Object, to: *?*Object, value: ?*Object) void {
    known();
    to.* = value;
}

export fn mono_gc_wbarrier_value_copy(to: [*]u8, from: [*]const u8, count: c_int, c: *Class) void {
    known();
    const size = cs.sizeIn(c) * @as(usize, @intCast(count));
    @memcpy(to[0..size], from[0..size]);
}

export fn mono_string_new_len(_: *u8, from: [*]const u8, len: c_uint) ?*String {
    known();
    return cs.text(from[0..len]);
}

export fn mono_string_chars(s: *String) ?[*]const u16 {
    return cs.chars(s);
}

export fn mono_string_length(s: *String) i32 {
    return s.length;
}

export fn mono_runtime_invoke(m: *Method, this: ?*anyopaque, args: [*]const ?*anyopaque, thrown: ?*?*Object) ?*Object {
    return cs.invoke(m, this, args, thrown);
}

export fn mono_gchandle_new(o: *Object, pinned: i32) u32 {
    return cs.hold(o, pinned != 0);
}

export fn mono_gchandle_get_target(h: u32) ?*Object {
    return cs.heldBy(h);
}

export fn mono_gchandle_free(h: u32) void {
    cs.letGo(h);
}
