//! CoreCLR, .NET's own runtime. It has no native API for this, so a C# helper in `clr/` does the work. Types, fields and methods are the runtime's handles, and a class and its type are the same.

const std = @import("std");
const builtin = @import("builtin");
const os = @import("lib_os");
const clr = @import("lib_clr");
const answer_room = @import("lib_memory").answer_room;
const copied = @import("lib_memory").copied;
const wraith = @import("wraith");
const t = @import("types.zig");
const Doors = @import("Doors.zig");
pub const H = @import("wraith_managed_clr").Wraith.Managed.Clr;

const W = wraith.Wraith;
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

const Allocator = std.mem.Allocator;
const word = @sizeOf(usize);

pub const kind: W.ManagedKind = .coreclr;
pub const modules = [_][]const u8{clr.fxr.coreclr_name};

/// An object's first word is its `MethodTable`, which is its type's handle.
pub const header_is_vtable = false;
pub const layout: t.Layout = .{ .header = word, .count = word, .first = 2 * word };

reflector: H.Reflector,
shared: *Shared,

const CoreClr = @This();

/// Once, as a backend's copied about.
const Shared = struct {
    gpa: Allocator,
    memory: W.Memory,
    id: u32,
    doors: Doors,

    /// For the rest.
    lock: os.sync.Mutex = .{},
    threads: std.ArrayList(*Facts) = .empty,
    label: [64]u8 = undefined,
};

/// The helper's answers in this call, as each is only valid until the next question.
const Facts = struct {
    arena: std.heap.ArenaAllocator,
    thread: u32,
    in: bool = false,
    assemblies: ?[]const H.Assembly = null,
    listed: std.hash_map.Auto(usize, []const usize) = .empty,
    nested: std.hash_map.Auto(usize, []const usize) = .empty,
    types: std.hash_map.Auto(usize, *const H.Type) = .empty,
    fields: std.hash_map.Auto(usize, []const H.Field) = .empty,
    field: std.hash_map.Auto(usize, *const H.Field) = .empty,
    methods: std.hash_map.Auto(usize, []const H.Method) = .empty,
    method: std.hash_map.Auto(usize, *const H.Method) = .empty,

    fn reset(f: *Facts) void {
        _ = f.arena.reset(.{ .retain_with_limit = answer_room });
        f.* = .{ .arena = f.arena, .thread = f.thread };
    }
};

/// This thread's, in the one of that id.
threadlocal var here: ?*Facts = null;
threadlocal var here_id: u32 = 0;
var last_id: os.atomic.Value(u32) = .init(0);

/// Over the helper in the game's, which `Dotnet` gives.
pub fn init(gpa: Allocator, api: W.Api, reflector: H.Reflector) error{OutOfMemory}!CoreClr {
    const s = try gpa.create(Shared);
    s.* = .{ .gpa = gpa, .memory = api.memory(), .id = last_id.fetchAdd(1, .monotonic) + 1, .doors = .{ .gpa = gpa, .memory = api.memory(), .code = api.code(), .reflector = reflector } };
    return .{ .reflector = reflector, .shared = s };
}

pub fn deinit(m: *const CoreClr) void {
    const s = m.shared;
    s.doors.deinit();
    for (s.threads.items) |f| {
        f.arena.deinit();
        s.gpa.destroy(f);
    }
    s.threads.deinit(s.gpa);
    s.gpa.destroy(s);
}

/// Like `.NET 10.0.1`.
pub fn label(m: *const CoreClr) []const u8 {
    return std.fmt.bufPrint(&m.shared.label, ".NET {s}", .{m.reflector.version().slice()}) catch ".NET";
}

/// Puts doors where methods have been compiled again. True while there are any to watch.
pub fn watch(m: *const CoreClr) bool {
    return m.shared.doors.watch();
}

fn facts(m: *const CoreClr) *Facts {
    std.debug.assert(here_id == m.shared.id);
    return here.?;
}

pub fn attachedHere(m: *const CoreClr) bool {
    return here_id == m.shared.id and here.?.in;
}

/// Calling in registers the thread with .NET, so this only starts what it needs.
pub fn attach(m: *const CoreClr) ?*Thread {
    const f = m.factsHere() catch return null;
    f.reset();
    f.in = true;
    here = f;
    here_id = m.shared.id;
    return @ptrCast(f);
}

