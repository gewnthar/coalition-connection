//! Coalition Connection: an EVE Online coalition auth server.
//!
//! Rules: safety first, then speed; no allocation after startup; every loop bounded;
//! functions of at most 70 lines with at least two assertions; every error handled.
//! See docs/architecture.md for the components and docs/roadmap.md for the build order.

pub const constants = @import("constants.zig");
pub const BoundedQueue = @import("bounded_queue.zig").BoundedQueue;
pub const StartupAllocator = @import("startup_allocator.zig").StartupAllocator;
pub const io = @import("io/root.zig");
pub const config = @import("config.zig");
pub const overflow_user = @import("overflow_user.zig");
pub const fits = @import("fits.zig");
pub const secret_file = @import("secret_file.zig");
pub const cloudflare_ranges = @import("deploy/cloudflare_ranges.zig");
pub const tz = @import("tz/root.zig");

// Components, in build order.
pub const sso = @import("sso/root.zig");
pub const net = @import("net/root.zig");
pub const esi = @import("esi/root.zig");
pub const sde = @import("sde/root.zig");
pub const access = @import("access/root.zig");
pub const storage = @import("storage/root.zig");
pub const valkey = @import("valkey/root.zig");
pub const sessions = @import("sessions/root.zig");
pub const users = @import("users/root.zig");
pub const pg = @import("pg/root.zig");
pub const html = @import("html/root.zig");
pub const tokens = @import("tokens/root.zig");
pub const live = @import("live/root.zig");
pub const importer = @import("importer/root.zig");
pub const services = @import("services/root.zig");
pub const taxes = @import("taxes/root.zig");
pub const audits = @import("audits/root.zig");
pub const srp = @import("srp/root.zig");
pub const admin = @import("admin/root.zig");
pub const mail = @import("mail/root.zig");
pub const alerts = @import("alerts/root.zig");
pub const industry = @import("industry/root.zig");

test {
    _ = constants;
    _ = @import("bounded_queue.zig");
    _ = @import("startup_allocator.zig");
    _ = io;
    _ = config;
    _ = overflow_user;
    _ = fits;
    _ = secret_file;
    _ = cloudflare_ranges;
    _ = tz;
    _ = sso;
    _ = net;
    _ = esi;
    _ = sde;
    _ = access;
    _ = storage;
    _ = valkey;
    _ = sessions;
    _ = users;
    _ = pg;
    _ = html;
    _ = tokens;
    _ = live;
    _ = importer;
    _ = services;
    _ = taxes;
    _ = audits;
    _ = srp;
    _ = admin;
    _ = mail;
    _ = alerts;
    _ = industry;
}
