//! Saves the game's next frame to the player's Pictures and the clipboard, and shows a toast.

const std = @import("std");
const atomic = @import("lib_atomic");
const wraith = @import("wraith");
const rt = @import("skry_rt_zig");
const Shell = @import("wraith_shell").Wraith.Shell;
const Ui = @import("wraith_ui").Wraith.Ui;
const W = wraith.Wraith;
const names = @import("shared_screenshots");

const Screenshots = @This();

/// Each one blocks its thread.
const io = std.Io.Threaded.global_single_threaded.io();

/// How long the game has to show a frame.
const frame_ms = 2000;

/// Frames that can still show the HUD after hiding it: one queued and one already started.
const still_shown = 2;

const title = "Screenshot";

a: std.mem.Allocator,
api: W.Api,
group: W.TaskGroup = .none,

/// One's being taken or saved.
busy: atomic.Value(bool) = .init(false),

/// Don't move it after this, as its tasks point at it.
pub fn start(s: *Screenshots) error{Closing}!void {
    s.group = s.api.tasks().group();
    if (s.group.table == null) return error.Closing;
}

/// In a task. One being saved is first.
pub fn stop(s: *Screenshots) void {
    if (s.group.table != null) s.group.drop();
    s.group = .none;
}

/// Any thread.
pub fn take(s: *Screenshots) void {
    if (s.busy.swap(true, .acquire)) {
        _ = s.api.toasts().push(.{ .title = .from(title), .text = .from("Still saving the last one."), .seconds = 2 });
        return;
    }
    if (!s.group.start(.init(s, run))) s.busy.store(false, .release);
}

fn run(s: *Screenshots) void {
    defer s.busy.store(false, .release);
    s.api.tasks().blocking(.init(s, takeOne));
}

fn takeOne(s: *Screenshots) void {
    var arena: std.heap.ArenaAllocator = .init(s.a);
    defer arena.deinit();
    const a = arena.allocator();
    const want = s.api.settings().of(Shell.Screenshots).get();
    // It only exists until this task gets something else
    const folder = a.dupe(u8, names.folderOf(want.folder.slice())) catch return;
    const image = s.captured(&want) catch |err| return s.tell(0, .{ .kind = .failure, .text = s.why(err) });
    defer image.drop();
    // Shown after the capture, so it's never in one
    const toast = s.api.toasts().push(.{ .title = .from(title), .text = .from("Saving..."), .seconds = 0 });
    s.tell(toast, s.save(a, image, folder, &want) catch |err| .{ .kind = .failure, .text = s.why(err) });
}

fn captured(s: *Screenshots, want: *const Shell.Screenshots) !W.Image {
    const huds = s.api.scene().components(W.HideHud);
    if (!want.hideHud or !huds.isApplied()) return s.next(want);
    // Driven, so it's no step to undo, and one the player has set is there after
    const hud = huds.drive(W.game_entity);
    if (hud.table == null) return error.Closing;
    defer hud.drop();
    hud.set(.from(W.HideHud{}));
    s.api.tasks().timeout(.init(s, letShow), frame_ms).check() catch |err| return if (err == error.TimedOut) error.NoFrames else err;
    return s.next(want);
}

/// Waits out the frames that may have the HUD still.
fn letShow(s: *Screenshots) void {
    for (0..still_shown) |_| s.api.tasks().enter(W.DrawUi, .after).check() catch return;
}

fn next(s: *Screenshots, want: *const Shell.Screenshots) !W.Image {
    const within: std.Io.Timeout = .{ .duration = .{ .raw = .fromMilliseconds(frame_ms), .clock = .awake } };
    const result = rt.awaitFor(io, s.api.graphics().capture(!want.hideOverlay), within) catch |err| return if (err == error.Timeout) error.NoFrames else err;
    return result.get();
}

const Said = struct {
    kind: Ui.ToastKind,
    text: []const u8,
};

