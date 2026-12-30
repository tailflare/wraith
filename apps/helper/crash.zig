//! Handles a crash: reads the game's memory, writes a text and JSON report and a minidump, then asks the player what to do.

const std = @import("std");
const builtin = @import("builtin");
const os = @import("lib_os");
const usage = @import("lib_usage");
const shared = @import("shared_crash");
const Dialog = @import("Dialog.zig");
const Report = @import("Report.zig");

const sys = os.sys;
const F = sys.Win32.Foundation;
const Debug = sys.Win32.System.Diagnostics.Debug;
const Threading = sys.Win32.System.Threading;
const Memory = sys.Win32.System.Memory;
const L = @import("shared_link").Link;
const W = @import("wraith").Wraith;

const stack_words = 4096;
const dump_ms = 30_000;

/// How many crashes a game's folder has.
const most_crashes = 5;

/// `arena` is never freed, as a thread stuck in the display's driver may still use it.
pub fn run(a: std.mem.Allocator, arena: std.mem.Allocator, io: std.Io, at: L.Crash) L.AfterCrash {
    const report = arena.create(Report) catch return .handBack;
    report.* = write(arena, io, at) catch return .handBack;
    return Dialog.ask(a, arena, io, report);
}

fn write(a: std.mem.Allocator, io: std.Io, at: L.Crash) !Report {
    const process = sys.opt(Threading.OpenProcess(.{ .PROCESS_QUERY_INFORMATION = true, .PROCESS_VM_READ = true }, sys.of(false), at.pid)) orelse return error.CantOpenProcess;
    var game: Game = .{ .process = process, .modules = modulesOf(a, process, at.pid), .symbols = .open(a, process) };
    const pointers_at: usize = @intCast(at.pointers);
    const pointers = try game.read(Debug.EXCEPTION_POINTERS, pointers_at);
    const record = try game.read(Debug.EXCEPTION_RECORD, @intFromPtr(pointers.ExceptionRecord));
    const context = try game.read(Debug.CONTEXT, @intFromPtr(pointers.ContextRecord));

    const x86 = builtin.cpu.arch == .x86;
    const ip: usize = if (x86) context.Eip else context.Rip;
    const details = game.read(shared.Details, @intCast(at.details)) catch shared.Details{};
    var r: Report = .{
        .version = @import("build_info").version,
        .exe = if (os.process.imagePathAlloc(a, at.pid)) |p| std.fs.path.basename(p) else |_| "?",
        .pid = at.pid,
        .thread = at.thread,
        .panic = panicOf(a, &game, &record),
        .what = .of(&record),
        .ip = .{ .address = ip, .where = game.describe(a, ip) },
        .registers = registersOf(a, &context),
        .stack = game.stack(a, if (x86) context.Esp else context.Rsp),
        .log = logOf(a, &game, @intCast(at.recent)),
        .up_ms = if (details.started == 0) 0 else (usage.timing.now() -| details.started) / std.time.ns_per_ms,
        .plugins = pluginsOf(a, &game, details.plugins),
        .environment = factsOf(a, &game, details.facts),
        .memory = memoryOf(process),
        .heaps = heapsOf(a, &game, details.heaps),
        .modules = loadedOf(a, game.modules),
        .theme = std.enums.tagName(W.Theme, at.theme) orelse "",
        .files = .{
            .report = try std.mem.concat(a, u8, &.{ at.path.slice(), shared.report_ext }),
            .json = try std.mem.concat(a, u8, &.{ at.path.slice(), shared.json_ext }),
            .dump = try std.mem.concat(a, u8, &.{ at.path.slice(), shared.dump_ext }),
        },
    };
    if (game.symbols) |*s| s.close();

    const dir = std.fs.path.dirname(at.path.slice()) orelse ".";
    const cwd = std.Io.Dir.cwd();
    cwd.createDirPath(io, dir) catch {};
    // First, as it's quick and the dump may not be
    var text: std.Io.Writer.Allocating = .init(a);
    r.writeText(&text.writer) catch {};
    append(io, r.files.report, text.written()) catch {};
    if (!dump(a, process, at.pid, r.files.dump.?, .{ .thread = at.thread, .pointers = pointers_at })) r.files.dump = null;
    var json: std.Io.Writer.Allocating = .init(a);
    r.writeJson(a, &json.writer) catch {};
    cwd.writeFile(io, .{ .sub_path = r.files.json, .data = json.written() }) catch {};
    prune(a, io, dir, most_crashes) catch {};
    return r;
}

