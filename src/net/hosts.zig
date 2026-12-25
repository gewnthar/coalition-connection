//! The hosts the app may call out to (roadmap core 7, core 65 and core 70): EVE's, its
//! static data's, the mail service's and Discord's, and nothing else.
//!
//! A request names its host by this enum, never by a string, so no input can point an
//! outgoing connection anywhere else. The certificate must be issued for the same name.
//! Every host is added on purpose: the compile-time check below lists the exact names.

const std = @import("std");
const assert = std.debug.assert;

pub const Host = enum {
    /// EVE SSO: the login code exchange and the signing keys.
    login,
    /// ESI, EVE's API.
    esi,
    /// Brevo's HTTPS API, which sends the app's email (src/mail/).
    brevo,
    /// CCP's static data export (src/sde/).
    sde,
    /// Discord's webhooks, which post a person's alerts to a channel of theirs
    /// (src/alerts/hook.zig). A pasted address may name another of Discord's hosts; the
    /// app always posts here.
    discord,

    pub fn name(host: Host) []const u8 {
        const text = switch (host) {
            .login => "login.eveonline.com",
            .esi => "esi.evetech.net",
            .brevo => "api.brevo.com",
            .sde => "sde.evetech.net",
            .discord => "discord.com",
        };
        return text;
    }
};

/// The allow list itself, name by name. A new host is added here and to `Host` together.
const allowed = [_][]const u8{ "login.eveonline.com", "esi.evetech.net", "api.brevo.com", "sde.evetech.net", "discord.com" };

comptime {
    assert(std.enums.values(Host).len == allowed.len);
    for (std.enums.values(Host), allowed) |host, text| {
        assert(std.mem.eql(u8, host.name(), text));
    }
}

test "hosts: every host is one of the exact names allowed" {
    try std.testing.expectEqual(allowed.len, std.enums.values(Host).len);
    for (std.enums.values(Host), allowed) |host, text| {
        try std.testing.expectEqualStrings(text, host.name());
    }
    try std.testing.expectEqualStrings("login.eveonline.com", Host.login.name());
    try std.testing.expectEqualStrings("esi.evetech.net", Host.esi.name());
    try std.testing.expectEqualStrings("api.brevo.com", Host.brevo.name());
    try std.testing.expectEqualStrings("sde.evetech.net", Host.sde.name());
    try std.testing.expectEqualStrings("discord.com", Host.discord.name());
}