/// Each part of it whether or not the others can be, and all at once.
fn save(s: *Screenshots, a: std.mem.Allocator, image: W.Image, folder: []const u8, want: *const Shell.Screenshots) !Said {
    const files = s.api.files();
    var wrong: std.ArrayList(u8) = .empty;
    const path = try s.pathIn(a, folder);
    const png = try std.mem.concat(a, u8, &.{ path, ".png" });
    const exr = try std.mem.concat(a, u8, &.{ path, ".exr" });

    const with_exr = want.exr and image.info().colorSpace != .srgb;
    const linear: @TypeOf(image.encode(.exr)) = if (with_exr) image.encode(.exr) else .none;
    // Tone mapped once, for both that need it
    const flat = made: {
        errdefer if (with_exr) linear.drop();
        break :made try (try rt.await(io, image.convert(.b8g8r8a8_unorm))).get();
    };
    defer flat.drop();
    const small = flat.encode(.png);
    if (want.copies) s.copy(flat) catch |err| try wrong.print(a, "Couldn't copy it: {s}\n", .{s.why(err)});
    const saved = write(files, small, png);
    const failed: ?[]const u8 = if (saved) null else |err| try a.dupe(u8, s.why(err));
    var also: []const u8 = "";
    if (with_exr) {
        if (write(files, linear, exr)) {
            also = " and an EXR";
        } else |err| try wrong.print(a, "Couldn't save the EXR: {s}\n", .{s.why(err)});
    }
    if (failed) |why_not| return .{ .kind = .failure, .text = try std.fmt.allocPrint(a, "Couldn't save it: {s}\n{s}", .{ why_not, wrong.items }) };
    const full = try a.dupe(u8, (try files.fullPath(.pictures, .from(png)).get()).slice());
    return .{
        .kind = if (wrong.items.len > 0) .warning else .success,
        .text = std.mem.trimEnd(u8, try std.fmt.allocPrint(a, "Saved {s}{s}\n{s}", .{ full, also, wrong.items }), "\n"),
    };
}

/// The next file's path in `folder`, without an extension.
fn pathIn(s: *Screenshots, a: std.mem.Allocator, folder: []const u8) ![]const u8 {
    const about = s.api.about();
    const game = if (about.install.get()) |i| i.name.slice() else "";
    const what = try a.dupe(u8, if (game.len > 0) game else std.fs.path.stem(about.exe.slice()));
    const at = s.api.time().date();
    var n: u32 = 1;
    while (true) : (n += 1) {
        const path = try std.fs.path.join(a, &.{ folder, try names.nameOf(a, what, at, n) });
        // Another taken in the same second
        const there = try rt.await(io, s.api.files().info(.pictures, .from(try std.mem.concat(a, u8, &.{ path, ".png" }))));
        _ = there.get() catch return path;
    }
}

fn write(files: W.Files, encoding: anytype, path: []const u8) !void {
    const file = try (try rt.await(io, encoding)).get();
    defer file.owner.drop();
    try (try rt.await(io, files.write(.pictures, .from(path), file.bytes))).check();
}

fn copy(s: *Screenshots, image: W.Image) !void {
    try (try rt.await(io, s.api.clipboard().setImage(image.info(), image.pixels()))).check();
}

/// Why the last call failed with `err`, valid until the next call.
fn why(s: *const Screenshots, err: anyerror) []const u8 {
    const said = rt.explanation(s.api.runtime(), err);
    if (said.len > 0) return said;
    return if (err == error.NoFrames) "No frame to take yet." else @errorName(err);
}

/// In place of the toast `id` is, if it's still there.
fn tell(s: *const Screenshots, id: u32, said: Said) void {
    if (said.kind != .success) std.log.warn("screenshot: {s}", .{said.text});
    const toast: Ui.Toast = .{ .kind = said.kind, .title = .from(title), .text = .from(said.text) };
    if (id == 0 or !s.api.toasts().update(id, toast)) _ = s.api.toasts().push(toast);
}
