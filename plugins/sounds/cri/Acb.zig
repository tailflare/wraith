//! CRI's `.acb`: cues and the sounds they play, stored in it or an `.awb` beside it.

const std = @import("std");
const Table = @import("Table.zig");
const big = Table.big;

const Acb = @This();

head: Table,

sounds: []const Sound,

pub const Sound = struct {
    /// Index in `inMemory`. Null if streamed.
    memory: ?u32,

    /// Index in an `.awb` beside this file.
    streamed: ?u32,

    port: u32,

    /// The first cue that plays it. Can be empty.
    cue: []const u8 = "",

    /// Its position in that cue, if it has several.
    nth: ?u32 = null,
};

/// `bytes` must outlive it. `deinit` it.
pub fn parse(a: std.mem.Allocator, bytes: []const u8) error{ OutOfMemory, Unreadable }!Acb {
    const head: Table = try .parse(bytes);
    if (head.rows == 0 or head.column("CueTable") == null) return error.Unreadable;
    const waves = head.inside("WaveformTable") orelse return .{ .head = head, .sounds = &.{} };
    const how = waves.column("Streaming");
    // Older files have one number for either
    const either = waves.column("Id");
    const memory = waves.column("MemoryAwbId") orelse either;
    const streamed = waves.column("StreamAwbId") orelse either;
    const port = waves.column("StreamAwbPortNo");
    const sounds = try a.alloc(Sound, waves.rows);
    errdefer a.free(sounds);
    for (sounds, 0..) |*s, i| {
        const streams = waves.int(i, how) orelse 0;
        const at = waves.int(i, port) orelse 0;
        s.* = .{
            // 2 means its start is in memory and all is streamed
            .memory = if (streams == 0) waves.int(i, memory) else null,
            .streamed = if (streams != 0) waves.int(i, streamed) else null,
            .port = if (at == none) 0 else at,
        };
    }
    var cues: Cues = .{ .head = head, .sounds = sounds };
    try cues.name(a);
    return .{ .head = head, .sounds = sounds };
}

pub fn deinit(x: *Acb, a: std.mem.Allocator) void {
    a.free(x.sounds);
}

pub fn inMemory(x: *const Acb) []const u8 {
    return x.head.data(0, x.head.column("AwbFile"));
}

/// Without extension. Null if the file doesn't say.
pub fn streamName(x: *const Acb, port: u32) ?[]const u8 {
    const names = x.head.inside("StreamAwbHash") orelse return null;
    const name = names.text(port, names.column("Name"));
    return if (name.len > 0) name else null;
}

const none = 0xffff;

const Cues = struct {
    head: Table,
    sounds: []Sound,

    /// Sounds found in this cue.
    found: u32 = 0,

    first: ?*Sound = null,

    /// Deeper than any real cue, for loops in damaged files.
    const deepest = 32;

    fn name(c: *Cues, a: std.mem.Allocator) error{OutOfMemory}!void {
        const cues = c.head.inside("CueTable") orelse return;
        const names = c.head.inside("CueNameTable") orelse return;
        const type_of = cues.column("ReferenceType");
        const index_of = cues.column("ReferenceIndex");
        const text = names.column("CueName");
        const cue_of = names.column("CueIndex");
        // Once, as there can be tens of thousands of cues
        const tables = try a.create(Tables);
        defer a.destroy(tables);
        tables.* = .init(c.head);
        for (0..names.rows) |i| {
            const cue = names.int(i, cue_of) orelse continue;
            c.found = 0;
            c.first = null;
            c.follow(tables, cues.int(cue, type_of) orelse continue, cues.int(cue, index_of) orelse continue, names.text(i, text), 0);
        }
    }

    fn follow(c: *Cues, t: *const Tables, kind: u32, index: u32, cue: []const u8, depth: u32) void {
        if (index == none or depth > deepest) return;
        switch (kind) {
            1 => c.play(index, cue),
            2 => c.followPairs(t, t.synths.data(index, .ReferenceItems), cue, depth),
            3 => c.followTracks(t, &t.sequences, index, cue, depth),
            8 => {
                c.followTracks(t, &t.block_sequences, index, cue, depth);
                var at: usize = 0;
                const blocks = t.block_sequences.data(index, .BlockIndex);
                while (big(u16, blocks, at)) |block| : (at += 2) c.followTracks(t, &t.blocks, block, cue, depth);
            },
            else => {},
        }
    }

    fn followTracks(c: *Cues, t: *const Tables, of: *const Found, index: u32, cue: []const u8, depth: u32) void {
        const tracks = of.data(index, .TrackIndex);
        const count = of.int(index, .NumTracks) orelse return;
        for (0..count) |i| {
            const track = big(u16, tracks, i * 2) orelse return;
            const event = t.tracks.int(track, .EventIndex) orelse continue;
            if (event == none) continue;
            // Each command is a code, a length, then data
            const does = t.events.data(event, .Command);
            var at: usize = 0;
            while (big(u16, does, at)) |code| {
                const size = big(u8, does, at + 2) orelse break;
                // These play something
                if ((code == 2000 or code == 2003) and size >= 4) c.followPairs(t, does[@min(at + 3, does.len)..@min(at + 7, does.len)], cue, depth);
                at += 3 + @as(usize, size);
            }
        }
    }

    /// Alternating kinds and indices.
    fn followPairs(c: *Cues, t: *const Tables, pairs: []const u8, cue: []const u8, depth: u32) void {
        var at: usize = 0;
        while (big(u16, pairs, at + 2)) |index| : (at += 4) c.follow(t, big(u16, pairs, at).?, index, cue, depth + 1);
    }

    fn play(c: *Cues, index: u32, cue: []const u8) void {
        if (index >= c.sounds.len) return;
        const s = &c.sounds[index];
        if (s.cue.len > 0) return;
        s.cue = cue;
        c.found += 1;
        if (c.first) |first| {
            first.nth = 1;
            s.nth = c.found;
        } else c.first = s;
    }
};

