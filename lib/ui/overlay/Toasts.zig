//! Toasts stacked in a corner, newest at the edge, each with its own timer. Push, update and dismiss from any thread, draw from one.

const std = @import("std");
const os = @import("lib_os");
const c = @import("lib_imgui").c;
const Ui = @import("wraith_ui").Wraith.Ui;
const icon = @import("../draw/icon.zig");
const paint = @import("../draw/paint.zig");
const Glitch = @import("../draw/Glitch.zig");
const Widgets = @import("../widgets/Widgets.zig");
const window_flags = @import("frame.zig").flags;
const Rect = paint.Rect;
const Shape = paint.Shape;
const fade = paint.fade;
const mix = paint.mix;

const Toasts = @This();

const width = 380;
const away = 24;
const gap = 12;

/// The total width they need, including margins.
pub const across = width + 2 * away;

a: std.mem.Allocator,

/// Over all that follows.
lock: os.sync.Mutex = .{},

/// The first `live` are showing, oldest first. The rest are kept to reuse their memory.
slots: std.ArrayList(Slot) = .empty,
live: usize = 0,

const Slot = struct {
    id: u32 = 0,
    kind: Ui.ToastKind = .info,
    title: std.ArrayList(u8) = .empty,
    text: std.ArrayList(u8) = .empty,
    marked: bool = false,
    mascot: bool = false,
    seconds: f32 = 0,
    progress: ?f32 = null,

    /// Seconds it's been shown, not counting while the mouse is on it.
    age: f32 = 0,

    closing: bool = false,
    glitch: Glitch = .{},
    over: bool = false,

    /// There's room on the screen for it.
    seen: bool = true,

    /// Its top, easing to its place. Null until it's drawn.
    top: ?f32 = null,

    /// How far its bar's filled, following `progress`.
    filled: f32 = 0,

    fn gone(s: *const Slot) bool {
        return s.closing and s.glitch.isGone();
    }

    fn close(s: *Slot) void {
        s.closing = true;
    }

    /// Still in progress, without a known percentage.
    fn waiting(s: *const Slot) bool {
        return s.seconds == 0 and s.kind == .info and s.progress == null;
    }

    fn set(s: *Slot, a: std.mem.Allocator, toast: Ui.Toast) !void {
        const title = toast.title.slice();
        const text = toast.text.slice();
        try s.title.ensureTotalCapacity(a, title.len);
        try s.text.ensureTotalCapacity(a, text.len);
        s.title.clearRetainingCapacity();
        s.title.appendSliceAssumeCapacity(title);
        s.text.clearRetainingCapacity();
        s.text.appendSliceAssumeCapacity(text);
        s.kind = toast.kind;
        s.marked = toast.marked;
        s.mascot = toast.mascot;
        s.seconds = @max(0, toast.seconds);
        s.progress = if (toast.progress.get()) |p| std.math.clamp(p, 0, 1) else null;
    }
};

pub fn init(a: std.mem.Allocator) Toasts {
    return .{ .a = a };
}

pub fn deinit(t: *Toasts) void {
    for (t.slots.items) |*s| {
        s.title.deinit(t.a);
        s.text.deinit(t.a);
    }
    t.slots.deinit(t.a);
}

/// `id` must be unique and not 0. Does nothing if out of memory.
pub fn push(t: *Toasts, id: u32, toast: Ui.Toast) void {
    t.lock.lock();
    defer t.lock.unlock();
    if (t.live == t.slots.items.len) t.slots.append(t.a, .{}) catch return;
    const s = &t.slots.items[t.live];
    s.set(t.a, toast) catch return;
    s.* = .{ .id = id, .kind = s.kind, .title = s.title, .text = s.text, .marked = s.marked, .mascot = s.mascot, .seconds = s.seconds, .progress = s.progress, .filled = s.progress orelse 0 };
    t.live += 1;
}

/// Its time starts again. False once it's gone.
pub fn update(t: *Toasts, id: u32, toast: Ui.Toast) bool {
    t.lock.lock();
    defer t.lock.unlock();
    const s = t.find(id) orelse return false;
    if (s.gone()) return false;
    s.set(t.a, toast) catch return false;
    // Shown in full again, without coming in
    s.age = 0;
    s.glitch = .there;
    s.closing = false;
    return true;
}

/// Fades it out.
pub fn dismiss(t: *Toasts, id: u32) void {
    t.lock.lock();
    defer t.lock.unlock();
    if (t.find(id)) |s| s.close();
}

/// Nothing to draw.
pub fn isEmpty(t: *Toasts) bool {
    t.lock.lock();
    defer t.lock.unlock();
    return t.live == 0;
}

