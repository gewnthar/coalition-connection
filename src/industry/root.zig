//! Industry (roadmap core 84): what it takes to make a thing from its own blueprint.
//!
//!   by_hand.zig  facts the static data export doesn't carry, each with its date
//!   cost.zig     whole-number arithmetic: amounts after savings, the fee, sums, trips
//!   book.zig     what the pages need of the game's data, in memory at a fixed size
//!   fill.zig     the Postgres job that fills a book
//!   shelf.zig    the book's two copies: pages read one while the other fills
//!   mine.zig     the Postgres job that reads what one person has for the page
//!   planner.zig  the whole chain of one thing, down to the raw materials
//!   tree.zig     the build tree: make or buy for each part, and its places
//!   planets.zig  the planet planners: tiers, factories, and what planets can make
//!   slots.zig    industry slots and planets: what skills allow, what a job holds

pub const by_hand = @import("by_hand.zig");
pub const cost = @import("cost.zig");
pub const book = @import("book.zig");
pub const fill = @import("fill.zig");
pub const shelf = @import("shelf.zig");
pub const mine = @import("mine.zig");
pub const planner = @import("planner.zig");
pub const tree = @import("tree.zig");
pub const planets = @import("planets.zig");
pub const slots = @import("slots.zig");

test {
    _ = by_hand;
    _ = cost;
    _ = book;
    _ = fill;
    _ = shelf;
    _ = mine;
    _ = planner;
    _ = tree;
    _ = planets;
    _ = slots;
}
