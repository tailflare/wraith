//! Theme colours as `0xRRGGBBAA`, for `Wraith.Ui.Draw`.

/// A game's own.
pub const Palette = struct {
    sun: u32,
    ground: u32,

    const suns = [_]u32{ 0xFF3EA5FF, 0xFF8A3DFF, 0x3DF2FFFF, 0xB266FFFF, 0xFFB547FF, 0x5EEAD4FF, 0xFF5C8AFF, 0x7C5CFFFF, 0xFF7AC2FF };
    const grounds = [_]u32{ 0x1E0F3DFF, 0x2B0F28FF, 0x0E1A3AFF, 0x1A0D33FF, 0x2A1508FF, 0x0B2622FF, 0x260B1CFF, 0x14122EFF, 0x0D2033FF, 0x24100CFF };

    /// Game `id`'s, the same each time, for when it has no picture.
    pub fn of(id: []const u8) Palette {
        const h = hash(id);
        return .{ .sun = suns[h % suns.len], .ground = grounds[(h >> 4) % grounds.len] };
    }
};

/// What a game with no picture looks like is by this.
pub fn hash(id: []const u8) u32 {
    var h: u32 = 0;
    for (id) |c| h = h *% 31 +% c;
    return h;
}

pub const floor = 0xFF8A3DFF;

const parts = @import("lib_ui").parts;
pub const fade = parts.fade;
pub const mix = parts.mix;
