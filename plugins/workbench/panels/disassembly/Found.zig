//! Searches the game's code for references to the selected address, or makes its signature. Cancelled when the selection moves.

const std = @import("std");
const wraith = @import("wraith");
const Shared = @import("../../Shared.zig");
const W = wraith.Wraith;
const skry = wraith.skry;
const lib_view = @import("lib_view");
const answered = lib_view.answered;
const Text = lib_view.Text;

const Found = @This();

shared: *Shared,
at: usize = 0,
references: std.ArrayList(usize) = .empty,

/// Empty if it has none, once it's been looked for.
signature: Text = .{},
looking: struct { references: State = .no, signature: State = .no } = .{},

/// Why one couldn't be, else empty.
problem: Text = .{},
pointing: Promise(References) = .none,
signing: Promise(Signature) = .none,

pub const State = enum { no, going, done };

const References = skry.ConstSlice(usize);
const Signature = skry.Opt(W.Signature);

fn Promise(comptime T: type) type {
    return wraith.Skry.Promise(skry.Result(W.CodeError, T));
}

pub fn deinit(f: *Found) void {
    f.letGo();
    f.references.deinit(f.shared.a);
    f.signature.deinit();
    f.problem.deinit();
}

fn letGo(f: *Found) void {
    if (f.pointing.table != null) _ = f.pointing.cancel();
    if (f.signing.table != null) _ = f.signing.cancel();
    f.pointing = .none;
    f.signing = .none;
}

/// Sets the address to look up.
pub fn of(f: *Found, address: usize) void {
    if (f.at == address) return;
    f.letGo();
    f.at = address;
    f.looking = .{};
    f.references.clearRetainingCapacity();
    f.signature.clear();
    f.problem.clear();
}

pub fn findReferences(f: *Found, address: usize) void {
    f.of(address);
    if (f.looking.references == .going) return;
    f.problem.clear();
    f.pointing = f.shared.api.code().references(address, std.math.maxInt(u32));
    f.looking.references = if (f.pointing.table == null) .no else .going;
}

pub fn makeSignature(f: *Found, address: usize) void {
    f.of(address);
    if (f.looking.signature == .going) return;
    f.problem.clear();
    f.signing = f.shared.api.code().signature(address);
    f.looking.signature = if (f.signing.table == null) .no else .going;
}

/// Takes the results. Call once a frame.
pub fn take(f: *Found) void {
    const a = f.shared.a;
    if (answered(&f.pointing)) |got| {
        f.looking.references = .done;
        if (got) |all| {
            f.references.clearRetainingCapacity();
            f.references.appendSlice(a, all) catch {};
        } else |err| {
            f.looking.references = .no;
            f.problem.set(a, f.shared.why(err)) catch {};
        }
    }
    if (answered(&f.signing)) |got| {
        f.looking.signature = .done;
        if (got) |found| {
            f.signature.set(a, if (found) |one| one.location.slice() else "") catch {};
        } else |err| {
            f.looking.signature = .no;
            f.problem.set(a, f.shared.why(err)) catch {};
        }
    }
}
