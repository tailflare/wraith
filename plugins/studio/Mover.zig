//! Studio's camera keys, and undoing its changes while closed.

const std = @import("std");
const atomic = @import("lib_atomic");
const wraith = @import("wraith");
const Flight = @import("plugins_shared").Flight;
const Flights = @import("plugins_shared").Flights;
const Studio = @import("wraith_studio").Wraith.Studio;
const W = wraith.Wraith;
const Skry = wraith.Skry;

const Mover = @This();

const io = @import("shared_builtin").io;

api: W.Api,
flights: Flights,
ticks: Skry.Owned = .none,

/// Always active.
reset_key: W.InputContext = .none,

/// Active while flying.
keys: W.InputContext = .none,

/// While closed, its changes are undone.
is_open: atomic.Value(bool) = .init(false),

// Game's thread only

was_open: bool = false,
was_withheld: bool = false,
has_keys: bool = false,

pub fn start(m: *Mover) !void {
    try m.flights.start();
    m.reset_key = m.api.input().context(false);
    m.keys = m.api.input().context(false);
    if (m.reset_key.table == null or m.keys.table == null) return error.Closing;
    _ = try m.reset_key.bindKey(Studio.CameraKeys, "reset", .{ .inTools = false }, .init(m, whenPressed(resetUsed)));
    _ = try m.keys.bindKey(Studio.CameraKeys, "stop", .{ .held = true }, .init(m, whenPressed(stopFlown)));
    _ = try m.keys.bindKey(Studio.CameraKeys, "orbit", .{ .held = true }, .init(m, whenPressed(toggleOrbit)));
    _ = try m.keys.bindKey(Studio.CameraKeys, "previous", .{ .held = true }, .init(m, whenPressed(goBack)));
    m.ticks = m.api.phases().before(W.Update, .init(m, tick));
    if (m.ticks.table == null) return error.Closing;
    m.reset_key.enable(true);
}

pub fn stop(m: *Mover) void {
    inline for (.{ &m.ticks, &m.reset_key, &m.keys }) |x| {
        x.drop();
        x.* = .none;
    }
    m.flights.stop();
}

fn whenPressed(comptime function: fn (*Mover) void) fn (*Mover, W.InputEvent) void {
    return struct {
        fn heard(m: *Mover, e: W.InputEvent) void {
            if (e.what.get()) |what| if (what == .press) function(m);
        }
    }.heard;
}

/// Call when its window opens or closes.
pub fn setOpen(m: *Mover, on: bool) void {
    if (m.is_open.swap(on, .acq_rel) != on and !on) m.flights.parkAll();
}

// Called by the keys

/// The camera of the view last used.
fn resetUsed(m: *Mover) void {
    const camera = camera: {
        m.flights.lock.lockUncancelable(io);
        defer m.flights.lock.unlock(io);
        break :camera m.flights.now().camera() orelse return;
    };
    m.flights.reset(&.{camera});
    m.api.history().step("Reset camera");
}

fn stopFlown(m: *Mover) void {
    m.flights.lock.lockUncancelable(io);
    defer m.flights.lock.unlock(io);
    if (m.flights.flown()) |x| x.park();
}

fn toggleOrbit(m: *Mover) void {
    const has_picks = m.flights.hasPicks();
    const flown: *Flight = flown: {
        m.flights.lock.lockUncancelable(io);
        defer m.flights.lock.unlock(io);
        const x = m.flights.flown() orelse return;
        if (x.orbits()) return x.goFree();
        break :flown x;
    };
    if (has_picks) return m.flights.ask(.{ .flight = flown, .around = .picks });
    _ = m.api.toasts().push(.{ .kind = .info, .title = .from("Nothing to orbit"), .text = .from("Select something to orbit in Studio first.") });
}

fn goBack(m: *Mover) void {
    m.flights.goBack();
}

// On the game's thread

fn tick(m: *Mover) void {
    const has_keys = has: {
        m.flights.lock.lockUncancelable(io);
        defer m.flights.lock.unlock(io);
        break :has m.flights.flown() != null;
    };
    if (has_keys != m.has_keys) m.keys.enable(has_keys);
    m.has_keys = has_keys;
    const is_open = m.is_open.load(.acquire);
    // When closed, moving cameras park first
    if (!is_open and m.flights.isMoving()) return;
    defer m.forgetWithheld(is_open);
    if (is_open == m.was_open) return;
    m.was_open = is_open;
    // Added cameras stay but are off, so their edits have something to be on
    if (is_open) m.api.history().restore() else m.api.history().setAside(&[_]wraith.skry.String{.from("Wraith.AddedCameras")});
}

/// Forgets changes when a plugin closes Studio, like when a photo mode ends.
fn forgetWithheld(m: *Mover, is_open: bool) void {
    const is_withheld = m.api.tools().isWithheld("wraith.studio", "studio");
    if (is_withheld and is_open) return;
    defer m.was_withheld = is_withheld;
    if (!is_withheld or m.was_withheld) return;
    m.api.history().setAside(&.{});
    m.api.history().forgetAside();
    m.api.scene().selection().set(&.{});
}
