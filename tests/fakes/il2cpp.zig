//! Enough of IL2CPP for the tests, as `GameAssembly.dll`, with the game from `csharp.zig`.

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

/// An object's first word is its class.
pub fn headOf(c: *Class) *const anyopaque {
    return c;
}

pub fn classOf(o: *Object) *Class {
    return @ptrCast(@alignCast(@constCast(o.head)));
}

// What IL2CPP exports

var domain: u8 = 0;

export fn il2cpp_get_corlib() ?*Image {
    return &cs.corlib;
}

export fn il2cpp_domain_get() ?*u8 {
    return &domain;
}

export fn il2cpp_domain_get_assemblies(_: *u8, count: *usize) [*]const *Image {
    known();
    const all = struct {
        const all = [_]*Image{ &cs.corlib, &cs.game };
    }.all;
    count.* = all.len;
    return &all;
}

export fn il2cpp_thread_current() ?*u8 {
    return if (cs.here) &domain else null;
}

export fn il2cpp_thread_attach(_: *u8) ?*anyopaque {
    cs.attach();
    return &domain;
}

export fn il2cpp_thread_detach(_: *anyopaque) void {
    cs.detach();
}

export fn il2cpp_assembly_get_image(x: *Image) ?*Image {
    return x;
}

export fn il2cpp_image_get_name(x: *Image) Name {
    return x.name;
}

export fn il2cpp_image_get_class_count(x: *Image) usize {
    return x.classes.len;
}

export fn il2cpp_image_get_class(x: *Image, i: usize) ?*Class {
    known();
    return x.classes[i];
}

export fn il2cpp_class_from_name(x: *Image, namespace: Name, name: Name) ?*Class {
    return cs.classNamed(x, namespace, name);
}

export fn il2cpp_class_get_name(c: *Class) Name {
    return c.name;
}

export fn il2cpp_class_get_namespace(c: *Class) Name {
    return c.namespace;
}

export fn il2cpp_class_get_parent(c: *Class) ?*Class {
    return c.parent;
}

export fn il2cpp_class_get_declaring_type(c: *Class) ?*Class {
    return c.outer;
}

export fn il2cpp_class_get_image(c: *Class) ?*Image {
    return c.image;
}

export fn il2cpp_class_get_nested_types(c: *Class, iter: *usize) ?*Class {
    return next(Class, c.nested, iter);
}

export fn il2cpp_class_get_fields(c: *Class, iter: *usize) ?*Field {
    return next(Field, c.fields, iter);
}

export fn il2cpp_class_get_methods(c: *Class, iter: *usize) ?*Method {
    return next(Method, c.methods, iter);
}

export fn il2cpp_class_is_assignable_from(to: *Class, c: *Class) bool {
    return cs.isAssignable(to, c);
}

export fn il2cpp_class_is_generic(_: *Class) bool {
    return false;
}

export fn il2cpp_class_instance_size(c: *Class) i32 {
    return c.size;
}

export fn il2cpp_class_is_valuetype(c: *Class) bool {
    return c.shape != .object;
}

export fn il2cpp_class_is_enum(c: *Class) bool {
    return c.shape == .enumeration;
}

export fn il2cpp_class_enum_basetype(c: *Class) ?*Type {
    return c.base;
}

export fn il2cpp_class_from_type(t: *Type) ?*Class {
    return t.class;
}

export fn il2cpp_class_get_type(c: *Class) ?*Type {
    return c.type;
}

export fn il2cpp_type_get_object(ty: *Type) ?*Object {
    return cs.typeObject(ty);
}

export fn il2cpp_class_get_element_class(c: *Class) ?*Class {
    return c.element;
}

export fn il2cpp_class_get_static_field_data(c: *Class) ?*anyopaque {
    if (!c.ready) @panic("its static constructor hasn't run");
    return c.statics;
}

export fn il2cpp_runtime_class_init(c: *Class) void {
    known();
    c.ready = true;
}

export fn il2cpp_field_get_name(f: *Field) Name {
    return f.name;
}

export fn il2cpp_field_get_offset(f: *Field) usize {
    return f.offset;
}

export fn il2cpp_field_get_type(f: *Field) ?*Type {
    return f.type;
}

export fn il2cpp_field_get_flags(f: *Field) c_int {
    return @intCast(f.flags);
}

export fn il2cpp_field_get_parent(f: *Field) ?*Class {
    return f.class;
}

