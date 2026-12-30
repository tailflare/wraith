//! The languages code's coloured in, each described by a file in `languages`.

const std = @import("std");
const os = @import("lib_os");
const Kind = @import("highlight.zig").Kind;

const Languages = @This();

arena: std.heap.ArenaAllocator,

/// Over `all`, and whether each is there to be found.
lock: os.sync.Mutex = .{},
all: std.ArrayList(*Language) = .empty,

pub const Language = struct {
    words: std.hash_map.String(Kind) = .empty,

    /// Words a type's name is after.
    types_after: std.hash_map.String(void) = .empty,

    is: File,

    /// Of what described it.
    hash: u64,

    /// Stops using it for new files, but existing ones may still show it.
    gone: bool = false,
};

/// Text between a start and an end: a string or comment.
pub const Text = struct {
    begin: []const u8,

    /// Null if it ends with the line.
    end: ?[]const u8 = null,

    /// A character that can repeat before the last letter of `begin`, and must repeat as often after the first of `end`, like the `=` in Lua's `[==[`.
    fill: ?[]const u8 = null,

    /// `\` escapes the next character. Others match exactly, like `""` for a quote.
    escapes: []const []const u8 = &.{},

    /// Goes on past its line. Comments with an end always do.
    lines: bool = false,

    /// The start and end of code inside it.
    code: ?[2][]const u8 = null,

    fn fits(t: Text) bool {
        if (t.begin.len == 0) return false;
        if (t.end) |e| if (e.len == 0) return false;
        if (t.fill) |f| if (f.len != 1) return false;
        if (t.code) |c| if (c[0].len == 0 or c[1].len == 0) return false;
        for (t.escapes) |e| if (e.len == 0) return false;
        return true;
    }
};

pub const File = struct {
    name: []const u8,
    extensions: []const []const u8,

    /// The first that fits is used, of these and `strings`.
    comments: []const Text = &.{},
    strings: []const Text = &.{},

    /// Has JavaScript's `/a/g`.
    regexes: bool = false,

    /// Words of each kind, with spaces between.
    words: struct { keyword: []const u8 = "", type: []const u8 = "", constant: []const u8 = "", function: []const u8 = "" } = .{},

    types_after: []const u8 = "",

    /// Whether capitalized names are types, or only some, depending on what's around them.
    capitals: enum { none, types, some } = .none,

    /// What comes before an attribute: `[` for ones in brackets, or a prefix like `@`.
    attributes: []const u8 = "",

    /// What comes before a compiler directive, at the start of a line.
    directives: []const u8 = "",

    /// After this it's always a name, even if it's a string or a keyword.
    named: []const u8 = "",

    /// `words` are in any case, and written here in lower.
    any_case: bool = false,

    /// What names may have besides letters, digits, `_` and `$`.
    letters: []const u8 = "",

    /// A line is an instruction, with any labels and keywords before it.
    instructions: bool = false,

    /// Has others' code in braces after the language's name, as Skry's `code js { }` and functions do.
    code: bool = false,
};

/// Adding a language is adding its file here.
const files = [_][]const u8{
    @embedFile("languages/skry.json"),
    @embedFile("languages/lua.json"),
    @embedFile("languages/javascript.json"),
    @embedFile("languages/csharp.json"),
    @embedFile("languages/json.json"),
    @embedFile("languages/xml.json"),
    @embedFile("languages/ini.json"),
    @embedFile("languages/yaml.json"),
    @embedFile("languages/slang.json"),
    @embedFile("languages/asm.json"),
};

pub fn init(a: std.mem.Allocator) !Languages {
    var l: Languages = .{ .arena = .init(a) };
    errdefer l.deinit();
    for (files) |f| _ = try l.add(f);
    return l;
}

pub fn deinit(l: *Languages) void {
    l.arena.deinit();
}

/// Adds one, replacing any with its name or extensions, until it's removed.
pub fn add(l: *Languages, json: []const u8) !*Language {
    l.lock.lock();
    defer l.lock.unlock();
    const a = l.arena.allocator();
    const hash = std.hash.Wyhash.hash(0, json);
    // Adding the same one again reuses it
    for (l.all.items, 0..) |x, i| if (x.gone and x.hash == hash) {
        x.gone = false;
        _ = l.all.orderedRemove(i);
        l.all.appendAssumeCapacity(x);
        return x;
    };
    const x = try a.create(Language);
    x.* = .{ .hash = hash, .is = try std.json.parseFromSliceLeaky(File, a, json, .{ .allocate = .alloc_always }) };
    for ([_][]const Text{ x.is.comments, x.is.strings }) |all| for (all) |t| if (!t.fits()) return error.BadLanguage;
    inline for (@typeInfo(@TypeOf(x.is.words)).@"struct".field_names) |kind| {
        var it = std.mem.tokenizeScalar(u8, @field(x.is.words, kind), ' ');
        while (it.next()) |w| try x.words.put(a, w, @field(Kind, kind));
    }
    var it = std.mem.tokenizeScalar(u8, x.is.types_after, ' ');
    while (it.next()) |w| try x.types_after.put(a, w, {});
    try l.all.append(a, x);
    return x;
}

pub fn remove(l: *Languages, x: *Language) void {
    l.lock.lock();
    defer l.lock.unlock();
    x.gone = true;
}

/// What a word is, if it's one of the language's.
pub fn wordOf(l: *const Language, name: []const u8) ?Kind {
    if (!l.is.any_case) return l.words.get(name);
    var buf: [32]u8 = undefined;
    if (name.len > buf.len) return null;
    const lower = buf[0..name.len];
    std.ascii.lowerString(lower, name);
    return l.words.get(lower);
}

/// By file name, or null for plain text.
pub fn of(l: *Languages, path: []const u8) ?*const Language {
    const end = std.fs.path.extension(path);
    return if (end.len < 2) null else l.named(end[1..]);
}

/// By its name, or what its files end with, as `js`.
pub fn named(l: *Languages, name: []const u8) ?*const Language {
    l.lock.lock();
    defer l.lock.unlock();
    var i = l.all.items.len;
    while (i > 0) {
        i -= 1;
        const x = l.all.items[i];
        if (x.gone) continue;
        if (std.ascii.eqlIgnoreCase(x.is.name, name)) return x;
        for (x.is.extensions) |e| if (std.ascii.eqlIgnoreCase(e, name)) return x;
    }
    return null;
}

const tests = struct {
    test "a language is added by its file" {
        const a = std.testing.allocator;
        var l: Languages = try .init(a);
        defer l.deinit();
        try std.testing.expectEqualStrings("C#", l.of("a/B.CS").?.is.name);
        try std.testing.expectEqual(null, l.of("a/b.txt"));
        const json =
            \\{ "name": "Example", "extensions": ["example"], "comments": [{ "begin": ";" }] }
        ;
        const added = try l.add(json);
        try std.testing.expectEqualStrings("Example", l.of("x.example").?.is.name);
        try std.testing.expectEqual(added, l.named("example").?);
        l.remove(added);
        try std.testing.expectEqual(null, l.of("x.example"));
        try std.testing.expectEqual(added, try l.add(json));
        try std.testing.expectEqual(added, l.of("x.example").?);
        try std.testing.expectError(error.BadLanguage, l.add(
            \\{ "name": "Bad", "extensions": [], "strings": [{ "begin": "" }] }
        ));
    }
};

test {
    _ = tests;
}
