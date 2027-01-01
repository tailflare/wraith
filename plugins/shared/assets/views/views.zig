//! Ways to see an asset, added as plugins add theirs. On the tool's thread.

const std = @import("std");
const wraith = @import("wraith");
const Animated = @import("Animated.zig");
const Bytes = @import("Bytes.zig");
const Contents = @import("Contents.zig");
const Heard = @import("Heard.zig");
const Pictured = @import("Pictured.zig");
const Common = @import("../../Common.zig");
const Written = @import("Written.zig");
const W = wraith.Wraith;
const Skry = wraith.Skry;
const skry = wraith.skry;

const count = 6;

pub const All = [count]Skry.Owned;

pub const Of = struct {
    common: *Common,
    page: W.ToolPage,
    asset: W.Asset,

    /// Null for the whole asset.
    item: ?W.AssetItem,

    /// The items, if all of an asset with several is shown.
    items: []const W.AssetItem,

    pub fn itemId(of: Of) u64 {
        return if (of.item) |x| x.id else 0;
    }

    pub fn hasPicture(of: Of) bool {
        return of.asset.hasPicture and if (of.item) |x| x.hasPicture else of.items.len == 0;
    }

    pub fn hasSound(of: Of) bool {
        return of.asset.hasSound and if (of.item) |x| x.hasSound else of.items.len == 0;
    }

    pub fn hasAnimation(of: Of) bool {
        return of.asset.hasAnimation and if (of.item) |x| x.hasAnimation else of.items.len == 0;
    }

    /// The item whose bytes are read, or null for the whole asset.
    pub fn file(of: Of) ?u64 {
        const x = of.item orelse return null;
        return if (x.fileSize.get() == null) null else x.id;
    }
};

/// Only in the tool `key`, which `common` is of. Drop them once its thread has ended.
pub fn add(common: *Common, key: []const u8) All {
    return .{
        addOne(common, key, "Contents", -40, Contents),
        addOne(common, key, "Picture", -30, Pictured),
        addOne(common, key, "Sound", -20, Heard),
        addOne(common, key, "Animation", -10, Animated),
        addOne(common, key, "Text", 100, Written),
        addOne(common, key, "Hex", 110, Bytes),
    };
}

/// `View.open` takes the page.
fn addOne(common: *Common, key: []const u8, title: []const u8, order: i32, comptime View: type) Skry.Owned {
    return common.api.tools().addAssetView(&.{}, .{ .title = .from(title), .order = order, .tools = .from(&[_]skry.String{.from(key)}) }, .init(common, struct {
        fn open(s: *Common, page: W.ToolPage, part: W.ShownAsset) W.ToolView {
            return (tryOpen(s, page, part) catch null) orelse {
                page.drop();
                return .none;
            };
        }

        fn tryOpen(s: *Common, page: W.ToolPage, part: W.ShownAsset) !?W.ToolView {
            const all = s.api.assets().get(&[_]u32{part.number});
            if (all.len == 0) return null;
            const of: Of = .{ .common = s, .page = page, .asset = all[0], .item = part.item.get(), .items = part.items.slice() };
            if (!View.has(of)) return null;
            const v = try s.a.create(View);
            errdefer s.a.destroy(v);
            try v.open(of);
            return .from(v);
        }
    }.open));
}
