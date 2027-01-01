//! `Wraith.ManagedRuntime` over a backend. Calls run here if the runtime knows this thread, or else on one of ours.
//! That's only attached while it has calls: games wait for attached threads on exit, and IL2CPP leaks a bit per attach.

const std = @import("std");
const os = @import("lib_os");
const rt = @import("skry_rt_zig");
const wraith = @import("wraith");
const t = @import("types.zig");
const answer_room = @import("lib_memory").answer_room;
const look = @import("lookups.zig");
const values = @import("values.zig");
const W = wraith.Wraith;
const skry = wraith.skry;
const Allocator = std.mem.Allocator;
const Error = values.Error;
const Within = @typeInfo(@TypeOf(W.ManagedRuntime.within)).@"fn".param_types[1].?;
const Value = values.Value;

/// Memory for call results, by thread id. Valid until the thread's next call.
const Threads = struct {
    /// One level per nested call, as a hook on a called method can call in again.
    const Thread = struct { levels: std.ArrayList(*std.heap.ArenaAllocator) = .empty, depth: usize = 0 };

    gpa: Allocator,
    lock: os.sync.Mutex = .{},
    all: std.hash_map.Auto(u32, *Thread) = .empty,

    fn deinit(x: *Threads) void {
        var it = x.all.valueIterator();
        while (it.next()) |thread| {
            for (thread.*.levels.items) |level| {
                level.deinit();
                x.gpa.destroy(level);
            }
            thread.*.levels.deinit(x.gpa);
            x.gpa.destroy(thread.*);
        }
        x.all.deinit(x.gpa);
    }

    /// This thread's, one level deeper until `depth` is restored.
    fn enter(x: *Threads) error{OutOfMemory}!struct { *Thread, Allocator } {
        const thread = blk: {
            x.lock.lock();
            defer x.lock.unlock();
            const got = try x.all.getOrPut(x.gpa, os.thread.currentId());
            if (got.found_existing) break :blk got.value_ptr.*;
            errdefer x.all.removeByPtr(got.key_ptr);
            const made = try x.gpa.create(Thread);
            made.* = .{};
            got.value_ptr.* = made;
            break :blk made;
        };
        if (thread.depth == thread.levels.items.len) {
            try thread.levels.ensureUnusedCapacity(x.gpa, 1);
            const level = try x.gpa.create(std.heap.ArenaAllocator);
            level.* = .init(x.gpa);
            thread.levels.appendAssumeCapacity(level);
        }
        const level = thread.levels.items[thread.depth];
        _ = level.reset(.{ .retain_with_limit = answer_room });
        thread.depth += 1;
        return .{ thread, level.allocator() };
    }
};

/// For the runtime's thread. On the caller's stack, which waits.
const Job = struct {
    node: std.DoublyLinkedList.Node = .{},
    work: *const fn (*Job) void,
    done: os.sync.Signal = .{},
};

/// How long the thread stays attached without calls.
const linger_ms = 100;

