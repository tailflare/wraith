//! A plugin's Skry files with the libraries they use. Public code is checked once and shared. A file with errors is hidden from the others.

const std = @import("std");
const os = @import("lib_os");
const lang = @import("skry_lang");
const dyn = @import("skry_dyn");
const usage = @import("lib_usage");
const Api = @import("shared_api");
const plugins = @import("shared_plugins");
const rt = @import("skry_rt_zig");
const Definition = @import("tweaks/Definition.zig");
const Project = @import("player/Project.zig");
const ScriptFile = @import("ScriptFile.zig");
const Targets = @import("player/Targets.zig");
const Allocator = std.mem.Allocator;
const Problem = ScriptFile.Problem;

const PluginSkry = @This();

const gpa = usage.heap.named("scripts");

pub const Error = lang.library.Error;

/// The plugin's.
id: []const u8,

/// The game's families. Null in tests.
targets: ?*Targets,
lock: os.sync.Mutex = .{},

/// The result for each file, by path, and for all public declarations under an empty one.
known: std.hash_map.String(*Checked) = .empty,

/// A plugin it sees, a library. What isn't a plugin has no path.
pub const Folder = struct {
    id: []const u8,
    path: []const u8,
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
    x.* = .{ .of = s, .arena = .init(gpa), .sees_all = project != null };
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
    arena: std.heap.ArenaAllocator,

    /// It doesn't depend on the ones it sees, so broken ones are skipped.
    sees_all: bool,

    /// Its own library's.
    name: []const u8 = "",
    loaded: lang.library.Loaded = undefined,
    files: []File = &.{},

    /// The skipped ones, by library.
    broken: []bool = &.{},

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
                for (item.attributes) |x| for ([_][]const u8{ "Tweak", "Group", "Action" }) |name| {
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
        s.arena.deinit();
        gpa.destroy(s);
    }

    fn fill(s: *Sources, io: std.Io, folders: []const Folder, project: ?*Project, problem: *[]const u8) Error!void {
        const a = s.arena.allocator();
        const loaded = load(a, io, folders, problem) catch |err| switch (err) {
            error.OutOfMemory => return error.OutOfMemory,
            else => if (s.sees_all) try loadSome(a, io, folders) else return err,
        };
        var files: std.ArrayList(File) = .empty;
        if (project) |p| {
            for (try p.list(a, "", "")) |path| {
                if (!plugins.isSkry(path)) continue;
                const source = p.read(a, path) catch |err| if (err == error.OutOfMemory) return error.OutOfMemory else continue;
                try files.append(a, .{ .path = path, .source = source, .is_private = plugins.isPrivate(path) });
            }
            s.loaded = loaded;
            s.name = try a.dupe(u8, s.of.id);
        } else {
            var theirs: std.ArrayList(lang.CheckInput) = .empty;
            const root = if (folders.len > 0 and folders[0].path.len > 0) try std.fs.path.resolve(a, &.{folders[0].path}) else "";
            for (loaded.inputs) |in| {
                if (in.library != null) try theirs.append(a, in) else try files.append(a, .{ .path = try relative(a, root, in.path), .source = in.source, .is_private = false });
            }
            s.loaded = .{ .inputs = theirs.items, .libraries = loaded.libraries, .folders = loaded.folders, .manifests = loaded.manifests };
            if (root.len > 0) {
                s.name = (try lang.library.manifest(a, io, std.Io.Dir.cwd(), root, problem)).name;
                try addPrivate(a, io, root, &files);
            }
        }
        s.files = files.items;
        s.broken = try a.alloc(bool, loaded.libraries.len);
        @memset(s.broken, false);
    }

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

    /// A library several of them name is read once.
    fn load(a: Allocator, io: std.Io, folders: []const Folder, problem: *[]const u8) Error!lang.library.Loaded {
        const cwd = std.Io.Dir.cwd();
        var given: std.ArrayList(lang.library.Given) = .empty;
        try given.appendSlice(a, &Api.libraries);
        var first: ?[]const u8 = null;
        for (folders, 0..) |f, i| {
            if (f.path.len == 0) continue;
            const dir = try std.fs.path.resolve(a, &.{f.path});
            if (i == 0) {
                first = dir;
                continue;
            }
            for (given.items[Api.libraries.len..]) |g| {
                if (std.ascii.eqlIgnoreCase(g.dir, dir)) break;
            } else if (first == null or !std.ascii.eqlIgnoreCase(first.?, dir)) try given.append(a, .{ .name = (try lang.library.manifest(a, io, cwd, dir, problem)).name, .dir = dir });
        }
        return lang.library.loadAll(a, io, cwd, first, given.items, problem);
    }

    /// The ones in `folders` that can be read.
    fn loadSome(a: Allocator, io: std.Io, folders: []const Folder) Error!lang.library.Loaded {
        var some: std.ArrayList(Folder) = .empty;
        var why: []const u8 = "";
        var loaded = try load(a, io, &.{}, &why);
        for (folders) |f| {
            try some.append(a, f);
            loaded = load(a, io, some.items, &why) catch |err| {
                if (err == error.OutOfMemory) return error.OutOfMemory;
                _ = some.pop();
                continue;
            };
        }
        return loaded;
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
        for (s.loaded.inputs) |in| if (!isApis(s.loaded.libraries[in.library.?]) and !isManifest(in.path)) return true;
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
        for (Api.libraries) |l| if (std.mem.eql(u8, l.name, library)) return true;
        return false;
    }

    /// What `whole` and its files can see, or for null, what they all can.
    fn inputs(s: *const Sources, a: Allocator, whole: ?*const File) error{OutOfMemory}![]const lang.CheckInput {
        var out: std.ArrayList(lang.CheckInput) = .empty;
        for (s.loaded.inputs) |in| if (!s.broken[in.library.?]) try out.append(a, in);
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

    const LeftOut = union(enum) {
        /// By path.
        file: []const u8,

        /// By name.
        library: []const u8,
    };

    fn leaveOut(s: *Sources, x: LeftOut) void {
        switch (x) {
            .file => |path| if (s.named(path)) |f| {
                f.is_broken = true;
            },
            .library => |name| for (s.loaded.libraries, s.broken) |l, *b| if (std.mem.eql(u8, l, name)) {
                b.* = true;
            },
        }
    }
};

/// The checked files and the results. Never changes, and is freed by its last holder.
pub const Checked = struct {
    refs: os.atomic.Value(u32) = .init(1),
    arena: std.heap.ArenaAllocator,
    sources: *Sources,

    /// Of all that it was checked with.
    hash: u64,

    /// Libraries first, the main file last.
    inputs: []const lang.CheckInput = &.{},

    /// Null if it's wrong itself.
    unit: ?lang.Unit = null,

    /// This game's, or any on this platform if `unsure`, which is enough for viewing. Null if there isn't one.
    variant: ?usize = null,

    /// Why which game this is isn't known, if it isn't.
    unsure: []const u8 = "",

    /// Problems in it and in what it uses.
    problems: []const Problem = &.{},

    /// The main file's tweaks, if they're valid.
    defined: Definition = .{ .entries = &.{}, .parts = &.{}, .mistakes = &.{} },
    left_out: []const Sources.LeftOut = &.{},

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

    /// Whether `p` is in the main file or in no file.
    pub fn isAbout(c: *const Checked, p: Problem) bool {
        return p.file.len == 0 or (if (c.file()) |f| std.mem.eql(u8, p.file, c.inputs[f].path) else false);
    }

    /// The main file's index in the unit.
    pub fn file(c: *const Checked) ?u32 {
        if (c.inputs.len == 0 or c.inputs[c.inputs.len - 1].outside or c.inputs[c.inputs.len - 1].library != null) return null;
        return @intCast(c.inputs.len - 1);
    }

    /// All that it was checked with, in `a`, for what runs its code.
    pub fn list(c: *const Checked, a: Allocator) error{OutOfMemory}![]const rt.api.SkryRt.Source {
        const out = try a.alloc(rt.api.SkryRt.Source, c.inputs.len);
        for (out, c.inputs) |*to, in| to.* = .{ .path = .from(in.path), .text = .from(in.source), .library = .from(if (in.library) |l| c.sources.loaded.libraries[l] else null), .is_private = in.private, .is_outside = in.outside };
        return out;
    }

    fn check(c: *Checked, whole: ?*Sources.File) error{OutOfMemory}!void {
        const a = c.arena.allocator();
        const s = c.sources;
        var problems: std.ArrayList(Problem) = .empty;
        var left_out: std.ArrayList(Sources.LeftOut) = .empty;
        defer {
            c.problems = problems.items;
            c.left_out = left_out.items;
        }
        while (true) {
            c.inputs = try s.inputs(a, whole);
            var diagnostics: std.ArrayList(lang.CheckDiagnostic) = .empty;
            c.unit = lang.check(a, c.inputs, .{ .libraries = s.loaded.libraries }, &diagnostics) catch |err| {
                if (err == error.OutOfMemory) return error.OutOfMemory;
                const before = left_out.items.len;
                for (diagnostics.items) |d| {
                    if (d.file == lang.no_file) {
                        try add(a, &problems, .{ .message = d.message });
                        continue;
                    }
                    const in = c.inputs[d.file];
                    const at = lang.location(in.source, d.at);
                    try add(a, &problems, .{ .file = in.path, .line = @intCast(at.line), .column = @intCast(at.column), .message = d.message });
                    const x: Sources.LeftOut = if (in.library) |l| blk: {
                        if (!s.sees_all or s.broken[l] or Sources.isApis(s.loaded.libraries[l])) continue;
                        break :blk .{ .library = s.loaded.libraries[l] };
                    } else blk: {
                        const f = s.named(in.path).?;
                        if (f == whole or f.is_broken) continue;
                        break :blk .{ .file = f.path };
                    };
                    s.leaveOut(x);
                    try left_out.append(a, x);
                }
                // Two of them can be wrong only together
                if (left_out.items.len == before and s.sees_all and !hasOwnProblem(problems.items, whole)) for (s.loaded.libraries, s.broken) |l, b| if (!b and !Sources.isApis(l)) {
                    const x: Sources.LeftOut = .{ .library = l };
                    s.leaveOut(x);
                    try left_out.append(a, x);
                };
                if (left_out.items.len > before) continue;
                return;
            };
            return;
        }
    }

    fn hasOwnProblem(problems: []const Problem, whole: ?*const Sources.File) bool {
        const w = whole orelse return false;
        for (problems) |p| if (std.mem.eql(u8, p.file, w.path)) return true;
        return false;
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
