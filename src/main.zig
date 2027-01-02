//! The server program, installed by `zig build` as `zig-out/bin/coalition-connection`.
//!
//! Job: start the process in the order every later component follows: close inherited
//! descriptors, refuse to run as the kernel's overflow user, read the config, make sure the
//! open-file limit covers every connection it allows, take the stop signals, read the
//! EVE client secret, the Valkey and Postgres passwords and the CA bundle and start the
//! outgoing workers (`Outbound`), size memory through the startup allocator (the connection
//! table, the local listener, the I/O type, the server loop's buffers, the Valkey driver,
//! the login routes and the Postgres driver), end startup, check the database's schema and
//! its own role, check the listener, say it is ready, then serve until a stop signal, and
//! stop in order.
//!
//! Schema: before it serves, the server checks the schema (src/pg/roles.zig) as a job on
//! the Postgres driver, signing in at 127.0.0.1 on the config's `postgres_port` as the
//! `postgres_username` role with the password from `postgres_password_file`. It waits for
//! exactly its own version, checking again every `postgres_schema_retry_ns` while the
//! schema is older or missing, and tries a job the driver couldn't run (Postgres down,
//! restarting, or slow) again, until `postgres_migration_wait_ns` has passed; then it
//! exits with `MigrationTimedOut`. A newer schema, or a role that owns `audit_log` or may
//! update, delete or truncate it, exits at once with the error that names it. A stop
//! signal meanwhile stops it cleanly, without serving. The driver's connections then stay
//! with the loop for the requests that query it.
//!
//! Migrate: `coalition-connection migrate <config file> <owner password file>` reads the
//! same config, then signs in as `postgres_owner_username` with the password in the file
//! its command line names, runs the migrator (src/pg/migrate.zig) until the schema is the
//! binary's, grants the app's role what it uses (src/pg/roles.zig), logs one line and
//! exits 0. It runs on epoll, retries and gives up as the server's check does, and exits 1
//! with the migrator's or the grants' error when Postgres refuses either, or on a stop
//! signal. The migrate unit runs it before the server's unit starts; the server's
//! container never gets the owner's password.
//!
//! Login: the loop serves `/login` and EVE's callback (src/live/login.zig) with the config's
//! client ID and callback URL, the secret from its file, Valkey at the pod's 127.0.0.1:6379
//! as the `valkey_username` user, and token exchanges and signing key fetches on the
//! outgoing workers. A secret file missing, readable by others or malformed, or a CA bundle
//! that can't be read, stops startup with a line naming the file.
//!
//! Inputs: the path of the config file, which src/config.zig reads and checks, after one
//! optional option: `coalition-connection [--io=epoll] <config file>`, or the migrate
//! command above. `--io=epoll` is the only option and `migrate` the only command word; a
//! path starting with `-` is refused rather than read as one. SIGTERM (what a
//! supervisor such as systemd or Podman sends) or SIGINT (Ctrl-C) stops it.
//!
//! Outputs: one line on stdout, `coalition-connection <version>`, once the listener is open
//! and checked, so a supervisor or a test can wait for it before connecting; then the
//! server loop's answers on the local socket. A stop that ends every connection exits 0. A
//! bad command line logs the usage on stderr and exits 2. Running as the overflow user, a
//! config the server refuses, an open-file limit that can't cover every connection, a
//! listener, ring or signal it can't set up, a version line it can't write, or a stop that
//! doesn't end every connection in time, logs why on stderr and exits 1; so does a secret
//! or CA bundle it can't use.
//!
//! Overflow user: in a user namespace, a file whose owner isn't mapped shows as owned by
//! the overflow user (/proc/sys/kernel/overflowuid, 65534 by default), so a server running
//! as that user would take a config owned by any unmapped user as its own. Before the
//! config is read, startup refuses to run as that user (src/overflow_user.zig), and refuses
//! as well when it can't read which user that is.
//!
//! Open files: every connection holds a socket, so the soft open-file limit (RLIMIT_NOFILE)
//! must cover the config's `connections_max`, the table entries kept for the pools'
//! connections (`connection_table_reserved`) and `descriptors_besides_connections`
//! (src/constants.zig), or accepts would fail for want of a descriptor while the
//! connection table still had room. At the common soft limit of 1,024 that would happen
//! after about 1,020 connections. The limit caps descriptor numbers, not how many are open,
//! so startup first closes every descriptor above standard error that the process
//! inherited: each would take a connection's number. Then, when the soft limit is short
//! and the hard limit allows it, startup raises the soft limit to exactly the need,
//! silently; otherwise it refuses to start, logging the limits it read and the need.
//!
//! I/O type: the io_uring ring (`io.real.Real`) by default. When the kernel refuses the ring
//! (`RingUnavailable`: io_uring switched off by the `kernel.io_uring_disabled` sysctl, as on
//! RHEL 10 and AlmaLinux 10, or blocked by a container's seccomp profile), startup logs one
//! info line naming io_uring_setup's errno and serves on epoll (`io.epoll.Epoll`) instead;
//! any other error setting up the ring still stops it. `--io=epoll` skips the ring and logs
//! one info line saying so. So a server that logged no `io:` line runs on io_uring.
//!
//! Serving: one thread runs the server loop (src/live/server.zig) on that I/O type. A
//! tick that handled nothing waits up to `idle_wait_ns` on the stop signals' descriptor, so
//! an idle server sleeps rather than spins, and a stop is seen within a tick. The loop keeps
//! no allocation: everything was sized during startup.
//!
//! Stopping: SIGTERM and SIGINT are blocked from startup on and read from a signalfd, so a
//! stop is an ordinary input the loop checks between ticks, never a handler running inside
//! one. On the first, the loop stops accepting, closes idle connections and answers the
//! requests already arriving with responses that close (`Server.stop`). The
//! accept in flight can't be cancelled, since the I/O contract cancels only a connection's
//! operations, so the server ends it the plain way: it connects to its own listener once
//! and closes that connection at once; the accept completes with it, and the loop closes it
//! like any client that sent nothing. Then it ticks until no connection is left, at most
//! `Settings.stopNs` (every connection ends within its read and write deadlines and the
//! drops after them, and a login's wait), and once no login waits it stops the Valkey
//! driver and the signing key fetches; then it closes the I/O type, the listener and the
//! table in order, and stops the outgoing workers. A second
//! signal, or that bound passing, stops at once instead: it logs how many connections were
//! left and exits 1 without closing them one by one, leaving the kernel to end them with
//! the process.
//!
//! Limits: no allocation after startup (the startup allocator enforces it); a config path
//! of at most `config_file_path_max` bytes; at most `write_attempts_max` write calls for the
//! version line; `serve_ticks_max` ticks of serving and `stopNs` of stopping.
//!
//! Both I/O types are checked against the I/O contract at compile time.
//!
//! This root file must never declare `io_simulation`: the simulator (src/io/sim.zig)
//! compiles into any program whose root declares it, and its seeded random bytes would make
//! every token predictable. The comptime block below refuses such a build.
//!
//! Linux only: the event loop is io_uring or epoll.

const std = @import("std");
const builtin = @import("builtin");
const assert = std.debug.assert;
const linux = std.os.linux;
const cc = @import("coalition_connection");
const build_options = @import("build_options");

const version_line = "coalition-connection " ++ build_options.version ++ "\n";

/// The I/O types the server can run on: the io_uring ring, and epoll where the ring is
/// refused or `--io=epoll` asks for it. The comptime block below checks both meet the I/O
/// contract; `serve` is the one place that picks between them.
const Real = cc.io.real.Real;
const Epoll = cc.io.epoll.Epoll;

const Table = cc.live.connections.Table;
const Listener = cc.io.listener.Listener;
const tls = cc.net.tls;
/// The outgoing worker pool, over std's TLS client.
const Pool = cc.net.pool.Pool(tls.Fetcher);
const Outgoing = cc.live.outgoing.Outgoing(Pool);
/// The server's one ESI queue, over the outgoing side.
const Esi = cc.esi.queue.Queue(Outgoing);

/// Longest version line. Reason: a semantic version with a short pre-release tag fits in
/// well under 64 bytes, and one bounded line keeps the write to a single call in practice.
const version_line_max: u32 = 64;

/// write calls one line may take. Reason: a write to a pipe or terminal is normally whole
/// in one call; a signal or a short write costs a retry, and the bound stops a full,
/// non-blocking stdout from spinning (there is no waiting here, only retries).
const write_attempts_max: u32 = 8;

/// Exit status of a server that started, served, and stopped with every connection ended.
const exit_success: u8 = 0;

/// Exit status when startup is refused (the config, the open-file limit, the listener, the
/// ring, the stop signals), the version line can't be written, or a stop leaves connections
/// open. Reason: one status for "the server didn't start or stop cleanly", apart from a bad
/// command line.
const exit_failure: u8 = 1;

/// How long a tick that handled nothing waits on the stop signals before the next tick.
/// Reason: a millisecond keeps the answer to a request that arrives while idle within about
/// a millisecond of its bytes, at the cost of a thousand wake-ups a second while idle; the
/// I/O contract has no call that waits for a completion yet.
const idle_wait_ns: u32 = 1_000_000;

/// Ticks the server serves before it stops on its own. Reason: a bound on the serving loop
/// that no server reaches (at least a microsecond a tick, about 584,000 years); a stop
/// signal is what ends it.
const serve_ticks_max: u64 = std.math.maxInt(u64);

/// Slack on the stop's bound past `Settings.stopNs`. Reason: deadlines are set from tick
/// readings a tick and an idle wait after the stop began; a second covers both many times.
const stop_margin_ns: u64 = std.time.ns_per_s;

/// The stop's whole bound: `Settings.stopNs` and `stop_margin_ns`. With the default
/// timeouts and the login's 90 s waits it is 281 s, which the app's Quadlet unit waits out
/// before it kills the server (deploy/coalition-connection.container; a test below checks
/// the unit against it). The login's exchanges and its signing key fetch end within the
/// outgoing request timeout, well inside the write deadlines' drops that follow a wait.
fn stopBoundNs(settings: cc.live.server.Settings) u64 {
    const stop_ns = settings.stopNs();
    const result = stop_ns + stop_margin_ns;
    // A connection part way through a request reads, then writes: the bound covers both,
    // and every drop after them.
    assert(result > settings.read_ns + settings.write_ns);
    assert(result > settings.write_ns * cc.constants.io_drop_attempts_max);
    // An exchange or key fetch started at a wait's last moment still ends inside the bound.
    assert(result > settings.read_ns + settings.login_ns +
        @as(u64, cc.constants.outgoing_request_timeout_ms) * std.time.ns_per_ms);
    return result;
}

/// Exit status for a command line the server doesn't accept. Reason: 2 is the usual status
/// for a usage error, so a supervisor or a script can tell it from a refused config.
const exit_usage: u8 = 2;

const config_path_max = cc.constants.config_file_path_max;
const descriptors_needed_max = cc.constants.descriptors_needed_max;
const descriptors_besides_connections = cc.constants.descriptors_besides_connections;

comptime {
    // `@hasDecl` sees only `pub` declarations, and the simulator checks with `@hasDecl`
    // too, so this catches every declaration that would let it in.
    if (@hasDecl(@This(), "io_simulation")) {
        @compileError("the server's root file must not declare io_simulation: " ++
            "io.sim.Sim would compile into production");
    }
    if (builtin.target.os.tag != .linux) {
        @compileError("the server runs on Linux only (io_uring, CLOCK_MONOTONIC, getrandom)");
    }
    cc.io.assertContract(Real);
    cc.io.assertContract(Epoll);
    assert(version_line.len > "coalition-connection \n".len);
    assert(version_line.len <= version_line_max);
    assert(config_path_max > 0);
    assert(exit_success != exit_failure and exit_failure != exit_usage);
    assert(idle_wait_ns > 0 and idle_wait_ns < std.time.ns_per_s);
}

pub const UsageError = error{
    /// Not exactly one argument after the program's name.
    ArgumentCount,
    /// The argument is the empty string.
    PathEmpty,
    /// The path starts with `-`, so it can't be told from an option.
    PathIsOption,
    /// Two arguments, and the first isn't `--io=epoll`, the only option.
    OptionUnknown,
    /// The argument is longer than `config_file_path_max` bytes.
    PathTooLong,
};

pub const MainError = error{StdoutUnavailable};

pub const StopError = error{
    /// sigprocmask or signalfd failed, so the server couldn't take SIGTERM and SIGINT as
    /// inputs; it refuses to serve rather than run with a stop that kills it mid-response.
    SignalsUnavailable,
    /// A second stop signal arrived, or the stop's bound passed, with connections still
    /// open; the process ends them by exiting.
    StopUnfinished,
};

pub const OutboundError = error{
    /// The CA bundle took more than `outgoing_ca_bundle_bytes_max` once read.
    CaBundleTooLarge,
    /// The wall clock couldn't be read, so a token's expiry couldn't be checked.
    ClockUnavailable,
} || cc.secret_file.Error || cc.valkey.driver.PasswordError || cc.pg.driver.PasswordError || tls.LoadFileError ||
    cc.net.pool.StartError || cc.live.login.SettingsError || cc.tokens.keys.LoadError || cc.mail.brevo.SettingsError ||
    cc.tokens.refresh.SettingsError;

/// Everything setting up the secrets, the outgoing pool, the connection table, the
/// listener, the I/O type, the server loop and the login routes can fail with, and the
/// schema's migration.
pub const ServeError = cc.io.listener.OpenError || cc.io.real.InitError || cc.io.epoll.InitError ||
    cc.live.server.InitError || OutboundError || MigrationError;

pub const MigrationError = error{
    /// The schema didn't reach the binary's version within `postgres_migration_wait_ns`:
    /// Postgres stayed unreachable, refused the login, or never answered in time, or the
    /// migrate command never ran.
    MigrationTimedOut,
    /// The token check didn't finish within `postgres_migration_wait_ns`, for the same
    /// reasons.
    TokenCheckTimedOut,
    /// A stop signal came before the migrate command had migrated and granted.
    MigrationStopped,
} || cc.pg.migrate.Error || cc.pg.roles.Error || cc.tokens.check.Error || cc.tokens.seal.SealError;

/// Which I/O type the server runs on: `automatic` sets up the ring and falls back to epoll
/// only when the kernel refuses it; `epoll` (`--io=epoll`) skips the ring.
pub const IoChoice = enum { automatic, epoll };

/// What the program does: serve, or bring the schema to the binary's version and grant
/// the app's role what it uses (`migrate`).
pub const Mode = enum { serve, migrate };

/// The command line, read by `command`. `owner_password_path` is set for `migrate` alone.
pub const Command = struct {
    config_path: [:0]const u8,
    io: IoChoice,
    mode: Mode = .serve,
    owner_password_path: ?[:0]const u8 = null,
};

/// The one option, before the config path.
const option_epoll = "--io=epoll";

/// The one command word, before the config path and the owner's password file.
const word_migrate = "migrate";

const usage_line = "usage: coalition-connection [" ++ option_epoll ++ "] <config file>, or coalition-connection " ++
    word_migrate ++ " <config file> <owner password file>";

pub const FileLimitError = error{
    /// close_range failed, so descriptors the process inherited may still take numbers
    /// the connections need.
    InheritedFilesUnclosed,
    /// getrlimit failed, so the server can't tell whether every connection gets a socket.
    FileLimitUnavailable,
    /// The hard open-file limit is below the need, so the soft limit can't be raised to it.
    FileLimitTooLow,
    /// setrlimit refused to raise the soft limit to the need.
    FileLimitRaiseFailed,
    /// The soft limit read back after a successful raise is below the need again: another
    /// process changed it in between (prlimit).
    FileLimitChanged,
};

/// Everything that stops the server after the command line: running as the overflow user,
/// a config the server refuses, an open-file limit that can't cover every connection, stop
/// signals, a table, listener, ring or loop it can't set up, a listener or version line
/// that fails before serving, or a stop that doesn't end every connection.
pub const RunError = cc.tokens.DumpError || FileLimitError || cc.overflow_user.CheckError || cc.overflow_user.ProxyCheckError ||
    cc.config.LoadError || MainError || StopError || ServeError;

/// What startup does about the open-file limit, decided by `fileLimitAction`.
pub const FileLimitAction = union(enum) {
    /// The soft limit already covers the need: leave both limits as they are.
    keep,
    /// The soft limit is short and the hard limit covers the need: set the soft limit to
    /// this value, the need, and leave the hard limit as it is.
    raise: u64,
    /// The hard limit is short too, so no unprivileged raise can meet the need.
    refuse,
};

pub fn main(init: std.process.Init.Minimal) u8 {
    const parsed = command(init.args) catch |err| {
        std.log.err(usage_line ++ " ({t})", .{err});
        return exit_usage;
    };
    assert(parsed.config_path.len > 0);
    assert(parsed.config_path.len <= config_path_max);
    // Each logs each error where it happens, with what it was doing.
    switch (parsed.mode) {
        .serve => run(parsed.config_path, cc.overflow_user.overflow_uid_path, parsed.io) catch return exit_failure,
        .migrate => runMigrate(parsed.config_path, parsed.owner_password_path.?, cc.overflow_user.overflow_uid_path) catch
            return exit_failure,
    }
    return exit_success;
}

/// The command line: the config file's path, the last argument, after `--io=epoll` or
/// nothing; or `migrate`, the config file's path and the owner's password file's.
fn command(arguments: std.process.Args) UsageError!Command {
    const vector = arguments.vector;
    if (vector.len < 2 or vector.len > 4) return error.ArgumentCount;
    if (isWord(vector[1], word_migrate)) return commandMigrate(vector);
    if (vector.len == 4) return error.ArgumentCount;
    var io: IoChoice = .automatic;
    if (vector.len == 3) {
        if (!isWord(vector[1], option_epoll)) return error.OptionUnknown;
        io = .epoll;
    }
    const path = try configPath(vector[vector.len - 1]);
    assert(path.len > 0 and path[0] != '-');
    // The path is the last argument itself, not a copy.
    assert(path.ptr == vector[vector.len - 1]);
    return .{ .config_path = path, .io = io };
}

/// `migrate <config file> <owner password file>`: both paths are checked as the config's
/// is. The migrate command runs on epoll: it opens one connection, once, and epoll runs
/// wherever the ring does.
fn commandMigrate(vector: []const [*:0]const u8) UsageError!Command {
    assert(vector.len >= 2 and isWord(vector[1], word_migrate));
    if (vector.len != 4) return error.ArgumentCount;
    const path = try configPath(vector[2]);
    const owner = try configPath(vector[3]);
    assert(path.ptr == vector[2] and owner.ptr == vector[3]);
    return .{ .config_path = path, .io = .epoll, .mode = .migrate, .owner_password_path = owner };
}

/// Whether `argument` is exactly `word`. The scan for its end reads at most
/// `word.len + 1` bytes, all inside the argument, since it stops at the first NUL.
fn isWord(argument: [*:0]const u8, comptime word: []const u8) bool {
    comptime assert(word.len > 0);
    var len: u32 = 0;
    while (len <= word.len and argument[len] != 0) : (len += 1) {}
    assert(len <= word.len + 1);
    if (len != word.len) return false;
    const taken = argument[0..len];
    assert(taken.len == word.len);
    return std.mem.eql(u8, taken, word);
}

/// The config file's path. The scan for the argument's end reads at most
/// `config_file_path_max + 1` bytes, all inside the argument, since it stops at the first
/// NUL.
fn configPath(argument: [*:0]const u8) UsageError![:0]const u8 {
    var len: u32 = 0;
    while (len <= config_path_max and argument[len] != 0) : (len += 1) {}
    assert(len <= config_path_max + 1);
    if (len > config_path_max) return error.PathTooLong;
    if (len == 0) return error.PathEmpty;
    if (argument[0] == '-') return error.PathIsOption;
    const path = argument[0..len :0];
    assert(path.len == len);
    assert(path[0] != '-');
    return path;
}

/// Runs startup in order (`prepare`), then serves until a stop signal (`serve`).
/// `overflow_uid_path` names the overflow user's file: the kernel's in the server, a test's
/// own in tests.
fn run(config_path: [:0]const u8, overflow_uid_path: [:0]const u8, io: IoChoice) RunError!void {
    assert(config_path.len > 0);
    assert(overflow_uid_path.len > 0);
    // First of all, before any component starts or any key is read: no core dumps, and no
    // ptrace attach by another unprivileged process. It logs its own errors.
    try cc.tokens.forbidCoreDumps();
    var startup: cc.StartupAllocator = .init(std.heap.page_allocator, cc.constants.memory_budget_bytes);
    assert(startup.allocationAllowed());
    const config = try prepare(&startup, config_path, overflow_uid_path);
    try serve(&startup, &config, io);
    assert(startup.bytes_live == 0);
}

/// The start up to the point where components size their memory: closes inherited
/// descriptors, refuses the overflow user, reads and checks the config at `config_path`,
/// refuses a config whose proxy user is the overflow user, and makes sure the open-file
/// limit covers it. Each step logs its own errors.
fn prepare(
    startup: *cc.StartupAllocator,
    config_path: [:0]const u8,
    overflow_uid_path: [:0]const u8,
) RunError!cc.config.Config {
    assert(startup.allocationAllowed());
    assert(startup.bytes_live == 0);
    // First, so nothing the server opens lands among the inherited descriptors. It and
    // ensureFileLimit log their own errors.
    try closeInheritedFiles();
    // Before the config, whose owner check trusts the server's own user ID. It logs its
    // own errors.
    const overflow_uid = try refuseOverflowUser(overflow_uid_path, linux.geteuid());
    // load frees its file buffer and parse scratch before it returns, so startup keeps only
    // the config value itself.
    const config = cc.config.load(startup.allocator(), config_path) catch |err| {
        // load logs a syntax error itself, by line and column, never the file's text.
        if (err != error.ConfigSyntax) std.log.err("config {s}: {t}", .{ config_path, err });
        assert(startup.bytes_live == 0);
        return err;
    };
    assert(startup.bytes_live == 0);
    assert(config.connections_max > 0);
    assert(config.connections_max <= cc.constants.http_connections_max);
    // Like the server's own user, the proxy's must not be the overflow user: the same
    // value, read once. It logs its own errors.
    try refuseOverflowProxy(overflow_uid, config.proxy_user);
    // After the config, so a bad config is reported as one, and before any component
    // opens a descriptor or startup ends. Raising the limit allocates nothing.
    try ensureFileLimit(descriptorsNeeded(config.connections_max));
    return config;
}

