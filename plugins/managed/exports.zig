//! A runtime's exports, found by name.

const std = @import("std");
const W = @import("wraith").Wraith;

pub const LoadError = error{ NoModule, MissingExport };

/// Loads `Api`'s exports from `module`, named `prefix` plus the field. Sets `missing` to the first one not found. Optional ones are only in some versions.
pub fn load(comptime Api: type, memory: W.Memory, comptime prefix: []const u8, module: []const u8, missing: *[]const u8) LoadError!Api {
    _ = memory.module(.from(module)).get() catch return error.NoModule;
    var api: Api = undefined;
    const info = @typeInfo(Api).@"struct";
    inline for (info.field_names, info.field_types) |name, T| {
        const at = memory.exported(.from(module), .from(prefix ++ name)).get() catch 0;
        if (@typeInfo(T) == .optional) {
            @field(api, name) = if (at == 0) null else @ptrFromInt(at);
        } else {
            if (at == 0) {
                missing.* = prefix ++ name;
                return error.MissingExport;
            }
            @field(api, name) = @ptrFromInt(at);
        }
    }
    return api;
}

/// The first of `modules` loaded, if any.
pub fn loaded(memory: W.Memory, modules: []const []const u8) ?[]const u8 {
    for (modules) |m| if (memory.module(.from(m)).get()) |_| return m else |_| {};
    return null;
}
