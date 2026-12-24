//! IL2CPP, through `il2cpp_` exports from GameAssembly.dll. The game's C# is already native code, so methods have addresses.

const std = @import("std");
const W = @import("wraith").Wraith;
const t = @import("types.zig");
const exports = @import("exports.zig");

const Domain = t.Domain;
const Assembly = t.Assembly;
const Image = t.Image;
const Class = t.Class;
const Field = t.Field;
const Method = t.Method;
const Type = t.Type;
const Object = t.Object;
const String = t.String;
const Thread = t.Thread;
const Name = t.Name;
const Iter = t.Iter;
const span = t.span;
const word = @sizeOf(usize);

pub const kind: W.ManagedKind = .il2cpp;
pub const modules = [_][]const u8{"GameAssembly.dll"};

/// What the game calls as it shuts its runtime down, with the pointers it takes.
pub const shutdown = .{ .name = "il2cpp_shutdown", .args = 0 };

/// An object's first word is its class.
pub const header_is_vtable = false;

pub const layout = t.unity_layout;

/// Each `il2cpp_` export by its name after the prefix. Optional ones are only in some versions.
pub const Api = struct {
    get_corlib: *const fn () callconv(.c) ?*Image,
    domain_get: *const fn () callconv(.c) ?*Domain,
    domain_get_assemblies: *const fn (*Domain, *usize) callconv(.c) ?[*]const *Assembly,
    thread_attach: *const fn (*Domain) callconv(.c) ?*Thread,
    thread_detach: *const fn (*Thread) callconv(.c) void,
    thread_current: *const fn () callconv(.c) ?*Thread,
    assembly_get_image: *const fn (*Assembly) callconv(.c) ?*Image,
    image_get_name: *const fn (*Image) callconv(.c) Name,

    /// Since Unity 2018.3.
    image_get_class_count: ?*const fn (*Image) callconv(.c) usize,
    image_get_class: ?*const fn (*Image, usize) callconv(.c) ?*Class,

    class_from_name: *const fn (*Image, [*:0]const u8, [*:0]const u8) callconv(.c) ?*Class,
    class_get_name: *const fn (*Class) callconv(.c) Name,
    class_get_namespace: *const fn (*Class) callconv(.c) Name,
    class_get_parent: *const fn (*Class) callconv(.c) ?*Class,
    class_get_declaring_type: *const fn (*Class) callconv(.c) ?*Class,
    class_get_image: *const fn (*Class) callconv(.c) ?*Image,
    class_get_nested_types: *const fn (*Class, Iter) callconv(.c) ?*Class,
    class_is_assignable_from: *const fn (*Class, *Class) callconv(.c) bool,
    class_is_generic: *const fn (*Class) callconv(.c) bool,
    class_get_element_class: *const fn (*Class) callconv(.c) ?*Class,
    class_get_fields: *const fn (*Class, Iter) callconv(.c) ?*Field,
    class_get_methods: *const fn (*Class, Iter) callconv(.c) ?*Method,
    class_instance_size: *const fn (*Class) callconv(.c) i32,
    class_is_valuetype: *const fn (*Class) callconv(.c) bool,
    class_is_enum: *const fn (*Class) callconv(.c) bool,
    class_enum_basetype: *const fn (*Class) callconv(.c) ?*Type,
    class_get_type: *const fn (*Class) callconv(.c) ?*Type,
    type_get_object: *const fn (*Type) callconv(.c) ?*Object,
    class_from_type: *const fn (*Type) callconv(.c) ?*Class,
    field_get_name: *const fn (*Field) callconv(.c) Name,
    field_get_offset: *const fn (*Field) callconv(.c) usize,
    field_get_type: *const fn (*Field) callconv(.c) ?*Type,
    field_get_flags: *const fn (*Field) callconv(.c) c_int,
    field_get_parent: *const fn (*Field) callconv(.c) ?*Class,
    field_static_get_value: *const fn (*Field, *anyopaque) callconv(.c) void,
    field_static_set_value: *const fn (*Field, ?*anyopaque) callconv(.c) void,
    field_get_value: *const fn (*Object, *Field, *anyopaque) callconv(.c) void,
    field_set_value: *const fn (*Object, *Field, ?*anyopaque) callconv(.c) void,

    /// Not in older Unity.
    class_get_static_field_data: ?*const fn (*Class) callconv(.c) ?*anyopaque,

    runtime_class_init: *const fn (*Class) callconv(.c) void,
    type_get_name: *const fn (*Type) callconv(.c) ?[*:0]u8,
    type_get_type: *const fn (*Type) callconv(.c) c_int,

    /// Not in older Unity.
    type_is_byref: ?*const fn (*Type) callconv(.c) bool,

    free: *const fn (?*anyopaque) callconv(.c) void,
    method_get_name: *const fn (*Method) callconv(.c) Name,
    method_get_param_count: *const fn (*Method) callconv(.c) u32,
    method_get_param: *const fn (*Method, u32) callconv(.c) ?*Type,
    method_get_param_name: ?*const fn (*Method, u32) callconv(.c) Name,
    method_get_return_type: *const fn (*Method) callconv(.c) ?*Type,
    method_get_class: *const fn (*Method) callconv(.c) ?*Class,
    method_get_flags: *const fn (*Method, ?*u32) callconv(.c) u32,
    object_get_class: *const fn (*Object) callconv(.c) ?*Class,
    object_get_virtual_method: ?*const fn (*Object, *Method) callconv(.c) ?*Method,
    object_unbox: *const fn (*Object) callconv(.c) ?*anyopaque,
    object_new: *const fn (*Class) callconv(.c) ?*Object,
    array_new: *const fn (*Class, usize) callconv(.c) ?*Object,

    /// Since Unity has collected a little at a time.
    gc_wbarrier_set_field: ?*const fn (*Object, *?*Object, ?*Object) callconv(.c) void,
    string_new_len: *const fn ([*]const u8, u32) callconv(.c) ?*String,
    string_chars: *const fn (*String) callconv(.c) ?[*]const u16,
    string_length: *const fn (*String) callconv(.c) i32,
    runtime_invoke: *const fn (*Method, ?*anyopaque, ?[*]const ?*anyopaque, ?*?*Object) callconv(.c) ?*Object,

    /// Handles are pointers from Unity 6, and `u32`s before, which only have the low half read.
    gchandle_new: *const fn (*Object, bool) callconv(.c) usize,
    gchandle_get_target: *const fn (usize) callconv(.c) ?*Object,
    gchandle_free: *const fn (usize) callconv(.c) void,

    resolve_icall: *const fn ([*:0]const u8) callconv(.c) ?*anyopaque,
};

