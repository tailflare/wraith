//! An asset's bytes, or those of one of its items, read in parts as some files are huge.

const std = @import("std");
const wraith = @import("wraith");
const lib_view = @import("lib_view");
const answered = lib_view.answered;
const bytes_ = @import("../../bytes/bytes.zig");
const cells = @import("../../bytes/cells.zig");
const numbers = @import("../../bytes/numbers.zig");
const units = @import("../../units.zig");
const Code = @import("../../bytes/Code.zig");
const Facts = @import("../../Facts.zig");
const Grid = @import("../../bytes/Grid.zig");
const Of = @import("views.zig").Of;
const Picked = @import("../../bytes/Picked.zig");
const Common = @import("../../Common.zig");
const Span = @import("../../bytes/Span.zig");
const Text = lib_view.Text;
const Ui = @import("wraith_ui").Wraith.Ui;
const Vec2f = @import("wraith_math").Wraith.Math.Vec2f;
const W = wraith.Wraith;
const Skry = wraith.Skry;

const Bytes = @This();

const Opening = @TypeOf(@as(W.Assets, undefined).openAsync(0));
const Unpacking = @TypeOf(@as(W.Assets, undefined).readItemAsync(0, 0));
const Asking = @TypeOf(@as(W.ByteReader, undefined).readAsync(0, 0));
const row_h = cells.row_h;

/// How much is read at a time.
const part = 256 << 10;

/// Reads more when the view is this close to the end of what's loaded.
const near = 16 << 10;

/// More than this isn't copied, as text three times its size.
const most_copied = 64 << 20;

common: *Common,
page: W.ToolPage,
number: u32,

/// Its item, or null for all of the asset.
item: ?u64,

/// Its size, once that's known.
size: ?usize = null,

/// Null before it's open.
reader: ?W.ByteReader = null,

opening: ?Opening = null,
unpacking: ?Unpacking = null,

/// The loaded part, from `start`.
there: ?Skry.Blob = null,
start: usize = 0,
asking: ?Asking = null,
asked: usize = 0,

/// Why it can't be read, or empty. It isn't retried until it's asked to.
problem: Text = .{},

/// Where it's typed to go to.
to: Text = .{},

/// What to copy once it's read, and whether as text.
copying: ?Asking = null,
copies_text: bool = false,

top: usize = 0,
picked: Picked = .{},

/// That side was last clicked.
as_text: bool = false,

// As of the last frame
rows: usize = 1,
per: usize = 16,
wheel: Span.Rows = .{},
edge: Span.Rows = .{},

/// For what's built, and a frame's text.
built: std.heap.ArenaAllocator,

said: std.heap.ArenaAllocator,

/// For its details, which outlast a frame's text.
detailed: std.heap.ArenaAllocator,

pub fn has(_: Of) bool {
    return true;
}

pub fn open(p: *Bytes, of: Of) !void {
    const s = of.common;
    const item = of.file();
    const size = if (item != null) of.item.?.fileSize.get() else of.asset.size.get();
    p.* = .{ .common = s, .page = of.page, .number = of.asset.number, .item = item, .size = if (size) |n| std.math.cast(usize, n) orelse std.math.maxInt(usize) else null, .built = .init(s.a), .said = .init(s.a), .detailed = .init(s.a) };
}

pub fn drop(p: *Bytes) void {
    p.forget();
    p.problem.deinit();
    p.to.deinit();
    p.built.deinit();
    p.said.deinit();
    p.detailed.deinit();
    p.page.drop();
    p.common.a.destroy(p);
}

/// Drops all that's loaded, or being read.
fn forget(p: *Bytes) void {
    inline for (.{ &p.asking, &p.copying, &p.opening, &p.unpacking, &p.reader }) |slot| {
        if (slot.*) |x| x.drop();
        slot.* = null;
    }
    p.setThere(null);
}

fn setThere(p: *Bytes, to: ?Skry.Blob) void {
    if (p.there) |blob| blob.owner.drop();
    p.there = to;
}

pub fn seen(p: *Bytes) void {
    p.read();
    p.copied() catch |err| p.fail("Can't copy it: ", err);
    p.page.changed();
}

// Reading

fn bytes(p: *const Bytes) []const u8 {
    return if (p.there) |blob| blob.bytes.slice() else "";
}

