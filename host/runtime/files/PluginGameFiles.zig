//! `Wraith.GameFiles` for one plugin.

const std = @import("std");
const wraith = @import("wraith");
const rt = @import("skry_rt_zig");
const FileOffers = @import("FileOffers.zig");
const Files = @import("Files.zig");
const PluginAssets = @import("../assets/PluginAssets.zig");
const GameFiles = @import("GameFiles.zig");
const W = wraith.Wraith;
const Skry = wraith.Skry;
const skry = wraith.skry;

const PluginGameFiles = @This();

/// Its plugin's, for its paths and whose it is.
files: *Files,

/// Null in tests.
seen: ?*GameFiles,

pub fn isHooked(p: *PluginGameFiles) bool {
    return if (p.seen) |g| g.isHooked() else false;
}

pub fn list(p: *PluginGameFiles) skry.ConstSlice(W.GameFile) {
    return if (p.seen) |g| g.list() else .empty;
}

pub fn activity(p: *PluginGameFiles) skry.ConstSlice(W.FileActivity) {
    return if (p.seen) |g| g.activity() else .empty;
}

pub fn replace(p: *PluginGameFiles, path: []const u8, with: W.FileAnswer) Skry.Owned {
    const s, const by = p.hooked() catch |err| {
        FileOffers.dropAnswer(with);
        return p.failed(path, err);
    };
    return s.offers.replace(p.files, by, path, with) catch |err| p.failed(path, err);
}

pub fn intercept(p: *PluginGameFiles, filter: W.FileFilter, answer: FileOffers.Answer) Skry.Owned {
    return p.interceptOn(filter, answer, false);
}

pub fn interceptUnsafe(p: *PluginGameFiles, filter: W.FileFilter, answer: FileOffers.Answer) Skry.Owned {
    return p.interceptOn(filter, answer, true);
}

/// Gives the game what replaces `source`'s assets as it opens their files.
pub fn replaceAssets(p: *PluginGameFiles, source: *PluginAssets.Source, files: W.AssetFiles) Skry.Owned {
    const s, const by = p.hooked() catch |err| return p.failed("assets", err);
    return s.offers.replaceAssets(p.files, by, source, files) catch |err| p.failed("assets", err);
}

fn interceptOn(p: *PluginGameFiles, filter: W.FileFilter, answer: FileOffers.Answer, here: bool) Skry.Owned {
    const s, const by = p.hooked() catch |err| {
        answer.drop();
        return p.failed("files", err);
    };
    return s.offers.intercept(p.files, by, filter, answer, here) catch |err| p.failed("files", err);
}

fn hooked(p: *PluginGameFiles) !struct { *GameFiles.State, skry.String } {
    const s = (if (p.seen) |g| g.state else null) orelse return error.NotHooked;
    return .{ s, try s.record.keep(p.files.id) };
}

fn failed(p: *PluginGameFiles, what: []const u8, err: anyerror) Skry.Owned {
    p.files.things.?.say("can't replace {s}: {s}", .{ what, if (err == error.NotHooked) "Wraith can't see the game's files" else rt.explanation(p.files.tasks.runtime, err) });
    return .none;
}