fn factsHere(m: *const CoreClr) error{OutOfMemory}!*Facts {
    const s = m.shared;
    if (here_id == s.id) return here.?;
    const id = os.thread.currentId();
    s.lock.lock();
    defer s.lock.unlock();
    // If its thread has ended, the next one with that id takes it
    for (s.threads.items) |f| if (f.thread == id) return f;
    try s.threads.ensureUnusedCapacity(s.gpa, 1);
    const f = try s.gpa.create(Facts);
    f.* = .{ .arena = .init(s.gpa), .thread = id };
    s.threads.appendAssumeCapacity(f);
    return f;
}

pub fn detach(_: *const CoreClr, _: *Thread) void {
    here.?.in = false;
}

// Facts

/// The result of `get` for `id`, asked for once per call.
fn list(m: *const CoreClr, comptime T: type, map: *std.hash_map.Auto(usize, []const T), id: usize, comptime get: anytype) []const T {
    const a = m.facts().arena.allocator();
    if (map.get(id)) |x| return x;
    const got = copied(a, get(m.reflector, id)) catch return &.{};
    map.put(a, id, got.slice()) catch {};
    return got.slice();
}

fn typeOf(m: *const CoreClr, handle: ?*const anyopaque) *const H.Type {
    const id = @intFromPtr(handle);
    const f = m.facts();
    if (f.types.get(id)) |x| return x;
    const a = f.arena.allocator();
    const x = a.create(H.Type) catch return &none;
    x.* = copied(a, m.reflector.describe(id)) catch return &none;
    f.types.put(a, id, x) catch {};
    return x;
}

const none = std.mem.zeroes(H.Type);

/// `ty`, or what it's a `ref` to.
fn under(m: *const CoreClr, ty: *Type) *Type {
    const x = m.typeOf(ty);
    return if (kindIn(x) == .byref) at(Type, x.of) orelse ty else ty;
}

fn kindIn(x: *const H.Type) t.ElementType {
    return @fromBackingInt(@intCast(x.kind));
}

fn fieldsOf(m: *const CoreClr, c: *Class) []const H.Field {
    const f = m.facts();
    const all = m.list(H.Field, &f.fields, @intFromPtr(c), H.Reflector.fields);
    if (all.len > 0 and !f.field.contains(all[0].id)) for (all) |*x| f.field.put(f.arena.allocator(), x.id, x) catch {};
    return all;
}

fn fieldOf(m: *const CoreClr, f: *Field) *const H.Field {
    const no_field = comptime std.mem.zeroes(H.Field);
    return m.facts().field.get(@intFromPtr(f)) orelse &no_field;
}

fn methodsOf(m: *const CoreClr, c: *Class) []const H.Method {
    const f = m.facts();
    const all = m.list(H.Method, &f.methods, @intFromPtr(c), H.Reflector.methods);
    if (all.len > 0 and !f.method.contains(all[0].id)) for (all) |*x| f.method.put(f.arena.allocator(), x.id, x) catch {};
    return all;
}

fn methodOf(m: *const CoreClr, method: *Method) *const H.Method {
    const no_method = comptime std.mem.zeroes(H.Method);
    const f = m.facts();
    const id = @intFromPtr(method);
    if (f.method.get(id)) |x| return x;
    const a = f.arena.allocator();
    const x = a.create(H.Method) catch return &no_method;
    x.* = copied(a, m.reflector.method(id)) catch return &no_method;
    f.method.put(a, id, x) catch {};
    return x;
}

fn at(comptime T: type, id: usize) ?*T {
    return if (id == 0) null else @ptrFromInt(id);
}

/// The next of `all`, counted in `iter`.
fn next(comptime T: type, all: anytype, iter: Iter) ?*T {
    const i = @intFromPtr(iter.*);
    if (i == all.len) return null;
    iter.* = @ptrFromInt(i + 1);
    return at(T, if (@TypeOf(all[i]) == usize) all[i] else all[i].id);
}

// Assemblies, each its one image

fn assembliesOf(m: *const CoreClr) error{OutOfMemory}![]const H.Assembly {
    const f = m.facts();
    if (f.assemblies) |x| return x;
    const all = (try copied(f.arena.allocator(), m.reflector.assemblies())).slice();
    f.assemblies = all;
    return all;
}