api: Api,

const Il2Cpp = @This();

pub fn load(memory: W.Memory, module: []const u8, missing: *[]const u8) exports.LoadError!Il2Cpp {
    return .{ .api = try exports.load(Api, memory, "il2cpp_", module, missing) };
}

pub fn label(_: []const u8) []const u8 {
    return "Unity IL2CPP";
}

/// Only reads a static, so it's safe before IL2CPP's started, unlike `domain_get`, which allocates.
pub fn started(m: *const Il2Cpp) bool {
    return m.api.get_corlib() != null;
}

/// This thread can call in, like the game's own.
pub fn attachedHere(m: *const Il2Cpp) bool {
    return m.api.thread_current() != null;
}

pub fn attach(m: *const Il2Cpp) ?*Thread {
    return m.api.thread_attach(m.api.domain_get() orelse return null);
}

pub fn detach(m: *const Il2Cpp, thread: *Thread) void {
    m.api.thread_detach(thread);
}

pub fn assemblies(m: *const Il2Cpp, a: std.mem.Allocator) error{OutOfMemory}![]*Assembly {
    const d = m.api.domain_get() orelse return &.{};
    var n: usize = 0;
    const list = m.api.domain_get_assemblies(d, &n) orelse return &.{};
    return a.dupe(*Assembly, @constCast(list[0..n]));
}

pub fn assemblyImage(m: *const Il2Cpp, x: *Assembly) ?*Image {
    return m.api.assembly_get_image(x);
}

pub fn imageName(m: *const Il2Cpp, i: *Image) []const u8 {
    return span(m.api.image_get_name(i));
}

/// 0 before Unity 2018.3, which can't list them.
pub fn classCount(m: *const Il2Cpp, i: *Image) usize {
    const count = m.api.image_get_class_count orelse return 0;
    return count(i);
}

