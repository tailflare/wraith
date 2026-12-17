//! Errors marked in an open file, from its last check or run, until it's edited.

const std = @import("std");
const Checks = @import("../../Checks.zig");
const Running = @import("../../Running.zig");
const Source = @import("Source.zig");
const Ui = @import("wraith_ui").Wraith.Ui;
const W = @import("wraith").Wraith;

const Marks = @This();

/// Holds their text.
arena: std.heap.ArenaAllocator,
all: std.ArrayList(Ui.Mark) = .empty,

/// It's been typed in since it ran, so that says nothing of it now.
edited: bool = false,

/// Of what running last found.
ran: u64 = 0,

pub fn init(a: std.mem.Allocator) Marks {
    return .{ .arena = .init(a) };
}

pub fn deinit(m: *Marks) void {
    m.arena.deinit();
}

/// Reads the current problems in `path`. If out of memory, some are skipped.
pub fn read(m: *Marks, s: *const Source, path: []const u8, checks: *const Checks, running: *const Running) void {
    var h: std.hash.Wyhash = .init(0);
    for (running.files) |f| for (f.problems.slice()) |p| if (std.mem.eql(u8, p.file.slice(), path)) {
        h.update(std.mem.asBytes(&[_]u32{ p.line, p.column }));
        h.update(p.message.slice());
    };
    const ran = h.final();
    if (m.ran != ran) m.edited = false;
    m.ran = ran;

    m.all = .empty;
    _ = m.arena.reset(.retain_capacity);
    m.add(s, path, checks.all) catch return;
    if (!m.edited) for (running.files) |f| m.add(s, path, f.problems.slice()) catch return;
}

fn add(m: *Marks, s: *const Source, path: []const u8, problems: []const W.FileProblem) error{OutOfMemory}!void {
    const a = m.arena.allocator();
    next: for (problems) |p| {
        if (p.line == 0 or !std.mem.eql(u8, p.file.slice(), path)) continue;
        const at = s.place(p);
        for (m.all.items) |x| if (x.range.start == at.start and std.mem.eql(u8, x.message.slice(), p.message.slice())) continue :next;
        try m.all.append(a, .{ .range = at, .message = .from(try a.dupe(u8, p.message.slice())) });
    }
}