/// Appends, as a game can crash again after the first one was handled.
fn append(io: std.Io, path: []const u8, text: []const u8) !void {
    const file = try std.Io.Dir.cwd().createFile(io, path, .{ .truncate = false, .read = true });
    defer file.close(io);
    const at = try file.length(io);
    const gap = if (at > 0) "\r\n" else "";
    try file.writePositionalAll(io, gap, at);
    try file.writePositionalAll(io, text, at + gap.len);
}

/// The game, read from outside.
const Game = struct {
    process: F.HANDLE,
    modules: []const Module,
    symbols: ?os.symbols.Remote,

    fn read(g: *const Game, comptime V: type, at: usize) error{Unreadable}!V {
        var value: V = undefined;
        return if (g.readInto(at, std.mem.asBytes(&value))) value else error.Unreadable;
    }

    fn readInto(g: *const Game, at: usize, out: []u8) bool {
        if (at == 0) return false;
        var n: usize = 0;
        return sys.ok(Debug.ReadProcessMemory(g.process, @ptrFromInt(at), out.ptr, out.len, &n)) and n == out.len;
    }

    /// All of a list, or none of it.
    fn listAt(g: *const Game, a: std.mem.Allocator, from: anytype) []const @TypeOf(from).Item {
        const out = a.alloc(@TypeOf(from).Item, from.len) catch return &.{};
        return if (from.len == 0 or g.readInto(from.at, std.mem.sliceAsBytes(out))) out else &.{};
    }

    fn textAt(g: *const Game, a: std.mem.Allocator, from: shared.Text) []const u8 {
        const out = a.alloc(u8, from.len) catch return "?";
        return if (from.len == 0 or g.readInto(from.at, out)) out else "?";
    }

    fn moduleAt(g: *const Game, at: usize) ?*const Module {
        return for (g.modules) |*m| {
            if (at >= m.in.base and at - m.in.base < m.in.size) break m;
        } else null;
    }

    fn describe(g: *Game, a: std.mem.Allocator, at: usize) []const u8 {
        const m = g.moduleAt(at) orelse return std.fmt.allocPrint(a, "0x{x}", .{at}) catch "?";
        if (g.symbols) |*s| if (s.describe(a, at, m.in) catch null) |text| return text;
        return std.fmt.allocPrint(a, "{s}+0x{x}", .{ m.in.name, at - m.in.base }) catch "?";
    }

    /// Words on the stack that point into code: a guess, but it needs no unwinding.
    fn stack(g: *Game, a: std.mem.Allocator, sp: usize) []const Report.Frame {
        var out: std.ArrayList(Report.Frame) = .empty;
        for (0..stack_words) |i| {
            const word = g.read(usize, sp + i * @sizeOf(usize)) catch break;
            const m = g.moduleAt(word) orelse continue;
            if (!m.hasCode(word)) continue;
            out.append(a, .{ .address = word, .where = g.describe(a, word) }) catch break;
        }
        return out.items;
    }
};

const Module = struct {
    in: os.symbols.Remote.Module,

    /// Its executable sections.
    code: []const Range,

    const Range = struct { start: usize, len: usize };

    fn hasCode(m: *const Module, at: usize) bool {
        for (m.code) |r| if (at >= r.start and at - r.start < r.len) return true;
        return false;
    }
};