/// Takes the stop signals, sets up the secrets and the outgoing side (`Outbound`), then
/// serves on the I/O type `io` picks (`serveOn`). The outgoing side is closed after the
/// server, except after a stop that didn't finish, which leaves it to the process's exit.
fn serve(startup: *cc.StartupAllocator, config: *const cc.config.Config, io: IoChoice) RunError!void {
    assert(startup.allocationAllowed());
    assert(config.connections_max > 0);
    // First, so the outgoing workers start with both signals blocked, as every thread
    // must: a thread that took SIGTERM would end the process mid-response.
    var stop: Stop = try .init();
    defer stop.deinit();
    const outbound = &Outbound.instance;
    try outbound.open(startup, config);
    serveOn(startup, config, &stop, outbound, io) catch |err| {
        if (err != error.StopUnfinished) outbound.close();
        return err;
    };
    outbound.close();
}

/// The migrate command: startup in the same order as the server's (`prepare`), then the
/// migrations and the grants (`Migrating`). `owner_password_path` names the owner role's
/// password file, which only the migrate unit mounts.
fn runMigrate(config_path: [:0]const u8, owner_password_path: [:0]const u8, overflow_uid_path: [:0]const u8) RunError!void {
    assert(config_path.len > 0 and owner_password_path.len > 0);
    assert(overflow_uid_path.len > 0);
    // As the server: it holds a password, so no core dumps and no ptrace attach.
    try cc.tokens.forbidCoreDumps();
    var startup: cc.StartupAllocator = .init(std.heap.page_allocator, cc.constants.memory_budget_bytes);
    assert(startup.allocationAllowed());
    const config = try prepare(&startup, config_path, overflow_uid_path);
    try Migrating.run(&startup, &config, owner_password_path);
    assert(startup.bytes_live == 0);
}

/// The migrate command's one run, on epoll, in static memory: signs in as
/// `postgres_owner_username` with the password from the file its command line names, runs
/// the migrator until the schema is the binary's, then the grants (src/pg/roles.zig), and
/// exits. A job the driver couldn't run is tried again until `postgres_migration_wait_ns`
/// passes; one Postgres refused stops it at once. A stop signal stops it with
/// `MigrationStopped`, so the server's unit, which requires this one, doesn't start.
const Migrating = struct {
    const Storage = cc.pg.driver.Driver(Epoll);
    const Migrator = cc.pg.migrate.Migrator(&cc.pg.migrate.schema);
    const Phase = enum { migrating, granting, done };

    var instance: Migrating = undefined;

    gpa: std.mem.Allocator,
    table: Table,
    io: Epoll,
    storage: Storage,
    migration: cc.pg.driver.MigrationExchange(Migrator),
    grants: cc.pg.roles.GrantExchange,
    phase: Phase,
    password_bytes: [cc.secret_file.size_max]u8,

    fn run(startup: *cc.StartupAllocator, config: *const cc.config.Config, owner_password_path: [:0]const u8) RunError!void {
        assert(startup.allocationAllowed());
        assert(owner_password_path.len > 0);
        var stop: Stop = try .init();
        defer stop.deinit();
        const self = &instance;
        try self.open(startup, config, owner_password_path);
        startup.finishStartup();
        assert(!startup.allocationAllowed());
        const result = self.runJobs(&stop);
        // The drain logs its own failure; the jobs' error, logged already, comes first.
        const drained = self.drain(startup, &stop);
        try result;
        try drained;
        std.log.info("Postgres: the schema is at version {d}, and " ++ cc.constants.postgres_username ++
            " has its grants", .{Migrator.version_latest});
    }

    /// Reads the owner's password, then sets up a table of the pools' entries, epoll and a
    /// driver of one connection, during startup. Logs the first failure, with everything
    /// before it closed.
    fn open(self: *Migrating, startup: *cc.StartupAllocator, config: *const cc.config.Config, path: [:0]const u8) ServeError!void {
        assert(startup.allocationAllowed());
        assert(path.len > 0);
        self.gpa = startup.allocator();
        self.phase = .migrating;
        errdefer std.crypto.secureZero(u8, &self.password_bytes);
        const password = cc.secret_file.read(path, &self.password_bytes) catch |err| {
            std.log.err("Postgres owner password {s}: {t}", .{ path, err });
            return err;
        };
        cc.pg.driver.checkPassword(password) catch |err| {
            std.log.err("Postgres owner password {s}: {t}", .{ path, err });
            return err;
        };
        const reserved = cc.constants.connection_table_reserved;
        self.table = Table.initReserved(self.gpa, reserved + 1, reserved) catch |err| {
            std.log.err("connection table of {d}: {t}", .{ reserved + 1, err });
            return err;
        };
        errdefer self.table.deinit(self.gpa);
        self.io.init(startup, &self.table, config.proxy_user) catch |err| {
            std.log.err("epoll: {t}", .{err});
            return err;
        };
        errdefer self.io.deinit();
        self.storage = Storage.init(startup, &self.io, &self.table, .{
            .address = cc.io.Address.ipv4(cc.constants.postgres_address_ipv4, config.postgres_port),
            .user = cc.constants.postgres_owner_username,
            .database = cc.constants.postgres_database,
            .password = password,
            .size = 1,
        }) catch |err| {
            std.log.err("Postgres driver: {t}", .{err});
            return err;
        };
        assert(self.table.capacity() == reserved + 1);
    }

    /// Runs the migration, then the grants, each tried again while the driver can't run
    /// it, until both are done, a stop signal comes, or the wait passes.
    fn runJobs(self: *Migrating, signals: *Stop) MigrationError!void {
        assert(self.phase == .migrating);
        assert(self.io.inFlight() == 0);
        const started = self.io.now();
        var submitted = false;
        var ticks: u64 = 0;
        while (ticks < serve_ticks_max) : (ticks += 1) {
            const now = self.io.now();
            if (now - started > cc.constants.postgres_migration_wait_ns) return self.timedOut();
            if (!submitted) {
                self.submitPhase(now);
                submitted = true;
            }
            const handled = self.pollStorage(now);
            self.storage.tick(self.io.now());
            if (self.storage.nextDone()) |done| {
                submitted = false;
                if (done.result) |_| {
                    self.phase = if (self.phase == .migrating) .granting else .done;
                    if (self.phase == .done) return;
                } else |err| {
                    // Postgres unreachable, slow or restarting: the next round tries again.
                    if (err == error.ExchangeFailed) return self.failed();
                }
            }
            switch (signals.requested(if (handled == 0) idle_wait_ns else 0)) {
                .none => {},
                .signal, .broken => {
                    std.log.err("Postgres: stopped before the schema and grants were done: {t}", .{error.MigrationStopped});
                    return error.MigrationStopped;
                },
            }
        }
        unreachable; // serve_ticks_max is never reached.
    }

    /// Submits the job for the phase afresh: the only job, so the line has room.
    fn submitPhase(self: *Migrating, now: u64) void {
        assert(self.phase != .done);
        assert(self.storage.waitingCount() == 0);
        // QueueFull is the only refusal, and it needs every job open.
        assert(self.storage.open < cc.constants.postgres_jobs_max);
        if (self.phase == .migrating) {
            self.migration = .{};
            self.storage.submitTimed(0, self.migration.exchange(), now, cc.constants.postgres_migration_timeout_ns) catch unreachable;
        } else {
            self.grants = .{};
            self.storage.submit(0, self.grants.exchange(), now) catch unreachable;
        }
    }

    fn timedOut(self: *const Migrating) MigrationError {
        assert(self.phase != .done);
        assert(self.phase == .migrating or !self.grants.done);
        const err = error.MigrationTimedOut;
        const counts = self.storage.counts;
        std.log.err("Postgres: the schema and grants weren't done within {d} s, at the {t} step (connect failures {d}, " ++
            "login failures {d}, timeouts {d}, lost {d}): {t}", .{
            cc.constants.postgres_migration_wait_ns / std.time.ns_per_s, self.phase,
            counts.connect_failures,                                     counts.login_failures,
            counts.timeouts,                                             counts.lost,
            err,
        });
        return err;
    }

    fn failed(self: *const Migrating) MigrationError {
        assert(self.phase != .done);
        if (self.phase == .migrating) return migrationFailed(&self.migration);
        const err = self.grants.failure.?;
        assert(!self.grants.done);
        if (self.grants.failed) |sqlstate| {
            std.log.err("Postgres: grants refused with SQLSTATE {s}: {t}", .{ &sqlstate, err });
        } else {
            std.log.err("Postgres: grants: {t}", .{err});
        }
        return err;
    }

    /// Hands every completion epoll has to the driver, the only one with operations out.
    fn pollStorage(self: *Migrating, now: u64) u32 {
        assert(self.table.capacity() == cc.constants.connection_table_reserved + 1);
        var completions: [cc.constants.server_completions_batch]cc.io.Completion = undefined;
        var handled: u32 = 0;
        var polls: u32 = 0;
        while (polls < cc.live.server.polls_per_tick_max) : (polls += 1) {
            const count = self.io.poll(&completions);
            for (completions[0..count]) |completion| {
                assert(Storage.owns(completion.id));
                self.storage.onCompletion(completion, now);
            }
            handled += count;
            if (count < completions.len) break;
        }
        assert(polls <= cc.live.server.polls_per_tick_max);
        return handled;
    }

    /// Stops the driver, ticks it until its connection is back, then closes epoll and
    /// frees everything, wiping the password. A drain that doesn't end in time leaves the
    /// rest to the process's exit.
    fn drain(self: *Migrating, startup: *cc.StartupAllocator, signals: *Stop) StopError!void {
        assert(!startup.allocationAllowed());
        assert(self.storage.waitingCount() <= 1);
        self.storage.stop(self.io.now());
        const started = self.io.now();
        const bound = 2 * cc.constants.postgres_login_timeout_ns;
        var ticks: u64 = 0;
        while (!self.storage.finished() and ticks < serve_ticks_max) : (ticks += 1) {
            if (self.io.now() - started > bound) {
                const err = error.StopUnfinished;
                std.log.err("Postgres: the connection still out {d} s after the migration: {t}", .{ bound / std.time.ns_per_s, err });
                return err;
            }
            const handled = self.pollStorage(self.io.now());
            self.storage.tick(self.io.now());
            var taken: u32 = 0;
            while (taken < cc.pg.driver.jobs_max) : (taken += 1) _ = self.storage.nextDone() orelse break;
            // Signals only pace the wait here: the drain ends on its own.
            if (signals.requested(if (handled == 0) idle_wait_ns else 0) == .broken) {
                const pause: linux.timespec = .{ .sec = 0, .nsec = idle_wait_ns };
                _ = linux.nanosleep(&pause, null);
            }
        }
        assert(self.io.inFlight() == 0);
        self.io.deinit();
        startup.beginShutdown();
        self.storage.deinit(self.gpa);
        self.table.deinit(self.gpa);
        std.crypto.secureZero(u8, &self.password_bytes);
    }
};

/// Logs why a migration stopped, from what its job kept, and returns it.
fn migrationFailed(job: anytype) MigrationError {
    const err = job.failure.?;
    assert(job.version == null);
    // Only the migrator's read names a changed step, and then Postgres refused nothing.
    assert(job.changed == null or job.sqlstate == null);
    if (job.sqlstate) |sqlstate| {
        std.log.err("Postgres: migration refused with SQLSTATE {s}: {t}", .{ &sqlstate, err });
    } else if (job.changed) |version| {
        std.log.err("Postgres: migration {d} differs from the one applied: {t}", .{ version, err });
    } else {
        std.log.err("Postgres: migration: {t}", .{err});
    }
    return err;
}

/// Serves on the I/O type `io` picks: on `automatic`, the ring, or epoll when the kernel
/// refuses the ring (logged once, with io_uring_setup's errno); on `epoll`, epoll (logged
/// once). A refused ring has freed what it set up after `outbound`, so epoll starts from
/// the table again; the listener is opened only after the I/O type.
fn serveOn(
    startup: *cc.StartupAllocator,
    config: *const cc.config.Config,
    stop: *Stop,
    outbound: *Outbound,
    io: IoChoice,
) RunError!void {
    assert(startup.allocationAllowed());
    assert(stop.fd > linux.STDERR_FILENO);
    assert(startup.bytes_live == outbound.bytes);
    switch (io) {
        .epoll => std.log.info("io: epoll, chosen with " ++ option_epoll, .{}),
        .automatic => {
            if (Serving(Real).serve(startup, config, stop, outbound)) |_| return else |err| switch (err) {
                error.RingUnavailable => {},
                else => return err,
            }
            // Only setting up the ring returns RingUnavailable, during startup, and a failed
            // setup frees the table set up before it.
            assert(startup.allocationAllowed());
            assert(startup.bytes_live == outbound.bytes);
            const refused = ringSetupErrno();
            if (refused == .SUCCESS) {
                std.log.info("io: io_uring refused after io_uring_setup succeeded, using epoll", .{});
            } else {
                std.log.info("io: io_uring refused (io_uring_setup errno {d}), using epoll", .{@backingInt(refused)});
            }
        },
    }
    try Serving(Epoll).serve(startup, config, stop, outbound);
}

/// The secrets and the outgoing side, the same for either I/O type, in static memory: the
/// workers hold pointers into it. The secrets are read once, checked, and kept for the
/// Valkey driver's logins and the token exchanges; the CA bundle is read once for every
/// worker; the workers start here and stop in `close`.
const Outbound = struct {
    var instance: Outbound = undefined;

    gpa: std.mem.Allocator,
    /// What the startup allocator holds once `open` ran: this alone, before the server.
    bytes: u64,
    eve_secret_bytes: [cc.secret_file.size_max]u8,
    valkey_password_bytes: [cc.secret_file.size_max]u8,
    valkey_password: []const u8,
    postgres_password_bytes: [cc.secret_file.size_max]u8,
    postgres_password: []const u8,
    /// The token key file's keys, read once; wiped in `close`.
    token_keys: cc.tokens.Keys,
    /// Checked, with the clock readings still to be set by the I/O type that serves.
    login: cc.live.login.Settings,
    trust: tls.Trust,
    fetchers: *[cc.net.pool.workers_max]tls.Fetcher,
    pool: Pool,
    cache: cc.sso.keys.Cache,
    outgoing: Outgoing,
    /// Email, when the config names a service: the API key and the sender, and each mail
    /// request slot's buffers; null with email off.
    mail_settings: cc.mail.brevo.Settings,
    mail_buffers: ?*[cc.mail.sender.requests_max]cc.mail.sender.Buffers,
    /// The ESI queue, set up over `outgoing`, and its requests' buffers: memory table rows.
    esi: *Esi,
    esi_buffers: *[cc.esi.queue.out_max]cc.esi.queue.Buffers,
    /// The client ID and Basic authorization the character reads' refreshes send.
    refresh_settings: cc.tokens.refresh.Settings,

    /// Reads and checks both secrets and the login's settings, reads the CA bundle and
    /// starts the workers, during startup. Logs each failure by name and path, never a
    /// secret's bytes, with everything before it undone.
    fn open(self: *Outbound, startup: *cc.StartupAllocator, config: *const cc.config.Config) ServeError!void {
        assert(startup.allocationAllowed());
        assert(config.eveClientId().len > 0);
        self.gpa = startup.allocator();
        errdefer std.crypto.secureZero(u8, &self.eve_secret_bytes);
        errdefer std.crypto.secureZero(u8, &self.valkey_password_bytes);
        errdefer std.crypto.secureZero(u8, &self.postgres_password_bytes);
        const secret = try readSecret("EVE client secret", &config.eve_client_secret_file, &self.eve_secret_bytes);
        self.login = cc.live.login.Settings.init(config.eveClientId(), secret, config.eveCallbackUrl(), 0, 0) catch |err| {
            // Only the secret can be wrong here: the config checked the ID and the URL's
            // form, but not whether a request can reach the URL's path.
            std.log.err("EVE client secret {s} or callback URL path: {t}", .{ config.eve_client_secret_file.path(), err });
            return err;
        };
        self.refresh_settings = cc.tokens.refresh.Settings.init(config.eveClientId(), secret) catch |err| {
            std.log.err("EVE client secret {s}: {t}", .{ config.eve_client_secret_file.path(), err });
            return err;
        };
        self.login.first_admins = config.first_admins;
        assert(self.login.first_admins.count <= cc.admin.first_admins_max);
        // With email on, the account page offers a contact email, queued under this cap.
        self.login.mail_daily_max = if (config.mail.service == .none) 0 else config.mail.daily_max;
        assert(self.login.mail_daily_max <= cc.constants.mail_daily_limit);
        self.valkey_password = try readSecret("Valkey password", &config.valkey_password_file, &self.valkey_password_bytes);
        cc.valkey.driver.checkPassword(self.valkey_password) catch |err| {
            std.log.err("Valkey password {s}: {t}", .{ config.valkey_password_file.path(), err });
            return err;
        };
        self.postgres_password = try readSecret("Postgres password", &config.postgres_password_file, &self.postgres_password_bytes);
        cc.pg.driver.checkPassword(self.postgres_password) catch |err| {
            std.log.err("Postgres password {s}: {t}", .{ config.postgres_password_file.path(), err });
            return err;
        };
        cc.tokens.keys.load(config.token_key_file.path(), &self.token_keys) catch |err| {
            std.log.err("token key file {s}: {t}", .{ config.token_key_file.path(), err });
            return err;
        };
        errdefer self.token_keys.wipe();
        try self.openMail(&config.mail);
        errdefer self.closeMail();
        try self.loadTrust(startup, config.ca_bundle_file.path());
        errdefer self.trust.bundle.deinit(self.gpa);
        try self.openEsi();
        errdefer self.closeEsi();
        self.fetchers = self.gpa.create([cc.net.pool.workers_max]tls.Fetcher) catch |err| {
            std.log.err("outgoing workers' buffers: {t}", .{err});
            return err;
        };
        errdefer self.gpa.destroy(self.fetchers);
        for (self.fetchers) |*fetcher| fetcher.* = .{ .trust = &self.trust };
        self.pool = .{ .transports = self.fetchers };
        self.pool.start() catch |err| {
            std.log.err("outgoing workers: {t}", .{err});
            return err;
        };
        self.cache = .{};
        self.outgoing = .{ .pool = &self.pool, .cache = &self.cache };
        self.esi.init(&self.outgoing, self.esi_buffers);
        self.bytes = startup.bytes_live;
        assert(self.bytes > 0);
    }

    /// With email on, reads and checks the API key with the sender, and takes the mail
    /// request slots' buffers; with it off, takes nothing. The key file's bytes are wiped
    /// once copied into the settings.
    fn openMail(self: *Outbound, settings: *const cc.config.Mail) OutboundError!void {
        assert(settings.daily_max > 0);
        self.mail_settings = .{};
        self.mail_buffers = null;
        if (settings.service == .none) return;
        assert(settings.service == .brevo);
        var key_bytes: [cc.secret_file.size_max]u8 = undefined;
        defer std.crypto.secureZero(u8, &key_bytes);
        const file = &settings.api_key_file.?;
        const key = try readSecret("mail API key", file, &key_bytes);
        self.mail_settings.init(key, settings.senderAddress(), settings.senderName()) catch |err| {
            std.log.err("mail API key {s} or sender: {t}", .{ file.path(), err });
            return err;
        };
        errdefer self.mail_settings.wipe();
        self.mail_buffers = self.gpa.create([cc.mail.sender.requests_max]cc.mail.sender.Buffers) catch |err| {
            std.log.err("mail request buffers: {t}", .{err});
            return err;
        };
        assert(self.mail_settings.api_key_len > 0);
    }

    /// Takes the ESI queue and its buffers, set up once the outgoing side is.
    fn openEsi(self: *Outbound) OutboundError!void {
        self.esi_buffers = self.gpa.create([cc.esi.queue.out_max]cc.esi.queue.Buffers) catch |err| {
            std.log.err("ESI request buffers: {t}", .{err});
            return err;
        };
        errdefer self.gpa.destroy(self.esi_buffers);
        self.esi = self.gpa.create(Esi) catch |err| {
            std.log.err("ESI queue: {t}", .{err});
            return err;
        };
        assert(@intFromPtr(self.esi) != @intFromPtr(self.esi_buffers));
        assert(@intFromPtr(self.esi) % @alignOf(Esi) == 0);
    }

    /// Frees what `openEsi` took, the buffers wiped first.
    fn closeEsi(self: *Outbound) void {
        assert(self.esi.out == 0 or self.esi.outgoing == &self.outgoing);
        std.crypto.secureZero(u8, std.mem.asBytes(self.esi_buffers));
        self.gpa.destroy(self.esi);
        self.gpa.destroy(self.esi_buffers);
    }

    /// Wipes the API key and frees the mail buffers, wiped first: what `openMail` took.
    fn closeMail(self: *Outbound) void {
        assert(self.mail_settings.api_key_len <= cc.mail.brevo.api_key_size_max);
        // Buffers are taken only once a key was read.
        assert(self.mail_buffers == null or self.mail_settings.api_key_len > 0);
        if (self.mail_buffers) |buffers| {
            std.crypto.secureZero(u8, std.mem.asBytes(buffers));
            self.gpa.destroy(buffers);
        }
        self.mail_buffers = null;
        self.mail_settings.wipe();
    }

    /// Reads the CA bundle at `path`, refusing one that takes more than
    /// `outgoing_ca_bundle_bytes_max`, the memory table's row.
    fn loadTrust(self: *Outbound, startup: *cc.StartupAllocator, path: [:0]const u8) OutboundError!void {
        assert(startup.allocationAllowed());
        assert(path.len > 1 and path[0] == '/');
        try checkBundleSize(path);
        const before = startup.bytes_live;
        self.trust = .{};
        self.trust.loadFile(self.gpa, std.Io.Threaded.global_single_threaded.io(), path) catch |err| {
            self.trust.bundle.deinit(self.gpa);
            std.log.err("CA bundle {s}: {t}", .{ path, err });
            return err;
        };
        const used = startup.bytes_live - before;
        if (used > cc.constants.outgoing_ca_bundle_bytes_max) {
            self.trust.bundle.deinit(self.gpa);
            const err = error.CaBundleTooLarge;
            std.log.err("CA bundle {s}: {d} bytes once read, over {d}: {t}", .{
                path, used, cc.constants.outgoing_ca_bundle_bytes_max, err,
            });
            return err;
        }
        assert(self.trust.bundle.map.count() > 0);
    }

    /// Stops the workers once nothing is out in the pool, frees the buffers and the bundle,
    /// and wipes both secrets, during shutdown or after a failed startup.
    fn close(self: *Outbound) void {
        assert(self.trust.bundle.map.count() > 0);
        assert(!self.cache.fetching);
        self.pool.stopWorkers();
        self.closeMail();
        self.closeEsi();
        self.gpa.destroy(self.fetchers);
        self.trust.bundle.deinit(self.gpa);
        std.crypto.secureZero(u8, &self.eve_secret_bytes);
        std.crypto.secureZero(u8, &self.valkey_password_bytes);
        self.valkey_password = &.{};
        std.crypto.secureZero(u8, &self.postgres_password_bytes);
        self.postgres_password = &.{};
        self.token_keys.wipe();
    }
};

