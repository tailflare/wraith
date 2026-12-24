//! Mono, through `mono_` exports from mono-2.0-bdwgc.dll or its other names. Anything that reads classes or runs code needs a thread Mono knows.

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
const VTable = opaque {};
const Signature = opaque {};

/// `mono_bool` is an int.
const Bool = i32;

pub const kind: W.ManagedKind = .mono;

/// Its DLL's names, newest first.
pub const modules = [_][]const u8{ "mono-2.0-bdwgc.dll", "mono-2.0-sgen.dll", "mono-2.0-boehm.dll", "mono.dll" };

/// What the game calls as it shuts its runtime down, with the pointers it takes.
pub const shutdown = .{ .name = "mono_jit_cleanup", .args = 1 };

/// An object starts with its vtable, which starts with its class.
pub const header_is_vtable = true;

pub const layout = t.unity_layout;

const typedef_table = 2;
const typedef_token = 0x02000000;

/// Each `mono_` export by its name after the prefix. Optional ones are only in some versions.
pub const Api = struct {
    get_corlib: *const fn () callconv(.c) ?*Image,
    get_root_domain: *const fn () callconv(.c) ?*Domain,
    thread_attach: *const fn (*Domain) callconv(.c) ?*Thread,
    thread_detach: *const fn (*Thread) callconv(.c) void,
    assembly_foreach: *const fn (*const fn (?*anyopaque, ?*anyopaque) callconv(.c) void, ?*anyopaque) callconv(.c) void,
    assembly_get_image: *const fn (*Assembly) callconv(.c) ?*Image,
    image_get_name: *const fn (*Image) callconv(.c) Name,
    image_get_table_rows: *const fn (*Image, c_int) callconv(.c) c_int,
    class_get: *const fn (*Image, u32) callconv(.c) ?*Class,
    class_from_name: *const fn (*Image, [*:0]const u8, [*:0]const u8) callconv(.c) ?*Class,
    class_get_name: *const fn (*Class) callconv(.c) Name,
    class_get_namespace: *const fn (*Class) callconv(.c) Name,
    class_get_parent: *const fn (*Class) callconv(.c) ?*Class,
    class_get_nesting_type: *const fn (*Class) callconv(.c) ?*Class,
    class_get_nested_types: *const fn (*Class, Iter) callconv(.c) ?*Class,
    class_is_assignable_from: *const fn (*Class, *Class) callconv(.c) Bool,
    class_get_image: *const fn (*Class) callconv(.c) ?*Image,
    class_get_fields: *const fn (*Class, Iter) callconv(.c) ?*Field,
    class_get_methods: *const fn (*Class, Iter) callconv(.c) ?*Method,
    class_instance_size: *const fn (*Class) callconv(.c) i32,
    class_is_valuetype: *const fn (*Class) callconv(.c) Bool,
    class_is_enum: *const fn (*Class) callconv(.c) Bool,
    class_enum_basetype: *const fn (*Class) callconv(.c) ?*Type,
    class_from_mono_type: *const fn (*Type) callconv(.c) ?*Class,
    class_get_type: *const fn (*Class) callconv(.c) ?*Type,
    type_get_object: *const fn (*Domain, *Type) callconv(.c) ?*Object,
    class_get_element_class: *const fn (*Class) callconv(.c) ?*Class,
    class_vtable: *const fn (*Domain, *Class) callconv(.c) ?*VTable,
    vtable_get_static_field_data: *const fn (*VTable) callconv(.c) ?*anyopaque,
    field_get_name: *const fn (*Field) callconv(.c) Name,
    field_get_offset: *const fn (*Field) callconv(.c) u32,
    field_get_type: *const fn (*Field) callconv(.c) ?*Type,
    field_get_flags: *const fn (*Field) callconv(.c) u32,
    field_get_parent: *const fn (*Field) callconv(.c) ?*Class,
    field_static_get_value: *const fn (*VTable, *Field, *anyopaque) callconv(.c) void,
    field_static_set_value: *const fn (*VTable, *Field, ?*anyopaque) callconv(.c) void,
    field_get_value: *const fn (*Object, *Field, *anyopaque) callconv(.c) void,
    field_set_value: *const fn (*Object, *Field, ?*anyopaque) callconv(.c) void,
    type_get_name: *const fn (*Type) callconv(.c) ?[*:0]u8,
    type_get_type: *const fn (*Type) callconv(.c) c_int,
    type_is_byref: *const fn (*Type) callconv(.c) Bool,
    free: *const fn (?*anyopaque) callconv(.c) void,
    method_get_name: *const fn (*Method) callconv(.c) Name,
    method_get_class: *const fn (*Method) callconv(.c) ?*Class,
    method_get_flags: *const fn (*Method, ?*u32) callconv(.c) u32,
    method_signature: *const fn (*Method) callconv(.c) ?*Signature,
    signature_get_param_count: *const fn (*Signature) callconv(.c) u32,
    signature_get_params: *const fn (*Signature, Iter) callconv(.c) ?*Type,
    signature_get_return_type: *const fn (*Signature) callconv(.c) ?*Type,
    compile_method: *const fn (*Method) callconv(.c) ?*anyopaque,
    object_get_class: *const fn (*Object) callconv(.c) ?*Class,
    object_get_virtual_method: ?*const fn (*Object, *Method) callconv(.c) ?*Method,
    object_unbox: *const fn (*Object) callconv(.c) ?*anyopaque,
    object_new: *const fn (*Domain, *Class) callconv(.c) ?*Object,
    array_new: *const fn (*Domain, *Class, usize) callconv(.c) ?*Object,
    gc_wbarrier_set_arrayref: *const fn (*Object, *anyopaque, ?*Object) callconv(.c) void,
    gc_wbarrier_value_copy: *const fn (*anyopaque, *const anyopaque, c_int, *Class) callconv(.c) void,
    string_new_len: *const fn (*Domain, [*]const u8, c_uint) callconv(.c) ?*String,
    string_chars: *const fn (*String) callconv(.c) ?[*]const u16,
    string_length: *const fn (*String) callconv(.c) i32,
    runtime_invoke: *const fn (*Method, ?*anyopaque, ?[*]const ?*anyopaque, ?*?*Object) callconv(.c) ?*Object,
    gchandle_new: *const fn (*Object, Bool) callconv(.c) u32,
    gchandle_get_target: *const fn (u32) callconv(.c) ?*Object,
    gchandle_free: *const fn (u32) callconv(.c) void,

    /// Unity's Mono from 2021 has pointer-wide handles, which the `u32` ones cut short.
    gchandle_new_v2: ?*const fn (*Object, Bool) callconv(.c) usize,
    gchandle_get_target_v2: ?*const fn (usize) callconv(.c) ?*Object,
    gchandle_free_v2: ?*const fn (usize) callconv(.c) void,

    lookup_internal_call: *const fn (*Method) callconv(.c) ?*anyopaque,
    method_get_param_names: ?*const fn (*Method, [*]Name) callconv(.c) void,

    /// Whether it needs types given, in Unity's.
    class_is_generic: ?*const fn (*Class) callconv(.c) Bool,

    /// The thread's own, null on threads Mono doesn't know.
    domain_get: *const fn () callconv(.c) ?*Domain,
};

