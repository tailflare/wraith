//! Reads, filters and makes raw input records. Their layout differs under WOW64, where `GetRawInputBuffer` uses 64-bit headers.

const std = @import("std");
const builtin = @import("builtin");
const os = @import("lib_os");
const input = @import("root.zig");
const messages = @import("messages.zig");

const W = input.W;
const Ui = @import("wraith_ui").Wraith.Ui;
const sys = os.sys;
const M = sys.Win32.UI.WindowsAndMessaging;
const Raw = sys.Win32.UI.Input;

pub const mouse_kind = @backingInt(Raw.RID_DEVICE_INFO_TYPE.RIM_TYPEMOUSE);
pub const keyboard_kind = @backingInt(Raw.RID_DEVICE_INFO_TYPE.RIM_TYPEKEYBOARD);
const key_break: u16 = M.RI_KEY_BREAK;
const key_e0: u16 = M.RI_KEY_E0;
const key_e1: u16 = M.RI_KEY_E1;
const wheel_bit: u16 = M.RI_MOUSE_WHEEL;
const hwheel_bit: u16 = M.RI_MOUSE_HWHEEL;
const move_absolute: u16 = 0x01;

/// What either read returns having failed.
pub const failed = std.math.maxInt(u32);

pub const GetData = Raw.GetRawInputData_fn;
pub const GetBuffer = Raw.GetRawInputBuffer_fn;

/// How records are laid out where they're read.
pub const Layout = struct {
    header: usize,

    /// Records in a buffer start on this.
    alignment: usize,

    pub fn keyboardSize(l: Layout) usize {
        return l.header + 16;
    }

    pub fn mouseSize(l: Layout) usize {
        return l.header + 24;
    }
};

const wide: Layout = .{ .header = 24, .alignment = 8 };
/// `GetRawInputData`'s.
pub const native: Layout = if (builtin.cpu.arch == .x86) .{ .header = 16, .alignment = 4 } else wide;
/// Room for the largest record in either layout.
pub const max_size = wide.mouseSize();

/// `GetRawInputBuffer`'s, which is 64-bit's under WOW64.
pub fn bufferLayout() Layout {
    if (builtin.cpu.arch != .x86) return native;
    const Cached = struct {
        var value: os.atomic.Value(u8) = .init(0);
    };
    switch (Cached.value.load(.monotonic)) {
        1 => return native,
        2 => return wide,
        else => {},
    }
    const Threading = sys.Win32.System.Threading;
    var machine: sys.Win32.System.SystemInformation.IMAGE_FILE_MACHINE = undefined;
    const wow = sys.ok(Threading.IsWow64Process2(Threading.GetCurrentProcess(), &machine, null)) and machine != .IMAGE_FILE_MACHINE_UNKNOWN;
    Cached.value.store(if (wow) 2 else 1, .monotonic);
    return if (wow) wide else native;
}

/// A `WM_INPUT`'s record into `buf`, given its lParam.
pub fn read(get: GetData, handle: isize, buf: *align(8) [max_size]u8) ?[]u8 {
    var size: u32 = buf.len;
    const len = get(@fromBackingInt(handle), .RID_INPUT, buf, &size, @intCast(native.header));
    if (len == failed or len < native.header) return null;
    return buf[0..len];
}

pub fn kindOf(record: []const u8) u32 {
    return std.mem.readInt(u32, record[0..4], .little);
}

/// A `GetRawInputBuffer` read's records.
pub const Records = struct {
    data: [*]u8,
    left: u32,
    layout: Layout,
    offset: usize = 0,

    pub fn next(r: *Records) ?[]u8 {
        if (r.left == 0) return null;
        r.left -= 1;
        const len = std.mem.readInt(u32, r.data[r.offset + 4 ..][0..4], .little);
        defer r.offset = std.mem.alignForward(usize, r.offset + len, r.layout.alignment);
        return r.data[r.offset..][0..len];
    }
};

pub const KeyRecord = struct { key: Ui.Key, up: bool };

/// A keyboard record's key, else null.
pub fn keyOf(record: []const u8, l: Layout) ?KeyRecord {
    if (record.len < l.keyboardSize() or kindOf(record) != keyboard_kind) return null;
    const h = l.header;
    const make = std.mem.readInt(u16, record[h..][0..2], .little);
    const flags = std.mem.readInt(u16, record[h + 2 ..][0..2], .little);
    const vk = std.mem.readInt(u16, record[h + 6 ..][0..2], .little);
    const key = messages.keyOfRaw(vk, make, flags & key_e0 != 0) orelse return null;
    return .{ .key = key, .up = flags & key_break != 0 };
}