/// Refuses a CA bundle file larger than `outgoing_ca_bundle_bytes_max` before it is read:
/// PEM is larger than the DER it holds, so a file within the limit can't load past it by
/// much, and a wrong path naming a large file is never read whole. A file whose size can't
/// be read is left for the load to report.
fn checkBundleSize(path: [:0]const u8) OutboundError!void {
    assert(path.len > 1 and path[0] == '/');
    var status: linux.Statx = undefined;
    const rc = linux.statx(linux.AT.FDCWD, path, 0, .{ .SIZE = true }, &status);
    if (linux.errno(rc) != .SUCCESS or !status.mask.SIZE) return;
    if (status.size > cc.constants.outgoing_ca_bundle_bytes_max) {
        const err = error.CaBundleTooLarge;
        std.log.err("CA bundle {s}: {d} bytes, over {d}: {t}", .{ path, status.size, cc.constants.outgoing_ca_bundle_bytes_max, err });
        return err;
    }
    assert(status.size <= cc.constants.outgoing_ca_bundle_bytes_max);
}

/// Reads the secret `what` from `file` into `buffer`, or logs its path and why not.
fn readSecret(what: []const u8, file: *const cc.config.FilePath, buffer: *[cc.secret_file.size_max]u8) cc.secret_file.Error![]const u8 {
    assert(what.len > 0);
    assert(file.len > 1);
    return cc.secret_file.read(file.path(), buffer) catch |err| {
        std.log.err("{s} {s}: {t}", .{ what, file.path(), err });
        return err;
    };
}

/// The wall clock's Unix seconds, read once beside the I/O type's clock so the login can
/// check a token's expiry. A clock before 1970 is refused as one that can't be read.
fn unixSeconds() OutboundError!i64 {
    var now: linux.timespec = .{ .sec = 0, .nsec = 0 };
    const errno = linux.errno(linux.clock_gettime(.REALTIME, &now));
    if (errno != .SUCCESS or now.sec <= 0) {
        const err = error.ClockUnavailable;
        std.log.err("wall clock: errno {d}, {d} s: {t}", .{ @backingInt(errno), now.sec, err });
        return err;
    }
    // The kernel normalizes what it hands back.
    assert(now.nsec >= 0 and now.nsec < std.time.ns_per_s);
    assert(errno == .SUCCESS);
    return now.sec;
}

/// The errno io_uring_setup returns, for the log line after the ring was refused: a
/// one-entry probe, made at once, closed at once if it succeeds. The standard library's
/// ring setup keeps no errno, and what refuses io_uring here (the sysctl, a seccomp
/// profile, a kernel without it) refuses every call the same way. `.SUCCESS` means the
/// refusal came after the call itself, from the mapping or the queue sizes.
fn ringSetupErrno() linux.E {
    var params = std.mem.zeroes(linux.io_uring_params);
    const rc = linux.io_uring_setup(1, &params);
    const err = linux.errno(rc);
    if (err == .SUCCESS) {
        // Startup closed every inherited descriptor above standard error.
        assert(rc > linux.STDERR_FILENO and rc <= std.math.maxInt(linux.fd_t));
        // The kernel fills in the queue it made, of at least the one entry asked for.
        assert(params.sq_entries >= 1);
        closeLogged(@intCast(rc), "io_uring probe");
    }
    return err;
}

/// The stop signals, SIGTERM and SIGINT, blocked for the whole process and read from a
/// non-blocking signalfd between ticks, so a stop never interrupts the loop part way.
const Stop = struct {
    fd: linux.fd_t,

    /// Blocks both signals and opens the descriptor that reads them, or logs and returns
    /// `SignalsUnavailable`. A signal that arrives from here on waits for `requested`.
    fn init() StopError!Stop {
        var set = linux.sigemptyset();
        linux.sigaddset(&set, .TERM);
        linux.sigaddset(&set, .INT);
        const masked = linux.errno(linux.sigprocmask(linux.SIG.BLOCK, &set, null));
        if (masked != .SUCCESS) {
            std.log.err("stop signals: sigprocmask failed, errno {d}: SignalsUnavailable", .{@backingInt(masked)});
            return error.SignalsUnavailable;
        }
        const rc = linux.signalfd(-1, &set, linux.SFD.NONBLOCK | linux.SFD.CLOEXEC);
        if (linux.errno(rc) != .SUCCESS) {
            std.log.err("stop signals: signalfd failed, errno {d}: SignalsUnavailable", .{@backingInt(linux.errno(rc))});
            return error.SignalsUnavailable;
        }
        const fd: linux.fd_t = @intCast(rc);
        // Startup closed every inherited descriptor above standard error.
        assert(fd > linux.STDERR_FILENO);
        return .{ .fd = fd };
    }

    /// Closes the descriptor. The signals stay blocked: the process is ending.
    fn deinit(self: *Stop) void {
        assert(self.fd > linux.STDERR_FILENO);
        closeLogged(self.fd, "stop signals");
        self.fd = -1;
    }

    /// What `requested` found: nothing yet, a stop signal, or a descriptor that failed.
    const Found = enum { none, signal, broken };

    /// Waits up to `wait_ns` for a stop signal and says whether one came. An errno the
    /// calls aren't documented to return here is logged and reported as `broken`, which
    /// stops the server in order rather than leave it deaf to SIGTERM.
    fn requested(self: *Stop, wait_ns: u32) Found {
        assert(self.fd > linux.STDERR_FILENO);
        assert(wait_ns <= idle_wait_ns);
        var poll_fds = [1]linux.pollfd{.{ .fd = self.fd, .events = linux.POLL.IN }};
        var timeout: linux.timespec = .{ .sec = 0, .nsec = wait_ns };
        const polled = linux.ppoll(&poll_fds, poll_fds.len, &timeout, null);
        switch (linux.errno(polled)) {
            .SUCCESS => if (polled == 0) return .none,
            .INTR => return .none,
            else => |err| {
                std.log.err("stop signals: ppoll failed, errno {d}: stopping", .{@backingInt(err)});
                return .broken;
            },
        }
        var info: linux.signalfd_siginfo = undefined;
        const rc = linux.read(self.fd, @ptrCast(&info), @sizeOf(linux.signalfd_siginfo));
        switch (linux.errno(rc)) {
            .SUCCESS => {
                // A signalfd hands over whole records, and only the signals it was made for.
                assert(rc == @sizeOf(linux.signalfd_siginfo));
                assert(info.signo == @backingInt(linux.SIG.TERM) or info.signo == @backingInt(linux.SIG.INT));
                return .signal;
            },
            // Taken between the poll and the read, or interrupted: none for now.
            .AGAIN, .INTR => return .none,
            else => |err| {
                std.log.err("stop signals: read failed, errno {d}: stopping", .{@backingInt(err)});
                return .broken;
            },
        }
    }
};

