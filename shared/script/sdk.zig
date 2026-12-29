//! Shared by the tools that make script types, like `wraith-lua-sdk.exe`. Writes a file for each library, with the language `L` writing the declarations.

const std = @import("std");
const lang = @import("skry_lang");

pub const Unit = lang.Unit;
const Allocator = std.mem.Allocator;
const Error = Allocator.Error;

/// Language `L`'s tool, its `main`.
pub fn main(comptime L: type, init: std.process.Init) !u8 {
    const a = init.arena.allocator();
    const io = init.io;
    var args = try init.minimal.args.iterateAllocator(a);
    _ = args.skip();
    if (@hasDecl(L, "check")) {
        const all = try init.minimal.args.toSlice(a);
        if (all.len > 1 and std.mem.eql(u8, all[1], "check")) return if (try L.check(a, io, all[2..])) 0 else 1;
    }
    var out: ?[]const u8 = null;
    var inputs: std.ArrayList([]const u8) = .empty;
    var libraries: std.ArrayList(lang.library.Given) = .empty;
    while (args.next()) |arg| {
        if (std.mem.eql(u8, arg, "--out")) {
            out = args.next();
        } else if (std.mem.eql(u8, arg, "--library")) {
            const given = args.next() orelse "";
            const eq = std.mem.findScalar(u8, given, '=') orelse return usage(L);
            const path = given[eq + 1 ..];
            try libraries.append(a, .{ .name = given[0..eq], .from = if (std.mem.endsWith(u8, path, ".skb")) .{ .skb = path } else .{ .folder = path } });
        } else try inputs.append(a, arg);
    }
    const dir = out orelse return usage(L);

    var files: Files(L) = .{ .a = a };
    if (inputs.items.len == 0) for (libraries.items) |l| {
        const unit = switch (l.from) {
            .skb => |path| try readSkb(a, io, path) orelse return 1,
            else => (try checked(a, io, .{ .given = l.name }, libraries.items) orelse return 1)[0],
        };
        try files.add(unit, try lang.library.fileName(a, l.name));
    };
    for (inputs.items) |path| {
        if (std.mem.endsWith(u8, path, ".json")) {
            var problem: []const u8 = "";
            const unit = lang.json.read(a, try std.Io.Dir.cwd().readFileAlloc(io, path, a, .limited(256 << 20)), &problem) catch |err| {
                std.debug.print("{s}: {s}\n", .{ path, if (problem.len > 0) problem else @errorName(err) });
                return 1;
            };
            try files.add(&unit, std.fs.path.stem(path));
        } else {
            const unit, const name = try checked(a, io, .{ .folder = path }, libraries.items) orelse return 1;
            try files.add(unit, try lang.library.fileName(a, name));
        }
    }

    const cwd = std.Io.Dir.cwd();
    try cwd.createDirPath(io, dir);
    for (files.names.keys(), files.names.values()) |name, *file| try write(L, a, io, dir, name, try file.text(a));
    try write(L, a, io, dir, "runtime", L.runtime);
    return 0;
}

fn write(comptime L: type, a: Allocator, io: std.Io, dir: []const u8, name: []const u8, text: []const u8) !void {
    const path = try std.fmt.allocPrint(a, "{s}/{s}{s}", .{ dir, name, L.extension });
    try std.Io.Dir.cwd().writeFile(io, .{ .sub_path = path, .data = try std.mem.concat(a, u8, &.{ L.header, text }) });
}

fn usage(comptime L: type) u8 {
    std.debug.print("usage: {s} --out <folder> [--library <name>=<folder or .skb>]... [<a .skry library's folder or unit.json>]...\n", .{L.tool});
    if (@hasDecl(L, "check")) std.debug.print("       {s} check <file>...\n", .{L.tool});
    return 2;
}

