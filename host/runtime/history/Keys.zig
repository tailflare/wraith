//! The undo and redo keys. They only take the key when there's something to undo.

const wraith = @import("wraith");
const W = wraith.Wraith;

const Keys = @This();

api: W.Api,
undo: One = .{},
redo: One = .{},

const One = struct {
    keys: W.InputContext = .none,
    on: bool = false,

    fn follow(x: *One, any: bool) void {
        if (x.on == any) return;
        x.on = any;
        x.keys.enable(any);
    }
};

/// Don't move it until `stop`, which must be called even if this fails.
pub fn start(k: *Keys) !void {
    const input = k.api.input();
    k.undo.keys = input.context(true);
    k.redo.keys = input.context(true);
    if (k.undo.keys.table == null or k.redo.keys.table == null) return error.Closing;
    _ = try k.undo.keys.bindKey(.from("Wraith.HistorySettings.undo"), .{ .undoes = true }, .init(k, undoPressed)).get();
    _ = try k.redo.keys.bindKey(.from("Wraith.HistorySettings.redo"), .{ .undoes = true }, .init(k, redoPressed)).get();
}

/// Each frame.
pub fn follow(k: *Keys) void {
    const history = k.api.history();
    k.undo.follow(history.undoes().optional() != null);
    k.redo.follow(history.redoes().optional() != null);
}

pub fn stop(k: *Keys) void {
    for ([_]*One{ &k.undo, &k.redo }) |x| if (x.keys.table != null) x.keys.drop();
}

fn undoPressed(k: *Keys, e: W.InputEvent) void {
    if (e.what.get()) |what| if (what == .press) k.api.history().undo();
}

fn redoPressed(k: *Keys, e: W.InputEvent) void {
    if (e.what.get()) |what| if (what == .press) k.api.history().redo();
}