/// The server's components on the I/O type `IO`, in static memory (`instance`): the loop
/// holds pointers to the I/O type and the table, and the I/O type to the table, and the
/// epoll type is too large for the stack.
fn Serving(comptime IO: type) type {
    comptime cc.io.assertContract(IO);
    comptime assert(IO == Real or IO == Epoll);
    return struct {
        const Self = @This();
        const Server = cc.live.server.LoginServer(IO, Pool);
        const Login = Server.Login;
        const Migrator = cc.pg.migrate.Migrator(&cc.pg.migrate.schema);
        const Sweep = cc.tokens.sweep.Sweep(IO);
        const Mail = cc.mail.Sender(IO, Outgoing);
        const AlertMail = cc.alerts.mail_sweep.Sweep(IO);
        const AlertHooks = cc.alerts.hook_sweep.Sweep(Outgoing);
        const AffiliationStore = cc.esi.affiliation_store.Store(Server.Storage);
        const Affiliations = cc.esi.affiliation_sweep.Sweep(AffiliationStore, Esi);
        const NamesStore = cc.esi.names_store.Store(Server.Storage);
        const Names = cc.esi.names_sweep.Sweep(NamesStore, Esi);
        const IndustryStore = cc.esi.industry_store.Store(Server.Storage);
        const Industry = cc.esi.industry_sweep.Sweep(IndustryStore, Esi);
        const Shelf = cc.industry.shelf.Shelf(Server.Storage);
        const FleetSweep = cc.users.fats_sweep.Sweeper(Server.Storage);
        const Refresher = cc.tokens.refresh.Refresher(IO, Outgoing);
        const ReadsStore = cc.esi.character_reads_store.Store(Server.Storage);
        const Reads = cc.esi.character_reads.Reads(ReadsStore, Refresher, Esi);
        const OnlineStore = cc.esi.online_sweep.Store(Server.Storage, cc.esi.online_sweep.online_spec);
        const OnlineSweep = cc.esi.online_sweep.Sweep(OnlineStore, Reads);
        const AlertsStore = cc.esi.online_sweep.Store(Server.Storage, cc.esi.online_sweep.alerts_spec);
        const AlertsSweep = cc.esi.online_sweep.Sweep(AlertsStore, Reads);
        const PlanetAlertsStore = cc.esi.online_sweep.Store(Server.Storage, cc.esi.online_sweep.planets_spec);
        const PlanetAlertsSweep = cc.esi.online_sweep.Sweep(PlanetAlertsStore, Reads);
        const ContractAlertsStore = cc.esi.online_sweep.Store(Server.Storage, cc.esi.online_sweep.contracts_spec);
        const ContractAlertsSweep = cc.esi.online_sweep.Sweep(ContractAlertsStore, Reads);
        const CorpContractAlertsStore = cc.esi.online_sweep.Store(Server.Storage, cc.esi.online_sweep.corp_contracts_spec);
        const CorpContractAlertsSweep = cc.esi.online_sweep.Sweep(CorpContractAlertsStore, Reads);
        const ProjectAlertsStore = cc.esi.online_sweep.Store(Server.Storage, cc.esi.online_sweep.projects_spec);
        const ProjectAlertsSweep = cc.esi.online_sweep.Sweep(ProjectAlertsStore, Reads);
        const IndustryAlertsStore = cc.esi.online_sweep.Store(Server.Storage, cc.esi.online_sweep.industry_spec);
        const IndustryAlertsSweep = cc.esi.online_sweep.Sweep(IndustryAlertsStore, Reads);
        const DenAlertsStore = cc.esi.online_sweep.Store(Server.Storage, cc.esi.online_sweep.dens_spec);
        const DenAlertsSweep = cc.esi.online_sweep.Sweep(DenAlertsStore, Reads);
        const StockpileAlertsStore = cc.esi.online_sweep.Store(Server.Storage, cc.esi.online_sweep.stockpiles_spec);
        const StockpileAlertsSweep = cc.esi.online_sweep.Sweep(StockpileAlertsStore, Reads);
        const SdeStore = cc.sde.store.Store(Server.Storage);
        const SdeLoader = cc.sde.loader.Loader(Outgoing, SdeStore);
        const name = if (IO == Real) "io_uring ring" else "epoll";

        /// The one instance. Each server process serves once, on one of the two types.
        var instance: Self = undefined;

        /// The startup allocator's interface, taken during startup, which frees everything
        /// at shutdown.
        gpa: std.mem.Allocator,
        table: Table,
        listener: Listener,
        io: IO,
        server: Server,
        /// The Valkey driver and the login routes, over `Outbound`'s pool.
        driver: Login.Driver,
        login: Login,
        /// The Postgres driver, and the schema check startup runs on it.
        storage: Server.Storage,
        schema_check: cc.pg.roles.CheckExchange(Migrator.version_latest),
        /// The token rows' check against the key file, run once the schema is migrated.
        token_check: cc.tokens.check.Job,
        /// The re-encrypt sweep, which submits jobs while serving beside the login's.
        sweep: Sweep,
        /// The mail sweep, beside it, when the config turns email on (`mail_on`).
        mail: Mail,
        mail_on: bool,
        /// The alert email sweep, beside it when email is on.
        alert_mail: AlertMail,
        /// The Discord alert sweep, over the outgoing pool's Discord lane.
        alert_hooks: AlertHooks,
        /// The ESI queue `Outbound` holds, which the login ticks.
        esi: *Esi,
        /// Each character's corporation and alliance, kept by the affiliation sweep, beside
        /// the other jobs.
        affiliation_store: AffiliationStore,
        affiliations: Affiliations,
        /// EVE's names for the IDs the stored rows use, kept by the name sweep.
        names_store: NamesStore,
        names: Names,
        /// EVE's public prices and cost indexes, kept by the price read.
        industry_store: IndustryStore,
        industry: Industry,
        /// The industry book's two copies, allocated at startup, and the fill that keeps
        /// them; the Build page reads the current one.
        books: *[2]cc.industry.book.Book,
        /// Works out whole chains: the fill's survey and the Build page share it.
        planner: *cc.industry.planner.Planner,
        shelf: Shelf,
        fleet_sweep: FleetSweep,
        /// Read jobs for pilots' own characters, their refreshes and their store, asked for
        /// by the My characters pages.
        refresher: Refresher,
        reads_store: ReadsStore,
        reads: Reads,
        /// The daily sweep of last times in game, which starts read jobs of its own.
        online_store: OnlineStore,
        online: OnlineSweep,
        /// The alerts' sweep, which judges watched skill queues and starts their reads.
        alerts_store: AlertsStore,
        alerts: AlertsSweep,
        planet_alerts_store: PlanetAlertsStore,
        planet_alerts: PlanetAlertsSweep,
        contract_alerts_store: ContractAlertsStore,
        contract_alerts: ContractAlertsSweep,
        corp_contract_alerts_store: CorpContractAlertsStore,
        corp_contract_alerts: CorpContractAlertsSweep,
        project_alerts_store: ProjectAlertsStore,
        project_alerts: ProjectAlertsSweep,
        industry_alerts_store: IndustryAlertsStore,
        industry_alerts: IndustryAlertsSweep,
        den_alerts_store: DenAlertsStore,
        den_alerts: DenAlertsSweep,
        stockpile_alerts_store: StockpileAlertsStore,
        stockpile_alerts: StockpileAlertsSweep,
        /// EVE's static data: the loader, its store, and the one stream it reads on the
        /// outgoing pool.
        sde_store: SdeStore,
        sde_stream: cc.sde.stream.Stream,
        sde: SdeLoader,

        /// Sets up the components (`open`), ends startup, checks the listener and says the
        /// server is ready, then serves until a stop and stops in order. A failed setup
        /// frees what it took during startup; a failure before serving closes every
        /// component in order; a stop that doesn't finish (`StopUnfinished`) leaves the rest
        /// to the process's exit, since connections are still in flight.
        /// The sweeps that claim characters to read: last time in game and each kind of alert.
        fn initSweeps(self: *Self) void {
            assert(self.reads.running() == 0);
            self.online_store.init(&self.storage);
            self.online.init(&self.online_store, &self.reads, self.io.now());
            self.alerts_store.init(&self.storage);
            self.alerts.init(&self.alerts_store, &self.reads, self.io.now());
            self.planet_alerts_store.init(&self.storage);
            self.planet_alerts.init(&self.planet_alerts_store, &self.reads, self.io.now());
            self.contract_alerts_store.init(&self.storage);
            self.contract_alerts.init(&self.contract_alerts_store, &self.reads, self.io.now());
            self.corp_contract_alerts_store.init(&self.storage);
            self.corp_contract_alerts.init(&self.corp_contract_alerts_store, &self.reads, self.io.now());
            self.project_alerts_store.init(&self.storage);
            self.project_alerts.init(&self.project_alerts_store, &self.reads, self.io.now());
            self.industry_alerts_store.init(&self.storage);
            self.industry_alerts.init(&self.industry_alerts_store, &self.reads, self.io.now());
            self.den_alerts_store.init(&self.storage);
            self.den_alerts.init(&self.den_alerts_store, &self.reads, self.io.now());
            self.stockpile_alerts_store.init(&self.storage);
            self.stockpile_alerts.init(&self.stockpile_alerts_store, &self.reads, self.io.now());
            assert(!self.online.claiming and !self.corp_contract_alerts.claiming and !self.project_alerts.claiming and !self.industry_alerts.claiming);
            assert(!self.den_alerts.claiming and !self.stockpile_alerts.claiming);
        }

        fn serve(startup: *cc.StartupAllocator, config: *const cc.config.Config, stop: *Stop, outbound: *Outbound) RunError!void {
            assert(startup.allocationAllowed());
            assert(stop.fd > linux.STDERR_FILENO);
            const self = &instance;
            try self.open(startup, config, outbound);
            startup.finishStartup();
            assert(!startup.allocationAllowed());
            // Only the Postgres driver has gone out yet, so on failure everything closes as
            // it is, once the Valkey driver, which has connected nothing, is stopped and
            // the Postgres driver has drained.
            const stopped = self.checkSchema(stop) catch |err| {
                // The check's error is logged already; a drain that doesn't finish
                // leaves the rest to the process's exit, as a stop that doesn't.
                try self.closeUnserved(startup, stop);
                return err;
            };
            if (stopped) return self.closeUnserved(startup, stop);
            const stopped_checking = self.checkTokens(stop, &outbound.token_keys) catch |err| {
                try self.closeUnserved(startup, stop);
                return err;
            };
            if (stopped_checking) return self.closeUnserved(startup, stop);
            self.server.attachStorage(&self.storage);
            // The schema is migrated: the login links characters and stores their sealed
            // tokens through the same driver.
            self.login.attachStorage(&self.storage, &outbound.token_keys);
            self.sweep = .init(&self.io, &outbound.token_keys, self.io.now());
            self.mail_on = outbound.mail_buffers != null;
            if (outbound.mail_buffers) |buffers| {
                self.mail = .init(&outbound.token_keys, &outbound.mail_settings, self.login.settings.origin, config.mail.daily_max, &outbound.outgoing, buffers, self.io.now());
                self.alert_mail.init(&self.io, &outbound.token_keys, self.login.settings.origin, config.mail.daily_max, self.io.now());
            }
            self.alert_hooks.init(&outbound.token_keys, self.login.settings.origin, &outbound.outgoing, self.io.now());
            self.esi = outbound.esi;
            self.login.attachEsi(outbound.esi);
            self.affiliation_store.init(&self.storage);
            self.affiliations.init(&self.affiliation_store, outbound.esi, self.io.now());
            self.names_store.init(&self.storage);
            self.names.init(&self.names_store, outbound.esi, self.io.now());
            self.industry_store.init(&self.storage);
            self.industry.init(&self.industry_store, outbound.esi, self.io.now());
            self.refresher = .{ .io = &self.io, .out = &outbound.outgoing, .keys = &outbound.token_keys, .cache = &outbound.cache, .settings = &outbound.refresh_settings };
            self.reads_store.init(&self.storage);
            self.reads.init(&self.reads_store, &self.refresher, outbound.esi);
            self.initSweeps();
            self.sde_store.init(&self.storage);
            self.sde_stream.init();
            self.sde.init(&outbound.outgoing, &self.sde_store, &self.sde_stream, self.io.now());
            self.shelf.init(&self.storage, self.books, self.planner, self.io.now());
            self.fleet_sweep.init(&self.storage, self.io.now());
            self.login.attachBooks(.{ .context = self, .book = currentBook, .planner = self.planner });
            self.login.attachReads(.{ .context = self, .request = readsRequest, .holds = readsHolds, .busy = readsBusy });
            self.server.attachStorageJobs(self.storageJobs());
            announceReady(self.listener.socket, self.listener.path()) catch |err| {
                try self.closeUnserved(startup, stop);
                return err;
            };
            self.serveUntilStopped(stop);
            // A stream waiting on the loop for its batch to be taken ends now, so the pool's
            // workers can stop.
            self.sde.stop();
            try self.stopInOrder(stop);
            self.close(startup);
            // Only the outgoing side is left, for `serve` to close.
            assert(startup.bytes_live == outbound.bytes);
        }

        /// The hooks for what submits Postgres jobs while serving: the token sweep, the
        /// affiliation sweep, and the mail sweep when email is on. Each job goes back to its owner by its tag.
        fn storageJobs(self: *Self) cc.pg.driver.Jobs(IO) {
            assert(self.sweep.state != .running);
            assert(!self.mail_on or !self.mail.running);
            assert(!self.mail_on or self.alert_mail.state == .idle);
            assert(self.alert_hooks.state == .idle);
            assert(self.affiliations.phase == .idle);
            assert(self.names.phase == .idle);
            assert(self.industry.phase == .idle);
            assert(self.sde.phase == .idle);
            assert(!self.shelf.filling);
            assert(!self.fleet_sweep.out);
            return .{ .context = self, .tick = tickJobs, .done = doneJobs };
        }

        /// The Build page reads the industry book through this.
        fn currentBook(context: *anyopaque) ?*const cc.industry.book.Book {
            const self: *Self = @ptrCast(@alignCast(context));
            assert(@intFromPtr(self.books) != 0);
            assert(self.shelf.books == self.books);
            return self.shelf.book();
        }

        /// The My characters pages ask for read jobs through these.
        fn readsRequest(context: *anyopaque, character_id: u32, user_id: u64) bool {
            const self: *Self = @ptrCast(@alignCast(context));
            assert(character_id > 0 and user_id > 0);
            _ = self.reads.request(character_id, user_id) catch |err| switch (err) {
                error.QueueFull => return false,
                // The rows the page read hold only checked IDs, and a session's user.
                error.CharacterIdInvalid, error.UserIdInvalid => unreachable,
            };
            assert(self.reads.holds(character_id));
            return true;
        }

        fn readsHolds(context: *anyopaque, character_id: u32) bool {
            const self: *Self = @ptrCast(@alignCast(context));
            assert(character_id > 0);
            return self.reads.holds(character_id);
        }

        fn readsBusy(context: *anyopaque, user_id: u64) bool {
            const self: *Self = @ptrCast(@alignCast(context));
            assert(user_id > 0);
            return self.reads.busy(user_id);
        }

        fn tickJobs(context: *anyopaque, storage: *Server.Storage, now: u64) void {
            const self: *Self = @ptrCast(@alignCast(context));
            assert(storage.io == &self.io);
            self.sweep.tick(storage, now);
            if (self.mail_on) {
                self.mail.tick(storage, now);
                self.alert_mail.tick(storage, now);
            }
            self.alert_hooks.tick(storage, now);
            // ESI's answers go back by their request's tag.
            var taken: u32 = 0;
            while (taken < cc.esi.queue.open_max) : (taken += 1) {
                const answer = self.esi.nextAnswer() orelse break;
                if (cc.esi.character_reads.isEsiTag(answer.tag)) {
                    self.reads.onAnswer(answer, now, self.login.unixNow(now));
                } else if (answer.tag == cc.esi.names_sweep.esi_tag) {
                    self.names.onAnswer(answer, now);
                } else if (answer.tag == cc.esi.industry_sweep.esi_tag) {
                    self.industry.onAnswer(answer, now);
                } else {
                    assert(answer.tag == cc.esi.affiliation_sweep.esi_tag);
                    self.affiliations.onAnswer(answer, now);
                }
            }
            self.affiliations.tick(now);
            self.names.tick(now);
            self.industry.tick(now);
            // The read jobs' refreshes come back through the login's pool loop.
            taken = 0;
            while (taken < cc.tokens.refresh.refreshes_max) : (taken += 1) {
                const done = self.login.nextRefreshDone() orelse break;
                const ours = self.reads.onFetched(done.tag, done.result, now, self.login.unixNow(now));
                assert(ours);
            }
            self.reads.tick(now, self.login.unixNow(now));
            self.online.tick(now);
            self.alerts.tick(now);
            self.planet_alerts.tick(now);
            self.contract_alerts.tick(now);
            self.corp_contract_alerts.tick(now);
            self.project_alerts.tick(now);
            self.industry_alerts.tick(now);
            self.den_alerts.tick(now);
            self.stockpile_alerts.tick(now);
            self.sde.tick(now);
            self.shelf.tick(now);
            self.fleet_sweep.tick(now, self.login.unixNow(now));
        }

        fn doneJobs(context: *anyopaque, done: cc.pg.driver.Done, now: u64) void {
            const self: *Self = @ptrCast(@alignCast(context));
            assert(done.tag == cc.tokens.sweep.job_tag or done.tag == cc.mail.sender.job_tag or
                done.tag == cc.esi.affiliation_store.job_tag or done.tag == cc.esi.names_store.job_tag or
                done.tag == cc.esi.industry_store.job_tag or
                done.tag == cc.esi.online_sweep.job_tag or cc.esi.character_reads_store.isJobTag(done.tag) or
                done.tag == cc.esi.online_sweep.alerts_spec.job_tag or done.tag == cc.esi.online_sweep.planets_spec.job_tag or
                done.tag == cc.esi.online_sweep.contracts_spec.job_tag or done.tag == cc.esi.online_sweep.corp_contracts_spec.job_tag or
                done.tag == cc.esi.online_sweep.projects_spec.job_tag or done.tag == cc.esi.online_sweep.industry_spec.job_tag or
                done.tag == cc.esi.online_sweep.dens_spec.job_tag or done.tag == cc.esi.online_sweep.stockpiles_spec.job_tag or
                done.tag == cc.sde.store.job_tag or done.tag == cc.alerts.mail_sweep.job_tag or
                done.tag == cc.alerts.hook_sweep.job_tag or done.tag == cc.industry.shelf.job_tag or
                done.tag == cc.users.fats_sweep.job_tag);
            if (cc.esi.character_reads_store.isJobTag(done.tag)) {
                const ended = self.reads_store.onDone(done);
                self.reads.onStored(ended.slot, ended.result, now, self.login.unixNow(now));
            } else if (done.tag == cc.tokens.sweep.job_tag) {
                self.sweep.onDone(done, now);
            } else if (done.tag == cc.esi.affiliation_store.job_tag) {
                self.affiliations.onStored(self.affiliation_store.onDone(done), now);
            } else if (done.tag == cc.esi.names_store.job_tag) {
                self.names.onStored(self.names_store.onDone(done), now);
            } else if (done.tag == cc.esi.industry_store.job_tag) {
                self.industry.onStored(self.industry_store.onDone(done), now);
            } else if (done.tag == cc.esi.online_sweep.job_tag) {
                self.online.onClaimed(self.online_store.onDone(done), now, self.login.unixNow(now));
            } else if (done.tag == cc.esi.online_sweep.alerts_spec.job_tag) {
                self.alerts.onClaimed(self.alerts_store.onDone(done), now, self.login.unixNow(now));
            } else if (done.tag == cc.esi.online_sweep.planets_spec.job_tag) {
                self.planet_alerts.onClaimed(self.planet_alerts_store.onDone(done), now, self.login.unixNow(now));
            } else if (done.tag == cc.esi.online_sweep.contracts_spec.job_tag) {
                self.contract_alerts.onClaimed(self.contract_alerts_store.onDone(done), now, self.login.unixNow(now));
            } else if (done.tag == cc.esi.online_sweep.corp_contracts_spec.job_tag) {
                self.corp_contract_alerts.onClaimed(self.corp_contract_alerts_store.onDone(done), now, self.login.unixNow(now));
            } else if (done.tag == cc.esi.online_sweep.projects_spec.job_tag) {
                self.project_alerts.onClaimed(self.project_alerts_store.onDone(done), now, self.login.unixNow(now));
            } else if (done.tag == cc.esi.online_sweep.industry_spec.job_tag) {
                self.industry_alerts.onClaimed(self.industry_alerts_store.onDone(done), now, self.login.unixNow(now));
            } else if (done.tag == cc.esi.online_sweep.dens_spec.job_tag) {
                self.den_alerts.onClaimed(self.den_alerts_store.onDone(done), now, self.login.unixNow(now));
            } else if (done.tag == cc.esi.online_sweep.stockpiles_spec.job_tag) {
                self.stockpile_alerts.onClaimed(self.stockpile_alerts_store.onDone(done), now, self.login.unixNow(now));
            } else if (done.tag == cc.sde.store.job_tag) {
                self.sde.onStored(self.sde_store.onDone(done), now);
            } else if (done.tag == cc.industry.shelf.job_tag) {
                self.shelf.onDone(done, now);
            } else if (done.tag == cc.users.fats_sweep.job_tag) {
                self.fleet_sweep.onDone(done, now);
            } else if (done.tag == cc.alerts.hook_sweep.job_tag) {
                self.alert_hooks.onDone(done, now);
            } else if (done.tag == cc.alerts.mail_sweep.job_tag) {
                assert(self.mail_on);
                self.alert_mail.onDone(done, now);
            } else {
                assert(self.mail_on);
                self.mail.onDone(done, now);
            }
        }

        /// Sets up the table sized from the config's `connections_max` (the limit the
        /// open-file check counted), the I/O type, the listener at the config's socket path,
        /// the loop and its login routes, during startup. Logs and returns the first
        /// failure, with everything before it closed, except a refused ring, which `serve`
        /// logs.
        fn open(self: *Self, startup: *cc.StartupAllocator, config: *const cc.config.Config, outbound: *Outbound) ServeError!void {
            assert(startup.allocationAllowed());
            assert(config.connections_max > 0 and config.connections_max <= cc.constants.http_connections_max);
            const gpa = startup.allocator();
            self.gpa = gpa;
            // The config's connections, plus the entries kept for the pools' connects.
            const reserved = cc.constants.connection_table_reserved;
            self.table = Table.initReserved(gpa, config.connections_max + reserved, reserved) catch |err| {
                std.log.err("connection table of {d}: {t}", .{ config.connections_max + reserved, err });
                return err;
            };
            errdefer self.table.deinit(gpa);
            // Before the listener, so a refused ring leaves only the table to free, and the
            // socket path is never given up and taken again for the fallback.
            initIo(&self.io, startup, &self.table, config.proxy_user) catch |err| {
                if (err != error.RingUnavailable) std.log.err(name ++ ": {t}", .{err});
                return err;
            };
            errdefer self.io.deinit();
            self.listener = cc.io.listener.open(config.socketPath()) catch |err| {
                std.log.err("listener {s}: {t}", .{ config.socketPath(), err });
                return err;
            };
            errdefer self.listener.close();
            const buffers = cc.constants.http_response_buffers_max;
            const settings: cc.live.server.Settings = .{ .login_ns = cc.constants.login_request_timeout_ns };
            self.server = Server.init(startup, &self.io, &self.table, self.listener.socket, buffers, settings) catch |err| {
                std.log.err("server loop: {t}", .{err});
                return err;
            };
            errdefer self.server.deinit(gpa);
            try self.openLogin(startup, outbound);
            errdefer self.driver.deinit(gpa);
            errdefer self.login.deinit(gpa);
            self.storage = Server.Storage.init(startup, &self.io, &self.table, .{
                .address = cc.io.Address.ipv4(cc.constants.postgres_address_ipv4, config.postgres_port),
                .user = cc.constants.postgres_username,
                .database = cc.constants.postgres_database,
                .password = outbound.postgres_password,
            }) catch |err| {
                std.log.err("Postgres driver: {t}", .{err});
                return err;
            };
            errdefer self.storage.deinit(gpa);
            self.books = gpa.create([2]cc.industry.book.Book) catch |err| {
                std.log.err("industry book: {t}", .{err});
                return err;
            };
            self.planner = gpa.create(cc.industry.planner.Planner) catch |err| {
                std.log.err("industry planner: {t}", .{err});
                gpa.destroy(self.books);
                return err;
            };
            assert(self.server.accepting and self.server.login != null);
            assert(self.table.capacity() == config.connections_max + self.table.reserved);
        }

        /// Sets up the Valkey driver and the login routes, one wait per table entry, and
        /// hands them to the loop, during startup. The login's clocks are read here, the I/O
        /// type's first.
        fn openLogin(self: *Self, startup: *cc.StartupAllocator, outbound: *Outbound) ServeError!void {
            assert(startup.allocationAllowed());
            assert(self.server.login == null);
            self.driver = Login.Driver.init(startup, &self.io, &self.table, .{
                .address = cc.io.Address.ipv4(cc.constants.valkey_address_ipv4, cc.constants.valkey_port),
                .username = cc.constants.valkey_username,
                .password = outbound.valkey_password,
            }) catch |err| {
                std.log.err("Valkey driver: {t}", .{err});
                return err;
            };
            errdefer self.driver.deinit(self.gpa);
            var settings = outbound.login;
            settings.clock_start_ns = self.io.now();
            settings.unix_start = try unixSeconds();
            self.login = Login.init(startup, &self.io, &self.driver, &outbound.outgoing, &outbound.cache, self.table.capacity(), settings) catch |err| {
                std.log.err("login routes: {t}", .{err});
                return err;
            };
            self.server.attachLogin(&self.login);
            assert(self.server.login == &self.login);
        }

        /// Sets up the I/O type in place: the ring's `init` returns it, epoll's fills it.
        fn initIo(io: *IO, startup: *cc.StartupAllocator, table: *Table, proxy_user: linux.uid_t) ServeError!void {
            assert(startup.allocationAllowed());
            assert(table.capacity() > 0);
            if (IO == Real) {
                io.* = try Real.init(startup, table, proxy_user);
            } else {
                try io.init(startup, table, proxy_user);
            }
        }

        /// Checks the schema on the Postgres driver (src/pg/roles.zig) until it is exactly
        /// the binary's, as the migrate unit leaves it, with the server's role kept apart
        /// from the audit log. An older schema, or none yet, is checked again after
        /// `postgres_schema_retry_ns`, and so is a job the driver couldn't run, until
        /// `postgres_migration_wait_ns` passes. Returns whether a stop signal came first;
        /// logs a failure.
        fn checkSchema(self: *Self, signals: *Stop) MigrationError!bool {
            assert(self.server.ticks == 0);
            assert(self.io.inFlight() == 0);
            const started = self.io.now();
            var submitted = false;
            var next_at = started;
            var ticks: u64 = 0;
            while (ticks < serve_ticks_max) : (ticks += 1) {
                const now = self.io.now();
                if (now - started > cc.constants.postgres_migration_wait_ns) return self.schemaTimedOut();
                if (!submitted and now >= next_at) {
                    self.schema_check = .{};
                    // The only job, so the line has room: QueueFull needs every job open.
                    assert(self.storage.open < cc.constants.postgres_jobs_max);
                    self.storage.submit(0, self.schema_check.exchange(), now) catch unreachable;
                    submitted = true;
                }
                const handled = self.pollStorage(now);
                self.storage.tick(self.io.now());
                if (self.storage.nextDone()) |done| {
                    submitted = false;
                    next_at = self.io.now() + cc.constants.postgres_schema_retry_ns;
                    if (done.result) |_| {
                        if (self.schema_check.found.? == .ready) return false;
                    } else |err| {
                        // Postgres unreachable, slow or restarting: the next round tries again.
                        if (err == error.ExchangeFailed) return self.schemaCheckFailed();
                    }
                }
                switch (signals.requested(if (handled == 0) idle_wait_ns else 0)) {
                    .none => {},
                    .signal, .broken => return true,
                }
            }
            unreachable; // serve_ticks_max is never reached.
        }

        fn schemaTimedOut(self: *const Self) MigrationError {
            const err = error.MigrationTimedOut;
            // The driver's counts say why: no connect, no login, or no answer in time; the
            // version seen says the migrate unit hasn't run.
            const counts = self.storage.counts;
            assert(self.schema_check.found != .ready);
            // Only startup checks the schema: the loop hasn't ticked.
            assert(self.server.ticks == 0);
            std.log.err("Postgres: the schema didn't reach version {d} within {d} s, last seen at {d} (connect failures {d}, " ++
                "login failures {d}, timeouts {d}, lost {d}): {t}", .{
                Migrator.version_latest,   cc.constants.postgres_migration_wait_ns / std.time.ns_per_s,
                self.schema_check.version, counts.connect_failures,
                counts.login_failures,     counts.timeouts,
                counts.lost,               err,
            });
            return err;
        }

        fn schemaCheckFailed(self: *const Self) MigrationError {
            const err = self.schema_check.failure.?;
            assert(self.schema_check.found == null);
            // Only startup checks the schema: the loop hasn't ticked.
            assert(self.server.ticks == 0);
            if (self.schema_check.failed) |sqlstate| {
                std.log.err("Postgres: schema check refused with SQLSTATE {s}: {t}", .{ &sqlstate, err });
            } else if (err == error.AuditLogOwned or err == error.AuditLogWritable) {
                std.log.err("Postgres: " ++ cc.constants.postgres_username ++ " could change audit_log; " ++
                    "the tables belong to " ++ cc.constants.postgres_owner_username ++ " (deploy/README.md): {t}", .{err});
            } else {
                std.log.err("Postgres: schema check: {t}", .{err});
            }
            return err;
        }

        /// Runs the token check (tokens/check.zig) on the Postgres driver, trying a job the
        /// driver couldn't run again until `postgres_migration_wait_ns` passes. Returns
        /// whether a stop signal came first; logs a failure.
        fn checkTokens(self: *Self, signals: *Stop, keys: *const cc.tokens.Keys) MigrationError!bool {
            assert(self.server.ticks == 0 and self.storage.waitingCount() == 0);
            assert(keys.count >= 1);
            const started = self.io.now();
            var submitted = false;
            var ticks: u64 = 0;
            while (ticks < serve_ticks_max) : (ticks += 1) {
                const now = self.io.now();
                if (now - started > cc.constants.postgres_migration_wait_ns) {
                    const err = error.TokenCheckTimedOut;
                    std.log.err("Postgres: the token check didn't finish within {d} s: {t}", .{
                        cc.constants.postgres_migration_wait_ns / std.time.ns_per_s, err,
                    });
                    return err;
                }
                if (!submitted) {
                    cc.tokens.check.Job.init(IO, &self.io, keys, &self.token_check) catch |err| {
                        std.log.err("token check: sealing a check value: {t}", .{err});
                        return err;
                    };
                    // The only job, so the line has room: QueueFull needs every job open.
                    assert(self.storage.open < cc.constants.postgres_jobs_max);
                    self.storage.submit(0, self.token_check.exchange(), now) catch unreachable;
                    submitted = true;
                }
                const handled = self.pollStorage(now);
                self.storage.tick(self.io.now());
                if (self.storage.nextDone()) |done| {
                    submitted = false;
                    if (done.result) |_| {
                        return false;
                    } else |err| {
                        if (err == error.ExchangeFailed) return self.tokenCheckFailed();
                    }
                }
                switch (signals.requested(if (handled == 0) idle_wait_ns else 0)) {
                    .none => {},
                    .signal, .broken => return true,
                }
            }
            unreachable; // serve_ticks_max is never reached.
        }

        fn tokenCheckFailed(self: *Self) MigrationError {
            const err = self.token_check.failure.?;
            if (self.token_check.sqlstate) |sqlstate| {
                std.log.err("Postgres: token check refused with SQLSTATE {s}: {t}", .{ &sqlstate, err });
            } else {
                std.log.err("token check against the key file: {t}", .{err});
            }
            assert(self.token_check.phase != .done);
            return err;
        }

        /// Hands every completion the I/O type has to the Postgres driver, the only one
        /// with operations out before serving. Returns how many there were.
        fn pollStorage(self: *Self, now: u64) u32 {
            assert(self.server.ticks == 0);
            var completions: [cc.constants.server_completions_batch]cc.io.Completion = undefined;
            var handled: u32 = 0;
            var polls: u32 = 0;
            while (polls < cc.live.server.polls_per_tick_max) : (polls += 1) {
                const count = self.io.poll(&completions);
                for (completions[0..count]) |completion| {
                    assert(Server.Storage.owns(completion.id));
                    self.storage.onCompletion(completion, now);
                }
                handled += count;
                if (count < completions.len) break;
            }
            assert(polls <= cc.live.server.polls_per_tick_max);
            return handled;
        }

        /// Closes everything after startup ended without serving: stops both drivers, ticks
        /// the Postgres driver until its connections are back (each ends within a login
        /// timeout and its drops), then closes in order.
        fn closeUnserved(self: *Self, startup: *cc.StartupAllocator, signals: *Stop) StopError!void {
            assert(self.server.ticks == 0);
            assert(!startup.allocationAllowed());
            self.login.stopDriver(self.io.now());
            if (!self.storage.stopping) self.storage.stop(self.io.now());
            // A connect in flight ends by its own deadline, the longest anything here waits;
            // drops and a cancel follow within a few ticks.
            const started = self.io.now();
            const bound = 2 * cc.constants.postgres_login_timeout_ns;
            var ticks: u64 = 0;
            while (!self.storage.finished() and ticks < serve_ticks_max) : (ticks += 1) {
                if (self.io.now() - started > bound) {
                    // Left to the process's exit, as a stop that didn't finish is.
                    const err = error.StopUnfinished;
                    std.log.err("Postgres: connections still out {d} s after startup ended: {t}", .{ bound / std.time.ns_per_s, err });
                    return err;
                }
                const handled = self.pollStorage(self.io.now());
                self.storage.tick(self.io.now());
                var taken: u32 = 0;
                while (taken < cc.pg.driver.jobs_max) : (taken += 1) _ = self.storage.nextDone() orelse break;
                // Signals only pace the wait here: the drain ends on its own.
                switch (signals.requested(if (handled == 0) idle_wait_ns else 0)) {
                    .none, .signal => {},
                    .broken => {
                        const pause: linux.timespec = .{ .sec = 0, .nsec = idle_wait_ns };
                        _ = linux.nanosleep(&pause, null);
                    },
                }
            }
            self.close(startup);
        }

        /// Ticks the loop until a stop signal, waiting on the signal after a tick that handled
        /// nothing.
        fn serveUntilStopped(self: *Self, signals: *Stop) void {
            assert(self.server.accepting);
            var ticks: u64 = 0;
            while (ticks < serve_ticks_max) : (ticks += 1) {
                const handled = self.server.tick();
                switch (signals.requested(if (handled == 0) idle_wait_ns else 0)) {
                    .none => {},
                    .signal, .broken => break,
                }
            }
            // Only a stop ends the loop: the loop never stops accepting by itself.
            assert(self.server.accepting);
        }

        /// Stops the loop (`Server.stop`), ends the accept in flight by connecting once, and
        /// ticks until no connection is left. A second stop signal, or `stopNs` passing, ends it early with
        /// `StopUnfinished`, logged.
        fn stopInOrder(self: *Self, signals: *Stop) StopError!void {
            assert(self.server.accepting);
            // Read first, so every deadline the stop leads to is set after it.
            const started = self.io.now();
            self.server.stop();
            if (self.server.accept != null) connectOnce(&self.listener.address);
            // Each tick may set a deadline up to a tick and an idle wait after the reading
            // above; the margin covers that, so a connection keeping to its deadlines is never
            // cut off by the bound.
            const bound = stopBoundNs(self.server.settings);
            var ticks: u64 = 0;
            while (!self.server.finished() and ticks < serve_ticks_max) : (ticks += 1) {
                if (self.io.now() - started > bound) return self.unfinished("its bound passed");
                const handled = self.server.tick();
                switch (signals.requested(if (handled == 0) idle_wait_ns else 0)) {
                    .none => {},
                    .signal => return self.unfinished("a second signal came"),
                    .broken => return self.unfinished("the stop signals' descriptor failed"),
                }
            }
            // finished means no connection and no accept, and a connection is released only
            // with nothing in flight, so the I/O type is empty too.
            assert(self.io.inFlight() == 0);
            assert(self.table.count() == 0);
        }

        fn unfinished(self: *const Self, why: []const u8) StopError {
            assert(why.len > 0);
            assert(!self.server.finished());
            const err = error.StopUnfinished;
            std.log.err("stop: {s} with {d} connections open and the accept {s}: {t}", .{
                why, self.table.count(), if (self.server.accept == null) "done" else "in flight", err,
            });
            return err;
        }

        /// Closes the I/O type, then the listener, then frees the loop's, the login's, the
        /// driver's and the table's memory, once nothing is left in flight.
        fn close(self: *Self, startup: *cc.StartupAllocator) void {
            assert(self.server.finished());
            assert(self.io.inFlight() == 0);
            self.io.deinit();
            self.listener.close();
            startup.beginShutdown();
            self.server.deinit(self.gpa);
            self.storage.deinit(self.gpa);
            self.gpa.destroy(self.books);
            self.gpa.destroy(self.planner);
            self.login.deinit(self.gpa);
            self.driver.deinit(self.gpa);
            self.table.deinit(self.gpa);
        }
    };
}