pub fn classAt(m: *const Il2Cpp, i: *Image, n: usize) ?*Class {
    const get = m.api.image_get_class orelse return null;
    return get(i, n);
}

pub fn classFromName(m: *const Il2Cpp, i: *Image, ns: [*:0]const u8, name: [*:0]const u8) ?*Class {
    return m.api.class_from_name(i, ns, name);
}

pub fn className(m: *const Il2Cpp, c: *Class) []const u8 {
    return span(m.api.class_get_name(c));
}

pub fn classNamespace(m: *const Il2Cpp, c: *Class) []const u8 {
    return span(m.api.class_get_namespace(c));
}

pub fn classParent(m: *const Il2Cpp, c: *Class) ?*Class {
    return m.api.class_get_parent(c);
}

pub fn classOuter(m: *const Il2Cpp, c: *Class) ?*Class {
    return m.api.class_get_declaring_type(c);
}

pub fn nextNested(m: *const Il2Cpp, c: *Class, iter: Iter) ?*Class {
    return m.api.class_get_nested_types(c, iter);
}

/// Whether a `c` can be given where a `to` is wanted.
pub fn isAssignable(m: *const Il2Cpp, to: *Class, c: *Class) bool {
    return m.api.class_is_assignable_from(to, c);
}

/// Whether it's one like `List<T>`, with no types given.
pub fn isOpen(m: *const Il2Cpp, c: *Class) bool {
    return m.api.class_is_generic(c);
}

pub fn classImage(m: *const Il2Cpp, c: *Class) ?*Image {
    return m.api.class_get_image(c);
}

/// Identifies `i` from one of its classes, like `classMark`.
pub fn imageMark(_: *const Il2Cpp, i: *Image) ?usize {
    return @intFromPtr(i);
}

/// The image `c` is in, which is read from it whatever it is.
pub fn classMark(m: *const Il2Cpp, c: *Class) ?usize {
    return @intFromPtr(m.classImage(c) orelse return null);
}

pub fn instanceSize(m: *const Il2Cpp, c: *Class) i32 {
    return m.api.class_instance_size(c);
}

pub fn isValueType(m: *const Il2Cpp, c: *Class) bool {
    return m.api.class_is_valuetype(c);
}

pub fn isEnum(m: *const Il2Cpp, c: *Class) bool {
    return m.api.class_is_enum(c);
}

pub fn enumBase(m: *const Il2Cpp, c: *Class) ?*Type {
    return m.api.class_enum_basetype(c);
}

pub fn classType(m: *const Il2Cpp, c: *Class) ?*Type {
    return m.api.class_get_type(c);
}

/// Its `System.Type`.
pub fn typeObject(m: *const Il2Cpp, ty: *Type) ?*Object {
    return m.api.type_get_object(ty);
}

pub fn typeClass(m: *const Il2Cpp, ty: *Type) ?*Class {
    return m.api.class_from_type(ty);
}

/// The element type of array type `ty`.
pub fn elementType(m: *const Il2Cpp, ty: *Type) ?*Type {
    return m.classType(m.api.class_get_element_class(m.typeClass(ty) orelse return null) orelse return null);
}

pub fn nextField(m: *const Il2Cpp, c: *Class, iter: Iter) ?*Field {
    return m.api.class_get_fields(c, iter);
}

pub fn fieldName(m: *const Il2Cpp, f: *Field) []const u8 {
    return span(m.api.field_get_name(f));
}

/// `types.thread_static` for a thread static, whose -1 comes back widened.
pub fn fieldOffset(m: *const Il2Cpp, f: *Field) u32 {
    return @truncate(m.api.field_get_offset(f));
}

pub fn fieldType(m: *const Il2Cpp, f: *Field) ?*Type {
    return m.api.field_get_type(f);
}

pub fn fieldParent(m: *const Il2Cpp, f: *Field) ?*Class {
    return m.api.field_get_parent(f);
}

pub fn fieldFlags(m: *const Il2Cpp, f: *Field) u32 {
    return @bitCast(m.api.field_get_flags(f));
}

/// A const's or static's value into `out`. A const's comes from its metadata.
pub fn staticValue(m: *const Il2Cpp, c: *Class, f: *Field, out: *anyopaque) bool {
    if (m.fieldFlags(f) & t.field_literal == 0) m.api.runtime_class_init(c);
    m.api.field_static_get_value(f, out);
    return true;
}

