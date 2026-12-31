//! The bar above a memory view: Back, Forward, the address, and live or original code.

const std = @import("std");
const lib_view = @import("lib_view");
const Shared = @import("../Shared.zig");
const units = @import("plugins_shared").units;
const Ui = @import("wraith_ui").Wraith.Ui;
const skry = @import("wraith").skry;
const W = @import("wraith").Wraith;
const Vec2f = @import("wraith_math").Wraith.Math.Vec2f;
const Text = lib_view.Text;

const AddressBar = @This();

shared: *Shared,
text: Text = .{},

/// Why the last typed isn't anywhere, else empty.
problem: Text = .{},

/// The history, and the position in it.
been: std.ArrayList(usize) = .empty,
at: usize = 0,
source: W.CodeSource = .live,

/// Focuses its box, and how many times it has.
asking: bool = false,
asked: u32 = 0,

/// Where it's been told to go since it was last drawn.
to: ?usize = null,

/// At its end.
more: ?More = null,

/// Extra controls for the toolbar, with memory that lasts until the next build.
pub const More = struct {
    ctx: *anyopaque,
    func: *const fn (ctx: *anyopaque, a: std.mem.Allocator, ui: Ui.View) error{OutOfMemory}!void,
};

const sources = [_]skry.String{ .from("Live"), .from("Memory snapshot"), .from("Disk snapshot") };

pub fn deinit(b: *AddressBar) void {
    b.text.deinit();
    b.problem.deinit();
    b.been.deinit(b.shared.a);
}

/// Adds it to the history, and drops anything ahead.
pub fn visit(b: *AddressBar, address: usize) void {
    if (b.been.items.len == 0 or b.been.items[b.at] != address) {
        if (b.been.items.len > 0) b.been.shrinkRetainingCapacity(b.at + 1);
        // Out of memory, it can't be gone back to
        if (b.been.append(b.shared.a, address)) b.at = b.been.items.len - 1 else |_| {}
    }
    b.say(address);
}

fn say(b: *AddressBar, address: usize) void {
    var buf: [18]u8 = undefined;
    b.text.set(b.shared.a, std.fmt.bufPrint(&buf, "0x{X}", .{address}) catch unreachable) catch {};
    b.problem.clear();
}

fn goBack(b: *AddressBar, to: usize) usize {
    b.at = to;
    b.say(b.been.items[to]);
    return b.been.items[to];
}

/// Where it's been told to go since this was last asked.
pub fn went(b: *AddressBar) ?usize {
    defer b.to = null;
    return b.to;
}

/// In the toolbar `t`, with what's wrong at the top of `ui`, a column without gaps.
pub fn build(b: *AddressBar, a: std.mem.Allocator, ui: Ui.View, t: Ui.View) !void {
    t.with(.{ .key = .from("back"), .tone = .quiet, .icon = .from("chevron-left"), .enabled = b.canBack(), .marked = true, .tip = .from(lib_view.keys.tipped(a, "Back", b.shared.keys.panel.now.back.slice()) catch "") }).button("", .init(b, back));
    t.with(.{ .key = .from("forward"), .tone = .quiet, .icon = .from("chevron-right"), .enabled = b.canForward(), .marked = true, .tip = .from(lib_view.keys.tipped(a, "Forward", b.shared.keys.panel.now.forward.slice()) catch "") }).button("", .init(b, forward));
    t.with(.{ .key = .from(std.mem.asBytes(&b.asked)), .grow = 1, .on = b.asking }).field("An address, game.exe+0x1234, a name or [pointer]+8", b.text.get(), .init(b, setText), .init(b, entered), .init(b, typed));
    t.with(.{ .key = .from("source"), .width = 130 }).choice("", &sources, @intCast(@backingInt(b.source)), .init(b, setSource));
    if (b.more) |x| try x.func(x.ctx, a, t);
    if (b.problem.get().len == 0) return;
    const problem = ui.with(.{ .key = .from("problem"), .padding = 3 }).row();
    problem.backdrop(.from(drawProblem));
    problem.with(.{ .tone = .danger, .cut = true, .grow = 1 }).text(b.problem.get());
}