/// Checks the listener the loop is about to accept on (`listenerReady`), then writes the
/// version line, which says the server is ready. Each failure is logged, and a refused
/// listener writes nothing.
fn announceReady(socket: cc.io.Socket, path: []const u8) (cc.io.listener.CheckError || MainError)!void {
    assert(socket >= 0);
    assert(path.len > 0);
    try listenerReady(socket, path);
    writeAll(linux.STDOUT_FILENO, version_line) catch |err| {
        std.log.err("version line: {t}", .{err});
        return err;
    };
}

/// Checks that `socket` is a listening Unix stream socket on a path before the loop accepts
/// on it (io.listener.check), logging what it is otherwise.
fn listenerReady(socket: cc.io.Socket, path: []const u8) cc.io.listener.CheckError!void {
    assert(socket >= 0);
    assert(path.len > 0);
    cc.io.listener.check(socket) catch |err| {
        std.log.err("listener {s}: {t}", .{ path, err });
        return err;
    };
}

/// Connects to the listener at `address` once and closes the connection at once, so the
/// accept in flight completes and the loop can stop: it closes the connection as one whose
/// client sent nothing. Without blocking: a full backlog (EAGAIN) means a connection is
/// already waiting, which completes the accept as well. Any other failure is logged, and
/// the stop then waits for a client, a second signal, or its bound. The connection comes
/// from the server's own user. When that isn't the proxy's (in production, where nginx has
/// a user of its own), the accept refuses it with PeerRefused, counts it and logs it as a
/// refused connection, which is expected at every stop; when it is (a development setup
/// that names its own user as the proxy's), it is accepted and closed as a client that
/// sent nothing. Either way the accept completes, which is all the stop needs.
fn connectOnce(address: *const linux.sockaddr.un) void {
    assert(address.family == linux.AF.UNIX);
    assert(address.path[0] == '/');
    const rc = linux.socket(linux.AF.UNIX, linux.SOCK.STREAM | linux.SOCK.NONBLOCK | linux.SOCK.CLOEXEC, 0);
    if (linux.errno(rc) != .SUCCESS) {
        std.log.err("stop: socket for the last accept failed, errno {d}", .{@backingInt(linux.errno(rc))});
        return;
    }
    const fd: linux.fd_t = @intCast(rc);
    defer closeLogged(fd, "stop's connection");
    const connected = linux.errno(linux.connect(fd, @ptrCast(address), @sizeOf(linux.sockaddr.un)));
    switch (connected) {
        .SUCCESS, .AGAIN => {},
        else => std.log.err("stop: connect to end the last accept failed, errno {d}", .{@backingInt(connected)}),
    }
}

/// Closes `fd`, logging a failure: nothing else can be done about one.
fn closeLogged(fd: linux.fd_t, what: []const u8) void {
    assert(fd >= 0);
    assert(what.len > 0);
    const closed = linux.errno(linux.close(fd));
    if (closed != .SUCCESS) std.log.err("{s}: close failed, errno {d}", .{ what, @backingInt(closed) });
}

/// Closes every descriptor above standard error, all of them inherited, since the server
/// has opened none yet. Each would take a number the open-file limit keeps for a
/// connection. Logs and returns `InheritedFilesUnclosed` when the kernel refuses.
fn closeInheritedFiles() FileLimitError!void {
    const first: linux.fd_t = linux.STDERR_FILENO + 1;
    const last: linux.fd_t = std.math.maxInt(linux.fd_t);
    assert(first == 3);
    assert(first < last);
    const close_errno = linux.errno(linux.close_range(first, last, .{ .CLOEXEC = false, .UNSHARE = false }));
    if (close_errno != .SUCCESS) {
        const err = error.InheritedFilesUnclosed;
        std.log.err("inherited descriptors: close_range failed, errno {d}: {t}", .{ @backingInt(close_errno), err });
        return err;
    }
}

/// Refuses to start when `server_uid` is the overflow user named by the file at `path`, or
/// when that file can't be read or parsed, logging which; otherwise returns that overflow
/// user. `path` is the kernel's file in the server; tests pass their own.
fn refuseOverflowUser(path: [:0]const u8, server_uid: linux.uid_t) cc.overflow_user.CheckError!linux.uid_t {
    assert(path.len > 0);
    assert(server_uid != std.math.maxInt(linux.uid_t));
    return cc.overflow_user.check(path, server_uid) catch |err| {
        switch (err) {
            error.OverflowUser => std.log.err("server user {d} is the overflow user ({s}): {t}: " ++
                "run the server as its own user", .{ server_uid, path, err }),
            error.OverflowUidUnavailable, error.OverflowUidMalformed => std.log.err("overflow user: {s}: {t}: " ++
                "the server can't tell whether it runs as that user", .{ path, err }),
        }
        return err;
    };
}

/// Refuses a config whose proxy user is `overflow_uid`, the overflow user startup read,
/// logging why.
fn refuseOverflowProxy(overflow_uid: linux.uid_t, proxy_uid: linux.uid_t) cc.overflow_user.ProxyCheckError!void {
    assert(overflow_uid != std.math.maxInt(linux.uid_t));
    assert(proxy_uid != std.math.maxInt(linux.uid_t));
    cc.overflow_user.checkProxy(overflow_uid, proxy_uid) catch |err| {
        switch (err) {
            error.ProxyIsOverflowUser => std.log.err("config: proxy user {d} is the overflow user: {t}: " ++
                "set nginx's own user ID", .{ proxy_uid, err }),
        }
        return err;
    };
}

/// The open-file limit a config allowing `connections_max` connections needs: those, the
/// table entries kept for the pools' connections, and the descriptors besides them.
fn descriptorsNeeded(connections_max: u32) u64 {
    assert(connections_max > 0);
    assert(connections_max <= cc.constants.http_connections_max);
    const need = @as(u64, connections_max) + cc.constants.connection_table_reserved + descriptors_besides_connections;
    assert(need <= descriptors_needed_max);
    return need;
}

/// Decides what startup does about the open-file limit, from the soft and hard limits and
/// the descriptors the server needs. Pure, so every case is tested without touching the
/// process's limits. A raise goes to the need itself, never to the hard limit, so the
/// process keeps no more headroom than the descriptors it counts.
fn fileLimitAction(soft: u64, hard: u64, need: u64) FileLimitAction {
    assert(need > 0);
    // The kernel never reports a soft limit above the hard one (readFileLimit checks).
    assert(soft <= hard);
    if (soft >= need) return .keep;
    if (hard < need) return .refuse;
    return .{ .raise = need };
}

/// Makes sure the soft open-file limit is at least `need`: keeps it, raises it, or refuses
/// with a named error after logging what it read and the need.
fn ensureFileLimit(need: u64) FileLimitError!void {
    // Every caller's need covers the descriptors the server holds besides connections.
    assert(need > descriptors_besides_connections);
    const before = try readFileLimit(need);
    switch (fileLimitAction(before.cur, before.max, need)) {
        .keep => return,
        .refuse => {
            const err = error.FileLimitTooLow;
            std.log.err("open-file limit: soft {d}, hard {d}, need {d}: {t}: raise the hard limit " ++
                "(ulimit -Hn, or LimitNOFILE= under systemd) or lower connections_max", .{ before.cur, before.max, need, err });
            return err;
        },
        .raise => |soft| {
            // The raise this function acts on is the one its reading called for.
            assert(before.cur < soft and soft == need);
            const raised: linux.rlimit = .{ .cur = soft, .max = before.max };
            const raise_errno = linux.errno(linux.setrlimit(.NOFILE, &raised));
            if (raise_errno != .SUCCESS) {
                const err = error.FileLimitRaiseFailed;
                std.log.err("open-file limit: raising soft {d} to {d} (hard {d}) failed, errno {d}: {t}", .{
                    before.cur, soft, before.max, @backingInt(raise_errno), err,
                });
                return err;
            }
        },
    }
    // The limits are the kernel's, read back: a soft limit short again is a named error,
    // not an assertion, since another process can change them through prlimit at any time.
    const after = try readFileLimit(need);
    if (after.cur < need) {
        const err = error.FileLimitChanged;
        std.log.err("open-file limit: soft {d} after raising, hard {d}, need {d}: {t}", .{ after.cur, after.max, need, err });
        return err;
    }
}

/// Reads RLIMIT_NOFILE. `need` goes into the log line when the read fails.
fn readFileLimit(need: u64) FileLimitError!linux.rlimit {
    assert(need > descriptors_besides_connections);
    // Soft above hard, so a read that leaves it untouched can't pass the check below.
    var limit: linux.rlimit = .{ .cur = std.math.maxInt(u64), .max = 0 };
    const read_errno = linux.errno(linux.getrlimit(.NOFILE, &limit));
    if (read_errno != .SUCCESS) {
        const err = error.FileLimitUnavailable;
        std.log.err("open-file limit: getrlimit failed, errno {d} (need {d}): {t}", .{ @backingInt(read_errno), need, err });
        return err;
    }
    // Linux refuses any setrlimit with the soft limit above the hard one.
    assert(limit.cur <= limit.max);
    return limit;
}

/// Writes all of `bytes` to `fd`, or returns `error.StdoutUnavailable` when the descriptor
/// is closed, broken or stays full.
fn writeAll(fd: linux.fd_t, bytes: []const u8) MainError!void {
    assert(fd >= 0);
    assert(bytes.len > 0 and bytes.len <= version_line_max);
    var written: u32 = 0;
    var attempts: u32 = 0;
    while (written < bytes.len and attempts < write_attempts_max) {
        attempts += 1;
        const rest = bytes[written..];
        const rc = linux.write(fd, rest.ptr, rest.len);
        switch (linux.errno(rc)) {
            .SUCCESS => {
                // write never reports more bytes than it was given.
                assert(rc <= rest.len);
                written += @intCast(rc);
            },
            // A signal arrived, or the descriptor is non-blocking and full: retry within
            // the bound.
            .INTR, .AGAIN => {},
            // EBADF (closed), EIO, ENOSPC and the rest: there is nowhere to report the
            // version, so the program fails. EPIPE lands here only when SIGPIPE is ignored;
            // by default the kernel ends the process with SIGPIPE when the reader is gone.
            else => return error.StdoutUnavailable,
        }
    }
    assert(attempts <= write_attempts_max);
    assert(written <= bytes.len);
    if (written < bytes.len) return error.StdoutUnavailable;
}

const testing = std.testing;

test "main: writeAll delivers the whole line through a pipe" {
    var fds: [2]linux.fd_t = undefined;
    try testing.expectEqual(linux.E.SUCCESS, linux.errno(linux.pipe2(&fds, .{ .CLOEXEC = true })));
    defer _ = linux.close(fds[0]);
    defer _ = linux.close(fds[1]);

    try writeAll(fds[1], version_line);
    var buffer: [version_line_max]u8 = undefined;
    const rc = linux.read(fds[0], &buffer, buffer.len);
    try testing.expectEqual(linux.E.SUCCESS, linux.errno(rc));
    try testing.expectEqualStrings(version_line, buffer[0..rc]);
}

test "main: writeAll to a closed descriptor fails with StdoutUnavailable" {
    var fds: [2]linux.fd_t = undefined;
    try testing.expectEqual(linux.E.SUCCESS, linux.errno(linux.pipe2(&fds, .{ .CLOEXEC = true })));
    _ = linux.close(fds[0]);
    // Closed: the write end's number is no longer a valid descriptor.
    try testing.expectEqual(linux.E.SUCCESS, linux.errno(linux.close(fds[1])));
    try testing.expectError(error.StdoutUnavailable, writeAll(fds[1], version_line));
}

const program = "coalition-connection";

test "main: the config path is the one argument after the program's name" {
    const absolute = [_][*:0]const u8{ program, "/etc/coalition-connection/config.zon" };
    const path = try pathOf(&absolute);
    try testing.expectEqualStrings("/etc/coalition-connection/config.zon", path);
    try testing.expectEqual(@as(u8, 0), path[path.len]);
    // A relative path resolves against the working directory, which is the caller's choice.
    const relative = [_][*:0]const u8{ program, "config.zon" };
    try testing.expectEqualStrings("config.zon", try pathOf(&relative));
    // A dash anywhere but first is part of the path.
    const dashed = [_][*:0]const u8{ program, "/etc/coalition-connection/-config.zon" };
    const dashed_path = try pathOf(&dashed);
    try testing.expectEqualStrings("/etc/coalition-connection/-config.zon", dashed_path);
}

/// The config path `command` reads from `vector`, which must choose the automatic I/O type.
fn pathOf(vector: []const [*:0]const u8) ![:0]const u8 {
    const parsed = try command(.{ .vector = vector });
    try testing.expectEqual(IoChoice.automatic, parsed.io);
    return parsed.config_path;
}

test "main: no argument, or more than two, is ArgumentCount" {
    const empty_vector = [_][*:0]const u8{};
    try testing.expectError(error.ArgumentCount, pathOf(&empty_vector));
    const name_only = [_][*:0]const u8{program};
    try testing.expectError(error.ArgumentCount, pathOf(&name_only));
    const three = [_][*:0]const u8{ program, option_epoll, "/a.zon", "/b.zon" };
    try testing.expectError(error.ArgumentCount, pathOf(&three));
}

test "main: --io=epoll before the path chooses epoll; anything else first is OptionUnknown" {
    const epoll = [_][*:0]const u8{ program, option_epoll, "/etc/coalition-connection/config.zon" };
    const parsed = try command(.{ .vector = &epoll });
    try testing.expectEqual(IoChoice.epoll, parsed.io);
    try testing.expectEqualStrings("/etc/coalition-connection/config.zon", parsed.config_path);
    // Two paths, a prefix, a longer word, another case, the option's value alone, or an
    // empty first argument: none is the option.
    const firsts = [_][*:0]const u8{ "/a.zon", "--io=epol", "--io=epolll", "--io=EPOLL", "epoll", "--io", "" };
    for (firsts) |first| {
        const vector = [_][*:0]const u8{ program, first, "/b.zon" };
        try testing.expectError(error.OptionUnknown, command(.{ .vector = &vector }));
    }
    // The path after the option is checked as ever.
    const alone = [_][*:0]const u8{ program, option_epoll };
    try testing.expectError(error.PathIsOption, command(.{ .vector = &alone }));
    const twice = [_][*:0]const u8{ program, option_epoll, option_epoll };
    try testing.expectError(error.PathIsOption, command(.{ .vector = &twice }));
    const empty = [_][*:0]const u8{ program, option_epoll, "" };
    try testing.expectError(error.PathEmpty, command(.{ .vector = &empty }));
}

test "main: migrate takes the config path and the owner's password file, and runs on epoll" {
    const migrating = [_][*:0]const u8{ program, word_migrate, "/etc/c.zon", "/run/secrets/owner" };
    const parsed = try command(.{ .vector = &migrating });
    try testing.expectEqual(Mode.migrate, parsed.mode);
    try testing.expectEqual(IoChoice.epoll, parsed.io);
    try testing.expectEqualStrings("/etc/c.zon", parsed.config_path);
    try testing.expectEqualStrings("/run/secrets/owner", parsed.owner_password_path.?);
    // Without either path, or with one too many, it is ArgumentCount; each path is checked.
    const short = [_][*:0]const u8{ program, word_migrate, "/etc/c.zon" };
    try testing.expectError(error.ArgumentCount, command(.{ .vector = &short }));
    const alone = [_][*:0]const u8{ program, word_migrate };
    try testing.expectError(error.ArgumentCount, command(.{ .vector = &alone }));
    const long = [_][*:0]const u8{ program, word_migrate, "/a", "/b", "/c" };
    try testing.expectError(error.ArgumentCount, command(.{ .vector = &long }));
    const dashed = [_][*:0]const u8{ program, word_migrate, "/a", "-b" };
    try testing.expectError(error.PathIsOption, command(.{ .vector = &dashed }));
    const empty = [_][*:0]const u8{ program, word_migrate, "", "/b" };
    try testing.expectError(error.PathEmpty, command(.{ .vector = &empty }));
    // Only the exact word is the command; serving never carries an owner's password.
    const near = [_][*:0]const u8{ program, "migrat", "/a", "/b" };
    try testing.expectError(error.ArgumentCount, command(.{ .vector = &near }));
    const served = [_][*:0]const u8{ program, "/a" };
    try testing.expectEqual(@as(?[:0]const u8, null), (try command(.{ .vector = &served })).owner_password_path);
}

test "main: an empty argument is PathEmpty, and one starting with - is PathIsOption" {
    const empty = [_][*:0]const u8{ program, "" };
    try testing.expectError(error.PathEmpty, pathOf(&empty));
    const options = [_][*:0]const u8{ "-", "-h", "--help", "--version", "--", "-/etc/config.zon" };
    for (options) |option| {
        const vector = [_][*:0]const u8{ program, option };
        try testing.expectError(error.PathIsOption, pathOf(&vector));
    }
}

test "main: a path of config_file_path_max bytes is accepted; one byte more is PathTooLong" {
    var buffer: [config_path_max + 2]u8 = @splat('a');
    buffer[0] = '/';
    buffer[config_path_max] = 0;
    const longest = [_][*:0]const u8{ program, buffer[0..config_path_max :0] };
    const path = try pathOf(&longest);
    try testing.expectEqual(@as(usize, config_path_max), path.len);
    // The path is the argument itself, not a copy.
    try testing.expectEqual(@intFromPtr(&buffer), @intFromPtr(path.ptr));

    // One byte more, and the scan stops at the bound, one byte before the argument's NUL.
    buffer[config_path_max] = 'a';
    buffer[config_path_max + 1] = 0;
    const over = [_][*:0]const u8{ program, buffer[0 .. config_path_max + 1 :0] };
    try testing.expectError(error.PathTooLong, pathOf(&over));
}

test "main: the version line names the program and ends in a newline" {
    try testing.expect(std.mem.startsWith(u8, version_line, "coalition-connection "));
    try testing.expect(std.mem.endsWith(u8, version_line, "\n"));
    try testing.expectEqual(@as(usize, 1), std.mem.count(u8, version_line, "\n"));
}

test "main: descriptorsNeeded is the config's connections, the pools' entries and the descriptors besides them" {
    const reserved: u64 = cc.constants.connection_table_reserved;
    try testing.expectEqual(1 + reserved + descriptors_besides_connections, descriptorsNeeded(1));
    try testing.expectEqual(1024 + reserved + descriptors_besides_connections, descriptorsNeeded(1024));
    try testing.expectEqual(descriptors_needed_max, descriptorsNeeded(cc.constants.http_connections_max));
}

test "main: fileLimitAction keeps, raises or refuses at need - 1, need and need + 1" {
    const need: u64 = descriptors_needed_max;
    // A soft limit well short of the need, derived from it so the cases hold for any limit.
    const short: u64 = need / 2;
    const unlimited = std.math.maxInt(u64);
    // Soft limit at need - 1, need and need + 1, with the hard limit at its largest.
    try testing.expectEqual(FileLimitAction{ .raise = need }, fileLimitAction(need - 1, unlimited, need));
    try testing.expectEqual(FileLimitAction.keep, fileLimitAction(need, unlimited, need));
    try testing.expectEqual(FileLimitAction.keep, fileLimitAction(need + 1, unlimited, need));
    // Hard limit at need - 1, need and need + 1, with the soft limit short.
    try testing.expectEqual(FileLimitAction.refuse, fileLimitAction(short, need - 1, need));
    try testing.expectEqual(FileLimitAction{ .raise = need }, fileLimitAction(short, need, need));
    try testing.expectEqual(FileLimitAction{ .raise = need }, fileLimitAction(short, need + 1, need));
    // Both limits at need - 1, need and need + 1.
    try testing.expectEqual(FileLimitAction.refuse, fileLimitAction(need - 1, need - 1, need));
    try testing.expectEqual(FileLimitAction.keep, fileLimitAction(need, need, need));
    try testing.expectEqual(FileLimitAction.keep, fileLimitAction(need + 1, need + 1, need));
}

test "main: fileLimitAction raises to the need, never to the hard limit, and never lowers" {
    const need: u64 = descriptors_needed_max;
    const unlimited = std.math.maxInt(u64);
    // A raise asks for exactly the need, however much room the hard limit leaves.
    try testing.expectEqual(FileLimitAction{ .raise = need }, fileLimitAction(0, unlimited, need));
    // A soft limit of 0 with a hard limit of 0 can't be raised.
    try testing.expectEqual(FileLimitAction.refuse, fileLimitAction(0, 0, need));
    // A soft limit already far above the need is kept, not lowered to it.
    try testing.expectEqual(FileLimitAction.keep, fileLimitAction(need * 4, unlimited, need));
}

/// Exit statuses of the forked children in the tests below. 0 means the child saw what the
/// test expects; the others say which step went wrong, so a failure names its cause.
const child_ok: u8 = 0;
const child_setup_failed: u8 = 10;
const child_wrong_result: u8 = 11;
const child_limit_wrong: u8 = 12;
const child_hard_too_low: u8 = 13;
const child_inherited_open: u8 = 14;

