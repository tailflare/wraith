//! `Wraith.Clipboard`, over `lib_os`'s, for a plugin's `Things`.

const std = @import("std");
const os = @import("lib_os");
const images = @import("lib_images");
const usage = @import("lib_usage");
const wraith = @import("wraith");
const rt = @import("skry_rt_zig");
const Answers = @import("../game/Answers.zig");
const Images = @import("../graphics/Images.zig");
const jobs = @import("../jobs.zig");
const Things = @import("../Things.zig");
const W = wraith.Wraith;
const Skry = wraith.Skry;
const skry = wraith.skry;

const Allocator = std.mem.Allocator;
const Error = W.ClipboardError.Error;
const gpa = usage.heap.named("clipboard");

const Text = skry.Result(W.ClipboardError, skry.String);
const Picture = skry.Result(W.ClipboardError, W.Image);

pub const Api = opaque {
    fn things(c: *Api) *Things {
        return @ptrCast(@alignCast(c));
    }

    pub fn text(c: *Api) Text {
        const a = Answers.fresh() catch |err| return .from(explained(c.things(), err));
        const there: ?[]const u8 = os.clipboard.textAlloc(a) catch |err| return .from(explained(c.things(), err));
        return .from(skry.String.from(there));
    }

    pub fn setText(c: *Api, to: []const u8) W.ClipboardError {
        os.clipboard.setText(gpa, to) catch |err| return .from(explained(c.things(), err));
        return @fromBackingInt(0);
    }

    pub fn image(c: *Api) Skry.Promise(Picture) {
        return jobs.start(c.things().tasks, Picture, null, .{c.things()}, struct {
            fn run(t: *Things, _: Allocator) Picture {
                const file = (os.clipboard.pictureAlloc(gpa) catch |err| return .from(explained(t, err))) orelse return .from(W.Image.none);
                defer gpa.free(file);
                const given = Images.decoded(t, file, null).get() catch return .from(explained(t, error.Unsupported));
                return .from(given);
            }
        }.run);
    }

    pub fn setImage(c: *Api, what: W.ImageInfo, pixels: []const u8) Skry.Promise(W.ClipboardError) {
        return jobs.start(c.things().tasks, W.ClipboardError, null, .{ c.things(), what, pixels }, struct {
            fn run(t: *Things, as: W.ImageInfo, bytes: []const u8, _: Allocator) W.ClipboardError {
                put(t, as, bytes) catch |err| return .from(explained(t, err));
                return @fromBackingInt(0);
            }
        }.run);
    }
};

/// Its first level.
fn put(t: *Things, what: W.ImageInfo, pixels: []const u8) !void {
    const given = try images.convert(gpa, t.tasks.fibers.io(), (try Images.known(what, pixels)).side(0), .b8g8r8a8_unorm);
    defer gpa.free(given.pixels);
    return os.clipboard.setPicture(given.width, given.height, given.pixels[0 .. @as(usize, given.width) * given.height * 4]);
}

fn explained(t: *Things, err: anyerror) Error {
    const r = t.tasks.runtime;
    return switch (err) {
        error.Busy => rt.explain(r, error.Busy, "another program is using the clipboard", .{}),
        error.OutOfMemory => rt.explain(r, error.Failed, "out of memory", .{}),
        error.Unreadable => rt.explain(r, error.Failed, "it has fewer pixels than its size needs", .{}),
        error.Unsupported => rt.explain(r, error.Failed, "unsupported format", .{}),
        else => rt.explain(r, error.Failed, "{t}", .{err}),
    };
}

const tests = struct {
    const testing = std.testing;
    const Harness = @import("../Harness.zig");

    test "text and a picture go on the clipboard and come back" {
        const io = testing.io;
        var h: Harness = undefined;
        try h.init(true);
        defer h.deinit();
        const c: W.Clipboard = .from(@as(*Api, @ptrCast(&h.plugins[0].things)));
        const said = "a\u{e9}\u{1F600}";
        try c.setText(said);
        try testing.expectEqualStrings(said, (try c.text()));

        const pixels = [_]u8{ 255, 0, 0, 255, 0, 0, 255, 128 };
        try rt.await(io, c.setImage(.{ .size = .{ .width = 1, .height = 2 }, .format = .r8g8b8a8_unorm }, &pixels));
        try testing.expectEqual(0, (try c.text()).len);
        const image = try rt.await(io, c.image());
        defer image.drop();
        try testing.expectEqualSlices(u8, &pixels, image.pixels());
    }
};

test {
    _ = tests;
}
