//! Each described by a file in `languages`.

const std = @import("std");
const os = @import("lib_os");
const Kind = @import("highlight.zig").Kind;

const Languages = @This();

arena: std.heap.ArenaAllocator,

/// Guards `all` and each `gone`.
lock: os.sync.Mutex = .{},
all: std.ArrayList(*Language) = .empty,

pub const Language = struct {
    words: std.hash_map.String(Kind) = .empty,

    /// Words before a type's name.
    types_after: std.hash_map.String(void) = .empty,

    is: File,

    /// The JSON's hash.
    hash: u64,

    /// Not for new files, but open files may still use it.
    gone: bool = false,
};

/// Like a string or comment.
pub const Text = struct {
    begin: []const u8,

    /// Null if it ends with the line.
    end: ?[]const u8 = null,

    /// Repeats before the last letter of `begin`, and as often after the first of `end`, like the `=` in Lua's `[==[`.
    fill: ?[]const u8 = null,

    /// `\` escapes the next character. Others match exactly, like `""` for a quote.
    escapes: []const []const u8 = &.{},

    /// Can span lines. Comments with an end always can.
    lines: bool = false,

    /// Around code inside it.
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

    /// The first match here or in `strings` wins.
    comments: []const Text = &.{},
    strings: []const Text = &.{},

    /// Like JavaScript's `/a/g`.
    regexes: bool = false,

    /// Separated by spaces.
    words: struct { keyword: []const u8 = "", type: []const u8 = "", constant: []const u8 = "", function: []const u8 = "" } = .{},

    types_after: []const u8 = "",

    /// Capitalized names are types. `some` goes by what's around them.
    capitals: enum { none, types, some } = .none,

    /// Starts an attribute: `[` for brackets, or a prefix like `@`.
    attributes: []const u8 = "",

    /// Starts a directive, at the start of a line.
    directives: []const u8 = "",

    /// Always a name after this, even if it's a string or keyword.
    named: []const u8 = "",

    /// `words` match any case. Write them in lower.
    any_case: bool = false,

    /// Allowed in names, besides letters, digits, `_` and `$`.
    letters: []const u8 = "",

    /// Lines are instructions, after any labels and keywords.
    instructions: bool = false,

    /// Has other languages' code in braces after their name, like Skry's `code js { }`.
    code: bool = false,
};

/// Add a language by adding its file.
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

/// Replaces any with its name or extensions.
pub fn add(l: *Languages, json: []const u8) !*Language {
    l.lock.lock();
    defer l.lock.unlock();
    const a = l.arena.allocator();
    const hash = std.hash.Wyhash.hash(0, json);
    // The same one again is reused
    for (l.all.items, 0..) |x, i| if (x.gone and x.hash == hash) {
        x.gone = false;
        _ = l.all.orderedRemove(i);
        l.all.appendAssumeCapacity(x);
        return x;
    }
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

pub fn wordOf(l: *const Language, name: []const u8) ?Kind {
    if (!l.is.any_case) return l.words.get(name);
    var buf: [32]u8 = undefined;
    if (name.len > buf.len) return null;
    const lower = buf[0..name.len];
    std.ascii.lowerString(lower, name);
    return l.words.get(lower);
}

/// By file name. Null for plain text.
pub fn of(l: *Languages, path: []const u8) ?*const Language {
    const end = std.fs.path.extension(path);
    return if (end.len < 2) null else l.named(end[1..]);
}

/// By name or extension, like `js`.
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