/// Parses and checks `root`, as scripts see it, with its name. Null after printing why.
fn checked(a: Allocator, io: std.Io, root: lang.library.Root, libraries: []const lang.library.Given) !?struct { *const Unit, []const u8 } {
    var problem: []const u8 = "";
    const loaded = lang.library.load(a, a, io, std.Io.Dir.cwd(), root, libraries, &problem) catch |err| {
        std.debug.print("{s}\n", .{if (problem.len > 0) problem else @errorName(err)});
        return null;
    };
    var problems: std.ArrayList(lang.Problem) = .empty;
    const units = lang.units(a, loaded, &.{}, &problems) catch |err| switch (err) {
        error.Failed => {
            for (problems.items) |p| std.debug.print("{s}:{d}:{d}: {s}\n", .{ p.path orelse "", p.line, p.column, p.message });
            return null;
        },
        else => |e| return e,
    };
    return .{ units[units.len - 1], loaded.root().name };
}

fn readSkb(a: Allocator, io: std.Io, path: []const u8) !?*const Unit {
    var problem: []const u8 = "";
    const unit = try a.create(Unit);
    unit.* = lang.skb.readFolder(a, a, io, std.Io.Dir.cwd(), std.fs.path.dirname(path) orelse ".", std.fs.path.stem(path), &problem) catch |err| {
        std.debug.print("{s}: {s}\n", .{ path, if (problem.len > 0) problem else @errorName(err) });
        return null;
    };
    return unit;
}

/// The files of types, by name: one for each library, and `stem`'s for what the unit declares.
pub fn Files(comptime L: type) type {
    return struct {
        a: Allocator,
        names: std.array_hash_map.String(L.File) = .empty,

        /// Full names written already, as libraries come with every unit using them.
        written: std.hash_map.String(void) = .empty,

        const Self = @This();

        pub fn add(fs: *Self, given: *const Unit, stem: []const u8) Error!void {
            const whole = try fs.a.create(Unit);
            whole.* = (try lang.inherited(fs.a, given)).*;
            const decls = try fs.a.dupe(Unit.Decl, whole.decls);
            // An inherited function takes and gives what its base's does
            for (decls) |*x| if (x.kind == .function) if (x.kind.function.base) |b| {
                x.kind.function.signature = whole.decl(b).kind.function.signature;
            };
            whole.decls = decls;
            const u: *const Unit = whole;
            for (u.decls, 0..) |x, i| {
                const d: Unit.DeclId = @fromBackingInt(@intCast(i));
                // An attribute can have a type's name
                if (u.isSkry(d) and std.mem.eql(u8, x.name, "Skry.Big")) continue;
                if (x.instance != null or x.kind == .attribute or (try fs.written.getOrPut(fs.a, x.name)).found_existing) continue;
                const name = if (u.libraryOf(d)) |l| try lang.library.fileName(fs.a, u.libraries[l].name) else stem;
                const file = try fs.names.getOrPut(fs.a, name);
                if (!file.found_existing) file.value_ptr.* = .{};
                try L.declare(fs.a, u, d, file.value_ptr);
            }
        }
    };
}

/// `a.b.C` as `a.b` and `C`.
pub fn split(name: []const u8) struct { []const u8, []const u8 } {
    const dot = std.mem.lastIndexOfScalar(u8, name, '.') orelse return .{ "", name };
    return .{ name[0..dot], name[dot + 1 ..] };
}

/// Whether `sig` is a function of type `on`, which its views take as `this`.
pub fn takesThis(u: *const Unit, sig: Unit.Signature, on: []const u8) bool {
    const d = u.find(on) orelse return false;
    return isViewed(u, d) and sig.params.len > 0 and std.mem.eql(u8, sig.params[0].name, "this");
}

/// Whether `d` is one a script views memory as.
pub fn isViewed(u: *const Unit, d: Unit.DeclId) bool {
    const x = u.decl(d);
    if (x.generics.len > 0 or u.bigIn(d) != null) return false;
    return switch (x.kind) {
        .@"struct" => true,
        .@"union" => |c| c.base == null,
        .@"opaque" => !u.isSkry(d),
        else => false,
    };
}