export fn il2cpp_field_static_get_value(f: *Field, out: [*]u8) void {
    const from = cs.staticBytes(f);
    @memcpy(out[0..from.len], from);
}

export fn il2cpp_field_static_set_value(f: *Field, value: ?[*]u8) void {
    known();
    cs.put(cs.bytesOf(f.class.statics.?, f), f, value);
}

export fn il2cpp_field_get_value(o: *Object, f: *Field, out: [*]u8) void {
    known();
    const from = cs.bytesOf(o, f);
    @memcpy(out[0..from.len], from);
}

export fn il2cpp_field_set_value(o: *Object, f: *Field, value: ?[*]u8) void {
    known();
    cs.put(cs.bytesOf(o, f), f, value);
}

export fn il2cpp_type_get_name(t: *Type) ?[*:0]u8 {
    return std.heap.c_allocator.dupeSentinel(u8, std.mem.span(t.name), 0) catch null;
}

export fn il2cpp_free(p: ?[*:0]u8) void {
    std.heap.c_allocator.free(std.mem.span(p orelse return));
}

export fn il2cpp_type_get_type(t: *Type) c_int {
    return t.kind;
}

export fn il2cpp_method_get_name(m: *Method) Name {
    return m.name;
}

export fn il2cpp_method_get_class(m: *Method) ?*Class {
    return m.class;
}

export fn il2cpp_method_get_flags(m: *Method, implementation: ?*u32) u32 {
    if (implementation) |x| x.* = if (m.internal) 0x1000 else 0;
    return m.flags;
}

export fn il2cpp_method_get_param_count(m: *Method) u32 {
    return @intCast(m.params.len);
}

export fn il2cpp_method_get_param(m: *Method, i: u32) ?*Type {
    return if (i < m.params.len) m.params[i] else null;
}

export fn il2cpp_method_get_param_name(m: *Method, i: u32) Name {
    return m.names[i];
}

export fn il2cpp_method_get_return_type(m: *Method) ?*Type {
    return m.gives;
}

/// Finds one by name, one with its signature, and one whose method was stripped.
export fn il2cpp_resolve_icall(name: [*:0]const u8) ?*const anyopaque {
    const is = struct {
        fn is(a: [*:0]const u8, b: []const u8) bool {
            return std.mem.eql(u8, std.mem.span(a), b);
        }
    }.is;
    if (is(name, "UnityEngine.Time::get_deltaTime")) return cs.get_delta_time.code;
    if (is(name, "UnityEngine.Time::setLayer(System.Int32,System.Single)")) return cs.set_layer.code;
    if (is(name, "UnityEngine.Time::get_timeScale")) return &timeScale;
    if (is(name, "UnityEngine.Time::get_frameCount")) return cs.get_frame_count.code;
    return null;
}

fn timeScale() callconv(.c) f32 {
    return 0.5;
}

export fn il2cpp_object_get_class(o: *Object) ?*Class {
    return classOf(o);
}

export fn il2cpp_object_get_virtual_method(o: *Object, m: *Method) ?*Method {
    return cs.overrideOf(classOf(o), m);
}

export fn il2cpp_object_unbox(o: *Object) ?*anyopaque {
    return cs.unbox(o);
}

export fn il2cpp_object_new(c: *Class) ?*Object {
    known();
    return cs.room(c, @intCast(c.size));
}

export fn il2cpp_array_new(c: *Class, n: usize) ?*Object {
    return cs.arrayOf(c, n);
}

export fn il2cpp_gc_wbarrier_set_field(_: *Object, to: *?*Object, value: ?*Object) void {
    known();
    to.* = value;
}

export fn il2cpp_string_new_len(from: [*]const u8, len: u32) ?*String {
    known();
    return cs.text(from[0..len]);
}

export fn il2cpp_string_chars(s: *String) ?[*]const u16 {
    return cs.chars(s);
}

export fn il2cpp_string_length(s: *String) i32 {
    return s.length;
}

export fn il2cpp_runtime_invoke(m: *Method, this: ?*anyopaque, args: [*]const ?*anyopaque, thrown: ?*?*Object) ?*Object {
    return cs.invoke(m, this, args, thrown);
}

export fn il2cpp_gchandle_new(o: *Object, pinned: bool) usize {
    return cs.hold(o, pinned);
}

export fn il2cpp_gchandle_get_target(h: usize) ?*Object {
    return cs.heldBy(h);
}

export fn il2cpp_gchandle_free(h: usize) void {
    cs.letGo(h);
}