/// Polls for a child's exit, `wait_poll_ns` apart. Reason: a child here does a few
/// syscalls, so 2,000 polls of 5 ms (10 s) is ample; past it the child is killed and the
/// test fails instead of hanging.
const wait_polls_max: u32 = 2_000;
const wait_poll_ns: u32 = 5 * std.time.ns_per_ms;

/// Bytes of a child's stderr kept, and read calls taken to drain it. Reason: a child logs
/// at most a few lines, and the pipe is drained only after the child has exited.
const child_stderr_max: u32 = 4096;
const child_stderr_reads_max: u32 = 64;

/// The short soft open-file limit the children start from: enough for the standard streams
/// and a few test descriptors, and far below any need.
const child_soft_limit: u64 = 64;

comptime {
    // The children's short soft limit is below the smallest need they ask for: 1,024
    // connections (the config in the start test) or the machine's hard limit, minus one.
    assert(child_soft_limit + 1 < descriptorsNeeded(1024));
    assert(child_stderr_max > 0 and child_stderr_reads_max > 0);
}

/// What a forked child left: its exit status and what it wrote to stderr.
const ChildResult = struct {
    status: u8,
    stderr_len: u32,
    stderr: [child_stderr_max]u8,
};

/// Runs `body` in a forked child, so changing limits or closing descriptors there can't
/// touch the test runner, and returns its exit status and its stderr, read from a pipe.
fn runInChild(comptime body: fn () u8) !ChildResult {
    var pipe: [2]linux.fd_t = undefined;
    try testing.expectEqual(linux.E.SUCCESS, linux.errno(linux.pipe2(&pipe, .{ .CLOEXEC = true })));
    defer _ = linux.close(pipe[0]);
    const pid_rc = linux.fork();
    if (linux.errno(pid_rc) != .SUCCESS) {
        _ = linux.close(pipe[1]);
        return error.TestUnexpectedResult;
    }
    if (pid_rc == 0) {
        // The child: stderr becomes the pipe's write end, and stdout goes nowhere.
        if (linux.errno(linux.dup2(pipe[1], linux.STDERR_FILENO)) != .SUCCESS) linux.exit_group(child_setup_failed);
        const null_rc = linux.open("/dev/null", .{ .ACCMODE = .WRONLY, .CLOEXEC = true }, 0);
        if (linux.errno(null_rc) != .SUCCESS) linux.exit_group(child_setup_failed);
        if (linux.errno(linux.dup2(@intCast(null_rc), linux.STDOUT_FILENO)) != .SUCCESS) linux.exit_group(child_setup_failed);
        linux.exit_group(body());
    }
    _ = linux.close(pipe[1]);
    const pid: linux.pid_t = @intCast(pid_rc);
    assert(pid > 0);
    const status = try waitChild(pid);
    var result: ChildResult = .{ .status = status, .stderr_len = 0, .stderr = undefined };
    result.stderr_len = drainPipe(pipe[0], &result.stderr);
    assert(result.stderr_len <= child_stderr_max);
    if (result.status != child_ok) {
        std.debug.print("child exited {d}; stderr:\n{s}\n", .{ result.status, result.stderr[0..result.stderr_len] });
    }
    return result;
}

/// Waits for `pid` to exit within `wait_polls_max` polls, killing and reaping it past that.
/// A child that ends on a signal (an assertion's panic, say) fails the test.
fn waitChild(pid: linux.pid_t) !u8 {
    assert(pid > 0);
    var polls: u32 = 0;
    while (polls < wait_polls_max) : (polls += 1) {
        var raw: i32 = 0;
        const rc = linux.waitpid(pid, &raw, linux.W.NOHANG);
        const errno = linux.errno(rc);
        if (errno == .INTR) continue;
        try testing.expectEqual(linux.E.SUCCESS, errno);
        if (rc == 0) {
            const pause: linux.timespec = .{ .sec = 0, .nsec = wait_poll_ns };
            _ = linux.nanosleep(&pause, null);
            continue;
        }
        // waitpid reports on the one child it was asked about.
        assert(rc == @as(usize, @intCast(pid)));
        const status: u32 = @bitCast(raw);
        if (!linux.W.IFEXITED(status)) {
            std.debug.print("child ended on signal {d}\n", .{@backingInt(linux.W.TERMSIG(status))});
            return error.TestUnexpectedResult;
        }
        return linux.W.EXITSTATUS(status);
    }
    _ = linux.kill(pid, .KILL);
    var raw: i32 = 0;
    _ = linux.waitpid(pid, &raw, 0);
    std.debug.print("child still running after {d} polls; killed\n", .{wait_polls_max});
    return error.TestUnexpectedResult;
}

/// Reads what is left in a pipe whose write ends are all closed, up to the buffer's size.
fn drainPipe(fd: linux.fd_t, buffer: *[child_stderr_max]u8) u32 {
    assert(fd >= 0);
    var len: u32 = 0;
    var reads: u32 = 0;
    while (len < buffer.len and reads < child_stderr_reads_max) : (reads += 1) {
        const rc = linux.read(fd, buffer[len..].ptr, buffer.len - len);
        const errno = linux.errno(rc);
        if (errno == .INTR) continue;
        if (errno != .SUCCESS or rc == 0) break;
        assert(rc <= buffer.len - len);
        len += @intCast(rc);
    }
    assert(len <= buffer.len);
    return len;
}

/// The child's open-file limits, or exit with `child_setup_failed`.
fn childFileLimit() linux.rlimit {
    var limit: linux.rlimit = .{ .cur = 0, .max = 0 };
    if (linux.errno(linux.getrlimit(.NOFILE, &limit)) != .SUCCESS) linux.exit_group(child_setup_failed);
    // Linux refuses any setrlimit with the soft limit above the hard one.
    assert(limit.cur <= limit.max);
    // Even a test runner's child keeps its standard streams under the limit.
    assert(limit.cur >= 3);
    return limit;
}

/// Sets both open-file limits, or exits the child with `child_setup_failed`.
fn childSetFileLimit(soft: u64, hard: u64) void {
    assert(soft <= hard);
    // Every child starts with a short soft limit, so the server has to act.
    assert(soft == child_soft_limit);
    const limit: linux.rlimit = .{ .cur = soft, .max = hard };
    if (linux.errno(linux.setrlimit(.NOFILE, &limit)) != .SUCCESS) linux.exit_group(child_setup_failed);
}

/// Child: the hard limit drops to one below the need, so ensureFileLimit must refuse with
/// FileLimitTooLow and leave the soft limit alone. The need is the largest one, or the
/// machine's own hard limit if that is lower, so the test runs on any machine.
fn childRefusesShortHardLimit() u8 {
    const hard = @min(childFileLimit().max, descriptors_needed_max) - 1;
    if (hard <= child_soft_limit) return child_hard_too_low;
    childSetFileLimit(child_soft_limit, hard);
    const result = ensureFileLimit(hard + 1);
    const left = childFileLimit();
    if (left.cur != child_soft_limit or left.max != hard) return child_limit_wrong;
    result catch |err| return if (err == error.FileLimitTooLow) child_ok else child_wrong_result;
    return child_wrong_result;
}

/// Child: the soft limit drops to `child_soft_limit` with the hard limit kept, so
/// ensureFileLimit must raise the soft limit to exactly the need and keep the hard limit.
fn childRaisesShortSoftLimit() u8 {
    const hard = childFileLimit().max;
    const need = @min(hard, descriptors_needed_max);
    if (need <= child_soft_limit + 1) return child_hard_too_low;
    childSetFileLimit(child_soft_limit, hard);
    ensureFileLimit(need) catch return child_wrong_result;
    const after = childFileLimit();
    if (after.cur != need or after.max != hard) return child_limit_wrong;
    return child_ok;
}

/// The fields after the first three, as the example config has them.
const child_config_rest = ".eve_client_id = \"0123456789abcdef0123456789abcdef\", " ++
    ".eve_callback_url = \"https://auth.example.org/sso/callback\", " ++
    ".eve_client_secret_file = \"/run/secrets/eve-client-secret\", " ++
    ".valkey_password_file = \"/run/secrets/valkey-password\", " ++
    ".ca_bundle_file = \"/etc/pki/tls/certs/ca-bundle.crt\", " ++
    ".postgres_port = 5432, .postgres_password_file = \"/run/secrets/postgres-app-password\", " ++
    ".token_key_file = \"/run/secrets/token-key\"";

/// The config the start test hands prepare: the example config's fields.
const child_config = ".{ .socket_path = \"/run/coalition-connection/app.sock\", .connections_max = 1024, .proxy_user = 101, " ++
    child_config_rest ++ " }\n";

/// Child: a start through prepare, up to where components size their memory, with a short
/// soft limit and an extra descriptor inherited. The config comes from a memory file on
/// standard input, the one descriptor above which startup closes everything. After
/// prepare, the soft limit is the config's need and the extra descriptor is closed.
fn childStartRaisesLimitAndClosesInherited() u8 {
    const hard = childFileLimit().max;
    const need = descriptorsNeeded(1024);
    if (hard < need) return child_hard_too_low;
    const memory_rc = linux.memfd_create("config", linux.MFD.CLOEXEC);
    if (linux.errno(memory_rc) != .SUCCESS) return child_setup_failed;
    const written = linux.write(@intCast(memory_rc), child_config, child_config.len);
    if (linux.errno(written) != .SUCCESS or written != child_config.len) return child_setup_failed;
    // A memfd starts 0777, and the config refuses a file others may write.
    if (linux.errno(linux.fchmod(@intCast(memory_rc), 0o600)) != .SUCCESS) return child_setup_failed;
    if (linux.errno(linux.dup2(@intCast(memory_rc), linux.STDIN_FILENO)) != .SUCCESS) return child_setup_failed;
    // memory_rc itself stays open: one more inherited descriptor startup must close.
    const inherited: linux.fd_t = @intCast(memory_rc);
    assert(inherited > linux.STDERR_FILENO);
    childSetFileLimit(child_soft_limit, hard);
    const overflow_uid = cc.overflow_user.read(cc.overflow_user.overflow_uid_path) catch return child_setup_failed;
    var startup: cc.StartupAllocator = .init(std.heap.page_allocator, cc.constants.memory_budget_bytes);
    if (linux.geteuid() == overflow_uid) {
        // Run as the overflow user, the start must stop before it reads the config.
        _ = prepare(&startup, "/proc/self/fd/0", cc.overflow_user.overflow_uid_path) catch |err| return if (err == error.OverflowUser) child_ok else child_wrong_result;
        return child_wrong_result;
    }
    const config = prepare(&startup, "/proc/self/fd/0", cc.overflow_user.overflow_uid_path) catch return child_wrong_result;
    if (config.connections_max != 1024 or config.proxy_user != 101) return child_wrong_result;
    const after = childFileLimit();
    if (after.cur != need or after.max != hard) return child_limit_wrong;
    const flags = linux.fcntl(inherited, linux.F.GETFD, 0);
    if (linux.errno(flags) != .BADF) return child_inherited_open;
    return child_ok;
}

test "main: a hard open-file limit below the need refuses with FileLimitTooLow and logs it" {
    const result = try runInChild(childRefusesShortHardLimit);
    try testing.expectEqual(child_ok, result.status);
    const logged = result.stderr[0..result.stderr_len];
    try testing.expect(std.mem.find(u8, logged, "open-file limit: soft 64, hard ") != null);
    try testing.expect(std.mem.find(u8, logged, ": FileLimitTooLow: raise the hard limit") != null);
}

test "main: a short soft open-file limit is raised to exactly the need, silently" {
    const result = try runInChild(childRaisesShortSoftLimit);
    try testing.expectEqual(child_ok, result.status);
    try testing.expectEqual(@as(u32, 0), result.stderr_len);
}

test "main: a start raises the soft limit to the config's need and closes inherited files" {
    const result = try runInChild(childStartRaisesLimitAndClosesInherited);
    try testing.expectEqual(child_ok, result.status);
    const overflow_uid = try cc.overflow_user.read(cc.overflow_user.overflow_uid_path);
    if (linux.geteuid() == overflow_uid) {
        // Run as the overflow user, the start logs its refusal and nothing else.
        const logged = result.stderr[0..result.stderr_len];
        try testing.expect(std.mem.endsWith(u8, logged, ": OverflowUser: run the server as its own user\n"));
        try testing.expectEqual(@as(usize, 1), std.mem.count(u8, logged, "\n"));
        return;
    }
    // A clean start logs nothing.
    try testing.expectEqual(@as(u32, 0), result.stderr_len);
}

/// Child: writes `bytes` into a memory file and runs refuseOverflowUser on it for the
/// child's own user, which must fail with `expected`.
fn childOverflowFile(bytes: []const u8, expected: cc.overflow_user.CheckError) u8 {
    assert(bytes.len > 0);
    var path_bytes: [overflow_path_size]u8 = @splat(0);
    const path = childMemoryFile(bytes, &path_bytes) orelse return child_setup_failed;
    _ = refuseOverflowUser(path, linux.geteuid()) catch |err| return if (err == expected) child_ok else child_wrong_result;
    return child_wrong_result;
}

/// Room for a /proc/self/fd path and its NUL.
const overflow_path_size: u32 = 32;

/// Writes `bytes` into a new memory file and returns its /proc/self/fd path, written into
/// `path_bytes`, or null when the child can't set it up. The file stays open.
fn childMemoryFile(bytes: []const u8, path_bytes: *[overflow_path_size]u8) ?[:0]const u8 {
    assert(bytes.len > 0);
    const memory_rc = linux.memfd_create("overflowuid", linux.MFD.CLOEXEC);
    if (linux.errno(memory_rc) != .SUCCESS) return null;
    const fd: linux.fd_t = @intCast(memory_rc);
    const written = linux.write(fd, bytes.ptr, bytes.len);
    if (linux.errno(written) != .SUCCESS or written != bytes.len) return null;
    const path = std.fmt.bufPrintSentinel(path_bytes, "/proc/self/fd/{d}", .{fd}, 0) catch return null;
    assert(path.len > "/proc/self/fd/".len);
    return path;
}

/// Child: a whole start through run, with an overflow user file naming the child's own
/// user and a config path that doesn't exist. The start must stop at the overflow user,
/// before it reads the config, which would fail with ConfigUnavailable.
fn childStartRefusesOverflowUserBeforeConfig() u8 {
    var line: [cc.constants.overflow_uid_file_size_max]u8 = undefined;
    const bytes = std.fmt.bufPrint(&line, "{d}\n", .{linux.geteuid()}) catch return child_setup_failed;
    var path_bytes: [overflow_path_size]u8 = @splat(0);
    const path = childMemoryFile(bytes, &path_bytes) orelse return child_setup_failed;
    // Startup closes every descriptor above standard error first, so the file goes on
    // standard input, the one way it stays open into the check.
    const opened = linux.open(path, .{ .ACCMODE = .RDONLY, .CLOEXEC = true }, 0);
    if (linux.errno(opened) != .SUCCESS) return child_setup_failed;
    if (linux.errno(linux.dup2(@intCast(opened), linux.STDIN_FILENO)) != .SUCCESS) return child_setup_failed;
    run(config_missing_path, "/proc/self/fd/0", .automatic) catch |err| return if (err == error.OverflowUser) child_ok else child_wrong_result;
    return child_wrong_result;
}

const config_missing_path = "/nonexistent/coalition-connection.zon";

/// Child: a start through prepare whose config names a proxy user, with an overflow user
/// file naming that same user, which is not the child's own (so the server's own check
/// passes). The config is read, then refused for its proxy user, before the open-file
/// limit, lowered first so a later check would have to raise it, is touched. Both files are
/// memory files reopened on standard input and standard output, which startup keeps.
fn childStartRefusesOverflowProxy() u8 {
    const own = linux.geteuid();
    const proxy: linux.uid_t = if (own == 0) 1 else own - 1;
    var config_text: [640]u8 = undefined;
    const config_bytes = std.fmt.bufPrint(&config_text, ".{{ .socket_path = \"/run/coalition-connection/app.sock\", " ++
        ".connections_max = 1024, .proxy_user = {d}, " ++ child_config_rest ++ " }}\n", .{proxy}) catch return child_setup_failed;
    var overflow_text: [cc.constants.overflow_uid_file_size_max]u8 = undefined;
    const overflow_bytes = std.fmt.bufPrint(&overflow_text, "{d}\n", .{proxy}) catch return child_setup_failed;
    var config_path: [overflow_path_size]u8 = @splat(0);
    const config_file = childMemoryFile(config_bytes, &config_path) orelse return child_setup_failed;
    var overflow_path: [overflow_path_size]u8 = @splat(0);
    const overflow_file = childMemoryFile(overflow_bytes, &overflow_path) orelse return child_setup_failed;
    if (!childFileOn(config_file, linux.STDIN_FILENO)) return child_setup_failed;
    if (!childFileOn(overflow_file, linux.STDOUT_FILENO)) return child_setup_failed;
    const hard = childFileLimit().max;
    if (hard < descriptorsNeeded(1024)) return child_hard_too_low;
    childSetFileLimit(child_soft_limit, hard);
    var startup: cc.StartupAllocator = .init(std.heap.page_allocator, cc.constants.memory_budget_bytes);
    _ = prepare(&startup, "/proc/self/fd/0", "/proc/self/fd/1") catch |err| {
        const after = childFileLimit();
        if (after.cur != child_soft_limit or after.max != hard) return child_limit_wrong;
        return if (err == error.ProxyIsOverflowUser) child_ok else child_wrong_result;
    };
    return child_wrong_result;
}

/// Opens the memory file at `path` again on descriptor `low`, and says whether it could.
fn childFileOn(path: [:0]const u8, low: linux.fd_t) bool {
    assert(path.len > 0);
    assert(low == linux.STDIN_FILENO or low == linux.STDOUT_FILENO);
    const opened = linux.open(path, .{ .ACCMODE = .RDONLY, .CLOEXEC = true }, 0);
    if (linux.errno(opened) != .SUCCESS) return false;
    // A memfd starts 0777, and the config refuses a file others may write.
    if (linux.errno(linux.fchmod(@intCast(opened), 0o600)) != .SUCCESS) return false;
    return linux.errno(linux.dup2(@intCast(opened), low)) == .SUCCESS;
}

/// Child: the overflow user named in the file is the child's own user.
fn childRefusesOverflowUser() u8 {
    var line: [cc.constants.overflow_uid_file_size_max]u8 = undefined;
    const bytes = std.fmt.bufPrint(&line, "{d}\n", .{linux.geteuid()}) catch return child_setup_failed;
    return childOverflowFile(bytes, error.OverflowUser);
}

/// Child: the overflow user file holds no number.
fn childRefusesMalformedOverflowFile() u8 {
    return childOverflowFile("nobody\n", error.OverflowUidMalformed);
}

/// Child: the overflow user file doesn't exist.
fn childRefusesMissingOverflowFile() u8 {
    const path = "/nonexistent/overflowuid";
    _ = refuseOverflowUser(path, linux.geteuid()) catch |err| {
        return if (err == error.OverflowUidUnavailable) child_ok else child_wrong_result;
    };
    return child_wrong_result;
}

/// Child: a whole start through run with an overflow user file that doesn't exist and a
/// config path that doesn't either. The start must stop at the overflow user file, never
/// guessing a default, before it reads the config.
fn childStartRefusesMissingOverflowFile() u8 {
    run(config_missing_path, "/nonexistent/overflowuid", .automatic) catch |err| {
        return if (err == error.OverflowUidUnavailable) child_ok else child_wrong_result;
    };
    return child_wrong_result;
}

test "main: running as the overflow user refuses to start with OverflowUser and logs it" {
    const result = try runInChild(childRefusesOverflowUser);
    try testing.expectEqual(child_ok, result.status);
    const logged = result.stderr[0..result.stderr_len];
    try testing.expect(std.mem.find(u8, logged, " is the overflow user (/proc/self/fd/") != null);
    try testing.expect(std.mem.find(u8, logged, "): OverflowUser: run the server as its own user\n") != null);
}

test "main: an overflow user file that can't be read or parsed refuses to start and logs it" {
    const missing = try runInChild(childRefusesMissingOverflowFile);
    try testing.expectEqual(child_ok, missing.status);
    try testing.expect(std.mem.endsWith(u8, missing.stderr[0..missing.stderr_len], "overflow user: " ++
        "/nonexistent/overflowuid: OverflowUidUnavailable: the server can't tell whether it runs as that user\n"));
    const malformed = try runInChild(childRefusesMalformedOverflowFile);
    try testing.expectEqual(child_ok, malformed.status);
    const logged = malformed.stderr[0..malformed.stderr_len];
    try testing.expect(std.mem.find(u8, logged, ": OverflowUidMalformed: the server can't tell") != null);
}

test "main: a start as the overflow user stops before it reads the config" {
    const result = try runInChild(childStartRefusesOverflowUserBeforeConfig);
    try testing.expectEqual(child_ok, result.status);
    const logged = result.stderr[0..result.stderr_len];
    try testing.expect(std.mem.endsWith(u8, logged, ": OverflowUser: run the server as its own user\n"));
    // One line: the config was never read, so nothing names it.
    try testing.expectEqual(@as(usize, 1), std.mem.count(u8, logged, "\n"));
    try testing.expect(std.mem.find(u8, logged, "config") == null);
}

test "main: a config whose proxy user is the overflow user is refused, and it is logged" {
    const result = try runInChild(childStartRefusesOverflowProxy);
    try testing.expectEqual(child_ok, result.status);
    const logged = result.stderr[0..result.stderr_len];
    try testing.expect(std.mem.endsWith(u8, logged, " is the overflow user: ProxyIsOverflowUser: set nginx's own user ID\n"));
    try testing.expect(std.mem.find(u8, logged, "config: proxy user ") != null);
    try testing.expectEqual(@as(usize, 1), std.mem.count(u8, logged, "\n"));
}

test "main: a start whose overflow user file can't be read stops before the config" {
    const result = try runInChild(childStartRefusesMissingOverflowFile);
    try testing.expectEqual(child_ok, result.status);
    const logged = result.stderr[0..result.stderr_len];
    try testing.expect(std.mem.endsWith(u8, logged, "/nonexistent/overflowuid: OverflowUidUnavailable: " ++
        "the server can't tell whether it runs as that user\n"));
    try testing.expect(std.mem.find(u8, logged, "coalition-connection.zon") == null);
}

