//! The hosts the app may call out to (roadmap core 7): EVE's, and nothing else.
//!
//! A request names its host by this enum, never by a string, so no input can point an
//! outgoing connection anywhere else. The certificate must be issued for the same name.

const std = @import("std");
const assert = std.debug.assert;

pub const Host = enum {
    /// EVE SSO: the login code exchange and the signing keys.
    login,
    /// ESI, EVE's API.
    esi,

    pub fn name(host: Host) []const u8 {
        const text = switch (host) {
            .login => "login.eveonline.com",
            .esi => "esi.evetech.net",
        };
        return text;
    }
};

comptime {
    // The allow list itself: every name is under one of EVE's domains.
    for (std.enums.values(Host)) |host| {
        const text = host.name();
        assert(std.mem.endsWith(u8, text, ".eveonline.com") or std.mem.endsWith(u8, text, ".evetech.net"));
    }
}

test "hosts: every host is one of EVE's" {
    for (std.enums.values(Host)) |host| {
        const text = host.name();
        try std.testing.expect(std.mem.endsWith(u8, text, ".eveonline.com") or
            std.mem.endsWith(u8, text, ".evetech.net"));
    }
    try std.testing.expectEqualStrings("login.eveonline.com", Host.login.name());
    try std.testing.expectEqualStrings("esi.evetech.net", Host.esi.name());
}