const Tables = struct {
    synths: Found,
    sequences: Found,
    block_sequences: Found,
    blocks: Found,
    tracks: Found,
    events: Found,

    fn init(head: Table) Tables {
        return .{
            .synths = .init(head, "SynthTable"),
            .sequences = .init(head, "SequenceTable"),
            .block_sequences = .init(head, "BlockSequenceTable"),
            .blocks = .init(head, "BlockTable"),
            .tracks = .init(head, "TrackTable"),
            // Older files have one table for every command
            .events = .init(head, if (head.inside("TrackEventTable") != null) "TrackEventTable" else "CommandTable"),
        };
    }
};

const Found = struct {
    table: ?Table,
    columns: std.enums.EnumArray(Name, ?Table.Column) = .initFill(null),

    const Name = enum { ReferenceItems, TrackIndex, NumTracks, BlockIndex, EventIndex, Command };

    fn init(head: Table, name: []const u8) Found {
        var f: Found = .{ .table = head.inside(name) };
        if (f.table) |*t| for (std.enums.values(Name)) |n| f.columns.set(n, t.column(@tagName(n)));
        return f;
    }

    fn int(f: *const Found, row: usize, name: Name) ?u32 {
        const t = f.table orelse return null;
        return t.int(row, f.columns.get(name));
    }

    fn data(f: *const Found, row: usize, name: Name) []const u8 {
        const t = f.table orelse return "";
        return t.data(row, f.columns.get(name));
    }
};

const tests = struct {
    const testing = std.testing;
    const made = Table.tests.made;

    test "sounds are named by the cues that play them" {
        var arena: std.heap.ArenaAllocator = .init(testing.allocator);
        defer arena.deinit();
        const a = arena.allocator();
        const cues = try made(a, &.{ "ReferenceType", "ReferenceIndex" }, &.{
            &.{ .{ .int = 3 }, .{ .int = 0 } },
            &.{ .{ .int = 1 }, .{ .int = 2 } },
        });
        const names = try made(a, &.{ "CueName", "CueIndex" }, &.{
            &.{ .{ .text = "theme" }, .{ .int = 1 } },
            &.{ .{ .text = "hit" }, .{ .int = 0 } },
        });
        const waves = try made(a, &.{ "MemoryAwbId", "StreamAwbId", "Streaming", "StreamAwbPortNo" }, &.{
            &.{ .{ .int = 4 }, .{ .int = none }, .{ .int = 0 }, .{ .int = none } },
            &.{ .{ .int = 5 }, .{ .int = none }, .{ .int = 0 }, .{ .int = none } },
            &.{ .{ .int = 6 }, .{ .int = 7 }, .{ .int = 2 }, .{ .int = 1 } },
            &.{ .{ .int = 8 }, .{ .int = none }, .{ .int = 0 }, .{ .int = none } },
        });
        // Sequence 0 has a track that plays synth 0, which has sounds 0 and 1
        const sequences = try made(a, &.{ "TrackIndex", "NumTracks" }, &.{&.{ .{ .data = "\x00\x00" }, .{ .int = 1 } }});
        const tracks = try made(a, &.{"EventIndex"}, &.{&.{.{ .int = 0 }}});
        const events = try made(a, &.{"Command"}, &.{&.{.{ .data = "\x07\xd0\x04\x00\x02\x00\x00\x00\x00\x00" }}});
        const synths = try made(a, &.{"ReferenceItems"}, &.{&.{.{ .data = "\x00\x01\x00\x00\x00\x01\x00\x01" }}});
        const streams = try made(a, &.{"Name"}, &.{ &.{.{ .text = "a" }}, &.{.{ .text = "b" }} });
        const file = try made(a, &.{ "CueTable", "CueNameTable", "WaveformTable", "SequenceTable", "TrackTable", "TrackEventTable", "SynthTable", "StreamAwbHash", "AwbFile" }, &.{&.{
            .{ .data = cues }, .{ .data = names }, .{ .data = waves }, .{ .data = sequences }, .{ .data = tracks }, .{ .data = events }, .{ .data = synths }, .{ .data = streams }, .{ .data = "AFS2" },
        }});
        var acb: Acb = try .parse(testing.allocator, file);
        defer acb.deinit(testing.allocator);
        try testing.expectEqualDeep(@as([]const Sound, &.{
            .{ .memory = 4, .streamed = null, .port = 0, .cue = "hit", .nth = 1 },
            .{ .memory = 5, .streamed = null, .port = 0, .cue = "hit", .nth = 2 },
            .{ .memory = null, .streamed = 7, .port = 1, .cue = "theme" },
            .{ .memory = 8, .streamed = null, .port = 0 },
        }), acb.sounds);
        try testing.expectEqualStrings("b", acb.streamName(1).?);
        try testing.expectEqualStrings("AFS2", acb.inMemory());
        try testing.expectError(error.Unreadable, parse(testing.allocator, cues));
    }
};

test {
    _ = tests;
}