/// Child: a TCP socket listening on the loopback and a Unix stream socket bound to no path
/// are each refused before the loop would accept on them, with the check's error logged.
fn childRefusesListenersNotLocal() u8 {
    const tcp_rc = linux.socket(linux.AF.INET, linux.SOCK.STREAM | linux.SOCK.CLOEXEC, 0);
    if (linux.errno(tcp_rc) != .SUCCESS) return child_setup_failed;
    const tcp: linux.fd_t = @intCast(tcp_rc);
    // Port 0: the kernel picks a free one, so the test never collides with a service.
    const loopback: linux.sockaddr.in = .{ .port = 0, .addr = std.mem.nativeToBig(u32, 0x7f000001) };
    if (linux.errno(linux.bind(tcp, @ptrCast(&loopback), @sizeOf(linux.sockaddr.in))) != .SUCCESS) return child_setup_failed;
    if (linux.errno(linux.listen(tcp, 1)) != .SUCCESS) return child_setup_failed;
    // announceReady is what serve runs before the first accept: it refuses before it
    // writes the version line.
    if (announceReady(tcp, "tcp")) |_| return child_wrong_result else |err| if (err != error.ListenerNotLocal) return child_wrong_result;
    const unix_rc = linux.socket(linux.AF.UNIX, linux.SOCK.STREAM | linux.SOCK.CLOEXEC, 0);
    if (linux.errno(unix_rc) != .SUCCESS) return child_setup_failed;
    const unnamed: linux.fd_t = @intCast(unix_rc);
    // A bind with the family alone gives it an abstract address the kernel picks: no path.
    const family: linux.sockaddr.un = .{ .path = @splat(0) };
    if (linux.errno(linux.bind(unnamed, @ptrCast(&family), @sizeOf(linux.sa_family_t))) != .SUCCESS) return child_setup_failed;
    if (linux.errno(linux.listen(unnamed, 1)) != .SUCCESS) return child_setup_failed;
    announceReady(unnamed, "unnamed") catch |err| return if (err == error.ListenerNotOnPath) child_ok else child_wrong_result;
    return child_wrong_result;
}

test "main: a TCP listener, or a Unix one on no path, is refused before the loop accepts on it" {
    const result = try runInChild(childRefusesListenersNotLocal);
    try testing.expectEqual(child_ok, result.status);
    const logged = result.stderr[0..result.stderr_len];
    try testing.expect(std.mem.find(u8, logged, "listener tcp: ListenerNotLocal\n") != null);
    try testing.expect(std.mem.find(u8, logged, "listener unnamed: ListenerNotOnPath\n") != null);
}

/// A classic BPF instruction, as seccomp filters take them (`struct sock_filter`).
const SockFilter = extern struct { code: u16, jt: u8, jf: u8, k: u32 };
/// A filter program (`struct sock_fprog`).
const SockFprog = extern struct { len: u16, filter: [*]const SockFilter };

/// The calling convention a seccomp filter sees (AUDIT_ARCH_*, linux/audit.h). Written
/// out because the standard library's `linux.AUDIT.ARCH.current` doesn't compile in 0.17.1.
const audit_arch: u32 = switch (builtin.cpu.arch) {
    .x86_64 => 0xc000003e,
    .aarch64 => 0xc00000b7,
    else => @compileError("refuseRing: add this architecture's AUDIT_ARCH value"),
};

/// Makes io_uring_setup fail with `errno` for this process from here on, and lets every
/// other call through, with a seccomp filter, as a container's profile or the
/// `kernel.io_uring_disabled` sysctl would. For a forked test child only: it can't be undone.
fn refuseRing(errno: linux.E) error{SeccompFailed}!void {
    assert(errno != .SUCCESS);
    assert(@backingInt(errno) <= 0xffff); // SECCOMP_RET_DATA holds 16 bits.
    const bpf = linux.BPF;
    const load: u16 = bpf.LD | bpf.W | bpf.ABS;
    const equal: u16 = bpf.JMP | bpf.JEQ | bpf.K;
    const filter = [_]SockFilter{
        .{ .code = load, .jt = 0, .jf = 0, .k = @offsetOf(linux.SECCOMP.data, "arch") },
        // Another calling convention: let it through (to the last instruction).
        .{ .code = equal, .jt = 0, .jf = 3, .k = audit_arch },
        .{ .code = load, .jt = 0, .jf = 0, .k = @offsetOf(linux.SECCOMP.data, "nr") },
        .{ .code = equal, .jt = 0, .jf = 1, .k = @backingInt(linux.SYS.io_uring_setup) },
        .{ .code = bpf.RET | bpf.K, .jt = 0, .jf = 0, .k = linux.SECCOMP.RET.ERRNO | @as(u32, @backingInt(errno)) },
        .{ .code = bpf.RET | bpf.K, .jt = 0, .jf = 0, .k = linux.SECCOMP.RET.ALLOW },
    };
    const filter_program: SockFprog = .{ .len = filter.len, .filter = &filter };
    // Without it an unprivileged process may not install a filter.
    if (linux.errno(linux.prctl(@backingInt(linux.PR.SET_NO_NEW_PRIVS), 1, 0, 0, 0)) != .SUCCESS) return error.SeccompFailed;
    if (linux.errno(linux.seccomp(linux.SECCOMP.SET_MODE_FILTER, 0, &filter_program)) != .SUCCESS) return error.SeccompFailed;
}

/// Connections the served child's table holds.
const served_connections: u32 = 4;

/// A server run through `serve` in a forked child, on a socket in a directory of the
/// test's own, as the parent sees it: the child's pid and the read ends of its stdout and
/// stderr. `start` takes the child's I/O choice, and an errno its seccomp filter makes
/// io_uring_setup fail with (`.SUCCESS` for none), so a test can refuse the ring.
const ServedChild = struct {
    pid: linux.pid_t,
    stdout: linux.fd_t,
    stderr: linux.fd_t,
    dir: [32:0]u8,
    config: cc.config.Config,
    /// The stand-in Postgres the child migrates and keeps its connections to, and the
    /// schema's version it ended at (`cleanUp`).
    postgres: cc.pg.stand_in.Process,
    schema: ?u32,

    /// Starts the stand-in Postgres with its schema at `schema`, makes the directory, then
    /// forks a child that serves on `<dir>/s` until stopped.
    fn start(self: *ServedChild, io: IoChoice, ring_errno: linux.E, schema: u32) !void {
        return self.startAs(.serve, io, ring_errno, schema, .kept_apart, null);
    }

    /// As `start`, for `mode`: `migrate` runs the migrate command instead, against a
    /// stand-in that takes the owner's role alone, with the config's Postgres password file
    /// as the owner's. The stand-in's role check finds the audit log as `audit`, and moves
    /// the schema to `catch_up` once it has found it older.
    fn startAs(self: *ServedChild, mode: Mode, io: IoChoice, ring_errno: linux.E, schema: u32, audit: cc.pg.stand_in.Audit, catch_up: ?u32) !void {
        var options = served_postgres;
        options.audit = audit;
        options.catch_up = catch_up;
        return self.startWith(mode, io, ring_errno, schema, options);
    }

    /// As `startAs`, with the stand-in's options whole.
    fn startWith(self: *ServedChild, mode: Mode, io: IoChoice, ring_errno: linux.E, schema: u32, options_given: cc.pg.stand_in.Options) !void {
        self.schema = null;
        var options = options_given;
        if (mode == .migrate) options.user = cc.constants.postgres_owner_username;
        self.postgres = try cc.pg.stand_in.Process.start(options, schema);
        errdefer _ = self.postgres.stop();
        var random: [8]u8 = undefined;
        try testing.expectEqual(random.len, linux.getrandom(&random, random.len, 0));
        const tag = std.mem.readInt(u64, &random, .little);
        self.dir = @splat(0);
        const dir = try std.fmt.bufPrintSentinel(&self.dir, "/tmp/cc-main-{x}", .{tag}, 0);
        try testing.expectEqual(linux.E.SUCCESS, linux.errno(linux.mkdir(dir, 0o700)));
        try servedConfig(&self.config, dir, self.postgres.port);
        var out: [2]linux.fd_t = undefined;
        var err: [2]linux.fd_t = undefined;
        try testing.expectEqual(linux.E.SUCCESS, linux.errno(linux.pipe2(&out, .{ .CLOEXEC = true })));
        try testing.expectEqual(linux.E.SUCCESS, linux.errno(linux.pipe2(&err, .{ .CLOEXEC = true })));
        const pid_rc = linux.fork();
        try testing.expectEqual(linux.E.SUCCESS, linux.errno(pid_rc));
        if (pid_rc == 0) {
            if (linux.errno(linux.dup2(out[1], linux.STDOUT_FILENO)) != .SUCCESS) linux.exit_group(child_setup_failed);
            if (linux.errno(linux.dup2(err[1], linux.STDERR_FILENO)) != .SUCCESS) linux.exit_group(child_setup_failed);
            if (ring_errno != .SUCCESS) refuseRing(ring_errno) catch linux.exit_group(child_setup_failed);
            // The test runner logs warnings and errors only; the I/O type's line is info.
            testing.log_level = .info;
            var startup: cc.StartupAllocator = .init(std.heap.page_allocator, cc.constants.memory_budget_bytes);
            switch (mode) {
                .serve => serve(&startup, &self.config, io) catch linux.exit_group(exit_failure),
                .migrate => Migrating.run(&startup, &self.config, self.config.postgres_password_file.path()) catch
                    linux.exit_group(exit_failure),
            }
            linux.exit_group(if (startup.bytes_live == 0) exit_success else child_wrong_result);
        }
        _ = linux.close(out[1]);
        _ = linux.close(err[1]);
        self.pid = @intCast(pid_rc);
        self.stdout = out[0];
        self.stderr = err[0];
        assert(self.pid > 0);
    }

    /// Reads the version line the child writes once it is ready; end of stream first
    /// means it stopped before that.
    fn waitReady(self: *ServedChild) !void {
        assert(self.stdout >= 0);
        var line: [version_line_max]u8 = undefined;
        const len = try clientRead(self.stdout, &line, @intCast(version_line.len));
        try testing.expectEqualStrings(version_line, line[0..len]);
    }

    fn connect(self: *const ServedChild) !linux.fd_t {
        assert(self.config.socket_path_len > 0);
        const rc = linux.socket(linux.AF.UNIX, linux.SOCK.STREAM | linux.SOCK.CLOEXEC, 0);
        try testing.expectEqual(linux.E.SUCCESS, linux.errno(rc));
        const client: linux.fd_t = @intCast(rc);
        errdefer _ = linux.close(client);
        var address: linux.sockaddr.un = .{ .path = @splat(0) };
        @memcpy(address.path[0..self.config.socket_path_len], self.config.socketPath());
        const connected = linux.connect(client, @ptrCast(&address), @sizeOf(linux.sockaddr.un));
        try testing.expectEqual(linux.E.SUCCESS, linux.errno(connected));
        return client;
    }

    fn signal(self: *const ServedChild, sig: linux.SIG) !void {
        assert(self.pid > 0);
        assert(sig == .TERM or sig == .INT);
        try testing.expectEqual(linux.E.SUCCESS, linux.errno(linux.kill(self.pid, sig)));
    }

    /// On a failed test: kills the child, reaps it, and cleans up as `finish` would, so no
    /// server is left running.
    fn abandon(self: *ServedChild) void {
        if (self.pid <= 0) return; // finish ran already.
        _ = linux.kill(self.pid, .KILL);
        _ = self.finish() catch {};
        assert(self.pid == 0);
    }

    /// Waits for the child's exit and returns its status and stderr, then removes the
    /// directory and the lock file the listener leaves in it.
    fn finish(self: *ServedChild) !ChildResult {
        assert(self.pid > 0);
        defer self.pid = 0;
        // Every path cleans up: the pipes, then the files the child left and the directory.
        defer self.cleanUp();
        var result: ChildResult = .{ .status = 0, .stderr_len = 0, .stderr = undefined };
        // waitChild reaps the child, or kills and reaps it, so its stderr has an end.
        const waited = waitChild(self.pid);
        result.stderr_len = drainPipe(self.stderr, &result.stderr);
        result.status = waited catch |err| {
            std.debug.print("served child's stderr:\n{s}\n", .{result.stderr[0..result.stderr_len]});
            return err;
        };
        assert(result.stderr_len <= child_stderr_max);
        return result;
    }

    fn cleanUp(self: *ServedChild) void {
        assert(self.stdout >= 0 and self.stderr >= 0);
        _ = linux.close(self.stdout);
        _ = linux.close(self.stderr);
        // The lock file stays after the listener closes, and a stop that didn't finish
        // leaves its socket file too. The directory is this test's own, 0700, so both are
        // the child's.
        var file: [48:0]u8 = @splat(0);
        const path = self.config.socketPath();
        @memcpy(file[0..path.len], path);
        _ = linux.unlink(&file);
        @memcpy(file[path.len..][0..".lock".len], ".lock");
        _ = linux.unlink(&file);
        _ = linux.unlink(self.config.eve_client_secret_file.path());
        _ = linux.unlink(self.config.valkey_password_file.path());
        _ = linux.unlink(self.config.postgres_password_file.path());
        _ = linux.unlink(self.config.token_key_file.path());
        // The child is gone, so the stand-in alone holds its quit pipe: it exits now.
        self.schema = self.postgres.stop();
        const dir = std.mem.sliceTo(&self.dir, 0);
        if (linux.errno(linux.rmdir(&self.dir)) != .SUCCESS) std.log.warn("test dir {s}: rmdir failed", .{dir});
        self.stdout = -1;
        self.stderr = -1;
    }
};

/// The system CA bundle's paths on Debian and on RHEL; the served child reads the first
/// that exists.
const served_bundle_paths = [_][:0]const u8{ "/etc/ssl/certs/ca-certificates.crt", "/etc/pki/tls/certs/ca-bundle.crt" };

/// The stand-in Postgres's role, database and made-up password, as the server signs in.
const served_postgres: cc.pg.stand_in.Options = .{
    .user = cc.constants.postgres_username,
    .database = cc.constants.postgres_database,
    .password = "madeUpPostgresPassword0123456789",
};

/// The served child's made-up token key file: key 2, the current one, then key 1, as after
/// a rotation, so the re-encrypt sweep runs a batch through the driver while it serves.
const served_token_key = "\x02" ++ "madeUpTokenKeyTwo123456789abcdef" ++ "\x01" ++ "madeUpTokenKey0123456789abcdefgh";

comptime {
    assert(served_token_key.len == 2 * cc.tokens.keys.record_size);
}

/// The served child's config: its socket and secrets in `dir`, made-up EVE settings, this
/// machine's CA bundle, and Postgres at `postgres_port`. The test's own connections stand
/// in for nginx's, so its user is the proxy's. Writes the three secret files and the token
/// key file, 0600, as the server requires.
fn servedConfig(config: *cc.config.Config, dir: []const u8, postgres_port: u16) !void {
    assert(dir.len > 0 and dir[0] == '/');
    assert(served_connections > 0 and postgres_port > 0);
    var bundle: ?[:0]const u8 = null;
    for (served_bundle_paths) |path| {
        if (bundle == null and linux.errno(linux.access(path, linux.R_OK)) == .SUCCESS) bundle = path;
    }
    var paths: [4][64:0]u8 = undefined;
    const secret = try std.fmt.bufPrintSentinel(&paths[0], "{s}/e", .{dir}, 0);
    const password = try std.fmt.bufPrintSentinel(&paths[1], "{s}/v", .{dir}, 0);
    const postgres = try std.fmt.bufPrintSentinel(&paths[2], "{s}/p", .{dir}, 0);
    const token_key = try std.mem.printSentinel(&paths[3], "{s}/k", .{dir}, 0);
    try writeTestFile(secret, "madeUpEveClientSecret\n");
    try writeTestFile(password, "madeUpValkeyPassword0123456789abcdef\n");
    try writeTestFile(postgres, served_postgres.password ++ "\n");
    try writeTestFile(token_key, served_token_key);
    var text: [1024:0]u8 = undefined;
    const source = try std.fmt.bufPrintSentinel(&text, ".{{ .socket_path = \"{s}/s\", .connections_max = {d}, " ++
        ".proxy_user = {d}, .eve_client_id = \"0123456789abcdef0123456789abcdef\", " ++
        ".eve_callback_url = \"https://auth.example.org/sso/callback\", .eve_client_secret_file = \"{s}\", " ++
        ".valkey_password_file = \"{s}\", .ca_bundle_file = \"{s}\", " ++
        ".postgres_port = {d}, .postgres_password_file = \"{s}\", .token_key_file = \"{s}\" }}", .{
        dir,           served_connections, linux.geteuid(), secret, password, bundle orelse return error.NoSystemBundle,
        postgres_port, postgres,           token_key,
    }, 0);
    const scratch = try testing.allocator.alloc(u8, cc.constants.config_parse_scratch_size_max);
    defer testing.allocator.free(scratch);
    var report: cc.config.SyntaxReport = .{};
    config.* = try cc.config.parse(source, scratch, &report);
}

/// Ways a start refuses what the config's files hold, for `childServeRefuses`.
const Refusal = enum { secret_missing, secret_malformed, password_short, postgres_short, key_short, key_readable, bundle_missing, bundle_too_large };

/// Child: a start through `serve` on the served child's config with one file made wrong
/// as `refusal` says, which must stop it with that file's error before it serves. It
/// cleans up its directory itself, since the parent never learns its name.
fn childServeRefuses(comptime refusal: Refusal) fn () u8 {
    return struct {
        fn body() u8 {
            var random: [8]u8 = undefined;
            if (linux.getrandom(&random, random.len, 0) != random.len) return child_setup_failed;
            var dir_bytes: [40:0]u8 = undefined;
            const dir = std.fmt.bufPrintSentinel(&dir_bytes, "/tmp/cc-refuse-{x}", .{&random}, 0) catch return child_setup_failed;
            if (linux.errno(linux.mkdir(dir, 0o700)) != .SUCCESS) return child_setup_failed;
            var config: cc.config.Config = undefined;
            // Every refusal comes before Postgres is reached, so no port answers.
            servedConfig(&config, dir, 1) catch return child_setup_failed;
            var extra: [64:0]u8 = @splat(0);
            const expected = breakFile(refusal, &config, dir, &extra) orelse return child_setup_failed;
            var startup: cc.StartupAllocator = .init(std.heap.page_allocator, cc.constants.memory_budget_bytes);
            const result = serve(&startup, &config, .epoll);
            _ = linux.unlink(config.eve_client_secret_file.path());
            _ = linux.unlink(config.valkey_password_file.path());
            _ = linux.unlink(config.postgres_password_file.path());
            _ = linux.unlink(config.token_key_file.path());
            if (extra[0] != 0) _ = linux.unlink(&extra);
            _ = linux.rmdir(dir);
            if (startup.bytes_live != 0) return child_wrong_result;
            _ = result catch |err| return if (err == expected) child_ok else child_wrong_result;
            return child_wrong_result;
        }
    }.body;
}

/// Makes the file `refusal` names wrong and returns the error the start must stop with.
/// A new file's path goes in `extra`, for the child to remove.
fn breakFile(refusal: Refusal, config: *cc.config.Config, dir: []const u8, extra: *[64:0]u8) ?RunError {
    assert(dir.len > 0);
    assert(extra[0] == 0);
    const secret = config.eve_client_secret_file.path();
    const password = config.valkey_password_file.path();
    switch (refusal) {
        .secret_missing => {
            _ = linux.unlink(secret);
            return error.SecretUnavailable;
        },
        .secret_malformed => {
            _ = linux.unlink(secret);
            writeTestFile(secret, "has a space\n") catch return null;
            return error.ClientSecretInvalid;
        },
        .password_short => {
            _ = linux.unlink(password);
            writeTestFile(password, "short\n") catch return null;
            return error.PasswordTooShort;
        },
        .postgres_short => {
            const postgres = config.postgres_password_file.path();
            _ = linux.unlink(postgres);
            writeTestFile(postgres, "short\n") catch return null;
            return error.PasswordTooShort;
        },
        .key_short => {
            const key = config.token_key_file.path();
            _ = linux.unlink(key);
            writeTestFile(key, served_token_key[0 .. served_token_key.len - 1]) catch return null;
            return error.KeySizeWrong;
        },
        .key_readable => {
            if (linux.errno(linux.chmod(config.token_key_file.path(), 0o640)) != .SUCCESS) return null;
            return error.KeyFileReadableByOthers;
        },
        .bundle_missing, .bundle_too_large => {
            const path = std.fmt.bufPrintSentinel(extra, "{s}/bundle", .{dir}, 0) catch return null;
            config.ca_bundle_file.len = @intCast(path.len);
            @memcpy(config.ca_bundle_file.bytes[0 .. path.len + 1], path[0 .. path.len + 1]);
            if (refusal == .bundle_missing) return error.FileNotFound;
            writeTestFile(path, "x") catch return null;
            const rc = linux.open(path, .{ .ACCMODE = .WRONLY, .CLOEXEC = true }, 0);
            if (linux.errno(rc) != .SUCCESS) return null;
            defer _ = linux.close(@intCast(rc));
            const size = cc.constants.outgoing_ca_bundle_bytes_max + 1;
            if (linux.errno(linux.ftruncate(@intCast(rc), size)) != .SUCCESS) return null;
            return error.CaBundleTooLarge;
        },
    }
}

