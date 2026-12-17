//! The features a `.skry` declares and lists in `Features` and `Without`. Only parsed, as they can come from plugins that aren't here.

const std = @import("std");
const lang = @import("skry_lang");
const Ast = lang.Ast;
const Allocator = std.mem.Allocator;

/// The features on a plugin's constant or a `targets` tag.
pub const Listed = struct {
    features: []const []const u8 = &.{},
    without: []const []const u8 = &.{},

    /// What `attributes` say, in full. All of it's `a`'s, for an arena.
    pub fn in(a: Allocator, attributes: []const Ast.Attribute, names: Names) error{OutOfMemory}!Listed {
        var features: std.ArrayList([]const u8) = .empty;
        var without: std.ArrayList([]const u8) = .empty;
        for (attributes) |x| {
            const name = x.name[x.name.len - 1];
            const to = if (std.mem.eql(u8, name, "Features")) &features else if (std.mem.eql(u8, name, "Without")) &without else continue;
            for (x.args orelse continue) |arg| switch (arg.value.kind) {
                .literal => |list| for (list) |one| try to.append(a, try names.full(a, one.value)),
                else => try to.append(a, try names.full(a, arg.value)),
            };
        }
        return .{ .features = features.items, .without = without.items };
    }

    pub fn isEmpty(l: Listed) bool {
        return l.features.len == 0 and l.without.len == 0;
    }
};

/// What names in a file can mean.
pub const Names = struct {
    /// Wraith's API, for full names. Null leaves names as written.
    unit: ?*const lang.Unit = null,

    /// The namespaces the file's in and uses.
    within: []const []const u8 = &.{},

    pub fn of(a: Allocator, unit: *const lang.Unit, items: []const Ast.Item) error{OutOfMemory}!Names {
        var within: std.ArrayList([]const u8) = .empty;
        try collect(a, items, &within);
        return .{ .unit = unit, .within = within.items };
    }

    fn collect(a: Allocator, items: []const Ast.Item, to: *std.ArrayList([]const u8)) error{OutOfMemory}!void {
        for (items) |item| switch (item.kind) {
            .namespace => |n| {
                // And the namespaces around it
                for (0..n.name.len) |i| try to.append(a, try std.mem.join(a, ".", n.name[0 .. n.name.len - i]));
                try collect(a, n.items orelse continue, to);
            },
            .use => |path| try to.append(a, try std.mem.join(a, ".", path)),
            else => {},
        };
    }

    /// Empty if it isn't a name.
    fn full(n: Names, a: Allocator, e: *const Ast.Expr) error{OutOfMemory}![]const u8 {
        if (e.kind != .path) return "";
        const written = try std.mem.join(a, ".", e.kind.path);
        const unit = n.unit orelse return written;
        for (n.within) |x| {
            const name = try std.mem.concat(a, u8, &.{ x, ".", written });
            if (unit.find(name) != null) return name;
        }
        return written;
    }
};

pub const Feature = struct {
    /// In full.
    name: []const u8,
    title: []const u8,
    summary: []const u8,

    /// What its `Icon` says, or empty.
    icon: []const u8 = "",
};

/// Adds the features `source` declares to `out`. None if it doesn't parse. Allocated in `a`, an arena.
pub fn declared(a: Allocator, source: []const u8, out: *std.ArrayList(Feature)) error{OutOfMemory}!void {
    if (std.mem.find(u8, source, "Feature") == null) return;
    const ast = lang.parse(a, source, null) catch |err| return if (err == error.OutOfMemory) error.OutOfMemory;
    return find(a, "", ast.items, out);
}

fn find(a: Allocator, around: []const u8, items: []const Ast.Item, out: *std.ArrayList(Feature)) error{OutOfMemory}!void {
    var within = around;
    for (items) |item| {
        const name = switch (item.kind) {
            .namespace => |n| {
                const inner = try joined(a, around, n.name);
                if (n.items) |x| try find(a, inner, x, out) else within = inner;
                continue;
            },
            .container => |x| x.name,
            .interface => |x| x.name,
            else => continue,
        };
        for (item.attributes) |x| {
            if (!std.mem.eql(u8, x.name[x.name.len - 1], "Feature")) continue;
            var texts: [2][]const u8 = .{ "", "" };
            for (x.args orelse &.{}, 0..) |arg, i| {
                const at = if (arg.key) |key| @intFromBool(std.mem.eql(u8, key[0].name, "summary")) else i;
                if (at < texts.len and arg.value.kind == .string) texts[at] = try lang.lex.unescaped(a, arg.value.kind.string);
            }
            try out.append(a, .{ .name = try joined(a, within, name), .title = texts[0], .summary = texts[1], .icon = try iconOf(a, item.attributes) });
        }
    }
}

fn iconOf(a: Allocator, attributes: []const Ast.Attribute) error{OutOfMemory}![]const u8 {
    for (attributes) |x| {
        const args = x.args orelse continue;
        if (!std.mem.eql(u8, x.name[x.name.len - 1], "Icon") or args.len == 0 or args[0].value.kind != .string) continue;
        return lang.lex.unescaped(a, args[0].value.kind.string);
    }
    return "";
}

fn joined(a: Allocator, within: []const u8, name: Ast.Path) error{OutOfMemory}![]const u8 {
    const written = try std.mem.join(a, ".", name);
    return if (within.len == 0) written else std.mem.concat(a, u8, &.{ within, ".", written });
}

const testing = std.testing;

test "features a file declares, in whichever kind of namespace" {
    var arena: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    var out: std.ArrayList(Feature) = .empty;
    try declared(a,
        \\namespace Example;
        \\[Feature("One", "The \"first\".")] struct One {}
        \\struct Not {}
        \\[Icon("bone"), Wraith.Feature(summary: "S", title: "Two")] trait Two {}
    , &out);
    try declared(a, "namespace A.B { [Feature(\"Three\", \"\")] struct Three {} }", &out);
    try declared(a, "[Feature(", &out);
    try testing.expectEqual(3, out.items.len);
    try testing.expectEqualStrings("Example.One", out.items[0].name);
    try testing.expectEqualStrings("The \"first\".", out.items[0].summary);
    try testing.expectEqualStrings("Two", out.items[1].title);
    try testing.expectEqualStrings("S", out.items[1].summary);
    try testing.expectEqualStrings("bone", out.items[1].icon);
    try testing.expectEqualStrings("", out.items[0].icon);
    try testing.expectEqualStrings("A.B.Three", out.items[2].name);
}
