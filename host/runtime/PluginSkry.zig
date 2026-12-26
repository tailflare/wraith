//! A plugin's Skry files with the libraries they use. Public code is checked once and shared. The others don't see files with errors.

const std = @import("std");
const os = @import("lib_os");
const lang = @import("skry_lang");
const dyn = @import("skry_dyn");
const usage = @import("lib_usage");
const Api = @import("shared_units");
const plugins = @import("shared_plugins");
const rt = @import("skry_rt_zig");
const Definition = @import("tweaks/Definition.zig");
const Project = @import("player/Project.zig");
const ScriptFile = @import("ScriptFile.zig");
const Targets = @import("player/Targets.zig");
const entry = @import("entry.zig");
const Bridges = @import("Bridges.zig");
const Allocator = std.mem.Allocator;
const Problem = ScriptFile.Problem;

const PluginSkry = @This();

const gpa = usage.heap.named("scripts");

pub const Error = lang.library.Error;

/// The plugin's.
id: []const u8,

/// The API's units, which every plugin uses.
api: *const Api,

/// Told when a unit of its goes.
bridges: *Bridges,

/// The game's families. Null in tests.
targets: ?*Targets,

lock: os.sync.Mutex = .{},

/// The result for each file, by path, and for all public declarations under an empty one.
known: std.hash_map.String(*Checked) = .empty,

/// A plugin it sees, a library. What isn't a plugin has no path.
pub const Folder = struct {
    id: []const u8,

    /// Its library's.
    name: []const u8,

    path: []const u8,

    /// The libraries of the plugins it uses, by name. The API's it always does.
    uses: []const []const u8 = &.{},

    /// The project's files, as they're in memory. Null for one in its folder.
    inputs: ?[]const lang.CheckInput = null,
};

/// Call when nothing is checking it. Results stay valid until they're released.
pub fn deinit(s: *PluginSkry) void {
    var it = s.known.iterator();
    while (it.next()) |x| {
        gpa.free(x.key_ptr.*);
        x.value_ptr.*.unref();
    }
    s.known.deinit(gpa);
}

/// Reads the files, its own folder first. The project's are in memory, so its folder has no path.
pub fn read(s: *PluginSkry, io: std.Io, folders: []const Folder, project: ?*Project, problem_a: Allocator, problem: *[]const u8) Error!*Sources {
    const x = try gpa.create(Sources);
    x.* = .{ .of = s, .api = s.api, .bridges = s.bridges, .arena = .init(gpa), .sees_all = project != null };
    errdefer x.unref();
    var why: []const u8 = "";
    x.fill(io, folders, project, &why) catch |err| {
        if (err != error.OutOfMemory) problem.* = try problem_a.dupe(u8, if (why.len > 0) why else @errorName(err));
        return err;
    };
    return x;
}

/// Forgets the file at `path`, which is gone.
pub fn forget(s: *PluginSkry, path: []const u8) void {
    s.lock.lock();
    defer s.lock.unlock();
    const was = s.known.fetchRemove(path) orelse return;
    gpa.free(was.key);
    was.value.unref();
}