api: Api,

const Mono = @This();

pub fn load(memory: W.Memory, module: []const u8, missing: *[]const u8) exports.LoadError!Mono {
    return .{ .api = try exports.load(Api, memory, "mono_", module, missing) };
}

pub fn label(module: []const u8) []const u8 {
    return if (std.ascii.startsWithIgnoreCase(module, "mono-2.0")) "Unity Mono" else "Mono";
}

/// Only reads statics, so it's safe before Mono's started and on any thread.
pub fn started(m: *const Mono) bool {
    return m.api.get_root_domain() != null and m.api.get_corlib() != null;
}

fn domain(m: *const Mono) ?*Domain {
    return m.api.get_root_domain();
}

/// This thread can call in, like the game's own.
pub fn attachedHere(m: *const Mono) bool {
    return m.api.domain_get() != null;
}

pub fn attach(m: *const Mono) ?*Thread {
    return m.api.thread_attach(m.domain() orelse return null);
}

pub fn detach(m: *const Mono, thread: *Thread) void {
    m.api.thread_detach(thread);
}

pub fn assemblies(m: *const Mono, a: std.mem.Allocator) error{OutOfMemory}![]*Assembly {
    const Gather = struct {
        list: std.ArrayList(*Assembly) = .empty,
        a: std.mem.Allocator,
        failed: bool = false,

        fn each(x: ?*anyopaque, ctx: ?*anyopaque) callconv(.c) void {
            const g: *@This() = @ptrCast(@alignCast(ctx.?));
            g.list.append(g.a, @ptrCast(x orelse return)) catch {
                g.failed = true;
            };
        }
    };
    var g: Gather = .{ .a = a };
    m.api.assembly_foreach(Gather.each, &g);
    if (g.failed) return error.OutOfMemory;
    return g.list.items;
}