fn find(t: *Toasts, id: u32) ?*Slot {
    if (id == 0) return null;
    for (t.slots.items[0..t.live]) |*s| if (s.id == id) return s;
    return null;
}

fn age(t: *Toasts, dt: f32) void {
    for (t.slots.items[0..t.live]) |*s| {
        if (s.closing or s.seen) s.glitch.step(dt, !s.closing);
        if (s.seen and !s.over and !s.closing) s.age += dt;
        if (s.seconds > 0 and s.age >= s.seconds) s.close();
    }
    // Swapped, not copied, so each slot keeps its memory
    var left: usize = 0;
    for (0..t.live) |i| {
        if (t.slots.items[i].gone()) continue;
        std.mem.swap(Slot, &t.slots.items[left], &t.slots.items[i]);
        left += 1;
    }
    t.live = left;
}

/// The height needed for all of them in a space `wide` across, with margins. Call in a frame of `w`.
pub fn height(t: *Toasts, w: *const Widgets, wide: f32) f32 {
    t.lock.lock();
    defer t.lock.unlock();
    var high: f32 = 2 * away - gap;
    for (t.slots.items[0..t.live]) |*s| high += gap + Look.of(w, s, @min(width, wide - 2 * away)).high;
    return high;
}

/// Call in a frame of `w`, outside any window, to draw them in front, clear of `bar` if there's one.
pub fn draw(t: *Toasts, w: *Widgets, all: Rect, place: Ui.ToastPlace, bar: ?Rect) void {
    t.lock.lock();
    defer t.lock.unlock();
    // Once it's known which are seen
    defer t.age(@min(w.step, 0.25));
    const down = switch (place) {
        .topLeft, .topMiddle, .topRight => true,
        else => false,
    };
    const wide = @min(width, all.w - 2 * away);
    var x = switch (place) {
        .topLeft, .bottomLeft => all.x + away,
        .topMiddle, .bottomMiddle => @round(all.x + (all.w - wide) / 2),
        else => all.right() - away - wide,
    };
    var at = if (down) all.y + away else all.bottom() - away;
    if (bar) |b| if (b.x < x + wide and b.right() > x) {
        if (b.w < b.h) {
            x = if (b.x < all.x + all.w / 2) b.right() + gap else b.x - gap - wide;
        } else if (!down) at = b.y - gap;
    };
    var i = t.live;
    while (i > 0) {
        i -= 1;
        const s = &t.slots.items[i];
        const look: Look = .of(w, s, wide);
        const top = if (down) at else at - look.high;
        s.seen = top >= all.y and top + look.high <= all.bottom();
        // Slides in from its edge, then follows the others as they come and go
        if (s.top) |*now| now.* += (top - now.*) * (1 - @exp(-16 * w.step)) else s.top = if (down) top - 20 else top + 20;
        if (s.seen) look.show(w, s, .{ .x = x, .y = @round(s.top.?), .w = wide, .h = look.high });
        // The ones after it close up as it fades
        const part = if (s.closing) s.glitch.alpha else 1;
        at += (if (down) look.high + gap else -look.high - gap) * part;
    }
}

