//! HTML: server-rendered pages, written into fixed buffers and escaped by default.
//!
//! Job:
//!   Give every page one writer that escapes text and attribute values on the way in, so
//!   names from EVE can't change a page's markup. Pages themselves come with the slices
//!   that serve them.
//!
//! Limits: none of its own; each page renders into a buffer its caller sizes.

pub const render = @import("render.zig");
pub const layout = @import("layout.zig");
pub const Writer = render.Writer;
pub const Markup = render.Markup;
pub const markup = render.markup;

test {
    _ = render;
    _ = layout;
}