/// `B` is a backend, like `Mono`.
pub fn Runtime(comptime B: type) type {
    return struct {
        b: B,
        gpa: Allocator,
        runtime: rt.Runtime,
        memory: W.Memory,
        addresses: W.Addresses,
        label: []const u8,
        threads: Threads,

        /// Guards the fields below.
        lock: os.sync.Mutex = .{},

        /// Found so far, by name. Classes are never unloaded.
        named: std.hash_map.String(*t.Class) = .empty,

        /// Methods `invoke` picked, by text and argument count, if only one takes that many.
        picked: std.hash_map.String(Picked) = .empty,

        /// Marks of loaded images, to recognize classes.
        loaded: std.hash_map.Auto(usize, void) = .empty,

        holds: std.DoublyLinkedList = .{},

        /// The game is shutting its runtime down, so no more calls.
        ended: os.atomic.Value(bool) = .init(false),

        calls: os.atomic.Value(u32) = .init(0),

        /// The runtime's thread, started by the first call. Its calls are guarded by `jobs_lock`.
        thread: ?os.thread.Thread = null,
        jobs: std.DoublyLinkedList = .{},
        jobs_lock: os.sync.Mutex = .{},
        wake: os.sync.Signal = .{},
        stopping: os.atomic.Value(bool) = .init(false),

        attached: os.atomic.Value(bool) = .init(false),

        const Self = @This();
        pub const Backend = B;
        pub const V = values.Values(Self);

        pub fn init(b: B, gpa: Allocator, api: W.Api, label: []const u8) Self {
            return .{ .b = b, .gpa = gpa, .runtime = api.runtime(), .memory = api.memory(), .addresses = api.addresses(), .label = label, .threads = .{ .gpa = gpa } };
        }

        /// Call once nothing is running in it. Releases what's still held.
        pub fn deinit(r: *Self) void {
            if (r.holds.first != null) _ = r.run(letGo, .{}) catch {};
            while (r.holds.popFirst()) |n| r.gpa.destroy(@as(*Hold, @fieldParentPtr("node", n)));
            var names = r.named.keyIterator();
            while (names.next()) |n| r.gpa.free(n.*);
            r.named.deinit(r.gpa);
            var picks = r.picked.keyIterator();
            while (picks.next()) |k| r.gpa.free(k.*);
            r.picked.deinit(r.gpa);
            r.loaded.deinit(r.gpa);
            if (r.thread) |th| {
                r.stopping.store(true, .release);
                r.wake.set();
                th.join();
            }
            r.threads.deinit();
            if (@hasDecl(B, "deinit")) r.b.deinit();
        }

        fn letGo(r: *Self, _: Allocator) Error!void {
            var at = r.holds.first;
            while (at) |n| : (at = n.next) r.b.freeHandle(@as(*Hold, @fieldParentPtr("node", n)).handle);
        }

        /// Runs `work(r, a, args...)` on an attached thread, and waits. `a` lasts until this thread's next call.
        pub fn run(r: *Self, comptime work: anytype, args: anytype) @typeInfo(@TypeOf(work)).@"fn".return_type.? {
            const Result = @typeInfo(@TypeOf(work)).@"fn".return_type.?;
            _ = r.calls.fetchAdd(1, .seq_cst);
            defer _ = r.calls.fetchSub(1, .release);
            if (r.ended.load(.seq_cst)) return error.NotRunning;
            const thread, const a = r.threads.enter() catch return error.Failed;
            defer thread.depth -= 1;
            if (r.b.attachedHere()) return @call(.auto, work, .{ r, a } ++ args);
            // Only runtimes the game shuts down wait for attached threads
            if (!@hasDecl(B, "shutdown")) {
                const told = r.b.attach() orelse return error.NotRunning;
                defer r.b.detach(told);
                return @call(.auto, work, .{ r, a } ++ args);
            }
            const Call = struct {
                job: Job = .{ .work = go },
                r: *Self,
                a: Allocator,
                args: @TypeOf(args),
                result: Result = error.NotRunning,

                /// Copied, as explanations are per thread.
                why: []const u8 = "",

                fn go(j: *Job) void {
                    const c: *@This() = @alignCast(@fieldParentPtr("job", j));
                    c.result = @call(.auto, work, .{ c.r, c.a } ++ c.args);
                    if (c.result) |_| {} else |err| c.why = c.a.dupe(u8, rt.explanation(c.r.runtime, err)) catch "";
                }
            };
            var call: Call = .{ .r = r, .a = a, .args = args };
            r.post(&call.job) catch return error.Failed;
            _ = call.job.done.wait(null);
            if (call.result) |_| {} else |err| if (call.why.len > 0) return rt.explain(r.runtime, err, "{s}", .{call.why});
            return call.result;
        }

        fn post(r: *Self, job: *Job) error{SystemResources}!void {
            {
                r.jobs_lock.lock();
                defer r.jobs_lock.unlock();
                if (r.thread == null) r.thread = try os.thread.spawn("Wraith managed", r, serve);
                r.jobs.append(&job.node);
            }
            r.wake.set();
        }

        fn next(r: *Self) ?*Job {
            r.jobs_lock.lock();
            defer r.jobs_lock.unlock();
            const node = r.jobs.popFirst() orelse return null;
            return @fieldParentPtr("node", node);
        }

        /// The runtime's thread, attached for calls and detached after `linger_ms` without any.
        fn serve(r: *Self) void {
            var held: ?*t.Thread = null;
            while (true) {
                if (r.next()) |job| {
                    if (held == null) {
                        held = r.b.attach();
                        r.attached.store(held != null, .release);
                    }
                    // Without it, the call fails with `NotRunning`
                    if (held != null) job.work(job);
                    job.done.set();
                    continue;
                }
                if (held != null and !r.ended.load(.acquire) and !r.stopping.load(.acquire) and r.wake.wait(linger_ms)) continue;
                if (held) |x| r.b.detach(x);
                held = null;
                r.attached.store(false, .release);
                if (r.stopping.load(.acquire)) return;
                _ = r.wake.wait(null);
            }
        }

        /// The game is shutting the runtime down. Fails new calls, waits for running ones, and detaches.
        pub fn end(r: *Self) void {
            r.ended.store(true, .seq_cst);
            while (r.calls.load(.acquire) != 0) os.thread.sleepMs(1);
            r.wake.set();
            while (r.attached.load(.acquire)) os.thread.sleepMs(1);
        }

        pub fn fail(r: *Self, err: Error, comptime fmt: []const u8, args: anytype) Error {
            return rt.explain(r.runtime, err, fmt, args);
        }

        pub fn count(r: *Self) Error!usize {
            return r.run(countWork, .{});
        }

        fn countWork(r: *Self, a: Allocator) Error!usize {
            return (r.b.assemblies(a) catch return error.Failed).len;
        }

        pub fn classNamed(r: *Self, a: Allocator, name: []const u8) Error!*t.Class {
            {
                r.lock.lock();
                defer r.lock.unlock();
                if (r.named.get(name)) |c| return c;
            }
            const c = if (look.Generic.parse(name)) |g|
                try r.filled(a, name, g)
            else
                (look.findClass(&r.b, a, name) catch return error.Failed) orelse return r.fail(error.NotFound, "no class {s}", .{name});
            r.remember(name, c);
            return c;
        }

        /// Made by C#'s own reflection.
        fn filled(r: *Self, a: Allocator, name: []const u8, g: look.Generic) Error!*t.Class {
            if (!B.fills_generics) return r.fail(error.Unsupported, "{s} is generic, and IL2CPP only has code for the ones the game was built with", .{name});
            var given: std.ArrayList(W.ManagedValue) = .empty;
            var args = g.args();
            while (args.next()) |arg| given.append(a, .of(.{ .object = try r.typeOf(a, arg) })) catch return error.Failed;
            const open = try r.typeOf(a, std.fmt.allocPrint(a, "{s}`{d}", .{ g.open, given.items.len }) catch return error.Failed);
            const made = try r.ask(a, open, "MakeGenericType", "System.Type[]", &.{.{ .list = .from(given.items) }});
            const handle = try r.ask(a, made.object, "get_TypeHandle", "", &.{});
            const ty = try r.ask(a, handle.object, "get_Value", "", &.{});
            return r.b.typeClass(@ptrFromInt(@as(usize, @bitCast(@as(isize, @intCast(ty.integer)))))) orelse r.fail(error.Failed, "no class for {s}", .{name});
        }

        /// The `System.Type` of a class, or of an array like `Game.Item[]`.
        fn typeOf(r: *Self, a: Allocator, name: []const u8) Error!usize {
            if (std.mem.cutSuffix(u8, name, "[]")) |of| return (try r.ask(a, try r.typeOf(a, of), "MakeArrayType", "", &.{})).object;
            return r.typeObjectWork(a, name);
        }

        /// The result of `method` on `object`.
        fn ask(r: *Self, a: Allocator, object: usize, method: []const u8, params: []const u8, args: []const Value) Error!Value {
            const c = try r.objectClass(a, object);
            var all = look.methods(&r.b, c, method);
            while (all.next()) |m| if (look.takes(&r.b, a, m, params) catch return error.Failed) {
                const given = std.mem.concat(a, Value, &.{ &.{.{ .object = object }}, args }) catch return error.Failed;
                return V.call(r, a, c, m, given);
            }
            return r.fail(error.NotFound, "no {s} in {s}", .{ method, try r.fullName(a, c) });
        }

        /// If out of memory, it's looked up again.
        pub fn remember(r: *Self, name: []const u8, c: *t.Class) void {
            r.lock.lock();
            defer r.lock.unlock();
            if (r.named.contains(name)) return;
            const copy = r.gpa.dupe(u8, name) catch return;
            r.named.put(r.gpa, copy, c) catch r.gpa.free(copy);
        }

        pub fn fullName(r: *Self, a: Allocator, c: *t.Class) Error![]const u8 {
            return look.fullName(&r.b, a, c) catch error.Failed;
        }

        fn typeName(r: *Self, a: Allocator, ty: ?*t.Type) Error!skry.String {
            return .from(r.b.typeName(a, ty) catch return error.Failed);
        }

        pub fn member(r: *Self, text: []const u8) Error!look.Member {
            return look.Member.parse(text) orelse r.fail(error.NotFound, "{s} should look like Game.Player:Heal", .{text});
        }

        /// Must be readable before a class is trusted.
        const class_bytes = 0x80;

        /// Checks that it's an object, as the runtime crashes on anything else.
        pub fn objectClass(r: *Self, a: Allocator, object: usize) Error!*t.Class {
            const word = @sizeOf(usize);
            check: {
                if (object % word != 0 or !r.memory.isReadable(object, 2 * word)) break :check;
                var class = r.memory.readPointer(object) catch break :check;
                if (B.header_is_vtable) class = r.memory.readPointer(class) catch break :check;
                if (class % word != 0 or !r.memory.isReadable(class, class_bytes)) break :check;
                if (!try r.isLoaded(a, r.b.classMark(@ptrFromInt(class)) orelse break :check)) break :check;
                return r.b.objectClass(@ptrFromInt(object)) orelse break :check;
            }
            return r.fail(error.Unreadable, "no object at 0x{x}", .{object});
        }

        fn isLoaded(r: *Self, a: Allocator, mark: usize) Error!bool {
            {
                r.lock.lock();
                defer r.lock.unlock();
                if (r.loaded.contains(mark)) return true;
            }
            const all = r.b.assemblies(a) catch return error.Failed;
            r.lock.lock();
            defer r.lock.unlock();
            for (all) |x| r.loaded.put(r.gpa, r.b.imageMark(r.b.assemblyImage(x) orelse continue) orelse continue, {}) catch return error.Failed;
            return r.loaded.contains(mark);
        }

        pub fn isText(r: *Self, a: Allocator, object: usize) bool {
            const c = r.objectClass(a, object) catch return false;
            return std.mem.eql(u8, r.b.className(c), "String") and std.mem.eql(u8, r.b.classNamespace(c), "System");
        }

        // `Wraith.ManagedRuntime`

        pub fn within(r: *Self, work: Within) Given("within") {
            defer work.drop();
            return r.run(withinWork, .{work});
        }

        fn withinWork(_: *Self, _: Allocator, work: Within) Error!void {
            work.call(.{});
        }

        fn Given(comptime method: []const u8) type {
            return @typeInfo(@TypeOf(@field(W.ManagedRuntime, method))).@"fn".return_type.?;
        }

        pub fn info(r: *Self) W.ManagedInfo {
            return .{ .kind = B.kind, .label = .from(r.label), .game = true };
        }

        pub fn images(r: *Self) Given("images") {
            return r.run(imagesWork, .{});
        }

        fn imagesWork(r: *Self, a: Allocator) Error![]const skry.String {
            var out: std.ArrayList(skry.String) = .empty;
            for (r.b.assemblies(a) catch return error.Failed) |x| {
                const image = r.b.assemblyImage(x) orelse continue;
                out.append(a, .from(r.b.imageName(image))) catch return error.Failed;
            }
            return out.items;
        }

        pub fn classes(r: *Self, image: []const u8) Given("classes") {
            return r.run(classesWork, .{image});
        }

        fn classesWork(r: *Self, a: Allocator, name: []const u8) Error![]const W.ManagedClass {
            const image = (look.findImage(&r.b, a, name) catch return error.Failed) orelse return r.fail(error.NotFound, "can't find {s}", .{name});
            var out: std.ArrayList(W.ManagedClass) = .empty;
            for (0..r.b.classCount(image)) |i| {
                const c = r.b.classAt(image, i) orelse continue;
                // Every image has one, and it's never useful
                if (std.mem.eql(u8, r.b.className(c), "<Module>")) continue;
                // No size, as that would initialize every class
                out.append(a, try r.classInfo(a, c, 0)) catch return error.Failed;
            }
            return out.items;
        }

        fn classInfo(r: *Self, a: Allocator, c: *t.Class, size: u32) Error!W.ManagedClass {
            return .{
                .name = .from(try r.fullName(a, c)),
                .image = if (r.b.classImage(c)) |x| .from(r.b.imageName(x)) else .empty,
                .parent = if (r.b.classParent(c)) |p| .from(try r.fullName(a, p)) else .empty,
                .shape = if (r.b.isEnum(c)) .enumeration else if (r.b.isValueType(c)) .value else .object,
                .size = size,
            };
        }

        pub fn find(r: *Self, class: []const u8) Given("find") {
            return r.run(findWork, .{class});
        }

        fn findWork(r: *Self, a: Allocator, name: []const u8) Error!W.ManagedClass {
            const c = try r.classNamed(a, name);
            return r.classInfo(a, c, @intCast(@max(0, r.b.instanceSize(c))));
        }

        pub fn fields(r: *Self, class: []const u8) Given("fields") {
            return r.run(fieldsWork, .{class});
        }

        fn fieldsWork(r: *Self, a: Allocator, name: []const u8) Error![]const W.ManagedField {
            const c = try r.classNamed(a, name);
            var out: std.ArrayList(W.ManagedField) = .empty;
            var iter: ?*anyopaque = null;
            while (r.b.nextField(c, &iter)) |f| out.append(a, .{
                .name = .from(r.b.fieldName(f)),
                .type = try r.typeName(a, r.b.fieldType(f)),
                .offset = .from(if (look.isStatic(&r.b, f)) null else r.b.fieldOffset(f)),
                .value = .from(if (look.isLiteral(&r.b, f)) V.constOf(r, c, f) else null),
            }) catch return error.Failed;
            return out.items;
        }

        pub fn methods(r: *Self, class: []const u8) Given("methods") {
            return r.run(methodsWork, .{class});
        }

        fn methodsWork(r: *Self, a: Allocator, name: []const u8) Error![]const W.ManagedMethod {
            const c = try r.classNamed(a, name);
            var out: std.ArrayList(W.ManagedMethod) = .empty;
            var iter: ?*anyopaque = null;
            while (r.b.nextMethod(c, &iter)) |m| {
                const params = a.alloc(W.ManagedParam, r.b.paramCount(m)) catch return error.Failed;
                const names = a.alloc(t.Name, params.len) catch return error.Failed;
                const said = r.b.paramNames(m, names);
                for (params, names, 0..) |*p, n, i| p.* = .{
                    .name = .from(if (said and t.span(n).len > 0) t.span(n) else std.fmt.allocPrint(a, "arg{d}", .{i}) catch return error.Failed),
                    .type = try r.typeName(a, r.b.paramType(m, @intCast(i))),
                };
                out.append(a, .{
                    .name = .from(r.b.methodName(m)),
                    .params = .from(params),
                    .type = try r.typeName(a, r.b.returnType(m)),
                    .isStatic = r.b.methodFlags(m) & t.method_static != 0,
                }) catch return error.Failed;
            }
            return out.items;
        }

        pub fn address(r: *Self, text: []const u8) Given("address") {
            return r.run(addressWork, .{text});
        }

        fn addressWork(r: *Self, a: Allocator, text: []const u8) Error!usize {
            const m = try r.member(text);
            if (m.internal) return r.internalWork(a, m, text);
            const c = try r.classNamed(a, m.class);
            if (try r.codedNamed(a, c, m, text)) |method| return r.codeOf(method, text);
            const f = try r.staticNamed(c, m);
            if (look.isLiteral(&r.b, f)) return r.fail(error.Unsupported, "{s} is a const, so it has no address", .{text});
            return r.placeOf(c, f, text);
        }

        fn codeOf(r: *Self, method: *t.Method, text: []const u8) Error!usize {
            return r.b.methodCode(method) orelse r.fail(error.Unsupported, "no code for {s}", .{text});
        }

        pub fn entry(r: *Self, method: []const u8) Given("entry") {
            return r.run(entryWork, .{method});
        }

        fn entryWork(r: *Self, a: Allocator, text: []const u8) Error!usize {
            const m = try r.member(text);
            if (m.internal) return r.internalWork(a, m, text);
            const method = try r.codedNamed(a, try r.classNamed(a, m.class), m, text) orelse return r.fail(error.NotFound, "no {s} in {s}", .{ m.name, m.class });
            if (!@hasDecl(B, "entry")) return r.codeOf(method, text);
            var why: []const u8 = "";
            return r.b.entry(method, &why) orelse r.fail(error.Unsupported, "can't hook {s}: {s}", .{ text, why });
        }

        /// With code. Null if none has the name.
        fn codedNamed(r: *Self, a: Allocator, c: *t.Class, m: look.Member, text: []const u8) Error!?*t.Method {
            var named = false;
            var all = look.methods(&r.b, c, m.name);
            while (all.next()) |method| {
                named = true;
                if (!(look.takes(&r.b, a, method, m.params) catch return error.Failed)) continue;
                if (r.b.methodFlags(method) & t.method_abstract != 0) return r.fail(error.Unsupported, "{s} is abstract, so hook an override instead", .{text});
                if (r.b.isOpen(r.b.methodClass(method) orelse c)) return r.fail(error.Unsupported, "{s} is generic, so it has no code until its class has type arguments", .{text});
                return method;
            }
            return if (named) r.fail(error.NotFound, "no {s}:{s} takes ({s})", .{ m.class, m.name, m.params.? }) else null;
        }

        /// By name, even if the game's C# method was stripped.
        fn internalWork(r: *Self, a: Allocator, m: look.Member, text: []const u8) Error!usize {
            if (@hasDecl(B, "internalNamed")) if (r.b.internalNamed(a, text) catch return error.Failed) |at| return at;
            const c = try r.classNamed(a, m.class);
            var named = false;
            var all = look.methods(&r.b, c, m.name);
            while (all.next()) |method| {
                named = true;
                if (!r.b.isInternal(method)) continue;
                if (!(look.takes(&r.b, a, method, m.params) catch return error.Failed)) continue;
                return (r.b.internalCode(a, method) catch return error.Failed) orelse r.fail(error.NotFound, "{s} has no code yet", .{text});
            }
            return if (named) r.fail(error.NotFound, "{s}:{s} isn't extern", .{ m.class, m.name }) else r.fail(error.NotFound, "no {s} in {s}", .{ m.name, m.class });
        }

        fn staticNamed(r: *Self, c: *t.Class, m: look.Member) Error!*t.Field {
            const f = look.findField(&r.b, c, m.name) orelse return r.fail(error.NotFound, "no {s} in {s}", .{ m.name, m.class });
            if (!look.isStatic(&r.b, f)) return r.fail(error.Unsupported, "{s}:{s} isn't static", .{ m.class, m.name });
            return f;
        }

        fn placeOf(r: *Self, c: *t.Class, f: *t.Field, text: []const u8) Error!usize {
            if (r.b.fieldOffset(f) == t.thread_static) return r.fail(error.Unsupported, "{s} is different for each thread", .{text});
            return r.b.staticAt(r.b.fieldParent(f) orelse c, f) orelse r.fail(error.NotFound, "{s}'s class isn't ready", .{text});
        }

        pub fn invoke(r: *Self, method: []const u8, args: []const W.ManagedValue) Given("invoke") {
            return if (r.run(invokeWork, .{ method, args })) |v| W.ManagedValue.of(v) else |err| err;
        }

        fn invokeWork(r: *Self, a: Allocator, text: []const u8, args: []const W.ManagedValue) Error!Value {
            const given = a.alloc(Value, args.len) catch return error.Failed;
            for (given, args) |*to, x| to.* = x.get() orelse return r.fail(error.Unsupported, "that isn't a value", .{});
            const key = std.fmt.allocPrint(a, "{s}#{d}", .{ text, args.len }) catch return error.Failed;
            const known = blk: {
                r.lock.lock();
                defer r.lock.unlock();
                break :blk r.picked.get(key);
            };
            if (known) |p| return V.call(r, a, p.class, p.method, given);
            const m = try r.member(text);
            const c = try r.classNamed(a, m.class);
            var only_one = false;
            const method = try V.pick(r, a, c, m, given, &only_one);
            if (only_one) r.rememberPick(key, .{ .class = c, .method = method });
            return V.call(r, a, c, method, given);
        }

        const Picked = struct { class: *t.Class, method: *t.Method };

        /// If out of memory, it's picked again.
        fn rememberPick(r: *Self, key: []const u8, p: Picked) void {
            r.lock.lock();
            defer r.lock.unlock();
            if (r.picked.contains(key)) return;
            const copy = r.gpa.dupe(u8, key) catch return;
            r.picked.put(r.gpa, copy, p) catch r.gpa.free(copy);
        }

        pub fn hold(r: *Self, object: usize) Given("hold") {
            return r.run(holdWork, .{object});
        }

        fn holdWork(r: *Self, a: Allocator, object: usize) Error!W.ManagedHold {
            _ = try r.objectClass(a, object);
            const h = r.gpa.create(Hold) catch return error.Failed;
            h.* = .{ .r = r, .handle = r.b.pin(@ptrFromInt(object)) };
            if (h.handle == 0) {
                r.gpa.destroy(h);
                return error.Failed;
            }
            r.lock.lock();
            defer r.lock.unlock();
            r.holds.append(&h.node);
            return .from(h);
        }

        const Hold = struct {
            r: *Self,
            handle: usize,
            node: std.DoublyLinkedList.Node = .{},

            pub fn address(h: *Hold) usize {
                return h.r.run(target, .{h.handle}) catch 0;
            }

            fn target(r: *Self, _: Allocator, handle: usize) Error!usize {
                return @intFromPtr(r.b.handleTarget(handle));
            }

            pub fn drop(h: *Hold) void {
                const r = h.r;
                {
                    r.lock.lock();
                    defer r.lock.unlock();
                    r.holds.remove(&h.node);
                }
                r.run(free, .{h.handle}) catch {};
                r.gpa.destroy(h);
            }

            fn free(r: *Self, _: Allocator, handle: usize) Error!void {
                r.b.freeHandle(handle);
            }
        };

        pub fn classOf(r: *Self, object: usize) Given("classOf") {
            return r.run(classOfWork, .{object});
        }

        fn classOfWork(r: *Self, a: Allocator, object: usize) Error![]const u8 {
            return try r.fullName(a, try r.objectClass(a, object));
        }

        pub fn textOf(r: *Self, object: usize) Given("textOf") {
            return r.run(textOfWork, .{object});
        }

        fn textOfWork(r: *Self, a: Allocator, object: usize) Error![]const u8 {
            if (!r.isText(a, object)) return r.fail(error.Unreadable, "no string at 0x{x}", .{object});
            return try V.readText(r, a, @ptrFromInt(object));
        }

        pub fn get(r: *Self, object: usize, field: []const u8) Given("get") {
            return if (r.run(V.get, .{ object, field })) |v| W.ManagedValue.of(v) else |err| err;
        }

        pub fn getStatic(r: *Self, text: []const u8) Given("getStatic") {
            return if (r.run(getStaticWork, .{text})) |v| W.ManagedValue.of(v) else |err| err;
        }

        fn getStaticWork(r: *Self, a: Allocator, text: []const u8) Error!Value {
            const m = try r.member(text);
            const c = try r.classNamed(a, m.class);
            const f = try r.staticNamed(c, m);
            return V.getStatic(r, a, c, f, if (look.isLiteral(&r.b, f)) null else try r.placeOf(c, f, text));
        }

        pub fn setStatic(r: *Self, text: []const u8, value: W.ManagedValue) Given("setStatic") {
            const v = value.get() orelse return r.fail(error.Unsupported, "that isn't a value", .{});
            return r.run(setStaticWork, .{ text, v });
        }

        fn setStaticWork(r: *Self, a: Allocator, text: []const u8, value: Value) Error!void {
            const m = try r.member(text);
            const c = try r.classNamed(a, m.class);
            const f = try r.staticNamed(c, m);
            if (look.isLiteral(&r.b, f)) return r.fail(error.Unsupported, "{s} is a const", .{text});
            return V.setStatic(r, a, c, f, value);
        }

        pub fn typeObject(r: *Self, class: []const u8) Given("typeObject") {
            return r.run(typeObjectWork, .{class});
        }

        fn typeObjectWork(r: *Self, a: Allocator, name: []const u8) Error!usize {
            const ty = try r.typeNamed(a, name);
            return @intFromPtr(r.b.typeObject(ty) orelse return r.fail(error.Failed, "no System.Type for {s}", .{name}));
        }

        pub fn typeHandle(r: *Self, class: []const u8) Given("typeHandle") {
            return r.run(typeHandleWork, .{class});
        }

        fn typeHandleWork(r: *Self, a: Allocator, name: []const u8) Error!usize {
            return @intFromPtr(try r.typeNamed(a, name));
        }

        fn typeNamed(r: *Self, a: Allocator, name: []const u8) Error!*t.Type {
            return r.b.classType(try r.classNamed(a, name)) orelse r.fail(error.NotFound, "{s} has no type", .{name});
        }

        pub fn classOfType(r: *Self, handle: usize) Given("classOfType") {
            return r.run(classOfTypeWork, .{handle});
        }

        fn classOfTypeWork(r: *Self, a: Allocator, handle: usize) Error![]const u8 {
            // The runtime crashes on bad handles, and this is all we can check
            if (handle == 0 or handle % @sizeOf(usize) != 0 or !r.memory.isReadable(handle, @sizeOf(usize))) return r.fail(error.Unreadable, "no type at 0x{x}", .{handle});
            const c = r.b.typeClass(@ptrFromInt(handle)) orelse return r.fail(error.NotFound, "no class for the type at 0x{x}", .{handle});
            return try r.fullName(a, c);
        }

        pub fn callNative(r: *Self, function: usize) Given("callNative") {
            return r.run(callNativeWork, .{function});
        }

        fn callNativeWork(r: *Self, _: Allocator, function: usize) Error!usize {
            if (function == 0) return r.fail(error.NotFound, "no function to call", .{});
            const f: *const fn () callconv(.c) usize = @ptrFromInt(function);
            return f();
        }

        pub fn gcHandleTarget(r: *Self, handle: usize) Given("gcHandleTarget") {
            return r.run(gcTargetWork, .{handle});
        }

        fn gcTargetWork(r: *Self, _: Allocator, handle: usize) Error!usize {
            if (handle == 0) return r.fail(error.NotFound, "no GC handle", .{});
            return @intFromPtr(r.b.gcTarget(handle) orelse return r.fail(error.NotFound, "GC handle 0x{x} has nothing", .{handle}));
        }

        pub fn holdGcHandle(r: *Self, handle: usize) Given("holdGcHandle") {
            return r.run(holdGcWork, .{handle});
        }

        fn holdGcWork(r: *Self, a: Allocator, handle: usize) Error!W.ManagedHold {
            return r.holdWork(a, try r.gcTargetWork(a, handle));
        }

        pub fn freeGcHandle(r: *Self, handle: usize) Given("freeGcHandle") {
            return r.run(freeGcWork, .{handle});
        }

        fn freeGcWork(r: *Self, _: Allocator, handle: usize) Error!void {
            if (handle == 0) return r.fail(error.NotFound, "no GC handle", .{});
            r.b.gcFree(handle);
        }

        pub fn set(r: *Self, object: usize, field: []const u8, value: W.ManagedValue) Given("set") {
            const v = value.get() orelse return r.fail(error.Unsupported, "that isn't a value", .{});
            return r.run(V.set, .{ object, field, v });
        }
    };
}