pub fn setStaticValue(m: *const Il2Cpp, c: *Class, f: *Field, value: ?*anyopaque) bool {
    m.api.runtime_class_init(c);
    m.api.field_static_set_value(f, value);
    return true;
}

pub fn getValue(m: *const Il2Cpp, o: *Object, f: *Field, out: *anyopaque) void {
    m.api.field_get_value(o, f, out);
}

pub fn setValue(m: *const Il2Cpp, o: *Object, f: *Field, value: ?*anyopaque) bool {
    m.api.field_set_value(o, f, value);
    return true;
}

pub fn typeName(m: *const Il2Cpp, a: std.mem.Allocator, ty: ?*Type) error{OutOfMemory}![]const u8 {
    const name = m.api.type_get_name(ty orelse return "") orelse return "";
    defer m.api.free(name);
    return a.dupe(u8, std.mem.span(name));
}

pub fn typeKind(m: *const Il2Cpp, ty: *Type) t.ElementType {
    return t.kindOf(m.api.type_get_type(ty));
}

/// `ref`, `out` or `in`.
pub fn isByRef(m: *const Il2Cpp, ty: *Type) bool {
    if (m.api.type_is_byref) |is| return is(ty);
    const name = m.api.type_get_name(ty) orelse return false;
    defer m.api.free(name);
    return std.mem.endsWith(u8, std.mem.span(name), "&");
}

pub fn nextMethod(m: *const Il2Cpp, c: *Class, iter: Iter) ?*Method {
    return m.api.class_get_methods(c, iter);
}

pub fn methodName(m: *const Il2Cpp, method: *Method) []const u8 {
    return span(m.api.method_get_name(method));
}

pub fn methodClass(m: *const Il2Cpp, method: *Method) ?*Class {
    return m.api.method_get_class(method);
}

pub fn methodFlags(m: *const Il2Cpp, method: *Method) u32 {
    return m.api.method_get_flags(method, null);
}

/// Whether it's `extern`, with its code in the engine.
pub fn isInternal(m: *const Il2Cpp, method: *Method) bool {
    var flags: u32 = 0;
    _ = m.api.method_get_flags(method, &flags);
    return flags & t.method_internal != 0;
}

pub fn paramCount(m: *const Il2Cpp, method: *Method) u32 {
    return m.api.method_get_param_count(method);
}

pub fn paramType(m: *const Il2Cpp, method: *Method, i: u32) ?*Type {
    return m.api.method_get_param(method, i);
}

/// Fills `out`, which has one per parameter. False if this IL2CPP can't tell.
pub fn paramNames(m: *const Il2Cpp, method: *Method, out: []Name) bool {
    const get = m.api.method_get_param_name orelse return false;
    for (out, 0..) |*n, i| n.* = get(method, @intCast(i));
    return true;
}

pub fn returnType(m: *const Il2Cpp, method: *Method) ?*Type {
    return m.api.method_get_return_type(method);
}

/// The first word of every `MethodInfo`. Null if it was left out, as nothing in the game calls it.
pub fn methodCode(_: *const Il2Cpp, method: *Method) ?usize {
    const first: *const usize = @ptrCast(@alignCast(method));
    return if (first.* == 0) null else first.*;
}

/// The native code for an internal call by name, like `UnityEngine.Time::get_deltaTime`, even if its method was stripped.
pub fn internalNamed(m: *const Il2Cpp, a: std.mem.Allocator, name: []const u8) error{OutOfMemory}!?usize {
    return @intFromPtr(m.api.resolve_icall(try a.dupeSentinel(u8, name, 0)) orelse return null);
}

/// The native code for a method's internal call. Nested classes use a slash, and some names include the signature, like `(System.Int32,System.Single&)`.
pub fn internalCode(m: *const Il2Cpp, a: std.mem.Allocator, method: *Method) error{OutOfMemory}!?usize {
    var name = try std.fmt.allocPrint(a, "::{s}", .{m.methodName(method)});
    var here = m.methodClass(method) orelse return null;
    while (m.classOuter(here)) |outer| : (here = outer) name = try std.fmt.allocPrint(a, "/{s}{s}", .{ m.className(here), name });
    const namespace = m.classNamespace(here);
    name = try std.fmt.allocPrint(a, "{s}{s}{s}{s}", .{ namespace, if (namespace.len > 0) "." else "", m.className(here), name });
    if (try m.internalNamed(a, name)) |at| return at;
    var full: std.ArrayList(u8) = .empty;
    try full.print(a, "{s}(", .{name});
    for (0..m.paramCount(method)) |i| try full.print(a, "{s}{s}", .{ if (i > 0) "," else "", try m.typeName(a, m.paramType(method, @intCast(i))) });
    try full.append(a, ')');
    return m.internalNamed(a, full.items);
}