fn modulesOf(a: std.mem.Allocator, process: F.HANDLE, pid: u32) []const Module {
    var out: std.ArrayList(Module) = .empty;
    var it = os.process.Modules.init(pid) catch return &.{};
    defer it.deinit();
    while (it.next()) |name| {
        const base = @intFromPtr(it.entry.modBaseAddr);
        var headers: [4096]u8 = undefined;
        var n: usize = 0;
        if (!sys.ok(Debug.ReadProcessMemory(process, @ptrFromInt(base), &headers, headers.len, &n))) n = 0;
        const path = std.mem.sliceTo(&it.entry.szExePath, 0);
        out.append(a, .{
            .in = .{ .base = base, .size = it.entry.modBaseSize, .name = a.dupe(u8, name) catch break, .path = std.unicode.wtf16LeToWtf8Alloc(a, path) catch break },
            .code = codeOf(a, headers[0..n], base) catch &.{},
        }) catch break;
    }
    return out.items;
}

/// The executable sections in a PE's headers, loaded at `base`.
fn codeOf(a: std.mem.Allocator, headers: []const u8, base: usize) ![]const Module.Range {
    var r: std.Io.Reader = .fixed(headers);
    if (!std.mem.eql(u8, try r.take(2), "MZ")) return error.NotPe;
    r.seek = 0x3c;
    const nt = try r.takeInt(u32, .little);
    if (nt > headers.len) return error.NotPe;
    r.seek = nt;
    if (!std.mem.eql(u8, try r.take(4), "PE\x00\x00")) return error.NotPe;
    const file = try r.takeStruct(std.coff.Header, .little);
    try r.discardAll(file.size_of_optional_header);
    var out: std.ArrayList(Module.Range) = .empty;
    for (0..file.number_of_sections) |_| {
        const s = r.takeStruct(std.coff.SectionHeader, .little) catch break;
        if (s.flags.MEM_EXECUTE) try out.append(a, .{ .start = base + s.virtual_address, .len = s.virtual_size });
    }
    return out.items;
}

const register_names = if (builtin.cpu.arch == .x86)
    [_][]const u8{ "Eax", "Ebx", "Ecx", "Edx", "Esi", "Edi", "Ebp", "Esp", "Eip", "EFlags" }
else
    [_][]const u8{ "Rax", "Rbx", "Rcx", "Rdx", "Rsi", "Rdi", "Rbp", "Rsp", "R8", "R9", "R10", "R11", "R12", "R13", "R14", "R15", "Rip", "EFlags" };

fn registersOf(a: std.mem.Allocator, context: *const Debug.CONTEXT) []const Report.Register {
    const out = a.alloc(Report.Register, register_names.len) catch return &.{};
    inline for (register_names, out) |name, *r| r.* = .{ .name = std.ascii.allocLowerString(a, name) catch name, .value = @field(context, name) };
    return out;
}

/// The panic message, if it's one of ours.
fn panicOf(a: std.mem.Allocator, game: *const Game, record: *const Debug.EXCEPTION_RECORD) ?[]const u8 {
    if (@as(u32, @bitCast(@backingInt(record.ExceptionCode))) != shared.panic_code or record.NumberParameters < 2) return null;
    const text = a.alloc(u8, record.ExceptionInformation[1]) catch return "?";
    return if (game.readInto(record.ExceptionInformation[0], text)) text else "?";
}

fn logOf(a: std.mem.Allocator, game: *const Game, at: usize) []const Report.Line {
    const recent = a.create(shared.Recent) catch return &.{};
    if (!game.readInto(at, std.mem.asBytes(recent))) return &.{};
    var out: std.ArrayList(Report.Line) = .empty;
    var i: usize = 0;
    while (recent.at(i)) |l| : (i += 1) out.append(a, .{ .level = game.textAt(a, l.level), .scope = game.textAt(a, l.scope), .message = game.textAt(a, l.message) }) catch break;
    return out.items;
}

fn factsOf(a: std.mem.Allocator, game: *const Game, from: shared.List(shared.Fact)) []const Report.Fact {
    const found = game.listAt(a, from);
    const out = a.alloc(Report.Fact, found.len) catch return &.{};
    for (found, out) |f, *to| to.* = .{ .group = game.textAt(a, f.group), .name = game.textAt(a, f.name), .value = game.textAt(a, f.value) };
    return out;
}

