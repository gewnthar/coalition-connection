//! The name sweep (roadmap core 59): keeps EVE's names for the IDs a pilot's characters'
//! rows use, from ESI's POST /universe/names.
//!
//! Job:
//!   Every `names_sweep_interval_ns`, while no batch is out, read up to `names_ids_max`
//!   due IDs from eve_names, longest due first (an ID is added there, due at once, by the
//!   statement that stores the row using it; read again `names_due_s` on), and ask ESI about all
//!   of them in one background request. A good answer is stored in one statement. An ID
//!   left out of it, or found bad by halving a refused batch, keeps any name stored and is
//!   asked about again in `names_retry_s`. The batching and halving are
//!   src/esi/id_sweep.zig's, shared with the affiliation sweep; this file says what is
//!   asked and how often.
//!
//! Limits (src/constants.zig):
//!   names_ids_max, names_sweep_interval_ns, names_failure_wait_ns, names_requests_max.

const std = @import("std");
const assert = std.debug.assert;
const constants = @import("../constants.zig");
const names = @import("names.zig");
const id_sweep = @import("id_sweep.zig");
const affiliation_sweep = @import("affiliation_sweep.zig");
const character_reads = @import("character_reads.zig");

/// The tag the sweep's ESI requests carry, by which the loop hands their answers back.
pub const esi_tag: u64 = 0x4a3e;

/// What the sweep asks about: IDs, by POST /universe/names.
pub const Kind = struct {
    pub const Item = names.Name;
    pub const route = .names;
    pub const esi_tag = 0x4a3e;
    pub const ids_max = names.ids_max;
    pub const id_max = names.id_max;
    pub const interval_ns = constants.names_sweep_interval_ns;
    pub const failure_wait_ns = constants.names_failure_wait_ns;
    pub const requests_max = constants.names_requests_max;
    pub const parse = names.parse;
};

comptime {
    assert(Kind.esi_tag == esi_tag);
    assert(esi_tag != affiliation_sweep.esi_tag);
    assert(!character_reads.isEsiTag(esi_tag));
}

pub const ids_max = Kind.ids_max;
pub const interval_ns = Kind.interval_ns;
pub const failure_wait_ns = Kind.failure_wait_ns;
pub const requests_max = Kind.requests_max;
pub const Job = id_sweep.JobOf(names.Name, ids_max);
pub const Answer = id_sweep.AnswerOf(names.Name);
pub const StoreError = id_sweep.StoreError;
pub const Phase = id_sweep.Phase;
pub const Counts = id_sweep.Counts;

pub fn Sweep(comptime Store: type, comptime Esi: type) type {
    return id_sweep.Sweep(Kind, Store, Esi);
}
