//! What `wraith-helper` reads from a crashed game, and Wraith's panics. Same layout in both, as their bitness matches.

const std = @import("std");
const os = @import("lib_os");

const sys = os.sys;
const Debug = sys.Win32.System.Diagnostics.Debug;

/// Text in the game's memory.
pub const Text = extern struct {
    at: usize = 0,
    len: usize = 0,

    pub fn of(text: []const u8) Text {
        return .{ .at = @intFromPtr(text.ptr), .len = text.len };
    }
};

/// A list in the game's memory.
pub fn List(comptime T: type) type {
    return extern struct {
        at: usize = 0,
        len: usize = 0,

        pub const Item = T;

        pub fn of(all: []const T) @This() {
            return .{ .at = @intFromPtr(all.ptr), .len = all.len };
        }
    };
}

/// What a report says besides the crash, which the runtime has ready.
pub const Details = extern struct {
    /// When Wraith got in, by `lib_usage.timing.now`.
    started: u64 = 0,

    facts: List(Fact) = .{},
    plugins: List(Plugin) = .{},
    heaps: Heaps = .{},
};

/// A `Wraith.EnvironmentFact`.
pub const Fact = extern struct { group: Text, name: Text, value: Text };

pub const Plugin = extern struct {
    id: Text,
    version: Text,

    /// Like `built in` or `from https://example.com`.
    source: Text,

    folder: Text,
    problem: Text,

    /// Where its `Wraith.PluginState` is, as it changes.
    state: usize,
};

/// Where `lib_usage`'s heaps are: the first one's pointer, and where each part of one is.
pub const Heaps = extern struct {
    first: usize = 0,
    next: usize = 0,
    owner: usize = 0,
    name: usize = 0,
    live: usize = 0,
    peak: usize = 0,
    count: usize = 0,
};

/// Where the log's last lines are, as the helper can't follow the log itself.
pub const Recent = extern struct {
    /// How many there have been.
    count: u64 = 0,

    lines: [room]Line = @splat(.{}),

    const room = 40;

    pub const Line = extern struct {
        level: Text = .{},
        scope: Text = .{},
        message: Text = .{},
    };

    /// Adds one. Not thread safe. Old ones are overwritten after `room` more.
    pub fn add(r: *Recent, level: []const u8, scope: []const u8, message: []const u8) void {
        r.lines[@intCast(r.count % room)] = .{ .level = .of(level), .scope = .of(scope), .message = .of(message) };
        r.count += 1;
    }

    /// The `n`th there has been is about to go.
    pub fn forget(r: *Recent, n: u64) void {
        if (r.count - n <= room) r.lines[@intCast(n % room)] = .{};
    }

    /// The `i`th there is, oldest first, or null.
    pub fn at(r: *const Recent, i: usize) ?*const Line {
        if (i >= @min(r.count, room)) return null;
        return &r.lines[@intCast((r.count -| room + i) % room)];
    }
};

/// What the helper writes, each a report's base and its extension.
pub const report_ext = ".txt";
pub const json_ext = ".json";
pub const dump_ext = ".dmp";

/// A crash's base in `dir`, like `kai-42-crash`, less what `exe` is in and its extension.
pub fn baseAlloc(a: std.mem.Allocator, dir: []const u8, exe: []const u8, pid: u32) error{OutOfMemory}![]u8 {
    return std.fmt.allocPrint(a, "{s}{c}{s}-{d}-crash", .{ dir, std.fs.path.sep, std.fs.path.stem(exe), pid });
}