/// Whether `d` is what an opaque's field is made of. Its views have the field itself.
pub fn isOfField(u: *const Unit, d: Unit.DeclId) bool {
    return switch (u.decl(d).kind) {
        .function => |f| f.found == .field,
        .static => |s| u.resolved(s.type) == .decl and std.mem.eql(u8, u.decl(u.resolved(s.type).decl).name, "Skry.FieldPlace"),
        else => false,
    };
}

pub const OpaqueField = struct { name: []const u8, doc: ?[]const u8, type: Unit.TypeId };

/// The fields of opaque `d`, its bases' too, in `a`.
pub fn fieldsOfOpaque(a: Allocator, u: *const Unit, d: Unit.DeclId) Error![]const OpaqueField {
    var out: std.ArrayList(OpaqueField) = .empty;
    var at: ?Unit.DeclId = d;
    while (at) |t| : (at = u.baseOf(t)) for (u.decls) |x| {
        if (x.kind != .function or x.kind.function.found != .field or x.kind.function.found.field.does == .sets) continue;
        const ns, const leaf = split(x.name);
        if (x.kind.function.base == null and std.mem.eql(u8, ns, u.decl(t).name)) try out.append(a, .{ .name = leaf, .doc = x.doc, .type = x.kind.function.signature.ret });
    };
    return out.items;
}

/// What a pointer is to a script: a view or object of a declaration, or null for an address.
pub fn pointee(u: *const Unit, child: Unit.TypeId) ?Unit.DeclId {
    const d = switch (u.resolved(child)) {
        .decl => |d| d,
        else => return null,
    };
    return if (isViewed(u, d) or isNative(u, d)) d else null;
}

fn isNative(u: *const Unit, d: Unit.DeclId) bool {
    const k = u.decl(d).kind;
    return k == .trait and k.trait.dispatch != .object;
}

/// Whether `t` is a Skry trait with a `drop`, which scripts' objects don't need.
pub fn isOwned(u: *const Unit, t: Unit.TypeId) bool {
    const x = switch (u.resolved(t)) {
        .decl => |d| u.decl(d),
        else => return false,
    };
    if (x.kind != .trait) return false;
    if (std.mem.eql(u8, x.name, "Skry.Owned")) return true;
    for (x.kind.trait.bases) |b| if (isOwned(u, b)) return true;
    return false;
}

/// Whether scripts can leave some of a trait's functions out, as they have defaults.
pub fn hasDefaults(x: *const Unit.Decl) bool {
    if (x.kind != .trait) return false;
    for (x.kind.trait.functions) |m| if (m.default != null) return true;
    return false;
}

/// Whether scripts can use it. Not yet supported for ones found by their namespace's loader.
pub fn isFound(u: *const Unit, d: Unit.DeclId) bool {
    return switch (u.decl(d).kind) {
        .function => |f| f.found != .table and f.found != .entry and !f.signature.variadic,
        .static => |s| s.found != .table,
        else => false,
    };
}

/// The error set a call's result fails with, through its promise, if it has one.
pub fn errorSet(u: *const Unit, ret: Unit.TypeId) ?Unit.TypeId {
    var t = ret;
    if (promised(u, t)) |inner| t = inner orelse return null;
    return switch (u.resolved(t)) {
        .error_union => |eu| eu.set,
        else => null,
    };
}

/// A promise's result type, null inside for `Done`. Null if it isn't a promise.
pub fn promised(u: *const Unit, t: Unit.TypeId) ??Unit.TypeId {
    const d = switch (u.resolved(t)) {
        .decl => |d| d,
        else => return null,
    };
    const x = u.decl(d);
    if (std.mem.eql(u8, x.name, "Skry.Done")) return @as(?Unit.TypeId, null);
    const i = x.instance orelse return null;
    if (!std.mem.eql(u8, u.decl(i.of).name, "Skry.Promise")) return null;
    return i.args[0].type;
}

/// Skry's promises, which become the language's.
pub fn isPromise(x: *const Unit.Decl) bool {
    return std.mem.eql(u8, x.name, "Skry.Promise") or std.mem.eql(u8, x.name, "Skry.Done");
}