pub fn assemblies(m: *const CoreClr, a: Allocator) error{OutOfMemory}![]*Assembly {
    const all = try m.assembliesOf();
    const out = try a.alloc(*Assembly, all.len);
    for (all, out) |x, *to| to.* = @ptrFromInt(x.id);
    return out;
}

pub fn assemblyImage(_: *const CoreClr, x: *Assembly) ?*Image {
    return @ptrCast(x);
}

fn imageOf(m: *const CoreClr, i: *Image) ?H.Assembly {
    for (m.assembliesOf() catch return null) |x| if (x.id == @intFromPtr(i)) return x;
    return null;
}

pub fn imageName(m: *const CoreClr, i: *Image) []const u8 {
    return if (m.imageOf(i)) |x| x.name.slice() else "";
}

/// The value at `classMark` in every class of `i`.
pub fn imageMark(m: *const CoreClr, i: *Image) ?usize {
    return if (m.imageOf(i)) |x| x.module else null;
}

/// A `MethodTable`'s module, in the same place since .NET 9. Readable even if it isn't one.
pub fn classMark(m: *const CoreClr, c: *Class) ?usize {
    return m.shared.memory.readPointer(@intFromPtr(c) + 0x10 + word).get() catch null;
}

pub fn classCount(m: *const CoreClr, i: *Image) usize {
    return m.typesIn(i).len;
}

pub fn classAt(m: *const CoreClr, i: *Image, n: usize) ?*Class {
    return at(Class, m.typesIn(i)[n]);
}

fn typesIn(m: *const CoreClr, i: *Image) []const usize {
    return m.list(usize, &m.facts().listed, @intFromPtr(i), H.Reflector.types);
}

pub fn classFromName(m: *const CoreClr, i: *Image, ns: [*:0]const u8, name: [*:0]const u8) ?*Class {
    return at(Class, m.reflector.find(@intFromPtr(i), .from(std.mem.span(ns)), .from(std.mem.span(name))));
}

// Classes

pub fn className(m: *const CoreClr, c: *Class) []const u8 {
    return m.typeOf(c).name.slice();
}

pub fn classNamespace(m: *const CoreClr, c: *Class) []const u8 {
    return m.typeOf(c).namespace.slice();
}

pub fn classParent(m: *const CoreClr, c: *Class) ?*Class {
    return at(Class, m.typeOf(c).parent);
}

pub fn classOuter(m: *const CoreClr, c: *Class) ?*Class {
    return at(Class, m.typeOf(c).outer);
}

pub fn nextNested(m: *const CoreClr, c: *Class, iter: Iter) ?*Class {
    return next(Class, m.list(usize, &m.facts().nested, @intFromPtr(c), H.Reflector.nested), iter);
}

/// Whether a `c` can be given where a `to` is wanted.
pub fn isAssignable(m: *const CoreClr, to: *Class, c: *Class) bool {
    return m.reflector.isAssignable(@intFromPtr(to), @intFromPtr(c));
}

/// Whether it's one like `List<T>`, with no types given.
pub fn isOpen(m: *const CoreClr, c: *Class) bool {
    return m.typeOf(c).isOpen;
}

pub fn classImage(m: *const CoreClr, c: *Class) ?*Image {
    return at(Image, m.typeOf(c).assembly);
}

pub fn instanceSize(m: *const CoreClr, c: *Class) i32 {
    return @intCast(m.typeOf(c).size);
}

pub fn isValueType(m: *const CoreClr, c: *Class) bool {
    return m.typeOf(c).isValue;
}

pub fn isEnum(m: *const CoreClr, c: *Class) bool {
    return m.typeOf(c).isEnum;
}

pub fn enumBase(m: *const CoreClr, c: *Class) ?*Type {
    return at(Type, m.typeOf(c).of);
}

pub fn classType(_: *const CoreClr, c: *Class) ?*Type {
    return @ptrCast(c);
}

/// Its `System.Type`.
pub fn typeObject(m: *const CoreClr, ty: *Type) ?*Object {
    return at(Object, m.reflector.typeObject(@intFromPtr(ty)));
}

pub fn typeClass(m: *const CoreClr, ty: *Type) ?*Class {
    return @ptrCast(m.under(ty));
}

/// The element type of array type `ty`.
pub fn elementType(m: *const CoreClr, ty: *Type) ?*Type {
    return at(Type, m.typeOf(m.under(ty)).of);
}

