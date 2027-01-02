//! Alerts (roadmap core 72): the kinds a pilot can turn on, their storage and scheduled
//! reads, and what the notifications page shows.
//!
//! Job:
//!   Tell a pilot when something about their characters needs them. Each kind is judged
//!   from data a scheduled background read keeps fresh (src/esi/online_sweep.zig's sweep,
//!   with src/alerts/watch.zig's claim), and each alert is a row the page words.
//!
//! Status: one kind, skill queues, shown on /notifications and, for those who ask, by
//! email (src/alerts/mail.zig, src/alerts/mail_sweep.zig).

const std = @import("std");
const assert = std.debug.assert;

pub const kinds = @import("kinds.zig");
pub const watch = @import("watch.zig");
pub const planets_watch = @import("planets_watch.zig");
pub const contracts_watch = @import("contracts_watch.zig");
pub const projects_watch = @import("projects_watch.zig");
pub const industry_watch = @import("industry_watch.zig");
pub const dens_watch = @import("dens_watch.zig");
pub const stockpiles_watch = @import("stockpiles_watch.zig");
pub const mail = @import("mail.zig");
pub const mail_sweep = @import("mail_sweep.zig");
pub const hook = @import("hook.zig");
pub const hook_sweep = @import("hook_sweep.zig");

comptime {
    assert(kinds.all.len > 0);
    assert(watch.judge_max > 0);
}

test {
    _ = kinds;
    _ = watch;
    _ = planets_watch;
    _ = contracts_watch;
    _ = projects_watch;
    _ = industry_watch;
    _ = dens_watch;
    _ = stockpiles_watch;
    _ = mail;
    _ = mail_sweep;
    _ = hook;
    _ = hook_sweep;
}