fn pluginsOf(a: std.mem.Allocator, game: *const Game, from: shared.List(shared.Plugin)) []const Report.Plugin {
    const found = game.listAt(a, from);
    const out = a.alloc(Report.Plugin, found.len) catch return &.{};
    for (found, out) |f, *to| to.* = .{
        .id = game.textAt(a, f.id),
        .version = game.textAt(a, f.version),
        .state = if (game.read(W.PluginState, f.state)) |s| std.enums.tagName(W.PluginState, s) orelse "?" else |_| "?",
        .source = game.textAt(a, f.source),
        .folder = game.textAt(a, f.folder),
        .problem = if (f.problem.len == 0) null else game.textAt(a, f.problem),
    };
    return out;
}

/// Its addresses by what has them, as Windows says.
fn memoryOf(process: F.HANDLE) Report.Memory {
    var m: Report.Memory = .{};
    const Status = sys.Win32.System.ProcessStatus;
    var c: Status.PROCESS_MEMORY_COUNTERS_EX = .{ .cb = @sizeOf(Status.PROCESS_MEMORY_COUNTERS_EX) };
    if (sys.ok(Status.K32GetProcessMemoryInfo(process, @ptrCast(&c), c.cb))) {
        m.working_set = c.WorkingSetSize;
        m.committed = c.PrivateUsage;
    }
    var at: usize = 0;
    var info: Memory.MEMORY_BASIC_INFORMATION = .{};
    while (Memory.VirtualQueryEx(process, @ptrFromInt(at), &info, @sizeOf(Memory.MEMORY_BASIC_INFORMATION)) != 0) {
        const size: usize = info.RegionSize;
        if (info.State.MEM_FREE) {
            m.free += size;
            m.largest_free = @max(m.largest_free, size);
        } else if (info.State.MEM_RESERVE) m.reserved += size else if (info.Type.MEM_IMAGE) m.images += size else if (info.Type.MEM_MAPPED) m.mapped += size else m.private += size;
        at = std.math.add(usize, @intFromPtr(info.BaseAddress), size) catch break;
    }
    return m;
}

/// Wraith's and its plugins' that were ever used, the biggest first.
fn heapsOf(a: std.mem.Allocator, game: *const Game, in: shared.Heaps) []const Report.Heap {
    var out: std.ArrayList(Report.Heap) = .empty;
    var at = game.read(usize, in.first) catch return &.{};
    while (at != 0) : (at = game.read(usize, at + in.next) catch break) {
        const owner = game.read([]const u8, at + in.owner) catch break;
        const name = game.read([]const u8, at + in.name) catch break;
        const peak = game.read(usize, at + in.peak) catch break;
        if (peak == 0) continue;
        out.append(a, .{
            .owner = game.textAt(a, .of(owner)),
            .name = game.textAt(a, .of(name)),
            .live = game.read(usize, at + in.live) catch break,
            .peak = peak,
            .count = game.read(usize, at + in.count) catch break,
        }) catch break;
    }
    std.mem.sort(Report.Heap, out.items, {}, struct {
        fn before(_: void, x: Report.Heap, y: Report.Heap) bool {
            return x.live > y.live;
        }
    }.before);
    return out.items;
}

/// In the order of their addresses.
fn loadedOf(a: std.mem.Allocator, modules: []const Module) []const Report.Module {
    const out = a.alloc(Report.Module, modules.len) catch return &.{};
    for (modules, out) |*m, *to| to.* = .{
        .name = m.in.name,
        .address = m.in.base,
        .size = m.in.size,
        .version = if (os.version.ofFile(a, m.in.path) catch null) |v| std.fmt.allocPrint(a, "{f}", .{v.file}) catch null else null,
        .path = m.in.path,
    };
    std.mem.sort(Report.Module, out, {}, struct {
        fn before(_: void, x: Report.Module, y: Report.Module) bool {
            return x.address < y.address;
        }
    }.before);
    return out;
}