// Fields

pub fn nextField(m: *const CoreClr, c: *Class, iter: Iter) ?*Field {
    return next(Field, m.fieldsOf(c), iter);
}

pub fn fieldName(m: *const CoreClr, f: *Field) []const u8 {
    return m.fieldOf(f).name.slice();
}

/// `types.thread_static` for a thread static.
pub fn fieldOffset(m: *const CoreClr, f: *Field) u32 {
    const x = m.fieldOf(f);
    return if (x.isPerThread) t.thread_static else x.offset;
}

pub fn fieldType(m: *const CoreClr, f: *Field) ?*Type {
    return at(Type, m.fieldOf(f).type);
}

pub fn fieldParent(m: *const CoreClr, f: *Field) ?*Class {
    return at(Class, m.fieldOf(f).owner);
}

pub fn fieldFlags(m: *const CoreClr, f: *Field) u32 {
    return m.fieldOf(f).flags;
}

/// Where static `f` is, once its class's static constructor has run.
pub fn staticAt(m: *const CoreClr, _: *Class, f: *Field) ?usize {
    const there = m.reflector.place(@intFromPtr(f));
    return if (there == 0) null else there;
}

/// A const's or static's value into `out`. A const's comes from its metadata.
pub fn staticValue(m: *const CoreClr, c: *Class, f: *Field, out: *anyopaque) bool {
    const to: *align(1) u64 = @ptrCast(out);
    if (m.fieldFlags(f) & t.field_literal != 0) {
        var bits: u64 = 0;
        defer to.* = bits;
        return m.reflector.constant(@intFromPtr(f), &bits);
    }
    m.copy(f, m.staticAt(c, f) orelse return false, out);
    return true;
}

/// False for one that can't be, like a `readonly`.
pub fn setStaticValue(m: *const CoreClr, _: *Class, f: *Field, value: ?*anyopaque) bool {
    return m.reflector.set(@intFromPtr(f), 0, @intFromPtr(value));
}

pub fn getValue(m: *const CoreClr, o: *Object, f: *Field, out: *anyopaque) void {
    m.copy(f, @intFromPtr(o) + m.fieldOffset(f), out);
}

pub fn setValue(m: *const CoreClr, o: *Object, f: *Field, value: ?*anyopaque) bool {
    return m.reflector.set(@intFromPtr(f), @intFromPtr(o), @intFromPtr(value));
}

/// Copies the value of `f` at `from`.
fn copy(m: *const CoreClr, f: *Field, from: usize, out: *anyopaque) void {
    const x = m.typeOf(@ptrFromInt(m.fieldOf(f).type));
    const size = if (x.isValue) x.size - word else word;
    @memcpy(@as([*]u8, @ptrCast(out))[0..size], @as([*]const u8, @ptrFromInt(from))[0..size]);
}

// Types

pub fn typeName(m: *const CoreClr, a: Allocator, ty: ?*Type) error{OutOfMemory}![]const u8 {
    return a.dupe(u8, m.typeOf(ty orelse return "").fullName.slice());
}

pub fn typeKind(m: *const CoreClr, ty: *Type) t.ElementType {
    return kindIn(m.typeOf(m.under(ty)));
}

/// `ref`, `out` or `in`.
pub fn isByRef(m: *const CoreClr, ty: *Type) bool {
    return kindIn(m.typeOf(ty)) == .byref;
}

// Methods

pub fn nextMethod(m: *const CoreClr, c: *Class, iter: Iter) ?*Method {
    return next(Method, m.methodsOf(c), iter);
}

pub fn methodName(m: *const CoreClr, method: *Method) []const u8 {
    return m.methodOf(method).name.slice();
}

pub fn methodClass(m: *const CoreClr, method: *Method) ?*Class {
    return at(Class, m.methodOf(method).owner);
}

pub fn methodFlags(m: *const CoreClr, method: *Method) u32 {
    return m.methodOf(method).flags;
}

/// Whether its code's in the engine, which Unity has a table of as none's `extern`.
pub fn isInternal(m: *const CoreClr, method: *Method) bool {
    return m.reflector.internal(@intFromPtr(method)) != 0;
}

pub fn paramCount(m: *const CoreClr, method: *Method) u32 {
    return @intCast(m.methodOf(method).params.len);
}

