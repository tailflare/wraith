//! Memory, this process's or another's: modules, protection, patterns, signatures and locations.

const std = @import("std");

const os_memory = @import("lib_os").memory;

pub const pattern = @import("pattern.zig");
pub const insn = @import("host_asm").insn;
pub const scans = @import("scans.zig");
pub const refs = @import("refs.zig");
pub const functions = @import("functions.zig");
pub const classes = @import("classes.zig");
pub const originals = @import("originals.zig");
pub const CodeSource = originals.CodeSource;
pub const Sources = originals.Sources;
pub const CodeSnapshot = @import("CodeSnapshot.zig");
pub const DiskImage = @import("DiskImage.zig");
pub const Exe = @import("Exe.zig");
pub const Memory = @import("Memory.zig");
pub const probe = @import("probe.zig");
pub const Symbols = @import("Symbols.zig");

/// Values found in memory, then fewer of them.
pub const Search = @import("Search.zig");

pub const values = @import("values.zig");
pub const Sig = @import("Sig.zig");

/// Makes signatures for addresses.
pub const sig_maker = @import("sig_maker.zig");

pub const Location = @import("Location.zig");
pub const Message = @import("host_asm").Message;

/// Pointer chasing where each step carries the first error.
pub const Address = @import("Address.zig");

pub const Module = @import("Module.zig");

/// A span of memory to signature scan.
pub const Range = @import("Range.zig");

/// RWX pages for code we write.
pub const pages = @import("pages.zig");

/// What's used in the game's memory, and whose it is.
pub const claims = @import("claims.zig");

/// Unused padding in a module's code.
pub const caves = @import("caves.zig");

/// Where a hook's relay and stub go: a cave, near pages or far.
pub const Placement = @import("Placement.zig");

pub const isReadable = os_memory.isReadable;
pub const Protection = os_memory.Protection;

/// Returns the first page's old protection.
pub const protect = os_memory.protect;

test {
    std.testing.refAllDecls(@This());
    _ = sig_maker;
    _ = probe;
    _ = Search;
    _ = values;
    _ = Location;
    _ = pages;
    _ = caves;
    _ = claims;
    _ = Placement;
}