test "main: a missing or malformed secret or key file, or a bad CA bundle, stops the start naming the file" {
    const cases = [_]struct { refusal: Refusal, logged: []const u8 }{
        .{ .refusal = .secret_missing, .logged = "/e: SecretUnavailable" },
        .{ .refusal = .secret_malformed, .logged = "/e or callback URL path: ClientSecretInvalid" },
        .{ .refusal = .password_short, .logged = "/v: PasswordTooShort" },
        .{ .refusal = .postgres_short, .logged = "/p: PasswordTooShort" },
        .{ .refusal = .key_short, .logged = "/k: KeySizeWrong" },
        .{ .refusal = .key_readable, .logged = "/k: KeyFileReadableByOthers" },
        .{ .refusal = .bundle_missing, .logged = "/bundle: FileNotFound" },
        .{ .refusal = .bundle_too_large, .logged = "/bundle: 4194305 bytes, over 4194304: CaBundleTooLarge" },
    };
    inline for (cases) |case| {
        const result = try runInChild(childServeRefuses(case.refusal));
        const logged = result.stderr[0..result.stderr_len];
        if (result.status != child_ok) std.debug.print("{t}: status {d}, stderr:\n{s}\n", .{ case.refusal, result.status, logged });
        try testing.expectEqual(child_ok, result.status);
        try testing.expect(std.mem.find(u8, logged, case.logged) != null);
        // No secret's or key's bytes reach the log.
        try testing.expect(std.mem.find(u8, logged, "madeUp") == null);
    }
}

/// Writes `bytes` to a new 0600 file at `path`.
fn writeTestFile(path: [:0]const u8, bytes: []const u8) !void {
    assert(path.len > 0 and bytes.len > 0);
    const rc = linux.open(path, .{ .ACCMODE = .WRONLY, .CREAT = true, .EXCL = true, .CLOEXEC = true }, 0o600);
    try testing.expectEqual(linux.E.SUCCESS, linux.errno(rc));
    const fd: linux.fd_t = @intCast(rc);
    defer _ = linux.close(fd);
    try testing.expectEqual(linux.E.SUCCESS, linux.errno(linux.fchmod(fd, 0o600)));
    try testing.expectEqual(bytes.len, linux.write(fd, bytes.ptr, bytes.len));
}

/// Waits for a client socket or pipe to have bytes, at most `client_wait_ms`.
const client_wait_ms: i32 = 5_000;
const client_reads_max: u32 = 64;

/// Reads from `fd` until it holds `want` bytes or end of stream, waiting at most
/// `client_wait_ms` for each read. Returns the bytes read.
fn clientRead(fd: linux.fd_t, buffer: []u8, want: u32) !u32 {
    assert(want <= buffer.len);
    assert(fd >= 0);
    var len: u32 = 0;
    var reads: u32 = 0;
    while (len < want and reads < client_reads_max) : (reads += 1) {
        var poll_fds = [1]linux.pollfd{.{ .fd = fd, .events = linux.POLL.IN }};
        const polled = linux.poll(&poll_fds, poll_fds.len, client_wait_ms);
        try testing.expectEqual(linux.E.SUCCESS, linux.errno(polled));
        if (polled == 0) return error.TestUnexpectedResult; // Nothing came in time.
        const rc = linux.read(fd, buffer[len..].ptr, buffer.len - len);
        try testing.expectEqual(linux.E.SUCCESS, linux.errno(rc));
        if (rc == 0) break;
        len += @intCast(rc);
    }
    assert(len <= buffer.len);
    return len;
}

/// nginx names the client in X-Real-IP; without it the server logs the request at info.
const served_get = "GET / HTTP/1.1\r\nHost: a\r\nX-Real-IP: 127.0.0.1\r\n\r\n";

/// Starts a served child on `io`, with io_uring_setup failing with `ring_errno` unless that
/// is `.SUCCESS`; gets the page over a kept-alive connection; stops it with SIGTERM, which
/// closes that idle connection; and checks it exits 0, having logged nothing when `logged`
/// is empty, and otherwise one line ending in `logged` (the test runner prefixes its own
/// scope and level).
fn servesAndStops(io: IoChoice, ring_errno: linux.E, logged: []const u8) !void {
    assert(io == .automatic or ring_errno == .SUCCESS);
    var child: ServedChild = undefined;
    try child.start(io, ring_errno, schema_latest);
    errdefer child.abandon();
    try child.waitReady();
    const client = try child.connect();
    defer _ = linux.close(client);
    try testing.expectEqual(served_get.len, linux.write(client, served_get, served_get.len));
    var response: [2048]u8 = undefined;
    const head = "HTTP/1.1 200 OK\r\n";
    const got = try clientRead(client, &response, @intCast(head.len));
    try testing.expectEqualStrings(head, response[0..head.len]);
    try testing.expect(got >= head.len);
    try child.signal(.TERM);
    // The kept-alive connection was idle, so the stop closes it: the client reads to end of
    // stream, after whatever was left of the page.
    _ = try clientRead(client, response[got..], @intCast(response.len - got));
    const result = try child.finish();
    if (result.status != exit_success) std.debug.print("{s}\n", .{result.stderr[0..result.stderr_len]});
    try testing.expectEqual(exit_success, result.status);
    // It only checked the schema, which it found at its own version.
    try testing.expectEqual(@as(?u32, schema_latest), child.schema);
    const stderr = result.stderr[0..result.stderr_len];
    if (logged.len == 0) return testing.expectEqualStrings("", stderr);
    try testing.expect(std.mem.endsWith(u8, stderr, logged));
    try testing.expectEqual(@as(usize, 1), std.mem.countScalar(u8, stderr, '\n'));
}

test "main: the server answers on its socket, then a stop signal closes the idle connection and exits 0" {
    // A clean start and stop on the ring log nothing.
    try servesAndStops(.automatic, .SUCCESS, "");
}

test "main: --io=epoll serves on epoll, saying so in one info line, and stops the same way" {
    try servesAndStops(.epoll, .SUCCESS, "(info): io: epoll, chosen with --io=epoll\n");
}

test "main: a ring the kernel refuses falls back to epoll, naming io_uring_setup's errno" {
    // EPERM is what kernel.io_uring_disabled=2 and Docker's default seccomp profile give;
    // ENOSYS is what a kernel without io_uring, or a profile that hides it, gives.
    try servesAndStops(.automatic, .PERM, "(info): io: io_uring refused (io_uring_setup errno 1), using epoll\n");
    try servesAndStops(.automatic, .NOSYS, "(info): io: io_uring refused (io_uring_setup errno 38), using epoll\n");
}

/// The schema's version this binary is built for.
const schema_latest: u32 = cc.pg.migrate.Migrator(&cc.pg.migrate.schema).version_latest;

/// Runs a child in `mode` against a stand-in at `schema`, its audit log as `audit`, and
/// checks it exits with `status`, its stderr ending in `logged`, the schema left at `left`.
fn expectChild(mode: Mode, schema: u32, audit: cc.pg.stand_in.Audit, status: u8, logged: []const u8, left: u32) !void {
    var child: ServedChild = undefined;
    try child.startAs(mode, .epoll, .SUCCESS, schema, audit, null);
    errdefer child.abandon();
    const result = try child.finish();
    const stderr = result.stderr[0..result.stderr_len];
    if (result.status != status or !std.mem.endsWith(u8, stderr, logged)) std.debug.print("{s}\n", .{stderr});
    try testing.expectEqual(status, result.status);
    try testing.expect(std.mem.endsWith(u8, stderr, logged));
    try testing.expectEqual(@as(?u32, left), child.schema);
}

test "main: a database whose schema is newer than the binary's stops the start, naming why" {
    // The schema was only read, never changed.
    try expectChild(.serve, 99, .kept_apart, exit_failure, "(err): Postgres: schema check: SchemaNewer\n", 99);
    try expectChild(.migrate, 99, .kept_apart, exit_failure, "(err): Postgres: migration: SchemaNewer\n", 99);
}

test "main: migrate brings an empty database to the binary's version as the owner, grants, and exits 0" {
    const logged = "(info): Postgres: the schema is at version " ++ std.fmt.comptimePrint("{d}", .{schema_latest}) ++
        ", and coalition_app has its grants\n";
    try expectChild(.migrate, 0, .kept_apart, exit_success, logged, schema_latest);
    // On a migrated database it applies nothing, and grants again.
    try expectChild(.migrate, schema_latest, .kept_apart, exit_success, logged, schema_latest);
}

test "main: the server waits for an older schema, then serves once the migrate unit has brought it up" {
    // No schema yet, then one a step behind: each is checked again a second later.
    const starts = [_]u32{ 0, schema_latest - 1 };
    for (starts) |start| {
        var child: ServedChild = undefined;
        const before = monotonicNs();
        try child.startAs(.serve, .epoll, .SUCCESS, start, .kept_apart, schema_latest);
        errdefer child.abandon();
        try child.waitReady();
        // The first check found it older, so it was ready only after the check a retry later.
        try testing.expect(monotonicNs() - before >= cc.constants.postgres_schema_retry_ns);
        try child.signal(.TERM);
        const result = try child.finish();
        if (result.status != exit_success) std.debug.print("{s}\n", .{result.stderr[0..result.stderr_len]});
        try testing.expectEqual(exit_success, result.status);
        try testing.expectEqual(@as(?u32, schema_latest), child.schema);
    }
}

/// The monotonic clock, in nanoseconds, for a test's lower bound on a wait.
fn monotonicNs() u64 {
    var now: linux.timespec = undefined;
    assert(linux.errno(linux.clock_gettime(.MONOTONIC, &now)) == .SUCCESS);
    assert(now.sec >= 0 and now.nsec >= 0);
    return @as(u64, @intCast(now.sec)) * std.time.ns_per_s + @as(u64, @intCast(now.nsec));
}

test "main: migrate runs the grants after the migrations, and stops with Postgres's refusal of them" {
    var child: ServedChild = undefined;
    var options = served_postgres;
    options.refuse_grants = true;
    try child.startWith(.migrate, .epoll, .SUCCESS, 0, options);
    errdefer child.abandon();
    const result = try child.finish();
    const stderr = result.stderr[0..result.stderr_len];
    if (result.status != exit_failure) std.debug.print("{s}\n", .{stderr});
    try testing.expectEqual(exit_failure, result.status);
    try testing.expect(std.mem.endsWith(u8, stderr, "(err): Postgres: grants refused with SQLSTATE 42501: RoleQueryFailed\n"));
    // The migrations committed before the grants were refused.
    try testing.expectEqual(@as(?u32, schema_latest), child.schema);
}

test "main: the server refuses to start when its role owns the audit log or may change it" {
    const owned = "(err): Postgres: coalition_app could change audit_log; the tables belong to coalition_owner " ++
        "(deploy/README.md): AuditLogOwned\n";
    try expectChild(.serve, schema_latest, .owned, exit_failure, owned, schema_latest);
    const writable = "(err): Postgres: coalition_app could change audit_log; the tables belong to coalition_owner " ++
        "(deploy/README.md): AuditLogWritable\n";
    try expectChild(.serve, schema_latest, .writable, exit_failure, writable, schema_latest);
}

test "main: any other error setting up the ring stops the server, without trying epoll" {
    // ENOMEM is RingResources: the system is short of memory, not refusing io_uring.
    var child: ServedChild = undefined;
    try child.start(.automatic, .NOMEM, 0);
    errdefer child.abandon();
    const result = try child.finish();
    try testing.expectEqual(exit_failure, result.status);
    const stderr = result.stderr[0..result.stderr_len];
    try testing.expect(std.mem.endsWith(u8, stderr, "(err): io_uring ring: RingResources\n"));
    // Nothing tried epoll: one line, the error.
    try testing.expectEqual(@as(usize, 1), std.mem.countScalar(u8, stderr, '\n'));
}

test "main: a second stop signal with a request still arriving stops at once with StopUnfinished" {
    try stopsAtSecondSignal(.automatic);
    try stopsAtSecondSignal(.epoll);
}

/// On `io`: a stop with a request still arriving waits for it, and a second signal then
/// stops at once with `StopUnfinished`, logged.
fn stopsAtSecondSignal(io: IoChoice) !void {
    var child: ServedChild = undefined;
    try child.start(io, .SUCCESS, schema_latest);
    errdefer child.abandon();
    try child.waitReady();
    const client = try child.connect();
    defer _ = linux.close(client);
    // Half a head: the connection reads on, up to its read deadline, so the stop can't end.
    const partial = "GET / HTTP/1.1\r\n";
    try testing.expectEqual(partial.len, linux.write(client, partial, partial.len));
    // Generous margins for a loaded build machine: the server reads the bytes within a
    // millisecond or two when nothing else runs.
    const pause: linux.timespec = .{ .sec = 0, .nsec = 300 * std.time.ns_per_ms };
    _ = linux.nanosleep(&pause, null);
    try child.signal(.TERM);
    // The connection stays open past the stop: it was mid-read, not idle. Had the bytes not
    // arrived in time, the stop would have closed it and the server exited 0.
    var poll_fds = [1]linux.pollfd{.{ .fd = client, .events = linux.POLL.IN }};
    try testing.expectEqual(@as(usize, 0), linux.poll(&poll_fds, poll_fds.len, 300));
    // A different signal, so the kernel can't merge it with the first.
    try child.signal(.INT);
    const result = try child.finish();
    try testing.expectEqual(exit_failure, result.status);
    const logged = result.stderr[0..result.stderr_len];
    try testing.expect(std.mem.find(u8, logged, "stop: a second signal came with ") != null);
    try testing.expect(std.mem.endsWith(u8, logged, ": StopUnfinished\n"));
}

test "main: a stop with a request still arriving answers it, closes the connection and exits 0" {
    try answersDuringStop(.automatic, "");
    try answersDuringStop(.epoll, "(info): io: epoll, chosen with --io=epoll\n");
}

/// On `io`: SIGTERM while a client is part way through a request. The server reads the
/// rest, answers with the whole page and "Connection: close", closes the connection, and
/// exits 0, having logged nothing when `logged` is empty, and otherwise one line ending in
/// `logged`. Exit 0 also means the stop kept to its bound: past `stopBoundNs`,
/// `stopInOrder` gives up with StopUnfinished and the server exits 1.
fn answersDuringStop(io: IoChoice, logged: []const u8) !void {
    assert(logged.len == 0 or logged[logged.len - 1] == '\n');
    var child: ServedChild = undefined;
    try child.start(io, .SUCCESS, schema_latest);
    errdefer child.abandon();
    try child.waitReady();
    const client = try child.connect();
    defer _ = linux.close(client);
    const partial = "GET / HTTP/1.1\r\n";
    comptime assert(std.mem.startsWith(u8, served_get, partial) and served_get.len > partial.len);
    try testing.expectEqual(partial.len, linux.write(client, partial, partial.len));
    // As in stopsAtSecondSignal: time for the server to read the bytes, so the stop finds
    // the connection mid-read rather than idle.
    const pause: linux.timespec = .{ .sec = 0, .nsec = 300 * std.time.ns_per_ms };
    _ = linux.nanosleep(&pause, null);
    try child.signal(.TERM);
    // Mid-read, the connection stays open past the stop.
    var poll_fds = [1]linux.pollfd{.{ .fd = client, .events = linux.POLL.IN }};
    try testing.expectEqual(@as(usize, 0), linux.poll(&poll_fds, poll_fds.len, 300));
    const rest = served_get[partial.len..];
    try testing.expectEqual(rest.len, linux.write(client, rest, rest.len));
    var response: [2048]u8 = undefined;
    const got = try clientRead(client, &response, response.len);
    try expectClosingPage(client, response[0..got]);
    const result = try child.finish();
    const stderr = result.stderr[0..result.stderr_len];
    if (result.status != exit_success) std.debug.print("{s}\n", .{stderr});
    try testing.expectEqual(exit_success, result.status);
    if (logged.len == 0) return testing.expectEqualStrings("", stderr);
    try testing.expect(std.mem.endsWith(u8, stderr, logged));
    try testing.expectEqual(@as(usize, 1), std.mem.countScalar(u8, stderr, '\n'));
}

/// Checks that `response` is a whole 200 OK page, its body exactly its Content-Length, with
/// "Connection: close", and that `client` then reads end of stream.
fn expectClosingPage(client: linux.fd_t, response: []const u8) !void {
    assert(client >= 0);
    // clientRead fills at most the buffer; a full one may have stopped short of the end.
    assert(response.len <= 2048);
    try testing.expect(response.len < 2048);
    try testing.expect(std.mem.startsWith(u8, response, "HTTP/1.1 200 OK\r\n"));
    const head_end = std.mem.find(u8, response, "\r\n\r\n") orelse return error.TestUnexpectedResult;
    const head = response[0 .. head_end + 2];
    try testing.expect(std.mem.find(u8, head, "\r\nConnection: close\r\n") != null);
    const field = "\r\nContent-Length: ";
    const at = std.mem.find(u8, head, field) orelse return error.TestUnexpectedResult;
    const value_end = std.mem.findPos(u8, head, at + field.len, "\r\n") orelse return error.TestUnexpectedResult;
    const length = try std.fmt.parseInt(u32, head[at + field.len .. value_end], 10);
    try testing.expectEqual(@as(usize, length), response.len - (head_end + 4));
    var poll_fds = [1]linux.pollfd{.{ .fd = client, .events = linux.POLL.IN }};
    try testing.expectEqual(@as(usize, 1), linux.poll(&poll_fds, poll_fds.len, client_wait_ms));
    var extra: [1]u8 = undefined;
    try testing.expectEqual(@as(usize, 0), linux.read(client, &extra, extra.len));
}

/// The app's Quadlet unit, whose stop timeouts must cover the server's stop.
const app_unit = @embedFile("app_unit");

/// Lines read from the unit. Reason: it has about 60; four times that leaves room to grow.
const unit_lines_max: u32 = 256;
/// Digits in a value. Reason: ten digits of seconds, times a second's nanoseconds, still
/// fit a u64, and no timeout needs more than ten digits.
const unit_digits_max: u32 = 10;

const UnitError = error{ UnitTooLong, UnitKeyMissing, UnitKeyRepeated, UnitValueInvalid };

/// The value of the one `key=` line in `section` of `unit` (in systemd's syntax, where a
/// key outside its section is ignored), a plain number of seconds: digits only, at most
/// `unit_digits_max`, as systemd takes it.
fn unitSeconds(unit: []const u8, section: []const u8, key: []const u8) UnitError!u64 {
    assert(unit.len > 0 and section.len > 2 and section[0] == '[');
    assert(key.len > 0 and std.mem.findScalar(u8, key, '=') == null);
    var lines = std.mem.splitScalar(u8, unit, '\n');
    var found: ?u64 = null;
    var inside = false;
    var count: u32 = 0;
    while (count < unit_lines_max) : (count += 1) {
        const line = lines.next() orelse break;
        if (std.mem.startsWith(u8, line, "[")) inside = std.mem.eql(u8, line, section);
        if (!inside or !std.mem.startsWith(u8, line, key) or line.len <= key.len or line[key.len] != '=') continue;
        if (found != null) return error.UnitKeyRepeated;
        found = try unitNumber(line[key.len + 1 ..]);
    } else if (lines.next() != null) return error.UnitTooLong;
    return found orelse error.UnitKeyMissing;
}

/// `text` as a number: one to `unit_digits_max` decimal digits and nothing else.
fn unitNumber(text: []const u8) UnitError!u64 {
    if (text.len == 0 or text.len > unit_digits_max) return error.UnitValueInvalid;
    var result: u64 = 0;
    for (text) |c| {
        if (c < '0' or c > '9') return error.UnitValueInvalid;
        result = result * 10 + (c - '0');
    }
    assert(result < std.math.maxInt(u64) / std.time.ns_per_s);
    assert(text.len > 1 or result < 10);
    return result;
}

test "main: the app's unit lets the stop's whole bound pass before Podman, then systemd, kill it" {
    const bound_ns = stopBoundNs(.{ .login_ns = cc.constants.login_request_timeout_ns });
    const stop_timeout = try unitSeconds(app_unit, "[Container]", "StopTimeout");
    const timeout_stop_sec = try unitSeconds(app_unit, "[Service]", "TimeoutStopSec");
    // Podman kills the server StopTimeout seconds after its SIGTERM. Ten digits at most, so
    // the product fits.
    try testing.expect(stop_timeout * std.time.ns_per_s > bound_ns);
    // systemd kills the stop Podman is still waiting on after TimeoutStopSec.
    try testing.expect(timeout_stop_sec > stop_timeout);
    // The unit's comment names the bound, in whole seconds rounded up.
    const bound_s = try std.math.divCeil(u64, bound_ns, std.time.ns_per_s);
    var said: [48]u8 = undefined;
    const text = try std.fmt.bufPrint(&said, "takes up to {d} s ", .{bound_s});
    try testing.expect(std.mem.find(u8, app_unit, text) != null);
}

test "main: unitSeconds reads one plain key in its section and names what it refuses" {
    const unit = "[Container]\nStopTimeout=200\n[Service]\nTimeoutStopSec=230\n";
    try testing.expectEqual(@as(u64, 200), try unitSeconds(unit, "[Container]", "StopTimeout"));
    try testing.expectEqual(@as(u64, 230), try unitSeconds(unit, "[Service]", "TimeoutStopSec"));
    // In the wrong section, systemd ignores it.
    try testing.expectError(error.UnitKeyMissing, unitSeconds(unit, "[Service]", "StopTimeout"));
    try testing.expectError(error.UnitKeyMissing, unitSeconds("[S]\n# StopTimeout=200\n", "[S]", "StopTimeout"));
    try testing.expectError(error.UnitKeyMissing, unitSeconds("[S]\nStopTimeoutSec=200\n", "[S]", "StopTimeout"));
    try testing.expectError(error.UnitKeyRepeated, unitSeconds("[S]\nStopTimeout=1\nStopTimeout=2\n", "[S]", "StopTimeout"));
    const invalid = [_][]const u8{ "200s", "+200", "2_00", "", "12345678901" };
    for (invalid) |value| {
        var buffer: [64]u8 = undefined;
        const text = try std.fmt.bufPrint(&buffer, "[S]\nStopTimeout={s}\n", .{value});
        try testing.expectError(error.UnitValueInvalid, unitSeconds(text, "[S]", "StopTimeout"));
    }
    // The bound counts lines: 256 pass, one more is too long.
    // n newlines split into n + 1 lines: 255 of them make exactly the bound's lines.
    const long: [unit_lines_max + 1]u8 = @splat('\n');
    try testing.expectError(error.UnitKeyMissing, unitSeconds(long[0 .. unit_lines_max - 1], "[S]", "StopTimeout"));
    try testing.expectError(error.UnitTooLong, unitSeconds(long[0..unit_lines_max], "[S]", "StopTimeout"));
}