/// Leaves a keyboard record saying nothing: an unknown key, which games skip.
pub fn blankKey(record: []u8, l: Layout) void {
    std.mem.writeInt(u16, record[l.header..][0..2], 0xFF, .little); // KEYBOARD_OVERRUN_MAKE_CODE
    std.mem.writeInt(u16, record[l.header + 6 ..][0..2], 0xFF, .little);
}

/// What a mouse record says.
pub const MouseRecord = struct {
    /// A bit per `MouseButton`.
    down: u8 = 0,
    up: u8 = 0,
    wheel: f32 = 0,
    hwheel: f32 = 0,

    /// Relative only. Absolute moves are ignored.
    dx: i32 = 0,
    dy: i32 = 0,
};

pub fn mouseOf(record: []const u8, l: Layout) ?MouseRecord {
    if (record.len < l.mouseSize() or kindOf(record) != mouse_kind) return null;
    const h = l.header;
    const flags = std.mem.readInt(u16, record[h..][0..2], .little);
    const buttons = std.mem.readInt(u16, record[h + 4 ..][0..2], .little);
    const data: i16 = @bitCast(std.mem.readInt(u16, record[h + 6 ..][0..2], .little));
    var m: MouseRecord = .{};
    for (0..5) |i| {
        if (buttons & (@as(u16, 1) << @intCast(2 * i)) != 0) m.down |= @as(u8, 1) << @intCast(i);
        if (buttons & (@as(u16, 1) << @intCast(2 * i + 1)) != 0) m.up |= @as(u8, 1) << @intCast(i);
    }
    const turn = @as(f32, @floatFromInt(data)) / 120;
    if (buttons & wheel_bit != 0) m.wheel = turn;
    if (buttons & hwheel_bit != 0) m.hwheel = turn;
    if (flags & move_absolute == 0) {
        m.dx = std.mem.readInt(i32, record[h + 12 ..][0..4], .little);
        m.dy = std.mem.readInt(i32, record[h + 16 ..][0..4], .little);
    }
    return m;
}

/// What to take out of a mouse record.
pub const MouseHide = struct {
    /// A bit per `MouseButton`.
    buttons: u8 = 0,
    wheel: bool = false,
    motion: bool = false,

    pub fn none(h: MouseHide) bool {
        return h.buttons == 0 and !h.wheel and !h.motion;
    }
};

pub fn stripMouse(record: []u8, l: Layout, hide: MouseHide) void {
    if (record.len < l.mouseSize() or kindOf(record) != mouse_kind or hide.none()) return;
    const h = l.header;
    var flags = std.mem.readInt(u16, record[h + 4 ..][0..2], .little);
    for (0..5) |i| if (hide.buttons & (@as(u8, 1) << @intCast(i)) != 0) {
        flags &= ~(@as(u16, 0b11) << @intCast(2 * i));
    };
    if (hide.wheel and flags & (wheel_bit | hwheel_bit) != 0) {
        flags &= ~(wheel_bit | hwheel_bit);
        std.mem.writeInt(u16, record[h + 6 ..][0..2], 0, .little);
    }
    std.mem.writeInt(u16, record[h + 4 ..][0..2], flags, .little);
    const raw = std.mem.readInt(u32, record[h + 8 ..][0..4], .little);
    std.mem.writeInt(u32, record[h + 8 ..][0..4], raw & ~@as(u32, hide.buttons), .little);
    if (hide.motion) {
        // Zero movement, marked relative. An absolute record would jump to 0,0
        std.mem.writeInt(u16, record[h..][0..2], 0, .little);
        @memset(record[h + 12 ..][0..8], 0);
    }
}

/// Keeps the records `keep` says to, packed and aligned. How many are left.
pub fn compact(data: [*]u8, count: u32, l: Layout, ctx: anytype, comptime passes: fn (@TypeOf(ctx), []u8) bool) u32 {
    var records: Records = .{ .data = data, .left = count, .layout = l };
    var write: usize = 0;
    var left: u32 = 0;
    while (records.next()) |record| {
        if (!passes(ctx, record)) continue;
        const at = @intFromPtr(record.ptr) - @intFromPtr(data);
        if (write != at) std.mem.copyForwards(u8, data[write..][0..record.len], record);
        write = std.mem.alignForward(usize, write + record.len, l.alignment);
        left += 1;
    }
    return left;
}

/// A key record's, less its up bit.
pub const Fields = struct { vk: u16 = 0, make: u16 = 0, flags: u16 = 0 };

