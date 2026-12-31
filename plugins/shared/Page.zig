//! A panel or document that others link to.

const W = @import("wraith").Wraith;

const Page = @This();

panel: W.DockPanel = .none,

/// For a document about something, or a plugin's panel, which have no `panel` of ours.
about: W.ToolPart = .none,

key: []const u8,

/// Owned by whoever set it.
title: []const u8,
icon: []const u8,
document: bool,
count: ?usize = null,

/// Sets its title, which must last until the next one.
pub fn entitle(p: *Page, title: []const u8) void {
    p.title = title;
    if (p.panel.table != null) p.panel.setTitle(title);
}

pub fn focus(p: *const Page) void {
    if (p.about.table != null) return p.about.focus();
    if (p.panel.table != null) p.panel.focus();
}

pub fn isSeen(p: *const Page) bool {
    return p.panel.table != null and p.panel.isSeen();
}