pub fn assemblyImage(m: *const Mono, x: *Assembly) ?*Image {
    return m.api.assembly_get_image(x);
}

pub fn imageName(m: *const Mono, i: *Image) []const u8 {
    return span(m.api.image_get_name(i));
}

pub fn classCount(m: *const Mono, i: *Image) usize {
    return @intCast(@max(0, m.api.image_get_table_rows(i, typedef_table)));
}

/// The image's type definitions by row. Row 1 is `<Module>`.
pub fn classAt(m: *const Mono, i: *Image, n: usize) ?*Class {
    return m.api.class_get(i, typedef_token | @as(u32, @intCast(n + 1)));
}

pub fn classFromName(m: *const Mono, i: *Image, ns: [*:0]const u8, name: [*:0]const u8) ?*Class {
    return m.api.class_from_name(i, ns, name);
}

pub fn className(m: *const Mono, c: *Class) []const u8 {
    return span(m.api.class_get_name(c));
}

pub fn classNamespace(m: *const Mono, c: *Class) []const u8 {
    return span(m.api.class_get_namespace(c));
}

pub fn classParent(m: *const Mono, c: *Class) ?*Class {
    return m.api.class_get_parent(c);
}

pub fn classOuter(m: *const Mono, c: *Class) ?*Class {
    return m.api.class_get_nesting_type(c);
}

pub fn nextNested(m: *const Mono, c: *Class, iter: Iter) ?*Class {
    return m.api.class_get_nested_types(c, iter);
}

/// Whether a `c` can be given where a `to` is wanted.
pub fn isAssignable(m: *const Mono, to: *Class, c: *Class) bool {
    return m.api.class_is_assignable_from(to, c) != 0;
}

/// Whether it's one like `List<T>`, with no types given.
pub fn isOpen(m: *const Mono, c: *Class) bool {
    const is = m.api.class_is_generic orelse return std.mem.indexOfScalar(u8, m.className(c), '`') != null;
    return is(c) != 0;
}

pub fn classImage(m: *const Mono, c: *Class) ?*Image {
    return m.api.class_get_image(c);
}

/// Identifies `i` from one of its classes, like `classMark`.
pub fn imageMark(_: *const Mono, i: *Image) ?usize {
    return @intFromPtr(i);
}

/// The image `c` is in, which is read from it whatever it is.
pub fn classMark(m: *const Mono, c: *Class) ?usize {
    return @intFromPtr(m.classImage(c) orelse return null);
}

pub fn instanceSize(m: *const Mono, c: *Class) i32 {
    return m.api.class_instance_size(c);
}

pub fn isValueType(m: *const Mono, c: *Class) bool {
    return m.api.class_is_valuetype(c) != 0;
}

pub fn isEnum(m: *const Mono, c: *Class) bool {
    return m.api.class_is_enum(c) != 0;
}

pub fn enumBase(m: *const Mono, c: *Class) ?*Type {
    return m.api.class_enum_basetype(c);
}

pub fn typeClass(m: *const Mono, ty: *Type) ?*Class {
    return m.api.class_from_mono_type(ty);
}

pub fn classType(m: *const Mono, c: *Class) ?*Type {
    return m.api.class_get_type(c);
}

/// Its `System.Type`.
pub fn typeObject(m: *const Mono, ty: *Type) ?*Object {
    return m.api.type_get_object(m.domain() orelse return null, ty);
}

/// The element type of array type `ty`.
pub fn elementType(m: *const Mono, ty: *Type) ?*Type {
    return m.classType(m.api.class_get_element_class(m.typeClass(ty) orelse return null) orelse return null);
}