const Look = struct {
    lit: paint.Color,
    title: paint.Style,
    text: paint.Style,
    block: paint.Block,
    text_h: f32 = 0,
    high: f32,

    /// Where its text starts.
    left: f32,

    const ghost_side = 56;
    const right = 18;
    const top = 15;
    const line_h = 20;

    fn of(w: *const Widgets, s: *const Slot, wide: f32) Look {
        const t = &w.theme.colors;
        const left: f32 = if (s.mascot) 14 + ghost_side + 14 else 20 + 20 + 14;
        var l: Look = .{
            .left = left,
            .lit = if (s.mascot) t.second else switch (s.kind) {
                .success => t.success,
                .warning => t.warn,
                .failure => t.danger,
                else => t.accent,
            },
            .title = w.display(13, 1.5),
            .text = if (s.marked) w.marked(w.body(16).in(t.soft)) else w.body(16).in(t.soft),
            .block = .{ .room = wide - left - right, .fit = .wrap },
            .high = top + 16,
        };
        l.title.caps = true;
        if (s.text.items.len > 0) l.text_h = @ceil(l.text.measure(l.block, s.text.items).y);
        l.high += l.text_h;
        if (s.title.items.len > 0) l.high += line_h + if (l.text_h > 0) @as(f32, 5) else 0;
        if (s.waiting() or s.progress != null) l.high += 14;
        l.high = @max(l.high, @as(f32, if (s.mascot) ghost_side + 16 else top + line_h + 16));
        return l;
    }

    fn show(l: *const Look, w: *Widgets, s: *Slot, r: Rect) void {
        var name: [24]u8 = undefined;
        c.ImGui_SetNextWindowPos(.{ .x = r.x, .y = r.y }, c.ImGuiCond_Always);
        c.ImGui_SetNextWindowSize(.{ .x = r.w, .y = r.h }, c.ImGuiCond_Always);
        c.ImGui_PushStyleVar(c.ImGuiStyleVar_WindowBorderSize, 0);
        defer c.ImGui_PopStyleVar();
        c.ImGui_SetNextWindowViewport(c.ImGui_GetMainViewport().*.ID);
        _ = c.ImGui_Begin(std.fmt.bufPrintSentinel(&name, "Toast {d}", .{s.id}, 0) catch unreachable, null, window_flags | c.ImGuiWindowFlags_NoFocusOnAppearing | c.ImGuiWindowFlags_NoNav);
        defer c.ImGui_End();
        c.wraith_to_front();
        const back = w.p;
        defer w.p = back;
        w.p = w.painter(c.ImGui_GetWindowDrawList().?);
        const p = w.p;
        const mark = p.mark();
        c.ImDrawList_PushClipRectFullScreen(p.list);
        defer {
            c.ImDrawList_PopClipRect(p.list);
            s.glitch.apply(p, mark, r, &w.theme.colors);
        }

        const it = w.item("toast", r, false);
        if (it.clicked) s.close();
        s.over = it.entered != null;
        if (s.progress) |to| s.filled += (to - s.filled) * (1 - @exp(-12 * w.step));
        l.put(w, s, it, r);
    }

    fn put(l: *const Look, w: *Widgets, s: *const Slot, it: Widgets.State, r: Rect) void {
        const t = &w.theme.colors;
        const p = w.p;
        const shape: Shape = .cut(r, 14, 14);
        p.glow(shape.slice(), fade(l.lit, 0.45 + 0.25 * it.hover), 24);
        p.fillShape(shape, fade(t.card, 0.98));
        p.outline(shape, if (s.kind == .failure) t.danger else mix(t.lineOn, t.accent, it.hover), 1);
        p.fill(.{ .x = r.x, .y = r.y, .w = 3, .h = r.h }, l.lit);
        if (s.mascot) w.mascot(.{ .x = r.x + 14 + ghost_side / 2, .y = r.y + r.h / 2 }, ghost_side, .{ .look = .plain, .shadow = false }) else l.sign(w, s, .{ .x = r.x + 20, .y = r.y + top, .w = 20, .h = 20 });

        const x = r.x + l.left;
        const room = r.w - l.left - right;
        var y = r.y + top;
        if (s.title.items.len > 0) {
            var beside = 30 * it.hover;
            if (s.progress) |part| {
                var buf: [8]u8 = undefined;
                const percent = std.fmt.bufPrint(&buf, "{d:.0}%", .{part * 100}) catch unreachable;
                beside = 52;
                p.textIn(w.mono(14).in(fade(l.lit, 1 - it.hover)), .{ .x = x, .y = y, .w = room, .h = line_h }, .right, percent);
            }
            p.textIn(l.title, .{ .x = x, .y = y, .w = room - beside, .h = line_h }, .left, s.title.items);
            y += line_h + 5;
        }
        if (l.text_h > 0) {
            _ = p.block(l.text, x, y, l.block, s.text.items);
            y += l.text_h;
        }
        if (s.waiting() or s.progress != null) l.bar(w, s, .{ .x = x, .y = y + 8, .w = room, .h = 6 });
        if (it.hover > 0) {
            const box: Rect = .{ .x = r.right() - right - 20, .y = r.y + 13, .w = 24, .h = 24 };
            p.fill(box, fade(t.well, it.hover));
            p.outline(.rect(box), fade(t.lineStrong, it.hover), 1);
            w.icon(box, 14, fade(t.text, it.hover), icon.named("x"));
        }
        if (s.seconds > 0 and !s.closing) {
            const part = std.math.clamp(1 - s.age / s.seconds, 0, 1);
            p.fill(.{ .x = r.x + 3, .y = r.bottom() - 2, .w = (r.w - 14 - 3) * part, .h = 2 }, fade(l.lit, 0.7 + 0.3 * it.hover));
        }
    }

    /// Spins while it's in progress.
    fn sign(l: *const Look, w: *const Widgets, s: *const Slot, r: Rect) void {
        if (s.kind == .info and (s.seconds == 0 or s.progress != null)) {
            const from = w.p.mark();
            w.icon(r, 20, l.lit, icon.named("loader-circle"));
            return w.p.tilt(from, .{ .x = r.x + 10, .y = r.y + 10 }, @floatCast(@mod(w.time * 5, std.math.tau)));
        }
        w.icon(r, 20, l.lit, switch (s.kind) {
            .success => icon.named("check"),
            .warning => icon.named("triangle-alert"),
            .failure => icon.named("x"),
            else => icon.named("info"),
        });
    }

    /// How far it is, or a part going across while that isn't known.
    fn bar(_: *const Look, w: *const Widgets, s: *const Slot, r: Rect) void {
        const t = &w.theme.colors;
        const p = w.p;
        p.fill(r, t.well);
        p.outline(.rect(r), t.lineStrong, 1);
        const part: Rect = if (s.progress != null) .{ .x = r.x, .y = r.y, .w = r.w * s.filled, .h = r.h } else part: {
            const at: f32 = @floatCast(@mod(w.time, 1.6) / 1.6);
            const one: Rect = .{ .x = r.x + r.w * (1.3 * at - 0.3), .y = r.y, .w = r.w * 0.3, .h = r.h };
            break :part one.overlap(r);
        };
        if (part.w <= 0) return;
        p.glow(Shape.rect(part).slice(), fade(t.accent, 0.5), 10);
        p.across(part, &.{ .{ .at = 0, .color = t.second }, .{ .at = 1, .color = t.accent } });
    }
};