/// Writes the dump on its own thread, in case it hangs. False if it failed.
fn dump(a: std.mem.Allocator, process: F.HANDLE, pid: u32, path: []const u8, at: os.dump.At) bool {
    const Dumping = struct {
        a: std.mem.Allocator,
        process: F.HANDLE,
        pid: u32,
        path: []const u8,
        at: os.dump.At,
        ok: bool = false,
        done: os.sync.Signal = .{},

        fn run(d: *@This()) void {
            d.ok = if (os.dump.write(d.a, d.process, d.pid, d.path, d.at)) true else |_| false;
            d.done.set();
        }
    };
    // Outlives this if it's late
    const d = a.create(Dumping) catch return false;
    d.* = .{ .a = a, .process = process, .pid = pid, .path = path, .at = at };
    const thread = os.thread.spawn("Wraith crash dump", d, Dumping.run) catch return false;
    thread.detach();
    return d.done.wait(dump_ms) and d.ok;
}

/// Deletes all but the newest `count` crashes in `path`, each a base and the files beside it.
fn prune(a: std.mem.Allocator, io: std.Io, path: []const u8, count: usize) !void {
    var dir = try std.Io.Dir.cwd().openDir(io, path, .{ .iterate = true });
    defer dir.close(io);
    const Crash = struct { newest: i96, files: std.ArrayList([]const u8) = .empty };
    var found: std.array_hash_map.String(Crash) = .empty;
    var it = dir.iterate();
    while (try it.next(io)) |entry| {
        const end = std.mem.find(u8, entry.name, "-crash.") orelse continue;
        const name = try a.dupe(u8, entry.name);
        const when = (dir.statFile(io, name, .{}) catch continue).mtime.nanoseconds;
        const crash = try found.getOrPut(a, name[0..end]);
        if (!crash.found_existing) crash.value_ptr.* = .{ .newest = when };
        crash.value_ptr.newest = @max(crash.value_ptr.newest, when);
        try crash.value_ptr.files.append(a, name);
    }
    if (found.count() <= count) return;
    const times = try a.alloc(i96, found.count());
    for (found.values(), times) |*x, *t| t.* = x.newest;
    std.mem.sort(i96, times, {}, std.sort.desc(i96));
    for (found.values()) |*x| if (x.newest < times[count - 1]) for (x.files.items) |name| dir.deleteFile(io, name) catch {};
}

