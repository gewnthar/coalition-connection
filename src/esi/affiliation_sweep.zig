//! The affiliation sweep (roadmap core 26): keeps each linked character's corporation,
//! alliance and faction from ESI, about once an hour.
//!
//! Job:
//!   Every `affiliation_sweep_interval_ns`, while no batch is out, read up to
//!   `esi_affiliation_ids_max` characters that are due, longest waiting first, and ask ESI
//!   about all of them in one background request on the ESI queue. A good answer is
//!   stored in one statement; a character missing from it keeps what was stored and is due
//!   again in `affiliation_retry_s`.
//!
//!   One bad ID makes ESI refuse the whole batch with a 400 or a 404. The sweep then asks
//!   again in halves, one request at a time, until the bad one is alone; that one keeps what
//!   was stored and is due again in `affiliation_retry_s`. A batch makes at most
//!   `affiliation_requests_max` requests; any character not settled by then stays due.
//!   Every other failure (no answer, a 5xx after the queue's retries, an answer that can't
//!   be read, a refused job) changes nothing, and the sweep waits
//!   `affiliation_failure_wait_ns`. Nothing is held across a restart: whatever was out
//!   stays due.
//!
//! The batching and halving are src/esi/id_sweep.zig's, shared with the name sweep; this
//! file says what is asked and how often. Generic over the store and the ESI queue, as
//! that file says, so the simulator drives the same code against a model database and a
//! scripted ESI.
//!
//! Inputs:
//!   The monotonic time; the store's results; ESI answers (untrusted, parsed with named
//!   errors).
//!
//! Outputs:
//!   Store jobs; ESI requests; `counts`.
//!
//! Limits (src/constants.zig):
//!   esi_affiliation_ids_max, affiliation_sweep_interval_ns, affiliation_failure_wait_ns,
//!   affiliation_requests_max.

const std = @import("std");
const assert = std.debug.assert;
const constants = @import("../constants.zig");
const affiliation = @import("affiliation.zig");
const id_sweep = @import("id_sweep.zig");

pub const ids_max = affiliation.ids_max;
pub const interval_ns = constants.affiliation_sweep_interval_ns;
pub const failure_wait_ns = constants.affiliation_failure_wait_ns;
pub const requests_max = constants.affiliation_requests_max;

/// The tag the sweep's ESI requests carry, by which the loop hands their answers back.
pub const esi_tag: u64 = 0xaff1;

/// What the sweep asks about: characters, by POST /characters/affiliation.
pub const Kind = struct {
    pub const Item = affiliation.Affiliation;
    pub const route = .affiliation;
    pub const esi_tag = 0xaff1;
    pub const ids_max = affiliation.ids_max;
    pub const id_max = affiliation.id_max;
    pub const interval_ns = constants.affiliation_sweep_interval_ns;
    pub const failure_wait_ns = constants.affiliation_failure_wait_ns;
    pub const requests_max = constants.affiliation_requests_max;
    pub const parse = affiliation.parse;
};

comptime {
    assert(Kind.esi_tag == esi_tag);
}

pub const Job = id_sweep.JobOf(affiliation.Affiliation, ids_max);
pub const Answer = id_sweep.AnswerOf(affiliation.Affiliation);
pub const StoreError = id_sweep.StoreError;
pub const Phase = id_sweep.Phase;
pub const Counts = id_sweep.Counts;

pub fn Sweep(comptime Store: type, comptime Esi: type) type {
    return id_sweep.Sweep(Kind, Store, Esi);
}