/// What a reader was last told is held, to release it.
pub const Held = struct {
    keys: input.KeySet = .empty,

    /// Each held key's record fields, for its release.
    fields: input.ForKeys(Fields) = @splat(.{}),

    /// A bit per `MouseButton`.
    buttons: u8 = 0,

    /// From a record about to go to the game.
    pub fn observe(self: *Held, record: []const u8, l: Layout) void {
        if (record.len < l.header) return;
        const h = l.header;
        switch (kindOf(record)) {
            keyboard_kind => {
                const k = keyOf(record, l) orelse return;
                const i = input.keyIndex(k.key);
                self.keys.setValue(i, !k.up);
                if (k.up) return;
                self.fields[i] = .{
                    .vk = std.mem.readInt(u16, record[h + 6 ..][0..2], .little),
                    .make = std.mem.readInt(u16, record[h..][0..2], .little),
                    .flags = std.mem.readInt(u16, record[h + 2 ..][0..2], .little) & (key_e0 | key_e1),
                };
            },
            mouse_kind => {
                const m = mouseOf(record, l) orelse return;
                self.buttons = (self.buttons | m.down) & ~m.up;
            },
            else => {},
        }
    }

    /// Moves `control` into `into` if it's held, to release it.
    pub fn take(self: *Held, control: input.Control, into: *Held) void {
        if (control.asKey()) |k| {
            const i = input.keyIndex(k);
            if (!self.keys.isSet(i)) return;
            self.keys.unset(i);
            into.keys.set(i);
            into.fields[i] = self.fields[i];
        }
        if (control.asMouseButton()) |b| {
            const bit = input.bitOf(b);
            into.buttons |= self.buttons & bit;
            self.buttons &= ~bit;
        }
    }

    pub fn isEmpty(self: *const Held) bool {
        return self.keys.count() == 0 and self.buttons == 0;
    }

    /// Writes the next release record to `out`. Null when there are no more.
    pub fn nextRelease(self: *Held, out: *align(8) [max_size]u8, l: Layout) ?[]const u8 {
        if (self.buttons != 0) {
            const r = out[0..l.mouseSize()];
            writeMouseUp(r, l, self.buttons);
            self.buttons = 0;
            return r;
        }
        const i = self.keys.toggleFirstSet() orelse return null;
        const r = out[0..l.keyboardSize()];
        writeKeyUp(r, l, self.fields[i]);
        return r;
    }

    /// Adds releases after `used` bytes of `buffer` while there's room. Returns how many.
    pub fn appendReleases(self: *Held, buffer: []u8, used: usize, l: Layout) u32 {
        var offset = std.mem.alignForward(usize, used, l.alignment);
        var added: u32 = 0;
        while (true) {
            const needed = if (self.buttons != 0) l.mouseSize() else if (self.keys.count() != 0) l.keyboardSize() else break;
            if (offset + needed > buffer.len) break;
            var record: [max_size]u8 align(8) = undefined;
            const r = self.nextRelease(&record, l).?;
            @memcpy(buffer[offset..][0..r.len], r);
            offset = std.mem.alignForward(usize, offset + r.len, l.alignment);
            added += 1;
        }
        return added;
    }
};

fn writeHeader(out: []u8, kind: u32) void {
    @memset(out, 0);
    std.mem.writeInt(u32, out[0..4], kind, .little);
    std.mem.writeInt(u32, out[4..8], @intCast(out.len), .little);
}

fn writeKeyUp(out: []u8, l: Layout, f: Fields) void {
    writeHeader(out, keyboard_kind);
    const h = l.header;
    std.mem.writeInt(u16, out[h..][0..2], f.make, .little);
    std.mem.writeInt(u16, out[h + 2 ..][0..2], f.flags | key_break, .little);
    std.mem.writeInt(u16, out[h + 6 ..][0..2], f.vk, .little);
    std.mem.writeInt(u32, out[h + 8 ..][0..4], M.WM_KEYUP, .little);
}

fn writeMouseUp(out: []u8, l: Layout, buttons: u8) void {
    writeHeader(out, mouse_kind);
    var up: u16 = 0;
    for (0..5) |i| {
        if (buttons & (@as(u8, 1) << @intCast(i)) != 0) up |= @as(u16, 1) << @intCast(2 * i + 1);
    }
    std.mem.writeInt(u16, out[l.header + 4 ..][0..2], up, .little);
}

