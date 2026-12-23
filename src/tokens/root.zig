//! Tokens at rest (roadmap core 38): pilots' ESI refresh tokens, encrypted before they
//! reach the database.
//!
//! Job:
//!   Keep the key file's keys in fixed arrays and seal and open one token at a time with
//!   XChaCha20-Poly1305, bound by its associated data to its character and kind. The key
//!   never leaves this module. See docs/architecture.md, "Tokens at rest".
//!
//! Inputs:
//!   The key file's path, at startup; random bytes from the I/O boundary for nonces; stored
//!   rows, which are outside data.
//!
//! Outputs:
//!   Sealed rows to store, tokens in wiped-after-use buffers, and a named error for each
//!   way a key file or a stored row can be wrong.
//!
//! Limits (src/constants.zig):
//!   token_size_max: the longest token, and the size of every token buffer.
//!   token_keys_max: keys in the key file, the current one and the previous one.
//!
//!   token_sweep_rows_max, token_sweep_interval_ns: the re-encrypt sweep's batches.
//!   token_refreshes_max, token_refresh_request_size_max: refreshes in flight at EVE.
//!
//! The rows live in Postgres (store.zig, migration 2). Before serving, the server checks
//! them against the key file (check.zig); while serving, the re-encrypt sweep moves rows
//! off the previous key (sweep.zig). Before an ESI read, a character's token is refreshed
//! at EVE and the new one sealed (refresh.zig).

const std = @import("std");
const assert = std.debug.assert;
const linux = std.os.linux;

pub const keys = @import("keys.zig");
pub const seal = @import("seal.zig");
pub const store = @import("store.zig");
pub const check = @import("check.zig");
pub const sweep = @import("sweep.zig");
pub const refresh = @import("refresh.zig");

pub const Keys = keys.Keys;
pub const Sealed = seal.Sealed;
pub const Stored = seal.Stored;
pub const Plain = seal.Plain;
pub const Kind = seal.Kind;

pub const DumpError = error{
    /// prctl refused to clear the dumpable flag, or the flag still reads as set.
    DumpableNotCleared,
};

/// Clears the process's dumpable flag, so no core dump or ptrace attach by another
/// unprivileged process can read the keys. Called first in `main`, before any component
/// starts and before the key file is read.
pub fn forbidCoreDumps() DumpError!void {
    const set_rc = linux.prctl(@backingInt(linux.PR.SET_DUMPABLE), 0, 0, 0, 0);
    const set_errno = linux.errno(set_rc);
    if (set_errno != .SUCCESS) {
        std.log.err("prctl(PR_SET_DUMPABLE, 0) failed, errno {d}", .{@backingInt(set_errno)});
        return error.DumpableNotCleared;
    }
    assert(set_rc == 0);
    const get_rc = linux.prctl(@backingInt(linux.PR.GET_DUMPABLE), 0, 0, 0, 0);
    if (linux.errno(get_rc) != .SUCCESS or get_rc != 0) {
        std.log.err("PR_GET_DUMPABLE reads {d} after clearing it", .{get_rc});
        return error.DumpableNotCleared;
    }
    assert(get_rc == 0);
}

test "tokens: after forbidCoreDumps, PR_GET_DUMPABLE reads 0" {
    try forbidCoreDumps();
    const rc = linux.prctl(@backingInt(linux.PR.GET_DUMPABLE), 0, 0, 0, 0);
    try std.testing.expectEqual(@as(usize, 0), rc);
    // Clearing it twice is fine: main may be the second caller in a test binary.
    try forbidCoreDumps();
}

test {
    _ = keys;
    _ = seal;
    _ = store;
    _ = check;
    _ = sweep;
    _ = refresh;
}
