//! Email sending (roadmap core 65): the app's mail, sent only through a sending service's
//! HTTPS API, never through a mail server of its own (docs/architecture.md, "Email").
//!
//! Job:
//!   Keep a bounded queue of sealed messages in Postgres and send them through Brevo, a
//!   few at a time, with retries, a daily cap per person and for the install, and nothing
//!   about a recipient in the clear outside the moment a request is written.
//!
//! Inputs:
//!   A caller's message (a kind, a user, a recipient, a subject and a text), queued in the
//!   caller's own statement (queue.zig's `insertText`); the config's mail settings and the
//!   API key's file, at startup.
//!
//! Outputs:
//!   Requests to api.brevo.com through the outgoing pool; rows written back; log lines
//!   naming a kind and a code only.
//!
//! Parts:
//!   message.zig: a message's limits, its layout and its sealing.
//!   queue.zig:   migration 9 and the queue's statements.
//!   brevo.zig:   the request Brevo takes and how its answers read.
//!   sender.zig:  the sweep that claims, sends and writes back.
//!
//! Email is off unless the config names a service: then nothing is queued, no sweep runs
//! and no page offers email.

pub const message = @import("message.zig");
pub const queue = @import("queue.zig");
pub const brevo = @import("brevo.zig");
pub const sender = @import("sender.zig");
pub const unsubscribe = @import("unsubscribe.zig");

pub const Kind = message.Kind;
pub const Message = message.Message;
pub const Sender = sender.Sender;
pub const Topic = unsubscribe.Topic;

/// Which service sends the install's email, from the config.
pub const Service = enum {
    /// Email is off.
    none,
    brevo,
};

test {
    _ = message;
    _ = queue;
    _ = brevo;
    _ = sender;
    _ = unsubscribe;
    _ = @import("sender_test.zig");
}
