//! Alerts (roadmap core 72): the kinds a pilot can turn on, their storage and scheduled
//! reads, and what the notifications page shows.
//!
//! Job:
//!   Tell a pilot when something about their characters needs them. Each kind is judged
//!   from data a scheduled background read keeps fresh (src/esi/online_sweep.zig's sweep,
//!   with src/alerts/watch.zig's claim), and each alert is a row the page words.
//!
//! Status: one kind, skill queues, shown on /notifications. Email is a later slice.

const std = @import("std");
const assert = std.debug.assert;

pub const kinds = @import("kinds.zig");
pub const watch = @import("watch.zig");

comptime {
    assert(kinds.all.len > 0);
    assert(watch.judge_max > 0);
}

test {
    _ = kinds;
    _ = watch;
}