const tests = struct {
    const testing = std.testing;
    const layouts = [_]Layout{ wide, .{ .header = 16, .alignment = 4 } };

    fn keyRecord(buf: []u8, l: Layout, vk: u16, make: u16, flags: u16) []u8 {
        const r = buf[0..l.keyboardSize()];
        writeHeader(r, keyboard_kind);
        std.mem.writeInt(u16, r[l.header..][0..2], make, .little);
        std.mem.writeInt(u16, r[l.header + 2 ..][0..2], flags, .little);
        std.mem.writeInt(u16, r[l.header + 6 ..][0..2], vk, .little);
        return r;
    }

    fn mouseRecord(buf: []u8, l: Layout, button_flags: u16, data: u16, dx: i32) []u8 {
        const r = buf[0..l.mouseSize()];
        writeHeader(r, mouse_kind);
        std.mem.writeInt(u16, r[l.header + 4 ..][0..2], button_flags, .little);
        std.mem.writeInt(u16, r[l.header + 6 ..][0..2], data, .little);
        std.mem.writeInt(i32, r[l.header + 12 ..][0..4], dx, .little);
        return r;
    }

    test "keyboard records, and blanking them" {
        for (layouts) |l| {
            var buf: [max_size]u8 align(8) = undefined;
            const r = keyRecord(&buf, l, 0x2D, 0x52, key_e0); // Insert
            try testing.expectEqual(Ui.Key.insert, keyOf(r, l).?.key);
            try testing.expect(!keyOf(r, l).?.up);
            const ctrl = keyRecord(&buf, l, 0x11, 0x1D, key_e0 | key_break);
            try testing.expectEqual(Ui.Key.rightCtrl, keyOf(ctrl, l).?.key);
            try testing.expect(keyOf(ctrl, l).?.up);
            blankKey(ctrl, l);
            try testing.expectEqual(null, keyOf(ctrl, l));
        }
    }

    test "mouse records, stripped by part" {
        for (layouts) |l| {
            var buf: [max_size]u8 align(8) = undefined;
            // Left down, right down and the wheel back a notch, moving 5
            const r = mouseRecord(&buf, l, 0x0001 | 0x0004 | wheel_bit, @bitCast(@as(i16, -120)), 5);
            const m = mouseOf(r, l).?;
            try testing.expectEqual(0b011, m.down);
            try testing.expectEqual(-1, m.wheel);
            try testing.expectEqual(5, m.dx);
            stripMouse(r, l, .{ .buttons = 0b10 });
            try testing.expectEqual(0b001, mouseOf(r, l).?.down);
            stripMouse(r, l, .{ .wheel = true, .motion = true });
            try testing.expectEqual(MouseRecord{ .down = 0b001 }, mouseOf(r, l).?);
        }
    }

    const OnlyKeys = struct {
        fn passes(_: void, record: []u8) bool {
            return kindOf(record) == keyboard_kind;
        }
    };

    test "compacting keeps records aligned" {
        for (layouts) |l| {
            var buf: [256]u8 align(8) = @splat(0);
            var at: usize = 0;
            _ = mouseRecord(buf[at..], l, 1, 0, 1);
            at = std.mem.alignForward(usize, at + l.mouseSize(), l.alignment);
            _ = keyRecord(buf[at..], l, 'A', 0x1E, 0);
            at = std.mem.alignForward(usize, at + l.keyboardSize(), l.alignment);
            _ = mouseRecord(buf[at..], l, 1, 0, 2);
            try testing.expectEqual(1, compact(&buf, 3, l, {}, OnlyKeys.passes));
            try testing.expectEqual(Ui.Key.a, keyOf(buf[0..l.keyboardSize()], l).?.key);
        }
    }

    test "held, and released by record" {
        for (layouts) |l| {
            var held: Held = .{};
            var buf: [max_size]u8 align(8) = undefined;
            held.observe(keyRecord(&buf, l, 'A', 0x1E, key_e0), l);
            held.observe(mouseRecord(&buf, l, 0x0001 | 0x0004, 0, 0), l);
            held.observe(mouseRecord(&buf, l, 0x0008, 0, 0), l); // right up
            try testing.expect(held.keys.isSet(input.keyIndex(.a)) and held.buttons == 0b001);

            var release: Held = .{};
            held.take(.key(.a), &release);
            held.take(.key(.b), &release);
            try testing.expect(held.keys.count() == 0 and held.buttons == 0b001);
            const up = release.nextRelease(&buf, l).?;
            try testing.expectEqual(l.keyboardSize(), up.len);
            try testing.expectEqual(Ui.Key.a, keyOf(up, l).?.key);
            try testing.expect(keyOf(up, l).?.up);
            try testing.expectEqual(null, release.nextRelease(&buf, l));

            // Into a buffer the game's half filled: what doesn't fit waits
            var pending: Held = .{ .buttons = 0b001 };
            pending.keys.set(input.keyIndex(.s));
            pending.keys.set(input.keyIndex(.w));
            var out: [128]u8 align(8) = @splat(0xEE);
            const room = std.mem.alignForward(usize, 30, l.alignment) + l.mouseSize() + l.keyboardSize();
            try testing.expectEqual(2, pending.appendReleases(out[0..room], 30, l));
            try testing.expect(pending.keys.isSet(input.keyIndex(.w)) and pending.buttons == 0);
            try testing.expectEqual(1, pending.appendReleases(&out, 0, l));
            try testing.expect(pending.isEmpty());
        }
    }

    test "the buffer's layout" {
        const l = bufferLayout();
        if (builtin.cpu.arch != .x86) try testing.expectEqual(native, l);
        try testing.expect(l.header == 16 or l.header == 24);
    }
};

test {
    _ = tests;
}