pub fn nextField(m: *const Mono, c: *Class, iter: Iter) ?*Field {
    return m.api.class_get_fields(c, iter);
}

pub fn fieldName(m: *const Mono, f: *Field) []const u8 {
    return span(m.api.field_get_name(f));
}

/// `types.thread_static` for a thread static.
pub fn fieldOffset(m: *const Mono, f: *Field) u32 {
    return m.api.field_get_offset(f);
}

pub fn fieldType(m: *const Mono, f: *Field) ?*Type {
    return m.api.field_get_type(f);
}

pub fn fieldParent(m: *const Mono, f: *Field) ?*Class {
    return m.api.field_get_parent(f);
}

pub fn fieldFlags(m: *const Mono, f: *Field) u32 {
    return m.api.field_get_flags(f);
}

/// A const's or static's value into `out`, false if it couldn't.
pub fn staticValue(m: *const Mono, c: *Class, f: *Field, out: *anyopaque) bool {
    const vt = m.api.class_vtable(m.domain() orelse return false, c) orelse return false;
    m.api.field_static_get_value(vt, f, out);
    return true;
}

/// As `setValue`, false if it couldn't.
pub fn setStaticValue(m: *const Mono, c: *Class, f: *Field, value: ?*anyopaque) bool {
    const vt = m.api.class_vtable(m.domain() orelse return false, c) orelse return false;
    m.api.field_static_set_value(vt, f, value);
    return true;
}

pub fn getValue(m: *const Mono, o: *Object, f: *Field, out: *anyopaque) void {
    m.api.field_get_value(o, f, out);
}

pub fn setValue(m: *const Mono, o: *Object, f: *Field, value: ?*anyopaque) bool {
    m.api.field_set_value(o, f, value);
    return true;
}

pub fn typeName(m: *const Mono, a: std.mem.Allocator, ty: ?*Type) error{OutOfMemory}![]const u8 {
    const name = m.api.type_get_name(ty orelse return "") orelse return "";
    defer m.api.free(name);
    return a.dupe(u8, std.mem.span(name));
}

pub fn typeKind(m: *const Mono, ty: *Type) t.ElementType {
    return t.kindOf(m.api.type_get_type(ty));
}

/// `ref`, `out` or `in`.
pub fn isByRef(m: *const Mono, ty: *Type) bool {
    return m.api.type_is_byref(ty) != 0;
}

pub fn nextMethod(m: *const Mono, c: *Class, iter: Iter) ?*Method {
    return m.api.class_get_methods(c, iter);
}

pub fn methodName(m: *const Mono, method: *Method) []const u8 {
    return span(m.api.method_get_name(method));
}

pub fn methodClass(m: *const Mono, method: *Method) ?*Class {
    return m.api.method_get_class(method);
}

pub fn methodFlags(m: *const Mono, method: *Method) u32 {
    return m.api.method_get_flags(method, null);
}

/// Whether it's `extern`, with its code in the engine.
pub fn isInternal(m: *const Mono, method: *Method) bool {
    var flags: u32 = 0;
    _ = m.api.method_get_flags(method, &flags);
    return flags & t.method_internal != 0;
}

pub fn paramCount(m: *const Mono, method: *Method) u32 {
    const sig = m.api.method_signature(method) orelse return 0;
    return m.api.signature_get_param_count(sig);
}

pub fn paramType(m: *const Mono, method: *Method, i: u32) ?*Type {
    const sig = m.api.method_signature(method) orelse return null;
    var iter: ?*anyopaque = null;
    var n: u32 = 0;
    while (m.api.signature_get_params(sig, &iter)) |ty| : (n += 1) if (n == i) return ty;
    return null;
}

/// Fills `out`, which has one per parameter. False if this Mono can't tell.
pub fn paramNames(m: *const Mono, method: *Method, out: []Name) bool {
    const get = m.api.method_get_param_names orelse return false;
    @memset(out, null);
    if (out.len > 0) get(method, out.ptr);
    return true;
}

pub fn returnType(m: *const Mono, method: *Method) ?*Type {
    const sig = m.api.method_signature(method) orelse return null;
    return m.api.signature_get_return_type(sig);
}

