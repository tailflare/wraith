//! The assembler box over the selected instructions. Checks the code as it's typed, whether it fits, and completes names.

const std = @import("std");
const fixed = @import("lib_view").keys.fixed;
const lib_view = @import("lib_view");
const rt = @import("skry_rt_zig");
const wraith = @import("wraith");
const Shared = @import("../../Shared.zig");
const bytes_ = @import("../../places/bytes.zig");
const units = @import("../../units.zig");
const Ui = @import("wraith_ui").Wraith.Ui;
const skry = wraith.skry;
const Text = lib_view.Text;

const Asm = @This();

shared: *Shared,

/// The instructions being replaced, or null if it isn't open.
over: ?struct { address: usize, bytes: []const u8, editor: Ui.Editor } = null,

/// What it makes, and why it makes nothing, else empty.
made: std.ArrayList(u8) = .empty,
problem: Text = .{},

const Completions = wraith.Skry.Promise(skry.Slice(Ui.Completion));

/// A shorter word's in too many.
const least_word = 2;

pub fn init(shared: *Shared) Asm {
    return .{ .shared = shared };
}

pub fn deinit(x: *Asm) void {
    x.stop();
    x.made.deinit(x.shared.a);
    x.problem.deinit();
}

/// Over the `size` bytes at `address`, starting as `text`. It stays where it is from here.
pub fn start(x: *Asm, address: usize, size: usize, text: []const u8) !void {
    x.stop();
    const a = x.shared.a;
    const bytes = try a.alloc(u8, size);
    errdefer a.free(bytes);
    try x.shared.api.memory().read(address, .from(bytes)).check();
    const editor = x.shared.api.editors().make(.{ .text = .from(text), .language = .from("asm") });
    if (editor.table == null) return error.Closing;
    const end: u32 = @intCast(text.len);
    editor.select(.{ .start = end, .end = end });
    x.over = .{ .address = address, .bytes = bytes, .editor = editor };
    x.assemble();
}

pub fn stop(x: *Asm) void {
    const o = x.over orelse return;
    x.shared.a.free(o.bytes);
    o.editor.drop();
    x.over = null;
}

/// Valid until the next call.
fn source(x: *const Asm) []const u8 {
    return std.mem.trim(u8, x.over.?.editor.text().slice(), " \t\r\n");
}

fn typed(x: *Asm, _: bool) void {
    x.assemble();
}

fn assemble(x: *Asm) void {
    const a = x.shared.a;
    x.made.clearRetainingCapacity();
    x.problem.clear();
    const code = x.source();
    if (code.len == 0) return;
    if (x.shared.api.code().assemble(.from(code), x.over.?.address).get()) |bytes| {
        x.made.appendSlice(a, bytes.slice()) catch {};
    } else |err| x.problem.set(a, x.shared.why(err)) catch {};
}

/// Replaces the old bytes, if they're still there.
fn apply(x: *Asm) void {
    const o = x.over orelse return;
    const code = x.source();
    if (code.len == 0) return;
    if (x.shared.patches.writeAsm(o.address, o.bytes.len, code, o.bytes)) x.stop() else |err| x.problem.set(x.shared.a, x.shared.why(err)) catch {};
}

/// Goes in the Inspector, while asm is being written.
pub fn build(x: *Asm, a: std.mem.Allocator, ui: Ui.View) void {
    const o = x.over orelse return;
    const head = ui.row();
    head.with(.{ .tone = .soft, .cut = true, .grow = 1 }).text(.from(units.say(a, "Asm over {d} bytes at {X}", .{ o.bytes.len, o.address })));
    head.with(.{ .tip = .from("Escape") }).button(.from("Cancel"), .init(x, stop));
    head.with(.{ .tone = .main, .enabled = x.made.items.len > 0, .tip = .from(lib_view.keys.tipped(a, "Overwrites the instructions. Restore original undoes it", x.shared.keys.panel.now.enter.slice()) catch "") }).button(.from("Apply"), .init(x, apply));

    const does = ui.editor(o.editor, 300);
    does.changed(.init(x, typed));
    does.completes(.init(x, completes));
    x.about(ui, a, o.bytes.len);
    ui.with(.{ .enabled = x.made.items.len > 0 }).command(.from("Apply"), x.shared.keys.panel.now.enter, .init(x, apply));
    ui.command(.from("Cancel"), fixed("Escape"), .init(x, stop));
}

/// What it makes, or why it doesn't.
fn about(x: *const Asm, ui: Ui.View, a: std.mem.Allocator, room: usize) void {
    if (x.problem.get().len > 0) return ui.with(.{ .tone = .danger }).text(.from(x.problem.get()));
    const n = x.made.items.len;
    if (n == 0) return;
    ui.text(.from(units.say(a, "Bytes: {s}", .{bytes_.say(a, x.made.items) catch ""})));
    if (n > room) return ui.with(.{ .tone = .warning }).text(.from(units.say(a, "Needs {d} bytes but only {d} fit, so it'll jump to new code.", .{ n, room })));
    ui.with(.{ .tone = .soft }).text(.from(if (n == room) "Fits exactly." else units.say(a, "Fits in {d} of {d} bytes. The rest is filled with nops.", .{ n, room })));
}

/// The game's names with the word in them, and where each is.
fn completes(x: *Asm, text: skry.String, caret: u32) Completions {
    const from, const to = lib_view.names.around(text.slice(), caret);
    if (to - from < least_word) return .none;
    const pair = rt.make(x.shared.api.runtime(), Completions) catch return .none;
    const all: []Ui.Completion = x.named(text.slice()[from..to], rt.holding(&pair.resolver)) catch &.{};
    rt.resolve(pair.resolver, skry.Slice(Ui.Completion).from(all));
    return pair.promise;
}

fn named(x: *const Asm, word: []const u8, a: std.mem.Allocator) ![]Ui.Completion {
    const all = x.shared.api.addresses().list(.from(word)).slice();
    const out = try a.alloc(Ui.Completion, all.len);
    for (out, all) |*to, *one| to.* = .{
        .text = .from(try a.dupe(u8, one.name.slice())),
        .detail = if (one.address.get()) |at| .from(try std.fmt.allocPrint(a, "{X}", .{at})) else .empty,
    };
    return out;
}