const tests = struct {
    const testing = std.testing;

    fn textOf(text: []const u8) Ui.Toast {
        return .{ .text = .from(text) };
    }

    test "a toast fades in, waits, fades out and goes, its time stopped under the mouse" {
        var t: Toasts = .init(testing.allocator);
        defer t.deinit();
        const id = 1;
        t.push(id, .{ .text = .from("Hello"), .seconds = 1 });
        t.age(0.5);
        const s = &t.slots.items[0];
        try testing.expectEqual(1, s.glitch.alpha);
        s.over = true;
        t.age(5);
        try testing.expect(!s.closing);
        s.over = false;
        t.age(0.6);
        try testing.expect(s.closing);
        // It was going away, so bring it back
        try testing.expect(t.update(id, textOf("Again")));
        try testing.expectEqual(1, s.glitch.alpha);
        t.dismiss(id);
        t.age(Glitch.out + 0.01);
        try testing.expectEqual(0, t.live);
        try testing.expect(!t.update(id, textOf("Late")));
    }

    test "the mouse doesn't stop a toast halfway through its glitch" {
        var t: Toasts = .init(testing.allocator);
        defer t.deinit();
        t.push(1, textOf("Hello"));
        const s = &t.slots.items[0];
        s.over = true;
        t.age(Glitch.in);
        try testing.expectEqual(Glitch.there, s.glitch);
        try testing.expectEqual(0, s.age);
    }

    test "one kept up till it's updated, as for something still going, then goes as usual" {
        var t: Toasts = .init(testing.allocator);
        defer t.deinit();
        const busy = 1;
        t.push(busy, .{ .text = .from("Saving..."), .seconds = 0 });
        t.push(2, .{ .kind = .warning, .text = .from("Other") });
        t.age(100);
        t.age(Glitch.out + 0.01);
        try testing.expectEqual(1, t.live);
        try testing.expect(t.slots.items[0].waiting());
        try testing.expect(t.update(busy, .{ .kind = .success, .text = .from("Saved."), .seconds = 2 }));
        try testing.expectEqualStrings("Saved.", t.slots.items[0].text.items);
        t.age(2);
        t.age(Glitch.out + 0.01);
        try testing.expectEqual(0, t.live);
        // Its room's used again
        t.push(3, textOf("Again"));
        try testing.expectEqual(2, t.slots.items.len);
        try testing.expect(!t.isEmpty());
    }

    test "those there's no room for wait for it, and a click closes one" {
        const Surface = @import("../surface/Surface.zig");
        var surface: Surface = try .init(testing.allocator, Surface.test_options);
        defer surface.deinit();
        var t: Toasts = .init(testing.allocator);
        defer t.deinit();
        for (1..6) |i| t.push(@intCast(i), .{ .text = .from("Hello"), .seconds = 100 });
        const newest = &t.slots.items[4];
        for (0..40) |i| {
            surface.mouse(.{ .x = 300, .y = 150 });
            if (i == 30 or i == 31) surface.button(.left, i == 30);
            surface.begin(500, 200, 1, 0.02);
            defer surface.end();
            surface.ui.begin();
            t.draw(&surface.ui, .{ .x = 0, .y = 0, .w = 500, .h = 200 }, .bottomRight, null);
            if (i == 29) try testing.expect(!newest.closing);
        }
        try testing.expectEqual(0, t.slots.items[0].age);
        try testing.expect(newest.closing);
    }
};

test {
    _ = tests;
}
