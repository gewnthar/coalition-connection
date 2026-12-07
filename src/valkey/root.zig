//! Valkey: the wire protocol the storage component speaks to Valkey.
//!
//! Job:
//!   Encode commands and decode replies (RESP3) over fixed buffers. Connections, AUTH and
//!   the commands sessions and queues use come in later slices.
//!
//! Limits (src/constants.zig):
//!   valkey_message_size_max, valkey_command_arguments_max, valkey_reply_values_max,
//!   valkey_reply_depth_max, valkey_line_size_max.

pub const resp3 = @import("resp3.zig");

test {
    _ = resp3;
}