pub fn paramType(m: *const CoreClr, method: *Method, i: u32) ?*Type {
    return at(Type, m.methodOf(method).params.slice()[i].type);
}

pub fn paramNames(m: *const CoreClr, method: *Method, out: []Name) bool {
    const a = m.facts().arena.allocator();
    for (out, m.methodOf(method).params.slice()) |*n, p| n.* = a.dupeSentinel(u8, p.name.slice(), 0) catch return false;
    return true;
}

pub fn returnType(m: *const CoreClr, method: *Method) ?*Type {
    return at(Type, m.methodOf(method).gives);
}

/// Its current code. .NET compiles it again after enough calls.
pub fn methodCode(m: *const CoreClr, method: *Method) ?usize {
    const stub = m.reflector.code(@intFromPtr(method));
    return if (stub == 0) null else m.shared.doors.follow(stub);
}

pub fn internalCode(m: *const CoreClr, _: Allocator, method: *Method) error{OutOfMemory}!?usize {
    const there = m.reflector.internal(@intFromPtr(method));
    return if (there == 0) null else there;
}

/// Where to hook it, as its own code can't be. Null with `why`.
pub fn entry(m: *const CoreClr, method: *Method, why: *[]const u8) ?usize {
    return m.shared.doors.entry(@intFromPtr(method), why);
}

// Objects

pub fn objectClass(_: *const CoreClr, o: *Object) ?*Class {
    // Its low bits are the collector's
    return at(Class, @as(*const usize, @ptrCast(@alignCast(o))).* & ~@as(usize, word - 1));
}

pub fn virtualMethod(m: *const CoreClr, o: *Object, method: *Method) ?*Method {
    return at(Method, m.reflector.overriding(@intFromPtr(o), @intFromPtr(method)));
}

pub fn unbox(_: *const CoreClr, o: *Object) ?*anyopaque {
    return @ptrFromInt(@intFromPtr(o) + word);
}

/// Not constructed: its `.ctor` is called next.
pub fn newObject(m: *const CoreClr, c: *Class) ?*Object {
    return at(Object, m.reflector.create(@intFromPtr(c)));
}

/// Of `n` `c`s, each zero.
pub fn newArray(m: *const CoreClr, c: *Class, n: usize) ?*Object {
    return at(Object, m.reflector.createArray(@intFromPtr(c), std.math.cast(u32, n) orelse return null));
}

/// The `i`th of array `o`, of `c`s: `value` is where a value's bytes are, or the object itself.
pub fn setItem(m: *const CoreClr, o: *Object, i: usize, _: *Class, value: ?*anyopaque) bool {
    return m.reflector.setItem(@intFromPtr(o), @intCast(i), @intFromPtr(value));
}

pub fn newString(m: *const CoreClr, text: []const u8) ?*String {
    return at(String, m.reflector.text(.from(text)));
}

pub fn stringChars(_: *const CoreClr, s: *String) []const u16 {
    const start = @intFromPtr(s) + word;
    const len: *const i32 = @ptrFromInt(start);
    return @as([*]const u16, @ptrFromInt(start + 4))[0..@intCast(@max(0, len.*))];
}

pub fn invoke(m: *const CoreClr, method: *Method, this: ?*anyopaque, args: ?[*]const ?*anyopaque, exception: ?*?*Object) ?*Object {
    var thrown: usize = 0;
    const result = m.reflector.invoke(@intFromPtr(method), @intFromPtr(this), @ptrCast(args), &thrown);
    if (exception) |e| e.* = at(Object, thrown);
    return at(Object, result);
}

/// A handle on `o` that keeps it where it is.
pub fn pin(m: *const CoreClr, o: *Object) usize {
    return m.reflector.hold(@intFromPtr(o));
}

pub fn handleTarget(m: *const CoreClr, handle: usize) ?*Object {
    return at(Object, m.reflector.held(handle));
}

pub fn freeHandle(m: *const CoreClr, handle: usize) void {
    m.reflector.release(handle);
}

/// What one of the game's own GC handles has.
pub fn gcTarget(m: *const CoreClr, handle: usize) ?*Object {
    return at(Object, m.reflector.gcTarget(handle));
}

pub fn gcFree(m: *const CoreClr, handle: usize) void {
    m.reflector.gcFree(handle);
}