/// The sources at one point in time. Only the task that read them checks them.
pub const Sources = struct {
    refs: os.atomic.Value(u32) = .init(1),
    of: *PluginSkry,

    /// Its plugin's, as it can outlive that.
    api: *const Api,

    bridges: *Bridges,
    arena: std.heap.ArenaAllocator,

    /// It doesn't depend on the ones it sees, so broken ones are skipped.
    sees_all: bool,

    /// Its own library's.
    name: []const u8 = "",

    /// The libraries it sees, the API's among them, each after those it uses.
    libraries: []const Library = &.{},

    /// Those its own files use, in `libraries`.
    uses: []const u32 = &.{},

    /// Of what's in `libraries`, so a check can be reused.
    libraries_hash: u64 = 0,

    /// Problems in the libraries, which leave them out.
    problems: []const Problem = &.{},

    files: []File = &.{},

    /// A library it sees: read from a `.skb`, or checked from its folder.
    pub const Library = struct {
        name: []const u8,

        /// Empty for the API's.
        folder: []const u8,

        unit: ?*const lang.Unit,

        /// Its `.skb`, for what runs code with it.
        skb: []const u8,

        /// Its files, if it was checked from its folder.
        inputs: []const lang.CheckInput,
    };

    pub const File = struct {
        /// Relative, with `/`.
        path: []const u8,

        source: []const u8,
        is_private: bool,

        /// It's wrong, so nothing sees it.
        is_broken: bool = false,

        /// Whether it has code or tweaks. Null if it doesn't parse.
        pub fn runs(f: *const File, a: Allocator) error{OutOfMemory}!?bool {
            const ast = lang.parse(a, f.source, null) catch |err| return if (err == error.OutOfMemory) error.OutOfMemory else null;
            return anyRuns(ast.items);
        }

        fn anyRuns(items: []const lang.Ast.Item) bool {
            for (items) |item| {
                for (item.attributes) |x| for ([_][]const u8{ "Tweak", "Group" }) |name| {
                    if (std.mem.eql(u8, x.name[x.name.len - 1], name)) return true;
                };
                switch (item.kind) {
                    .code => return true,
                    .function => |x| if (x.code != null) return true,
                    .namespace => |n| if (n.items) |inside| if (anyRuns(inside)) return true,
                    else => {},
                }
            }
            return false;
        }

        fn input(f: *const File, is_whole: bool) lang.CheckInput {
            return .{ .path = f.path, .source = f.source, .private = f.is_private, .outside = !is_whole };
        }
    };

    pub fn ref(s: *Sources) void {
        _ = s.refs.fetchAdd(1, .monotonic);
    }

    pub fn unref(s: *Sources) void {
        if (s.refs.fetchSub(1, .acq_rel) != 1) return;
        for (s.libraries) |l| if (l.unit) |u| if (std.mem.findScalar(*const lang.Unit, s.api.all, u) == null) s.bridges.forget(u);
        s.arena.deinit();
        gpa.destroy(s);
    }

    fn fill(s: *Sources, io: std.Io, given: []const Folder, project: ?*Project, problem: *[]const u8) Error!void {
        const a = s.arena.allocator();
        const api = s.api;
        const folders = try a.alloc(Folder, given.len);
        for (given, folders) |f, *to| to.* = try copyOf(a, f);
        const loaded = load(a, io, api, folders, problem) catch |err| switch (err) {
            error.OutOfMemory => return error.OutOfMemory,
            else => if (s.sees_all) try loadSome(a, io, api, folders) else return err,
        };
        const root = loaded.root();
        try s.checkLibraries(loaded.libraries[0 .. loaded.libraries.len - 1]);
        s.uses = root.uses;
        var files: std.ArrayList(File) = .empty;
        if (project) |p| {
            for (try p.list(a, "", "")) |path| {
                if (!plugins.isSkry(path)) continue;
                const source = p.read(a, path) catch |err| if (err == error.OutOfMemory) return error.OutOfMemory else continue;
                try files.append(a, .{ .path = path, .source = source, .is_private = plugins.isPrivate(path) });
            }
            s.name = try a.dupe(u8, s.of.id);
        } else if (root.folder.len > 0) {
            for (root.inputs) |in| try files.append(a, .{ .path = try relative(a, root.folder, in.path), .source = in.source, .is_private = false });
            s.name = root.name;
            try addPrivate(a, io, root.folder, &files);
        }
        s.files = files.items;
    }

    /// What it says lives as long as the results.
    fn copyOf(a: Allocator, f: Folder) error{OutOfMemory}!Folder {
        const uses = try a.alloc([]const u8, f.uses.len);
        for (f.uses, uses) |u, *to| to.* = try a.dupe(u8, u);
        const inputs_copy = if (f.inputs) |all| try a.dupe(lang.CheckInput, all) else null;
        if (inputs_copy) |all| for (all) |*in| {
            in.path = try a.dupe(u8, in.path);
            in.source = try a.dupe(u8, in.source);
        };
        return .{ .inputs = inputs_copy, .id = try a.dupe(u8, f.id), .name = try a.dupe(u8, f.name), .path = try a.dupe(u8, f.path), .uses = uses };
    }

    /// Checks the libraries given as folders, and those built with other versions of what's here. Leaves out broken ones.
    fn checkLibraries(s: *Sources, found: []const lang.library.Library) error{OutOfMemory}!void {
        const a = s.arena.allocator();
        const out = try a.alloc(Library, found.len);
        var checking: Checking = .{ .a = a, .found = found, .out = out };
        for (0..found.len) |i| try checking.library(i);
        var h: std.hash.Wyhash = .init(0);
        for (out) |*to| {
            if (to.skb.len == 0) to.skb = for (Api.skbs) |x| {
                if (std.mem.eql(u8, x.name, to.name)) break x.text;
            } else if (to.unit) |u| written: {
                var text: std.Io.Writer.Allocating = .init(a);
                lang.skb.write(a, u.*, &text.writer) catch return error.OutOfMemory;
                break :written text.written();
            } else "";
            h.update(to.name);
            h.update(to.skb);
        }
        s.libraries = out;
        s.problems = checking.problems.items;
        s.libraries_hash = h.final();
    }

    /// Makes each library's unit. Each is after those it uses.
    const Checking = struct {
        a: Allocator,
        found: []const lang.library.Library,
        out: []Library,
        problems: std.ArrayList(Problem) = .empty,

        fn library(x: *Checking, i: usize) error{OutOfMemory}!void {
            const l = x.found[i];
            const to = &x.out[i];
            to.* = .{ .name = l.name, .folder = l.folder, .unit = l.unit, .skb = l.skb, .inputs = l.inputs };
            if (isApis(l.name)) return;
            var used: std.ArrayList(lang.CheckLibrary) = .empty;
            for (l.uses) |u| {
                const unit = x.out[u].unit orelse {
                    to.unit = null;
                    to.skb = "";
                    return x.say("{s} can't be used, as it uses {s}", .{ l.name, x.out[u].name });
                };
                try used.append(x.a, .{ .name = x.out[u].name, .unit = unit });
            }
            const built = l.unit orelse {
                to.unit = try x.check(l.name, l.inputs, used.items);
                return;
            };
            var diagnostics: std.ArrayList(lang.CheckDiagnostic) = .empty;
            to.unit = lang.rebuilt(x.a, l.name, built, used.items, &diagnostics) catch |err| switch (err) {
                error.OutOfMemory => return error.OutOfMemory,
                error.CheckFailed => null,
            };
            if (to.unit == built) return;
            to.skb = "";
            for (diagnostics.items) |d| try x.say("{s} has to be rebuilt before its types can be used: {s}", .{ l.name, d.message });
        }

        /// Null if it's wrong, as `problems` says.
        fn check(x: *Checking, name: []const u8, files: []const lang.CheckInput, used: []const lang.CheckLibrary) error{OutOfMemory}!?*const lang.Unit {
            var diagnostics: std.ArrayList(lang.CheckDiagnostic) = .empty;
            const unit = try x.a.create(lang.Unit);
            unit.* = lang.check(x.a, files, .{ .name = name, .libraries = used }, &diagnostics) catch |err| {
                if (err == error.OutOfMemory) return error.OutOfMemory;
                for (diagnostics.items) |d| {
                    if (d.file >= files.len) {
                        try x.say("{s}: {s}", .{ name, d.message });
                        continue;
                    }
                    const in = files[d.file];
                    const at = lang.location(in.source, d.at);
                    try x.problems.append(x.a, .{ .file = in.path, .line = @intCast(at.line), .column = @intCast(at.column), .message = d.message });
                }
                return null;
            };
            return unit;
        }

        fn say(x: *Checking, comptime fmt: []const u8, args: anytype) error{OutOfMemory}!void {
            try x.problems.append(x.a, .{ .message = try std.fmt.allocPrint(x.a, fmt, args) });
        }
    };

    /// A library's are only its `.skry`, so these are read here.
    fn addPrivate(a: Allocator, io: std.Io, root: []const u8, files: *std.ArrayList(File)) Error!void {
        var dir = try std.Io.Dir.cwd().openDir(io, root, .{ .iterate = true });
        defer dir.close(io);
        var walker = try dir.walk(a);
        defer walker.deinit(io);
        while (try walker.next(io)) |e| if (e.kind == .file and plugins.isPrivate(e.path)) {
            const path = try a.dupe(u8, e.path);
            std.mem.replaceScalar(u8, path, '\\', '/');
            try files.append(a, .{ .path = path, .source = try dir.readFileAlloc(io, e.path, a, .unlimited), .is_private = true });
        };
    }

    /// `path`, in `root`, relative to it and with `/`.
    fn relative(a: Allocator, root: []const u8, path: []const u8) error{OutOfMemory}![]const u8 {
        const out = try a.dupe(u8, std.mem.trimStart(u8, path[root.len..], "\\/"));
        std.mem.replaceScalar(u8, out, '\\', '/');
        return out;
    }

    /// The first of `folders` with what it uses, or the API alone. Each library is read once.
    fn load(a: Allocator, io: std.Io, api: *const Api, folders: []const Folder, problem: *[]const u8) Error!lang.library.Loaded {
        const root: Folder = if (folders.len > 0) folders[0] else .{ .id = "", .name = "", .path = "" };
        // What it was built with, as `deps` has it. A real build has all it uses there
        const deps = if (root.path.len > 0) try std.fs.path.join(a, &.{ try std.fs.path.resolve(a, &.{root.path}), entry.deps }) else "";
        var given: std.ArrayList(lang.library.Given) = .empty;
        for (Api.skbs, api.all) |l, u| {
            const built = try builtIn(a, io, deps, l.name);
            const same = if (built) |path| same: {
                const text = try std.Io.Dir.cwd().readFileAlloc(io, path, gpa, .unlimited);
                defer gpa.free(text);
                break :same std.mem.eql(u8, text, l.text);
            } else true;
            try given.append(a, .{ .name = l.name, .from = if (same) .{ .unit = u } else .{ .skb = built.? } });
        }
        if (folders.len > 1) for (folders[1..]) |f| {
            for (given.items) |g| {
                if (std.mem.eql(u8, g.name, f.name)) break;
            } else try given.append(a, if (try builtIn(a, io, deps, f.name)) |path| .{ .name = f.name, .from = .{ .skb = path } } else try givenOf(a, io, f));
        };
        try given.append(a, .{ .name = root.name, .from = .{ .folder = if (root.path.len > 0) try std.fs.path.resolve(a, &.{root.path}) else "" }, .uses = try usesOf(a, root) });
        const found = try lang.library.load(a, gpa, io, std.Io.Dir.cwd(), .{ .given = root.name }, given.items, problem);
        const all = try a.dupe(lang.library.Library, found.libraries);
        for (folders) |f| if (f.inputs) |its| for (all) |*l| {
            if (l.unit == null and std.mem.eql(u8, l.name, f.name)) l.inputs = its;
        };
        return .{ .libraries = all, .read = found.read };
    }

    /// Library `name`'s `.skb` in `deps`, if it's there.
    fn builtIn(a: Allocator, io: std.Io, deps: []const u8, name: []const u8) error{OutOfMemory}!?[]const u8 {
        if (deps.len == 0) return null;
        const path = try std.fs.path.join(a, &.{ deps, try std.fmt.allocPrint(a, "{s}.skb", .{name}) });
        std.Io.Dir.cwd().access(io, path, .{}) catch return null;
        return path;
    }

    /// The first of `folders` with those of the rest that can be read.
    fn loadSome(a: Allocator, io: std.Io, api: *const Api, folders: []const Folder) Error!lang.library.Loaded {
        var some: std.ArrayList(Folder) = .empty;
        try some.appendSlice(a, folders);
        var uses: std.ArrayList([]const u8) = .empty;
        var why: []const u8 = "";
        if (folders.len == 0) return load(a, io, api, folders, &why);
        for (folders[1..], 1..) |f, i| {
            std.mem.swap(Folder, &some.items[0], &some.items[i]);
            defer std.mem.swap(Folder, &some.items[0], &some.items[i]);
            _ = load(a, io, api, some.items, &why) catch |err| if (err == error.OutOfMemory) return error.OutOfMemory else continue;
            try uses.append(a, f.name);
        }
        some.items[0].uses = uses.items;
        return load(a, io, api, some.items, &why);
    }

    /// The library `f` is: its `.skb` if it's built, else its folder.
    fn givenOf(a: Allocator, io: std.Io, f: Folder) Error!lang.library.Given {
        if (f.inputs != null) return .{ .name = f.name, .from = .{ .folder = "" }, .uses = try usesOf(a, f) };
        const folder = try std.fs.path.resolve(a, &.{f.path});
        const skb = try std.fs.path.join(a, &.{ folder, try std.fmt.allocPrint(a, "{s}.skb", .{f.name}) });
        const built = if (std.Io.Dir.cwd().access(io, skb, .{})) |_| true else |_| false;
        return .{ .name = f.name, .from = if (built) .{ .skb = skb } else .{ .folder = folder }, .uses = try usesOf(a, f) };
    }

    fn usesOf(a: Allocator, f: Folder) error{OutOfMemory}![]const []const u8 {
        return std.mem.concat(a, []const u8, &.{ &Api.names, f.uses });
    }

    /// Adds `f` as if it were saved here.
    pub fn write(s: *Sources, f: *File, text: []const u8) error{OutOfMemory}!void {
        f.source = try s.arena.allocator().dupe(u8, text);
    }

    pub fn named(s: *const Sources, path: []const u8) ?*File {
        for (s.files) |*f| if (std.mem.eql(u8, f.path, path)) return f;
        return null;
    }

    /// Whether any plugin has more than a `plugin.skry`. Most don't.
    pub fn declares(s: *const Sources) bool {
        if (s.hasOwn()) return true;
        for (s.libraries) |l| {
            if (isApis(l.name)) continue;
            for (l.inputs) |in| if (!isManifest(in.path)) return true;
            if (l.inputs.len > 0) continue;
            const u = l.unit orelse continue;
            for (u.decls, 0..) |d, i| if (u.libraryOf(@fromBackingInt(@intCast(i))) == null and !std.mem.endsWith(u8, d.name, ".plugin")) return true;
        }
        return false;
    }

    /// Whether its own files are more than that.
    pub fn hasOwn(s: *const Sources) bool {
        for (s.files) |f| if (!isManifest(f.path)) return true;
        return false;
    }

    fn isManifest(path: []const u8) bool {
        return std.mem.eql(u8, std.fs.path.basename(path), plugins.file_name);
    }

    fn isApis(library: []const u8) bool {
        for (Api.names) |name| if (std.mem.eql(u8, name, library)) return true;
        return false;
    }

    /// Whether its own files are checked without `l`: it has games and isn't named. Else a plugin's games would have to be these too.
    fn leavesOut(s: *const Sources, l: Library) bool {
        const unit = l.unit orelse return false;
        if (s.sees_all or unit.targets.len == 0) return false;
        for (s.files) |f| if (plugins.names(f.source, l.name)) return false;
        return true;
    }

    /// The libraries its own files use, without broken ones.
    fn usedLibraries(s: *const Sources, a: Allocator) error{OutOfMemory}!?[]const lang.CheckLibrary {
        var out: std.ArrayList(lang.CheckLibrary) = .empty;
        for (s.uses) |i| {
            const l = s.libraries[i];
            if (s.leavesOut(l)) continue;
            if (l.unit) |u| try out.append(a, .{ .name = l.name, .unit = u }) else if (!s.sees_all) return null;
        }
        return out.items;
    }

    /// What `whole` and its files can see, or for null, what they all can.
    fn inputs(s: *const Sources, a: Allocator, whole: ?*const File) error{OutOfMemory}![]const lang.CheckInput {
        var out: std.ArrayList(lang.CheckInput) = .empty;
        for (s.files) |*f| if (!f.is_broken and f != whole) {
            const in = f.input(false);
            // One with nothing for the others is nothing to them, wrong or not
            if (!f.is_private or try lang.hasShared(a, in)) try out.append(a, in);
        };
        if (whole) |w| try out.append(a, w.input(true));
        return out.items;
    }

    fn hashOf(s: *const Sources, a: Allocator, whole: ?*const File) error{OutOfMemory}!u64 {
        var h: std.hash.Wyhash = .init(0);
        // Includes which game this is
        if (s.of.targets) |t| h.update(std.mem.asBytes(&t.changes.load(.acquire)));
        h.update(std.mem.asBytes(&s.libraries_hash));
        for (try s.inputs(a, whole)) |in| {
            for ([_][]const u8{ in.path, in.source }) |text| {
                h.update(std.mem.asBytes(&text.len));
                h.update(text);
            }
            h.update(if (in.outside) "\x00" else "\x01");
        }
        return h.final();
    }

    /// Checks one file with what it sees, or with null, everything public. Files with errors are left out afterwards.
    pub fn check(s: *Sources, whole: ?*File) error{OutOfMemory}!*Checked {
        const path = if (whole) |w| w.path else "";
        var scratch: std.heap.ArenaAllocator = .init(gpa);
        defer scratch.deinit();
        const hash = try s.hashOf(scratch.allocator(), whole);
        {
            s.of.lock.lock();
            defer s.of.lock.unlock();
            if (s.of.known.get(path)) |had| if (had.hash == hash) {
                for (had.left_out) |x| s.leaveOut(x);
                had.ref();
                return had;
            };
        }
        const c = try Checked.create(s, whole, hash);
        errdefer c.unref();
        s.of.lock.lock();
        defer s.of.lock.unlock();
        const at = try s.of.known.getOrPut(gpa, path);
        if (at.found_existing) at.value_ptr.*.unref() else at.key_ptr.* = gpa.dupe(u8, path) catch |err| {
            s.of.known.removeByPtr(at.key_ptr);
            return err;
        };
        at.value_ptr.* = c;
        c.ref();
        return c;
    }

    /// Leaves out the file at `path`.
    fn leaveOut(s: *Sources, path: []const u8) void {
        if (s.named(path)) |f| f.is_broken = true;
    }
};