fn read(p: *Bytes) void {
    if (p.asking != null) {
        const got = answered(&p.asking) orelse return;
        p.take(got) catch |err| return p.fail("", err);
    }
    if (p.problem.get().len > 0) return;
    if (p.opening != null) {
        const got = answered(&p.opening) orelse return;
        p.reader = got catch |err| return p.fail("", err);
        if (p.reader.?.size()) |n| p.size = std.math.cast(usize, n) orelse std.math.maxInt(usize);
    }
    if (p.unpacking != null) {
        const got = answered(&p.unpacking) orelse return;
        p.unpacked(got) catch |err| return p.fail("", err);
    }
    const reader = p.reader orelse {
        if (p.item) |item| {
            const x = p.common.api.assets().readItemAsync(p.number, item);
            if (x.table != null) p.unpacking = x;
            return;
        }
        const x = p.common.api.assets().openAsync(p.number);
        if (x.table != null) p.opening = x;
        return;
    };
    const wide = (p.rows + 1) * p.per;
    if (p.there != null and covers(p.start, p.bytes().len, p.size, p.top, wide)) return;
    p.asked = std.mem.alignBackward(usize, p.top -| part / 2, 4096);
    const x = reader.readAsync(p.asked, part);
    if (x.table != null) p.asking = x;
}

fn unpacked(p: *Bytes, got: anyerror!Skry.Blob) !void {
    const blob = try got;
    defer blob.owner.drop();
    p.reader = try p.common.api.bytes().reader(blob);
    p.size = @intCast(blob.bytes.len);
}

/// Whether `len` bytes from `start` include the `page` bytes from `top`, and some around them.
fn covers(start: usize, len: usize, size: ?usize, top: usize, page: usize) bool {
    const end = top +| page +| near;
    return (start == 0 or top -| near >= start) and @min(end, size orelse end) <= start + len;
}

fn take(p: *Bytes, got: anyerror!Skry.Blob) !void {
    const blob = try got;
    p.setThere(blob);
    p.start = p.asked;
    const there = blob.bytes.len;
    // It can be shorter than its source said
    if (there < part) p.size = p.start + @as(usize, @intCast(there));
}

fn fail(p: *Bytes, comptime what: []const u8, err: anyerror) void {
    _ = p.said.reset(.retain_capacity);
    p.problem.set(p.common.a, units.say(p.said.allocator(), what ++ "{s}", .{p.common.why(err)})) catch {};
}

fn again(p: *Bytes) void {
    p.forget();
    p.problem.clear();
}

/// Its size, as far as it's known.
fn length(p: *const Bytes) usize {
    return p.size orelse (p.start + p.bytes().len);
}

// Building

pub fn build(p: *Bytes, ui: Ui.View, tools: Ui.View) void {
    _ = p.built.reset(.retain_capacity);
    p.tryBuild(p.built.allocator(), ui, tools) catch ui.with(.{ .tone = .danger }).text("Out of memory.");
}

fn tryBuild(p: *Bytes, a: std.mem.Allocator, ui: Ui.View, tools: Ui.View) !void {
    tools.with(.{ .key = .from("to"), .width = 190, .tip = .from("Like 0x1F0 or 496") }).field("Go to offset", p.to.get(), .init(p, setTo), .init(p, go), .none);
    if (p.size) |n| tools.with(.{ .key = .from("size"), .tone = .quiet }).text(units.say(a, "{s} ({s} bytes)", .{ units.size(a, n), units.count(a, n) }));
    if (p.problem.get().len > 0) {
        const row = ui.with(.{ .key = .from("problem"), .padding = 4, .spacing = 8 }).row();
        row.with(.{ .tone = .danger, .grow = 1 }).text(p.problem.get());
        row.with(.{ .size = .small }).button("Try again", .init(p, again));
    }
    if (p.size == 0) ui.with(.{ .key = .from("none"), .padding = 8 }).row().with(.{ .tone = .quiet }).text("Empty.");
    ui.with(.{ .key = .from("bytes") }).canvas(0, .init(p, draw));
    const any = p.picked.first() != null;
    try O.inView(p, a, ui, &.{
        .{ .does = .copy, .label = "Copy", .keys = p.common.keys.copy, .enabled = any, .tip = "Copies hex, or text if you clicked that side" },
        .{ .does = .copy_offset, .label = "Copy offset", .keys = p.common.keys.copy_address, .enabled = any },
        .line,
    });
}