/// Whether a slice of it is bytes.
pub fn isByte(u: *const Unit, child: Unit.TypeId) bool {
    const c = u.resolved(child);
    return c == .int and c.int.bits == 8 and !c.int.signed;
}

/// Whether a field can be left out: it has a default, is optional, or is only on some variants.
pub fn isLeftOut(u: *const Unit, x: *const Unit.Decl, f: Unit.Field) bool {
    return f.default != null or (f.type != null and u.resolved(f.type.?) == .optional) or f.only.count() < x.only.count();
}

/// How many of `sig`'s parameters are required. The rest can be null.
pub fn needed(u: *const Unit, sig: Unit.Signature) usize {
    var n = paramsOf(sig).len;
    while (n > 0 and u.resolved(sig.params[n - 1].type) == .optional) n -= 1;
    return n;
}

/// `sig`'s parameters as a script sees them, without the result pointer.
pub fn paramsOf(sig: Unit.Signature) []const Unit.Param {
    return sig.params[0 .. sig.params.len - @intFromBool(sig.result != null)];
}

/// What a lent `T` of a generic's is: what `t` points at, and whether it can be null.
pub fn lentOf(u: *const Unit, t: Unit.TypeId) struct { type: Unit.TypeId, can_be_null: bool } {
    return switch (u.resolved(t)) {
        .optional => |child| .{ .type = u.resolved(child).pointer.child, .can_be_null = true },
        .pointer => |p| .{ .type = p.child, .can_be_null = false },
        else => unreachable,
    };
}

/// Whether scripts can call it. Not if it asks for more than one type.
pub fn isCallable(m: Unit.Trait.Method) bool {
    return m.generics.len <= 1;
}

/// Whether a generic function can be asked for trait `d`, whose name is then a value. Not Skry's traits.
pub fn isAskedFor(u: *const Unit, d: Unit.DeclId) bool {
    const x = u.decl(d);
    return x.kind == .trait and x.generics.len == 0 and x.instance == null and x.kind.trait.dispatch == .object and !u.isSkry(d);
}

/// What `d` is in the signature of a generic asking for `of`: its `T`, or what `T` itself is given as.
pub fn genericName(a: Allocator, d: *const Unit.Decl, of: ?Unit.OfType) Error!?[]const u8 {
    const g = of orelse return if (std.mem.eql(u8, d.name, "Skry.AnyValue")) "any" else null;
    const is_trait = g.can_be == .trait;
    if (std.mem.eql(u8, d.name, if (is_trait) "Skry.Any" else "Skry.AnyValue")) return g.name;
    if (std.mem.eql(u8, d.name, "Skry.TypeId")) return try std.fmt.allocPrint(a, "Wraith.Script.{s}<{s}>", .{ if (is_trait) "Trait" else "Struct", g.name });
    return null;
}

/// `name`, with `_` after it if it's one of `reserved`.
pub fn unreserved(a: Allocator, name: []const u8, reserved: []const []const u8) Error![]const u8 {
    for (reserved) |k| if (std.mem.eql(u8, k, name)) return std.fmt.allocPrint(a, "{s}_", .{name});
    return name;
}

/// For a tool's tests: each file's text, by name, of `source` checked with Skry's types.
pub fn testFiles(comptime L: type, a: Allocator, source: []const u8) !Files(L) {
    var diagnostics: std.ArrayList(lang.CheckDiagnostic) = .empty;
    const u = try a.create(Unit);
    u.* = lang.check(a, &.{.{ .path = "t.skry", .source = source }}, .{}, &diagnostics) catch |err| {
        for (diagnostics.items) |d| std.debug.print("{s}\n", .{d.message});
        return err;
    };
    var files: Files(L) = .{ .a = a };
    try files.add(u, "t");
    return files;
}

/// That each of `parts` is in `text`.
pub fn expectParts(text: []const u8, parts: []const []const u8) !void {
    for (parts) |part| if (std.mem.indexOf(u8, text, part) == null) {
        std.debug.print("missing:\n{s}\nin:\n{s}\n", .{ part, text });
        return error.TestUnexpectedResult;
    };
}