fn drawProblem(d: Ui.Draw, size: Vec2f) void {
    d.rect(.{}, size, d.colors().dangerBg, 0, 0);
}

fn back(b: *AddressBar) void {
    if (b.canBack()) b.to = b.goBack(b.at - 1);
}

fn forward(b: *AddressBar) void {
    if (b.canForward()) b.to = b.goBack(b.at + 1);
}

fn setText(b: *AddressBar, to: []const u8) void {
    b.text.set(b.shared.a, to) catch {};
}

fn entered(b: *AddressBar, to: []const u8) void {
    b.setText(to);
    const address = b.find() orelse return;
    b.visit(address);
    b.to = address;
}

fn typed(b: *AddressBar, _: bool) void {
    b.asking = false;
}

fn setSource(b: *AddressBar, to: u32) void {
    b.source = @fromBackingInt(@intCast(to));
}

fn ask(b: *AddressBar) void {
    b.asking = true;
    b.asked +%= 1;
}

/// Looks up the typed text, or shows the problem and returns null.
fn find(b: *AddressBar) ?usize {
    const text = std.mem.trim(u8, b.text.get(), " \t");
    if (text.len == 0) return null;
    if (bare(text)) |address| return address;
    return b.shared.api.addresses().find(text, &.{}) catch |err| {
        b.complain("", err);
        return null;
    };
}

/// Parses an address like in the rows, in hex without `0x`.
pub fn bare(text: []const u8) ?usize {
    if (!std.ascii.isDigit(text[0])) return null;
    return std.fmt.parseInt(usize, text, 16) catch null;
}

/// Shows an error after `what`, until it next goes somewhere.
pub fn complain(b: *AddressBar, what: []const u8, err: anyerror) void {
    const said = std.mem.concat(b.shared.a, u8, &.{ what, b.shared.why(err) }) catch return;
    defer b.shared.a.free(said);
    b.problem.set(b.shared.a, said) catch {};
}

fn canBack(b: *const AddressBar) bool {
    return b.at > 0;
}

fn canForward(b: *const AddressBar) bool {
    return b.at + 1 < b.been.items.len;
}

pub fn commands(b: *AddressBar, ui: Ui.View) void {
    ui.command("Go to address", b.shared.keys.panel.now.goTo.slice(), .init(b, ask));
    ui.with(.{ .enabled = b.canBack() }).command("Back", b.shared.keys.panel.now.back.slice(), .init(b, back));
    ui.with(.{ .enabled = b.canForward() }).command("Forward", b.shared.keys.panel.now.forward.slice(), .init(b, forward));
}

const tests = struct {
    test bare {
        const testing = std.testing;
        try testing.expectEqual(0x7FF7CA, bare("7FF7CA"));
        try testing.expectEqual(0x1000, bare("1000"));
        for ([_][]const u8{ "0x1000", "add", "1000+8", "game.exe" }) |text| try testing.expectEqual(null, bare(text));
    }

    test "Back and Forward go over what's been visited, and a visit forgets what was ahead" {
        const testing = std.testing;
        var shared: Shared = undefined;
        shared.a = testing.allocator;
        var b: AddressBar = .{ .shared = &shared };
        defer b.deinit();
        for ([_]usize{ 0x1000, 0x2000, 0x2000, 0x3000 }) |address| b.visit(address);
        try testing.expectEqual(3, b.been.items.len);
        try testing.expectEqual(0x2000, b.goBack(b.at - 1));
        try testing.expect(b.canForward());
        b.visit(0x4000);
        try testing.expectEqualSlices(usize, &.{ 0x1000, 0x2000, 0x4000 }, b.been.items);
        try testing.expectEqualStrings("0x4000", b.text.get());
        try testing.expect(!b.canForward());
    }
};

test {
    _ = tests;
}
