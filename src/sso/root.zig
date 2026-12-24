//! EVE SSO login, mains and alts.
//!
//! Job:
//!   Log a user in through EVE SSO (OAuth 2.0 authorization code flow) and verify the
//!   returned token before trusting any claim in it.
//!   Link characters to a user: one main, any number of alts up to the limit, and detect a
//!   character that changed hands (its owner hash changed) so it is unlinked.
//!
//! Inputs:
//!   SSO callbacks (code and state), tokens from EVE's token endpoint, signing keys.
//!
//! Outputs:
//!   A session for the user; character links; stored refresh tokens for the ESI client.
//!
//! Limits (src/constants.zig):
//!   characters_per_user_max
//!   characters_max
//!   users_max
//!
//! Parts:
//!   authorize.zig: the authorization redirect, with state and PKCE (roadmap core 17).
//!   jwt.zig: the access token's signature and claim checks (roadmap core 19).
//!   json.zig: the bounded JSON reader jwt.zig reads the token's header and claims with.
//!   keys.zig: EVE's signing keys, cached, and when to fetch them again (roadmap core 19).
//!   token_endpoint.zig: requests to EVE's token endpoint and the checks on its replies.
//!
//! Status: the redirect and the token checks are built, and the login routes that use them
//! (/login, the callback and its token exchange) are in src/live/login.zig; storing tokens
//! and character links are still to come (docs/roadmap.md, core milestone, SSO slices).

const std = @import("std");
const assert = std.debug.assert;
const constants = @import("../constants.zig");

pub const authorize = @import("authorize.zig");
pub const jwt = @import("jwt.zig");
pub const json = @import("json.zig");
pub const keys = @import("keys.zig");
pub const token_endpoint = @import("token_endpoint.zig");
pub const scopes = @import("scopes.zig");
/// Fixed keys and tokens, for the JWT tests and its fuzz target.
pub const jwt_vectors = @import("jwt_vectors.zig");

comptime {
    assert(constants.characters_per_user_max <= constants.characters_max);
    assert(constants.users_max <= constants.characters_max);
}

test {
    _ = authorize;
    _ = jwt;
    _ = json;
    _ = keys;
    _ = token_endpoint;
    _ = scopes;
}

test "sso: stub compiles and its limits are set" {
    try std.testing.expect(constants.characters_per_user_max > 0);
    try std.testing.expect(constants.characters_max > 0);
    try std.testing.expect(constants.users_max > 0);
}
