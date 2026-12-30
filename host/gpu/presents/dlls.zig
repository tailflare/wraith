//! Loaded graphics DLLs, and the wrappers among them, like DXVK and ReShade.

const std = @import("std");

const os = @import("lib_os");

/// Graphics APIs' DLLs, and names wrappers load under.
const names = [_][]const u8{
    "ddraw.dll",      "d3d8.dll",      "d3d9.dll",      "d3d10.dll",      "d3d10_1.dll",
    "d3d10core.dll",  "d3d11.dll",     "d3d12.dll",     "dxgi.dll",       "opengl32.dll",
    "vulkan-1.dll",   "ReShade64.dll", "ReShade32.dll", "SpecialK64.dll", "SpecialK32.dll",
    "dxvk_d3d11.dll", "dxvk_dxgi.dll",
};

pub const Known = enum {
    dxvk,
    d3d8to9,
    dgvoodoo,
    reshade,
    special_k,
    wine,
    enb,

    /// In the description or product name, whatever the case.
    const markers = [_]struct { Known, []const u8 }{
        .{ .dxvk, "dxvk" },
        .{ .d3d8to9, "d3d8to9" },
        .{ .dgvoodoo, "dgvoodoo" },
        .{ .reshade, "reshade" },
        .{ .special_k, "special k" },
        .{ .wine, "wine" },
        .{ .enb, "enbseries" },
    };

    pub fn label(k: Known) []const u8 {
        return switch (k) {
            .dxvk => "DXVK",
            .d3d8to9 => "d3d8to9",
            .dgvoodoo => "dgVoodoo",
            .reshade => "ReShade",
            .special_k => "Special K",
            .wine => "Wine",
            .enb => "ENB",
        };
    }

    fn of(info: *const os.version.FileInfo) ?Known {
        for (markers) |m| {
            if (std.ascii.findIgnoreCase(info.description, m[1]) != null) return m[0];
            if (std.ascii.findIgnoreCase(info.product_name, m[1]) != null) return m[0];
        }
        return null;
    }
};

pub const Dll = struct {
    name: []const u8,
    path: []const u8,

    /// From the system folder, so Windows' own unless replaced there.
    system: bool,

    info: ?os.version.FileInfo,
    known: ?Known,

    pub fn replaced(d: *const Dll) bool {
        return !d.system or d.known != null;
    }

    /// What it is, like `dxvk, "DXVK", version 2.4.0.0`.
    pub fn format(d: *const Dll, w: *std.Io.Writer) std.Io.Writer.Error!void {
        if (d.known) |k| try w.print("{t}", .{k}) else try w.writeAll(if (d.system) "Windows'" else "not from Windows");
        const info = d.info orelse return w.writeAll(", no version resource");
        if (d.replaced()) {
            if (info.description.len != 0) try w.print(", \"{s}\"", .{info.description});
            if (info.product_name.len != 0) try w.print(", product \"{s}\"", .{info.product_name});
        }
        if (info.versions) |v| try w.print(", version {f}", .{v.product});
    }
};

pub const Report = struct {
    arena: std.heap.ArenaAllocator,
    dlls: []Dll,

    pub fn deinit(r: *Report) void {
        r.arena.deinit();
        r.* = undefined;
    }

    /// Like `"d3d8.dll"`.
    pub fn find(r: *const Report, name: []const u8) ?*const Dll {
        for (r.dlls) |*d| if (std.ascii.eqlIgnoreCase(d.name, name)) return d;
        return null;
    }

    pub fn has(r: *const Report, known: Known) bool {
        for (r.dlls) |*d| if (d.known == known) return true;
        return false;
    }
};

pub fn scan(allocator: std.mem.Allocator) !Report {
    var arena: std.heap.ArenaAllocator = .init(allocator);
    errdefer arena.deinit();
    const a = arena.allocator();
    var dlls: std.ArrayList(Dll) = .empty;
    for (names) |name| {
        const base = os.module.findBase(name) orelse continue;
        const path = try os.module.pathOf(a, base) orelse continue;
        var info = os.version.fileInfo(a, path) catch null;
        try dlls.append(a, .{
            .name = name,
            .path = path,
            .system = os.module.inSystemTree(path),
            .known = if (info) |*i| Known.of(i) else null,
            .info = info,
        });
    }
    return .{ .arena = arena, .dlls = try dlls.toOwnedSlice(a) };
}

const tests = struct {
    test "finds loaded DLLs" {
        // Loads Windows' d3d9 if nothing has yet.
        _ = try os.module.systemBase("d3d9.dll");
        var report = try scan(std.testing.allocator);
        defer report.deinit();
        const d3d9 = report.find("d3d9.dll").?;
        try std.testing.expect(d3d9.system);
        try std.testing.expect(!d3d9.replaced());
        try std.testing.expect(std.mem.find(u8, d3d9.info.?.company_name, "Microsoft") != null);
        try std.testing.expect(!report.has(.dxvk));
    }

    test "recognizes wrappers" {
        var info: os.version.FileInfo = .{ .description = "d3d8to9 Wrapper", .product_name = "" };
        try std.testing.expectEqual(Known.d3d8to9, Known.of(&info).?);
        info = .{ .description = "", .product_name = "DXVK" };
        try std.testing.expectEqual(Known.dxvk, Known.of(&info).?);
        info = .{ .description = "Direct3D 9 Runtime", .product_name = "Microsoft® Windows® Operating System" };
        try std.testing.expectEqual(null, Known.of(&info));
    }
};

test {
    _ = tests;
}