fn draw(p: *Bytes, d: Ui.Draw, all: Vec2f) void {
    _ = p.said.reset(.retain_capacity);
    const a = p.said.allocator();
    var code: Code = .of(d);
    const g: Grid = .of(code.char, all.x - Span.wide);
    cells.heads(code, a, all.x, g);
    const in: Vec2f = .{ .x = all.x, .y = @max(all.y - cells.head_h, 1) };
    code.d = d.within(.{ .x = 0, .y = cells.head_h }, in);
    p.per = g.per;
    p.rows = @trunc(@max(in.y / row_h, 1));
    p.setTop(p.top);
    const area = code.d.area(1, .{}, .{ .x = in.x - Span.wide, .y = in.y });
    const len = p.length();
    if (code.d.scrollbar(0, .{ .x = in.x - Span.wide, .y = 0 }, .{ .x = Span.wide, .y = in.y }, @floatFromInt(p.top), @floatFromInt(p.rows * g.per), @floatFromInt(len))) |to| p.setTop(@trunc(@max(to, 0)));
    p.scroll(p.wheel.take(area.wheel * Span.wheel_rows));
    if (len == 0) return;
    p.mouse(area, g);
    if (p.picked.from != null and code.d.focused() and p.picked.step(code.d, g.per, p.rows, len - 1)) p.setTop(p.picked.reveal(p.top, g.per, p.rows));

    const there = p.bytes();
    const colors = code.d.colors();
    for (0..p.rows + 1) |i| {
        const row = p.top +| i * g.per;
        if (row >= len) break;
        const y = @as(f32, @floatFromInt(i)) * row_h;
        _ = code.say(Grid.pad, y, row_h, colors.dim, Grid.address(a, row));
        for (0..@min(g.per, len - row)) |n| {
            const at = row + n;
            cells.behind(code, g, y, n, at, p.picked, p.as_text);
            // The rest is being read
            if (at >= p.start and at - p.start < there.len) cells.byte(code, a, g, y, n, there[at - p.start], colors.text, null);
        }
    }
}

/// On a row, with the last of them at the end at most.
fn setTop(p: *Bytes, to: usize) void {
    const all = std.mem.alignForward(usize, @min(p.length(), std.math.maxInt(usize) - p.per), p.per);
    p.top = std.mem.alignBackward(usize, @min(to, all -| p.rows * p.per), p.per);
}

fn scroll(p: *Bytes, by: isize) void {
    if (by != 0) p.setTop(Picked.moved(p.top, by * @as(isize, @intCast(p.per)), std.math.maxInt(usize)));
}

fn mouse(p: *Bytes, area: Ui.Area, g: Grid) void {
    if (!area.held) p.edge = .{};
    if (area.pressed or area.right) {
        const over = p.under(area, g);
        if (!area.right or !p.picked.has(over)) {
            p.picked.to(over, area.pressed and area.shift);
            p.as_text = g.onText(area.at.x);
        }
    } else if (area.held) {
        p.scroll(p.edge.take(area.edge / row_h));
        p.picked.to(p.under(area, g), true);
    }
}

/// The byte the mouse is nearest to.
fn under(p: *const Bytes, area: Ui.Area, g: Grid) usize {
    const i = std.math.clamp(@floor(area.at.y / row_h), 0, @as(f32, @floatFromInt(p.rows - 1)));
    return @min(p.top +| @as(usize, @trunc(i)) * g.per +| g.byteAt(area.at.x), p.length() - 1);
}

pub fn hasDetails(_: *Bytes) bool {
    return true;
}

pub fn details(p: *Bytes, ui: Ui.View) void {
    _ = p.detailed.reset(.retain_capacity);
    p.tryDetails(p.detailed.allocator(), ui) catch ui.with(.{ .tone = .danger }).text("Out of memory.");
}