/// The checked files and the results. Never changes, and is freed by its last holder.
pub const Checked = struct {
    refs: os.atomic.Value(u32) = .init(1),
    arena: std.heap.ArenaAllocator,
    sources: *Sources,

    /// Of all that it was checked with.
    hash: u64,

    /// Its own files, the main one last.
    inputs: []const lang.CheckInput = &.{},

    unit: ?lang.Unit = null,

    /// This game's, or any on this platform if `unsure`, which is enough for viewing. Null if there isn't one.
    variant: ?usize = null,

    /// Why which game this is isn't known, if it isn't.
    unsure: []const u8 = "",

    /// Problems in it and in what it uses.
    problems: []const Problem = &.{},

    /// The main file's tweaks, if they're valid.
    defined: Definition = .{ .entries = &.{}, .parts = &.{}, .mistakes = &.{} },

    /// The paths of files left out.
    left_out: []const []const u8 = &.{},

    /// The checked unit, valid as long as that is.
    pub const Seen = struct { unit: *const lang.Unit, variant: usize, checked: *const Checked };

    fn create(s: *Sources, whole: ?*Sources.File, hash: u64) error{OutOfMemory}!*Checked {
        const c = try gpa.create(Checked);
        s.ref();
        c.* = .{ .arena = .init(gpa), .sources = s, .hash = hash };
        errdefer c.unref();
        const was_broken = if (whole) |w| w.is_broken else false;
        defer if (whole) |w| {
            w.is_broken = was_broken;
        };
        try c.check(whole);
        if (c.unit) |*u| try c.place(u, whole);
        return c;
    }

    pub fn ref(c: *const Checked) void {
        _ = @constCast(c).refs.fetchAdd(1, .monotonic);
    }

    pub fn unref(shared: *const Checked) void {
        const c = @constCast(shared);
        if (c.refs.fetchSub(1, .acq_rel) != 1) return;
        if (c.unit) |*u| c.sources.bridges.forget(u);
        c.sources.unref();
        c.arena.deinit();
        gpa.destroy(c);
    }

    /// For code to run with it. Null if it can't, as `why` says.
    pub fn seen(c: *const Checked) ?Seen {
        if (c.unsure.len > 0) return null;
        return .{ .unit = if (c.unit) |*u| u else return null, .variant = c.variant orelse return null, .checked = c };
    }

    /// Why there's no `seen`, in `a`.
    pub fn why(c: *const Checked, a: Allocator) error{OutOfMemory}![]const u8 {
        if (c.unsure.len > 0) return a.dupe(u8, c.unsure);
        if (c.problems.len == 0) return "nothing in it supports this platform";
        const p = c.problems[0];
        return if (p.file.len > 0) std.fmt.allocPrint(a, "{s}:{d}:{d}: {s}", .{ p.file, p.line, p.column, p.message }) else a.dupe(u8, p.message);
    }

    /// Whether `p` is in the main file, or in none and stops it.
    pub fn isAbout(c: *const Checked, p: Problem) bool {
        return (p.file.len == 0 and c.unit == null) or (if (c.file()) |f| std.mem.eql(u8, p.file, c.inputs[f].path) else false);
    }

    /// The main file's index in the unit.
    pub fn file(c: *const Checked) ?u32 {
        if (c.inputs.len == 0 or c.inputs[c.inputs.len - 1].outside) return null;
        return @intCast(c.inputs.len - 1);
    }

    /// Its files and the `.skb` of each library they're checked with, in `a`, for running its code.
    pub fn list(c: *const Checked, a: Allocator) error{OutOfMemory}!struct { []const rt.api.SkryRt.Source, []const rt.api.SkryRt.Library } {
        const files = try a.alloc(rt.api.SkryRt.Source, c.inputs.len);
        for (files, c.inputs) |*to, in| to.* = .{ .path = .from(try a.dupe(u8, in.path)), .text = .from(try a.dupe(u8, in.source)), .is_private = in.private, .is_outside = in.outside };
        var libraries: std.ArrayList(rt.api.SkryRt.Library) = .empty;
        for (c.sources.libraries) |l| if (l.skb.len > 0 and !c.sources.leavesOut(l)) try libraries.append(a, .{ .name = .from(try a.dupe(u8, l.name)), .skb = .from(try a.dupe(u8, l.skb)) });
        return .{ files, libraries.items };
    }

    fn check(c: *Checked, whole: ?*Sources.File) error{OutOfMemory}!void {
        const a = c.arena.allocator();
        const s = c.sources;
        var problems: std.ArrayList(Problem) = .empty;
        var left_out: std.ArrayList([]const u8) = .empty;
        defer {
            c.problems = problems.items;
            c.left_out = left_out.items;
        }
        if (try s.usedLibraries(a)) |libraries| try c.checkWith(a, whole, libraries, &problems, &left_out);
        // Its own come first, for `why`
        for (s.problems) |p| try add(a, &problems, p);
    }

    fn checkWith(c: *Checked, a: Allocator, whole: ?*Sources.File, libraries: []const lang.CheckLibrary, problems: *std.ArrayList(Problem), left_out: *std.ArrayList([]const u8)) error{OutOfMemory}!void {
        const s = c.sources;
        while (true) {
            c.inputs = try s.inputs(a, whole);
            var diagnostics: std.ArrayList(lang.CheckDiagnostic) = .empty;
            c.unit = lang.check(a, c.inputs, .{ .libraries = libraries }, &diagnostics) catch |err| {
                if (err == error.OutOfMemory) return error.OutOfMemory;
                const before = left_out.items.len;
                for (diagnostics.items) |d| {
                    if (d.file >= c.inputs.len) {
                        try add(a, problems, .{ .message = d.message });
                        continue;
                    }
                    const in = c.inputs[d.file];
                    const at = lang.location(in.source, d.at);
                    try add(a, problems, .{ .file = in.path, .line = @intCast(at.line), .column = @intCast(at.column), .message = d.message });
                    const f = s.named(in.path).?;
                    if (f == whole or f.is_broken) continue;
                    s.leaveOut(f.path);
                    try left_out.append(a, f.path);
                }
                if (left_out.items.len > before) continue;
                return;
            };
            return;
        }
    }

    /// Skips duplicates, as it can be found again after another is left out
    fn add(a: Allocator, all: *std.ArrayList(Problem), p: Problem) error{OutOfMemory}!void {
        for (all.items) |x| if (x.line == p.line and x.column == p.column and std.mem.eql(u8, x.file, p.file) and std.mem.eql(u8, x.message, p.message)) return;
        try all.append(a, p);
    }

    /// Which game it's for, and what `whole` has for that.
    fn place(c: *Checked, unit: *const lang.Unit, whole: ?*const Sources.File) error{OutOfMemory}!void {
        const a = c.arena.allocator();
        if (c.sources.of.targets) |t| switch (try t.variantOf(unit)) {
            .of => |v| c.variant = v,
            .unknown => |set| {
                c.unsure = try std.fmt.allocPrint(a, "can't tell which of {s}'s games this is. Pick it in the workbench's title bar", .{set});
                for (unit.variants, 0..) |v, i| if (v.platform == dyn.platform.?) {
                    c.variant = i;
                    break;
                };
            },
        } else c.variant = unit.variant(dyn.platform.?, &.{});

        const f = whole orelse return;
        const key = try (ScriptFile.Place{ .plugin = c.sources.of.id, .path = f.path }).keyIn(a);
        c.defined = try .read(a, unit, c.variant orelse return, c.file().?, key, f.source);
        if (c.defined.mistakes.len == 0) return;
        const problems = try a.alloc(Problem, c.problems.len + c.defined.mistakes.len);
        for (problems[0..c.defined.mistakes.len], c.defined.mistakes) |*to, m| {
            const at = lang.location(f.source, m.at);
            to.* = .{ .file = f.path, .line = @intCast(at.line), .column = @intCast(at.column), .message = m.message };
        }
        @memcpy(problems[c.defined.mistakes.len..], c.problems);
        c.problems = problems;
    }
};