/// What an exception is.
pub const What = struct {
    code: u32,

    /// Like `access violation`.
    name: []const u8,

    continuable: bool,
    fault: ?Fault = null,

    /// What the game ended itself with.
    exit: ?usize = null,

    pub const Fault = struct {
        /// Like `reading`.
        access: []const u8,

        address: usize,
    };

    pub fn of(record: *const Debug.EXCEPTION_RECORD) What {
        const code: u32 = @bitCast(@backingInt(record.ExceptionCode));
        const info = &record.ExceptionInformation;
        var what: What = .{ .code = code, .name = nameOf(code), .continuable = record.ExceptionFlags & 1 == 0 };
        // Access violations and in-page errors say which address was used, and how
        if ((code == 0xC0000005 or code == 0xC0000006) and record.NumberParameters >= 2) what.fault = .{
            .access = switch (info[0]) {
                0 => "reading",
                1 => "writing",
                8 => "executing",
                else => "touching",
            },
            .address = info[1],
        };
        if (code == ended_code and record.NumberParameters >= 1) what.exit = info[0];
        return what;
    }

    /// Like `access violation reading 0x10`.
    pub fn format(w: What, to: *std.Io.Writer) std.Io.Writer.Error!void {
        try to.writeAll(w.name);
        if (w.fault) |f| try to.print(" {s} 0x{x}", .{ f.access, f.address });
        if (w.exit) |code| try to.print(" with code {d}", .{code});
        if (std.mem.eql(u8, w.name, unknown)) try to.print(" 0x{X:0>8}", .{w.code});
    }

    const unknown = "exception";

    fn nameOf(code: u32) []const u8 {
        return switch (code) {
            0xC0000005 => "access violation",
            0x80000001 => "guard page hit",
            0xC0000006 => "page couldn't be read in",
            0x80000003 => "unhandled breakpoint",
            0x80000004 => "unhandled single step",
            0xC000001D => "illegal instruction",
            0xC0000096 => "privileged instruction",
            0x80000002 => "misaligned data",
            0xC0000094 => "integer divide by zero",
            0xC0000095 => "integer overflow",
            0xC000008D...0xC0000093, 0xC00002B4, 0xC00002B5 => "floating point exception",
            0xC00000FD => "stack overflow",
            0xC0000409 => "stack buffer overrun",
            0xE06D7363 => "unhandled C++ exception",
            0xE0434352 => "unhandled C# exception",
            panic_code => "panic in Wraith",
            ended_code => "the game ended itself",
            else => unknown,
        };
    }
};

/// What the game ending itself with a code other than 0 is reported as, with the code.
pub const ended_code: u32 = 0xE057_4558;

/// The exception a panic's raised as, with its message's address and length.
pub const panic_code: u32 = 0xE057_5250;

/// Use as `pub const panic` in DLLs that load into the game, so panics are reported like other crashes.
pub const panic = std.debug.FullPanic(panicked);

fn panicked(message: []const u8, _: ?usize) noreturn {
    @branchHint(.cold);
    // Nothing's logged, as it may hold the log's lock or a heap's
    var said = [2]usize{ @intFromPtr(message.ptr), message.len };
    Debug.RaiseException(panic_code, 1, said.len, &said[0]);
    @trap();
}

const tests = struct {
    const testing = std.testing;

    test Recent {
        var r: Recent = .{};
        try testing.expectEqual(null, r.at(0));
        const text = "abcdefghijklmnopqrstuvwxyzabcdefghijklmnopqrs";
        for (0..45) |i| r.add("info", "a", text[i..]);
        try testing.expectEqual(40, r.at(0).?.message.len);
        try testing.expectEqual(1, r.at(39).?.message.len);
        try testing.expectEqual(null, r.at(40));
        // One that was already dropped, and one that wasn't
        r.forget(4);
        try testing.expectEqual(1, r.at(39).?.message.len);
        r.forget(5);
        try testing.expectEqual(0, r.at(0).?.message.len);
    }

    test baseAlloc {
        const base = try baseAlloc(testing.allocator, "C:\\crashes", "C:\\Games\\Kai.exe", 42);
        defer testing.allocator.free(base);
        try testing.expectEqualStrings("C:\\crashes\\Kai-42-crash", base);
    }

    test What {
        var buf: [100]u8 = undefined;
        var touched: Debug.EXCEPTION_RECORD = .{ .ExceptionCode = @fromBackingInt(@bitCast(@as(u32, 0xC0000005))), .NumberParameters = 2 };
        touched.ExceptionInformation[0..2].* = .{ 8, 0x40 };
        try testing.expectEqualStrings("access violation executing 0x40", try std.fmt.bufPrint(&buf, "{f}", .{What.of(&touched)}));
        const other: Debug.EXCEPTION_RECORD = .{ .ExceptionCode = @fromBackingInt(0x1234), .ExceptionFlags = 1 };
        try testing.expectEqualStrings("exception 0x00001234", try std.fmt.bufPrint(&buf, "{f}", .{What.of(&other)}));
        try testing.expect(!What.of(&other).continuable);
    }
};

test {
    _ = tests;
}
