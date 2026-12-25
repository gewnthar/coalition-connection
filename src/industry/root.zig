//! Industry (roadmap core 84): what it takes to make a thing from its own blueprint.
//!
//!   by_hand.zig  facts the static data export doesn't carry, each with its date
//!   cost.zig     whole-number arithmetic: amounts after savings, the fee, sums, trips
//!   book.zig     what the pages need of the game's data, in memory at a fixed size

pub const by_hand = @import("by_hand.zig");
pub const cost = @import("cost.zig");
pub const book = @import("book.zig");

test {
    _ = by_hand;
    _ = cost;
    _ = book;
}