const tests = struct {
    const testing = std.testing;

    noinline fn here() usize {
        return @returnAddress();
    }

    test "a crash in a process, here this one, written from its facts" {
        var arena: std.heap.ArenaAllocator = .init(testing.allocator);
        defer arena.deinit();
        const a = arena.allocator();
        var tmp = testing.tmpDir(.{});
        defer tmp.cleanup();
        const dir = try tmp.dir.realPathFileAlloc(testing.io, ".", a);

        // What the runtime leaves
        var stack: [8]usize = .{ 0, 0x10, here(), 0, 0, 0, 0, 0 };
        var record: Debug.EXCEPTION_RECORD = .{ .ExceptionCode = @fromBackingInt(@bitCast(@as(u32, 0xC0000005))), .NumberParameters = 2 };
        record.ExceptionInformation[0..2].* = .{ 1, 0x10 };
        var context: Debug.CONTEXT = .{};
        if (builtin.cpu.arch == .x86) {
            context.Eip = here();
            context.Esp = @intFromPtr(&stack);
        } else {
            context.Rip = here();
            context.Rsp = @intFromPtr(&stack);
        }
        const pointers: Debug.EXCEPTION_POINTERS = .{ .ExceptionRecord = &record, .ContextRecord = &context };
        var recent: shared.Recent = .{};
        recent.add("info", "wraith.runtime", "before the crash");
        const state: W.PluginState = .starting;
        const plugins = [_]shared.Plugin{.{ .id = .of("example.one"), .version = .of("1.2.0"), .source = .of("from a file"), .folder = .of("C:\\example\\one"), .problem = .{}, .state = @intFromPtr(&state) }};
        const facts = [_]shared.Fact{.{ .group = .of("Renderer"), .name = .of("GPU"), .value = .of("Example 1") }};
        const Record = usage.heap.Record;
        const heap = try usage.heap.find("example.one", "models");
        const bytes = try heap.allocator().alloc(u8, 5 << 20);
        defer heap.allocator().free(bytes);
        const details: shared.Details = .{ .started = usage.timing.now(), .facts = .of(&facts), .plugins = .of(&plugins), .heaps = .{ .first = @intFromPtr(&usage.heap.records.first_), .next = @offsetOf(Record, "next"), .owner = @offsetOf(Record, "owner"), .name = @offsetOf(Record, "name"), .live = @offsetOf(Record, "live_bytes"), .peak = @offsetOf(Record, "peak_bytes"), .count = @offsetOf(Record, "live_allocs") } };

        const base = try std.fs.path.join(a, &.{ dir, "new", "kai-42-crash" });
        const at: L.Crash = .{ .pid = std.os.windows.GetCurrentProcessId(), .thread = os.thread.currentId(), .pointers = @intFromPtr(&pointers), .recent = @intFromPtr(&recent), .details = @intFromPtr(&details), .path = .from(base), .theme = .ember };
        const r = try write(a, testing.io, at);
        try testing.expectEqualStrings("access violation", r.what.name);
        try testing.expect(r.stack.len > 0 and std.mem.find(u8, r.ip.where, "crash.zig:") != null);
        try testing.expectEqual(null, r.panic);
        try testing.expectEqualStrings("ember", r.theme);
        try testing.expectEqualStrings("starting", r.plugins[0].state);
        try testing.expectEqual(null, r.plugins[0].problem);
        try testing.expectEqualStrings("Example 1", r.environment[0].value);
        try testing.expectEqualStrings("models", r.heaps[0].name);
        try testing.expectEqual(5 << 20, r.heaps[0].live);
        try testing.expect(r.memory.images > 0 and r.memory.private > 5 << 20 and r.memory.largest_free > 0 and r.memory.largest_free <= r.memory.free);
        for (r.modules) |*m| {
            if (!std.ascii.eqlIgnoreCase(m.name, "kernel32.dll")) continue;
            try testing.expect(m.version != null and m.size > 0 and std.fs.path.isAbsolute(m.path));
            break;
        } else return error.TestUnexpectedResult;
        const dumped = try tmp.dir.readFileAlloc(testing.io, "new/kai-42-crash.dmp", a, .unlimited);
        try testing.expectEqualStrings("MDMP", dumped[0..4]);
        try testing.expect((try tmp.dir.readFileAlloc(testing.io, "new/kai-42-crash.json", a, .unlimited)).len > 0);

        // A panic after it, in the same report
        const message = "index out of bounds";
        record.ExceptionCode = @fromBackingInt(@bitCast(shared.panic_code));
        record.ExceptionInformation[0..2].* = .{ @intFromPtr(message.ptr), message.len };
        try testing.expectEqualStrings(message, (try write(a, testing.io, at)).panic.?);
        const text = try tmp.dir.readFileAlloc(testing.io, "new/kai-42-crash.txt", a, .unlimited);
        for ([_][]const u8{ "What: access violation writing 0x10 in ", "(wraith.runtime) before the crash", "Panic: index out of bounds\r\n" }) |part| try testing.expect(std.mem.find(u8, text, part) != null);
    }

    test prune {
        const io = testing.io;
        var arena: std.heap.ArenaAllocator = .init(testing.allocator);
        defer arena.deinit();
        const a = arena.allocator();
        var tmp = testing.tmpDir(.{ .iterate = true });
        defer tmp.cleanup();
        for (0..5) |i| {
            for ([_][]const u8{ shared.report_ext, shared.dump_ext }) |ext| try tmp.dir.writeFile(io, .{ .sub_path = try std.fmt.allocPrint(a, "game-{d}-crash{s}", .{ i, ext }), .data = "" });
            // Apart in time, the newest last
            os.thread.sleepMs(20);
        }
        try tmp.dir.writeFile(io, .{ .sub_path = "notes.txt", .data = "" });
        try prune(a, io, try tmp.dir.realPathFileAlloc(io, ".", a), 3);
        var left: usize = 0;
        var it = tmp.dir.iterate();
        while (try it.next(io)) |e| : (left += 1) try testing.expect(!std.mem.startsWith(u8, e.name, "game-0-") and !std.mem.startsWith(u8, e.name, "game-1-"));
        try testing.expectEqual(7, left);
    }
};

test {
    _ = tests;
    _ = Dialog;
    _ = Report;
}
