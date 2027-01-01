//! The log in the game's console, colored by level. Has its own thread, so a paused console blocks nobody.

const std = @import("std");
const os = @import("lib_os");
const resources = @import("shared_resources");
const Log = @import("shared_log");
const W = @import("wraith").Wraith;

const LogConsole = @This();

gpa: std.mem.Allocator,
log: *Log,
console: os.Console,
thread: os.thread.Thread = undefined,
wake: os.sync.Signal = .{},
stopping: os.atomic.Value(bool) = .init(false),

pub fn open(gpa: std.mem.Allocator, log: *Log) !*LogConsole {
    const c = try gpa.create(LogConsole);
    errdefer gpa.destroy(c);
    c.* = .{ .gpa = gpa, .log = log, .console = try .open(std.unicode.utf8ToUtf16LeStringLiteral("Wraith")) };
    errdefer c.console.close();
    c.thread = try os.thread.spawn("Wraith log console", c, run);
    log.listen(&c.wake);
    return c;
}

/// Writes the rest, then closes it.
pub fn close(c: *LogConsole) void {
    c.log.listen(null);
    c.stopping.store(true, .release);
    c.wake.set();
    c.thread.join();
    c.console.close();
    c.gpa.destroy(c);
}

fn run(c: *LogConsole) void {
    c.console.write("\x1b[35m" ++ resources.logo_txt ++ "\x1b[0m\n");
    var arena: std.heap.ArenaAllocator = .init(c.gpa);
    defer arena.deinit();
    const a = arena.allocator();
    var next: u64 = 0;
    while (true) {
        const last = c.stopping.load(.acquire);
        while (c.log.since(a, next)) |page| : (_ = arena.reset(.retain_capacity)) {
            const entries = page.entries.slice();
            // Paused so long that lines were dropped
            const missed = page.next - entries.len - next;
            if (missed > 0) c.console.write(std.fmt.allocPrint(a, "\x1b[90m{d} lines dropped, the log was full\x1b[0m\n", .{missed}) catch "");
            next = page.next;
            if (entries.len == 0) break;
            for (entries) |e| c.console.write(line(a, e) catch continue);
        } else |_| {}
        if (last) return;
        _ = c.wake.wait(null);
    }
}

/// Like ` info  example.plugin  Started`.
fn line(gpa: std.mem.Allocator, e: W.LogEntry) error{OutOfMemory}![]u8 {
    const colour = switch (e.level) {
        .err => "31",
        .warn => "33",
        .info => "36",
        else => "90",
    };
    return std.fmt.allocPrint(gpa, "\x1b[{s}m{s:>5}\x1b[0m  \x1b[90m{s}\x1b[0m  {s}\n", .{ colour, std.enums.tagName(W.Level, e.level) orelse "?", e.scope.slice(), e.message.slice() });
}

const tests = struct {
    test line {
        const text = try line(std.testing.allocator, .{ .level = .warn, .at = 0, .scope = .from("example.plugin"), .message = .from("hello") });
        defer std.testing.allocator.free(text);
        try std.testing.expectEqualStrings("\x1b[33m warn\x1b[0m  \x1b[90mexample.plugin\x1b[0m  hello\n", text);
    }
};

test {
    _ = tests;
}
