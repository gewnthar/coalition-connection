//! Sessions: who is logged in, and the logins still waiting for EVE.
//!
//! Job:
//!   Give each logged-in user a session in Valkey, named by an opaque random ID in a
//!   Secure, HttpOnly, SameSite=Lax cookie, that ends at logout or when its expiry passes;
//!   and keep each login's state and PKCE verifier in Valkey under a short expiry until
//!   EVE's callback claims them, once. Both build Valkey commands and read their replies;
//!   neither does I/O.
//!
//! Parts:
//!   session.zig: session IDs, their keys, commands and cookies (roadmap core 21).
//!   login_wait.zig: the login's state and verifier between redirect and callback.
//!
//! Limits (src/constants.zig):
//!   session_lifetime_seconds, login_wait_seconds.

pub const session = @import("session.zig");
pub const login_wait = @import("login_wait.zig");

test {
    _ = session;
    _ = login_wait;
}