fn tryDetails(p: *Bytes, a: std.mem.Allocator, ui: Ui.View) !void {
    const first = p.picked.first() orelse return ui.with(.{ .tone = .quiet }).text("Select a byte to see its values.");
    const f: Facts = .init(ui, a, p.common, null);
    const n = p.picked.last().? - first +| 1;
    f.say("Selected", .plain, if (n > 1) units.say(a, "0x{X}, {s} bytes", .{ first, units.count(a, n) }) else units.say(a, "0x{X}", .{first}));
    const there = p.bytes();
    if (first < p.start or first - p.start >= there.len) return;
    const from = there[first - p.start ..];
    const as_numbers = f.head("numbers", "As numbers");
    for (numbers.rows) |row| {
        const room = as_numbers.room(row.label);
        for (row.fields, 0..) |field, i| {
            const text = numbers.say(field, from, a);
            const one = room.with(.{ .key = .from(std.mem.asBytes(&i)), .grow = 1 }).row();
            one.with(.{ .cut = true }).text(text);
            if (text.len > 0) one.press(try lib_view.handlers.press(a, Common.copy, .{ p.common, text }));
        }
    }
    const text = for (from[0..@min(from.len, 256)], 0..) |one, i| {
        if (!std.ascii.isPrint(one)) break from[0..i];
    } else from[0..@min(from.len, 256)];
    f.head("is", "Type").say("Text", if (text.len > 0) .plain else .quiet, if (text.len > 0) text else "none");
}

// Actions

fn setTo(p: *Bytes, text: []const u8) void {
    p.to.set(p.common.a, text) catch {};
}

fn go(p: *Bytes, text: []const u8) void {
    p.setTo(text);
    const at = offsetIn(text) orelse return p.problem.set(p.common.a, "Not a valid offset. Try something like 0x1F0 or 496") catch {};
    if (at >= p.length()) return p.problem.set(p.common.a, "That's past the end") catch {};
    p.problem.clear();
    p.picked.to(at, false);
    p.setTop(at -| 4 * p.per);
}

fn offsetIn(text: []const u8) ?usize {
    return std.fmt.parseInt(usize, std.mem.trim(u8, text, " "), 0) catch null;
}

const Does = enum { copy, copy_offset };
const O = @import("../../offers.zig").Offers(Bytes, Does, do);

fn do(p: *Bytes, what: Does) void {
    switch (what) {
        .copy => {
            const first = p.picked.first() orelse return;
            const n = p.picked.last().? - first +| 1;
            if (n > most_copied) return p.problem.set(p.common.a, "Too much to copy as text") catch {};
            const reader = p.reader orelse return;
            if (p.copying) |x| x.drop();
            const x = reader.readAsync(first, n);
            p.copying = if (x.table != null) x else null;
            p.copies_text = p.as_text;
        },
        .copy_offset => {
            var text: [18]u8 = undefined;
            p.common.copy(std.fmt.bufPrint(&text, "0x{X}", .{p.picked.first() orelse return}) catch unreachable);
        },
    }
}

/// Copies it once it's been read.
fn copied(p: *Bytes) !void {
    const blob = try (answered(&p.copying) orelse return);
    defer blob.owner.drop();
    var out: std.Io.Writer.Allocating = .init(p.common.a);
    defer out.deinit();
    if (p.copies_text) {
        for (blob.bytes.slice()) |one| try out.writer.writeByte(if (std.ascii.isPrint(one)) one else '.');
    } else try bytes_.write(&out.writer, blob.bytes.slice());
    p.common.copy(out.written());
}

const tests = struct {
    const testing = std.testing;

    test "read again as what's shown nears the end of what's there" {
        const k = 1 << 10;
        // From its start, and all of a small one
        try testing.expect(covers(0, part, 1000 * k, 0, 4 * k));
        try testing.expect(covers(0, 100, 100, 0, 4 * k));
        try testing.expect(!covers(0, part, null, part - 4 * k, 4 * k));
        try testing.expect(covers(100 * k, part, 1000 * k, 200 * k, 4 * k));
        try testing.expect(!covers(100 * k, part, 1000 * k, 110 * k, 4 * k));
        try testing.expect(!covers(100 * k, part, 1000 * k, 50 * k, 4 * k));
        try testing.expect(!covers(100 * k, part, 1000 * k, 345 * k, 4 * k));
        try testing.expect(covers(800 * k, 200 * k, 1000 * k, 996 * k, 4 * k));
    }

    test offsetIn {
        for ([_][]const u8{ "0x1F0", " 496 ", "1F0" }, [_]?usize{ 496, 496, null }) |text, at| try testing.expectEqual(at, offsetIn(text));
    }
};

test {
    _ = tests;
}
