//! Shared by our tools. Each makes its own `Common`.

pub const Common = @import("Common.zig");

// Details and its contents
pub const Abouts = @import("Abouts.zig");
pub const Details = @import("Details.zig");
pub const Page = @import("Page.zig");
pub const Tabs = @import("Tabs.zig");

// Actions on what's in the game
pub const Actions = @import("scene/Actions.zig");
pub const Changes = @import("scene/Changes.zig");
pub const Copying = @import("scene/Copying.zig").Copying;
pub const Components = @import("scene/Components.zig");
pub const Entities = @import("scene/Entities.zig");
pub const NewComponent = @import("scene/NewComponent.zig");
pub const Nodes = @import("scene/Nodes.zig");
pub const pose = @import("scene/pose.zig");

// Cameras and views
pub const CameraViews = @import("camera/Views.zig");
pub const Flight = @import("camera/Flight.zig");
pub const Flights = @import("camera/Flights.zig");
pub const Strip = @import("camera/Strip.zig");

// Posing and animation
pub const Posing = @import("posing/Posing.zig");
pub const Steps = @import("Steps.zig");

// The selection, drawn in the world
pub const Handles = @import("scene/Handles.zig");
pub const Marks = @import("scene/Marks.zig");
pub const gizmo = @import("scene/gizmo.zig");

pub const Facts = @import("Facts.zig");
pub const Ghost = @import("Ghost.zig");
pub const Rows = @import("Rows.zig");
pub const names = @import("names.zig");
pub const offers = @import("offers.zig");
pub const units = @import("units.zig");

pub const disk = @import("disk.zig");
pub const paths = @import("paths.zig");

// Bytes, shown as text
pub const Code = @import("bytes/Code.zig");
pub const Grid = @import("bytes/Grid.zig");
pub const Picked = @import("bytes/Picked.zig");
pub const Span = @import("bytes/Span.zig");
pub const bytes = @import("bytes/bytes.zig");
pub const cells = @import("bytes/cells.zig");
pub const numbers = @import("bytes/numbers.zig");

// The game's assets
pub const AssetViews = @import("assets/views/views.zig");
pub const Animation = @import("assets/Animation.zig");
pub const Items = @import("assets/Items.zig");
pub const Player = @import("assets/Player.zig");
pub const Sound = @import("assets/Sound.zig");
pub const Texture = @import("assets/Texture.zig");
pub const ids = @import("assets/ids.zig");

test {
    @import("std").testing.refAllDecls(@This());
    _ = @import("camera/framing.zig");
    _ = @import("posing/Animations.zig");
    _ = @import("posing/Ik.zig");
}