/// Null in older Unity.
fn staticData(m: *const Il2Cpp, c: *Class) ?usize {
    const get = m.api.class_get_static_field_data orelse return null;
    // Null until its static constructor has run
    m.api.runtime_class_init(c);
    return @intFromPtr(get(c) orelse return null);
}

/// Where static `f` of `c` is.
pub fn staticAt(m: *const Il2Cpp, c: *Class, f: *Field) ?usize {
    return (m.staticData(c) orelse return null) + m.fieldOffset(f);
}

pub fn objectClass(m: *const Il2Cpp, o: *Object) ?*Class {
    return m.api.object_get_class(o);
}

pub fn virtualMethod(m: *const Il2Cpp, o: *Object, method: *Method) ?*Method {
    const get = m.api.object_get_virtual_method orelse return null;
    return get(o, method);
}

pub fn unbox(m: *const Il2Cpp, o: *Object) ?*anyopaque {
    return m.api.object_unbox(o);
}

/// Not constructed: its `.ctor` is called next.
pub fn newObject(m: *const Il2Cpp, c: *Class) ?*Object {
    return m.api.object_new(c);
}

/// Of `n` `c`s, each zero.
pub fn newArray(m: *const Il2Cpp, c: *Class, n: usize) ?*Object {
    return m.api.array_new(c, n);
}

/// The `i`th of array `o`, of `c`s: `value` is where a value's bytes are, or the object itself.
pub fn setItem(m: *const Il2Cpp, o: *Object, i: usize, c: *Class, value: ?*anyopaque) bool {
    if (!m.isValueType(c)) {
        const to: *?*Object = @ptrCast(@alignCast(t.itemAt(layout, o, i, word)));
        m.store(o, to, @ptrCast(@alignCast(value)));
        return true;
    }
    const size: usize = @intCast(m.instanceSize(c) - @as(i32, layout.header));
    const to: [*]u8 = @ptrCast(t.itemAt(layout, o, i, size));
    @memcpy(to[0..size], @as([*]const u8, @ptrCast(value orelse return false))[0..size]);
    // Any of its words may be an object the collector's to know of
    if (size % word == 0) for (@as([*]?*Object, @ptrCast(@alignCast(to)))[0 .. size / word]) |*at| m.store(o, at, at.*);
    return true;
}

fn store(m: *const Il2Cpp, o: *Object, to: *?*Object, value: ?*Object) void {
    if (m.api.gc_wbarrier_set_field) |set| set(o, to, value) else to.* = value;
}

pub fn newString(m: *const Il2Cpp, text: []const u8) ?*String {
    return m.api.string_new_len(text.ptr, @intCast(text.len));
}

pub fn stringChars(m: *const Il2Cpp, s: *String) []const u16 {
    const chars = m.api.string_chars(s) orelse return &.{};
    return chars[0..@intCast(@max(0, m.api.string_length(s)))];
}

pub fn invoke(m: *const Il2Cpp, method: *Method, this: ?*anyopaque, args: ?[*]const ?*anyopaque, exception: ?*?*Object) ?*Object {
    return m.api.runtime_invoke(method, this, args, exception);
}

/// A pinned handle on `o`. 0 if it couldn't.
pub fn pin(m: *const Il2Cpp, o: *Object) usize {
    return m.api.gchandle_new(o, true);
}

pub fn handleTarget(m: *const Il2Cpp, handle: usize) ?*Object {
    return m.api.gchandle_get_target(handle);
}

pub fn freeHandle(m: *const Il2Cpp, handle: usize) void {
    m.api.gchandle_free(handle);
}

/// The game's own handles are ours too.
pub const gcTarget = handleTarget;
pub const gcFree = freeHandle;
