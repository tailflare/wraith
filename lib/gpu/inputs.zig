//! What a vertex shader reads, as each graphics API is told, from the shader's reflection and a vertex's own type.

const std = @import("std");
const Vk = @import("vulkan").Vulkan;
const root = @import("root.zig");

const Input = root.shaders.Input;

/// `Element`s for `inputs`, each a field of `T`.
pub fn d3d(comptime Element: type, comptime T: type, comptime inputs: []const Input) [inputs.len]Element {
    const all = comptime all: {
        var out: [inputs.len]Element = undefined;
        for (inputs, &out) |i, *to| to.* = .{ .SemanticName = i.semantic, .SemanticIndex = i.index, .Format = @field(@FieldType(Element, "Format"), "DXGI_FORMAT_" ++ formatOf(T, i, "FLOAT")), .AlignedByteOffset = @offsetOf(T, i.field) };
        break :all out;
    };
    return all;
}

const Attribute = Vk.VkVertexInputAttributeDescription;

/// As `d3d`.
pub fn vulkan(comptime T: type, comptime inputs: []const Input) [inputs.len]Attribute {
    const all = comptime all: {
        var out: [inputs.len]Attribute = undefined;
        for (inputs, &out) |i, *to| to.* = .{ .location = i.location, .format = @field(@FieldType(Attribute, "format"), "VK_FORMAT_" ++ formatOf(T, i, "SFLOAT")), .offset = @offsetOf(T, i.field) };
        break :all out;
    };
    return all;
}

/// Like `R8G8B8A8_UNORM`. `float` is what the API calls those.
fn formatOf(comptime T: type, comptime i: Input, comptime float: []const u8) []const u8 {
    const Field = @FieldType(T, i.field);
    const len, const Of = switch (@typeInfo(Field)) {
        .array => |x| .{ x.len, x.child },
        else => .{ 1, Field },
    };
    const kind = switch (@typeInfo(Of)) {
        .float => float,
        .int => |x| (if (x.signedness == .signed) "S" else "U") ++ if (i.is_float) "NORM" else "INT",
        else => @compileError("a vertex can't have " ++ @typeName(Field)),
    };
    var out: []const u8 = "";
    for ("RGBA"[0..len]) |channel| out = out ++ std.fmt.comptimePrint("{c}{d}", .{ channel, @bitSizeOf(Of) });
    return out ++ "_" ++ kind;
}

const tests = struct {
    test "formats are named by what's in memory and what the shader reads" {
        const V = extern struct { at: [3]f32, color: [4]u8, bones: [4]u8, normal: [2]i16, one: i32 };
        const cases = [_]struct { []const u8, bool, []const u8 }{
            .{ "at", true, "R32G32B32_FLOAT" },
            .{ "color", true, "R8G8B8A8_UNORM" },
            .{ "bones", false, "R8G8B8A8_UINT" },
            .{ "normal", true, "R16G16_SNORM" },
            .{ "one", false, "R32_SINT" },
        };
        inline for (cases) |c| try std.testing.expectEqualStrings(c[2], comptime formatOf(V, .{ .field = c[0], .semantic = "", .index = 0, .location = 0, .is_float = c[1] }, "FLOAT"));
    }
};

test {
    _ = tests;
}
