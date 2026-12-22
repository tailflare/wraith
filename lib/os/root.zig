//! OS helpers on skry-libs' Win32: libraries, COM, time, locks, threads, fibers, memory, modules, pipes, paths, the registry, Credential Manager, processes and more.

pub const sys = @import("sys.zig");
pub const Library = @import("Library.zig");
pub const com = @import("com.zig");
pub const time = @import("time.zig");
pub const sync = @import("sync.zig");
pub const thread = @import("thread.zig");
pub const fiber = @import("fiber.zig");
/// Freezing the other threads while code changes.
pub const freeze = @import("freeze.zig");

pub const memory = @import("memory.zig");
pub const module = @import("module.zig");
pub const symbols = @import("symbols.zig");
pub const Mapped = @import("Mapped.zig");
pub const Loads = @import("Loads.zig");
pub const user = @import("user.zig");
pub const pipe = @import("pipe.zig");
pub const path = @import("path.zig");
pub const folder = @import("folder.zig");
pub const registry = @import("registry.zig");
pub const credentials = @import("credentials.zig");
pub const pc = @import("pc.zig");
pub const shell = @import("shell.zig");
pub const clipboard = @import("clipboard.zig");
pub const process = @import("process.zig");
pub const Console = @import("Console.zig");
pub const version = @import("version.zig");
pub const drivers = @import("drivers.zig");
pub const dump = @import("dump.zig");
pub const Watch = @import("Watch.zig");

/// `lib_atomic`, for what takes `lib_os` alone.
pub const atomic = @import("lib_atomic");

test {
    _ = sys;
    _ = Library;
    _ = com;
    _ = time;
    _ = sync;
    _ = thread;
    _ = fiber;
    _ = freeze;
    _ = memory;
    _ = module;
    _ = symbols;
    _ = Mapped;
    _ = Loads;
    _ = user;
    _ = pipe;
    _ = path;
    _ = folder;
    _ = registry;
    _ = credentials;
    _ = pc;
    _ = shell;
    _ = process;
    _ = Console;
    _ = version;
    _ = drivers;
    _ = dump;
    _ = Watch;
}