/// Its native code, compiled now if it isn't yet.
pub fn methodCode(m: *const Mono, method: *Method) ?usize {
    return @intFromPtr(m.api.compile_method(method) orelse return null);
}

/// The native code behind an internal call, by its method.
pub fn internalCode(m: *const Mono, _: std.mem.Allocator, method: *Method) error{OutOfMemory}!?usize {
    return @intFromPtr(m.api.lookup_internal_call(method) orelse return null);
}

fn staticData(m: *const Mono, c: *Class) ?usize {
    const vt = m.api.class_vtable(m.domain() orelse return null, c) orelse return null;
    return @intFromPtr(m.api.vtable_get_static_field_data(vt) orelse return null);
}

/// Where static `f` of `c` is.
pub fn staticAt(m: *const Mono, c: *Class, f: *Field) ?usize {
    return (m.staticData(c) orelse return null) + m.fieldOffset(f);
}

pub fn objectClass(m: *const Mono, o: *Object) ?*Class {
    return m.api.object_get_class(o);
}

pub fn virtualMethod(m: *const Mono, o: *Object, method: *Method) ?*Method {
    const get = m.api.object_get_virtual_method orelse return null;
    return get(o, method);
}

pub fn unbox(m: *const Mono, o: *Object) ?*anyopaque {
    return m.api.object_unbox(o);
}

/// Not constructed: its `.ctor` is called next.
pub fn newObject(m: *const Mono, c: *Class) ?*Object {
    return m.api.object_new(m.domain() orelse return null, c);
}

/// Of `n` `c`s, each zero.
pub fn newArray(m: *const Mono, c: *Class, n: usize) ?*Object {
    return m.api.array_new(m.domain() orelse return null, c, n);
}

/// The `i`th of array `o`, of `c`s: `value` is where a value's bytes are, or the object itself.
pub fn setItem(m: *const Mono, o: *Object, i: usize, c: *Class, value: ?*anyopaque) bool {
    const to = t.itemAt(layout, o, i, if (m.isValueType(c)) @intCast(m.instanceSize(c) - @as(i32, layout.header)) else word);
    if (m.isValueType(c)) m.api.gc_wbarrier_value_copy(to, value orelse return false, 1, c) else m.api.gc_wbarrier_set_arrayref(o, to, @ptrCast(@alignCast(value)));
    return true;
}

pub fn newString(m: *const Mono, text: []const u8) ?*String {
    return m.api.string_new_len(m.domain() orelse return null, text.ptr, @intCast(text.len));
}

pub fn stringChars(m: *const Mono, s: *String) []const u16 {
    const chars = m.api.string_chars(s) orelse return &.{};
    return chars[0..@intCast(@max(0, m.api.string_length(s)))];
}

pub fn invoke(m: *const Mono, method: *Method, this: ?*anyopaque, args: ?[*]const ?*anyopaque, exception: ?*?*Object) ?*Object {
    return m.api.runtime_invoke(method, this, args, exception);
}

/// The pointer-wide handle calls, if this Mono has all three.
fn wide(m: *const Mono) ?struct {
    new: *const fn (*Object, Bool) callconv(.c) usize,
    target: *const fn (usize) callconv(.c) ?*Object,
    free: *const fn (usize) callconv(.c) void,
} {
    return .{
        .new = m.api.gchandle_new_v2 orelse return null,
        .target = m.api.gchandle_get_target_v2 orelse return null,
        .free = m.api.gchandle_free_v2 orelse return null,
    };
}

/// A pinned handle on `o`, pointer-wide where it can be. 0 if it couldn't.
pub fn pin(m: *const Mono, o: *Object) usize {
    if (m.wide()) |w| return w.new(o, 1);
    return m.api.gchandle_new(o, 1);
}

pub fn handleTarget(m: *const Mono, handle: usize) ?*Object {
    if (m.wide()) |w| return w.target(handle);
    return m.api.gchandle_get_target(@truncate(handle));
}

pub fn freeHandle(m: *const Mono, handle: usize) void {
    if (m.wide()) |w| return w.free(handle);
    m.api.gchandle_free(@truncate(handle));
}

/// The game's own handles are ours too.
pub const gcTarget = handleTarget;
pub const gcFree = freeHandle;
