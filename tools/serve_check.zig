//! Build helper: starts the built server program on the example config, asks it for the
//! page over its local socket, stops it with SIGTERM, and checks how it went.
//!
//! `zig build test` runs this after the server's own tests. The example config's socket
//! path, /run/coalition-connection/app.sock, needs a directory set up for the service, so
//! the check rewrites that one path to `app.sock` in a fresh directory of its own (mode
//! 0700 under /tmp), writes the result there as a 0600 file, and starts the server on it.
//! The check's own requests stand in for nginx's, so it also rewrites the example's proxy
//! user to the user the check runs as; the server closes every connection from anyone
//! else. The example's secret files are the unit's mounts, so the check writes a made-up
//! EVE client secret and Valkey password as 0600 files in its directory and points the
//! config at them, and points the CA bundle at this machine's own (Debian's or RHEL's
//! path). It stands in for Postgres too: a child process listens on a free port of
//! 127.0.0.1 and answers as src/pg/stand_in.zig does, and the check points the config's
//! Postgres port and password file at it and a made-up password. It writes a made-up token
//! key file (key ID 1 and 32 bytes) and points the config at it. Everything else in the
//! example reaches the server unchanged; with no Valkey to reach and the made-up client,
//! the server keeps serving the page. First the program's migrate command must bring a
//! stand-in's schema up from nothing as the owner's role and exit 0; the server then serves
//! on a second stand-in at that version, as the app's role.
//!
//! The server must print its version line once it is ready, answer a kept-alive GET of /
//! with 200 OK, then on SIGTERM close that connection (the client reads to end of stream)
//! and exit 0, having written nothing else to stdout. On stderr it may write only the line
//! that names its I/O type: on `epoll` (the server started with `--io=epoll`) exactly
//! `info: io: epoll, chosen with --io=epoll`; on `automatic` nothing where io_uring_setup
//! works for the check itself, and otherwise exactly the line saying the kernel refused the
//! ring, with the errno the check gets, so the check passes on a host where io_uring is
//! switched off without letting a needless fallback through.
//!
//! Usage: serve_check <server program> <example config> <version> <automatic|epoll>. Exits 0 when every
//! check holds, 1 otherwise, with the reason and the server's stderr on stderr. Linux
//! only, like the server.

const std = @import("std");
const assert = std.debug.assert;
const linux = std.os.linux;
const stand_in = @import("pg_stand_in");

/// The example's socket path, which the check replaces. It must appear exactly once.
const example_socket_path = "\"/run/coalition-connection/app.sock\"";
/// The example's proxy user, which the check replaces with its own. It must appear exactly
/// once.
const example_proxy_user = ".proxy_user = 101,";
/// The example's secret and bundle files, which the check replaces. Each must appear
/// exactly once.
const example_secret_file = "\"/run/secrets/eve-client-secret\"";
const example_password_file = "\"/run/secrets/valkey-password\"";
const example_bundle_file = "\"/etc/coalition-connection/app/ca-bundle.pem\"";
const example_postgres_port = ".postgres_port = 5432,";
const example_postgres_file = "\"/run/secrets/postgres-app-password\"";
const example_token_key_file = "\"/run/secrets/token-key\"";
/// The system CA bundle's paths on Debian and on RHEL; the first that exists is used.
const bundle_paths = [_][:0]const u8{ "/etc/ssl/certs/ca-certificates.crt", "/etc/pki/tls/certs/ca-bundle.crt" };
/// The made-up secrets: letters and digits, as the server requires, with the newline a
/// secret file usually ends with.
const made_up_secret = "madeUpEveClientSecret0123456789\n";
const made_up_password = "madeUpValkeyPassword0123456789abcdef\n";
const made_up_postgres_password = "madeUpPostgresPassword0123456789abcdef";
/// The made-up token key file: key ID 1, then its 32 bytes, with no newline (it's binary).
const made_up_token_key = "\x01" ++ "madeUpTokenKey0123456789abcdefgh";

comptime {
    assert(made_up_token_key.len == 33);
}

/// The largest config handled. Reason: the config file's own limit (4 KiB), with room.
const config_size_max: u32 = 16 * 1024;
/// Longest argument. Reason: a path in the build's cache, well inside PATH_MAX.
const argument_max: u32 = 4096;
/// Read or write calls for one file or one answer. Reason: each fits a few calls; the bound
/// leaves room for interrupted ones.
const calls_max: u32 = 64;
/// How long one wait for the server may take. Reason: a start or an answer takes well
/// under a second; ten leave room for a loaded build machine.
const wait_ms: i32 = 10_000;
/// waitpid polls before the server is killed. Reason: 2,000 polls of 5 ms, ten seconds.
const exit_polls_max: u32 = 2_000;
const exit_poll_ns: u32 = 5 * std.time.ns_per_ms;

/// The check stands in for nginx, so it names the client in X-Real-IP as nginx does;
/// without it the server would log the request as having no client address.
const request = "GET / HTTP/1.1\r\nHost: localhost\r\nX-Real-IP: 127.0.0.1\r\n\r\n";
const status_line = "HTTP/1.1 200 OK\r\n";

const CheckError = error{ SetupFailed, ConfigUnusable, ServerFailed };

/// Which I/O type the server is started on: its own choice, or epoll by `--io=epoll`.
const Io = enum { automatic, epoll };

/// What the server logs on `--io=epoll`, and what it logs when it falls back to epoll on
/// its own, with io_uring_setup's errno.
const logged_epoll = "info: io: epoll, chosen with --io=epoll\n";
const logged_fallback = "info: io: io_uring refused (io_uring_setup errno {d}), using epoll\n";

/// Paths of the check's own files: the directory, the config in it, and the socket the
/// server opens there (and the lock file beside it).
const Paths = struct {
    dir: [64:0]u8 = @splat(0),
    config: [80:0]u8 = @splat(0),
    socket: [80:0]u8 = @splat(0),
    lock: [96:0]u8 = @splat(0),
    secret: [80:0]u8 = @splat(0),
    password: [80:0]u8 = @splat(0),
    postgres: [80:0]u8 = @splat(0),
    token_key: [80:0]u8 = @splat(0),
};

/// The server child: its pid and the read ends of its stdout and stderr.
const Child = struct {
    pid: linux.pid_t,
    stdout: linux.fd_t,
    stderr: linux.fd_t,
};

pub fn main(init: std.process.Init.Minimal) u8 {
    const vector = init.args.vector;
    if (vector.len != 5) {
        std.debug.print("usage: serve_check <server program> <example config> <version> <automatic|epoll>\n", .{});
        return 1;
    }
    const server = argument(vector[1]) orelse return usage("server path");
    const example = argument(vector[2]) orelse return usage("config path");
    const version = argument(vector[3]) orelse return usage("version");
    const io = std.meta.stringToEnum(Io, argument(vector[4]) orelse return usage("I/O type")) orelse
        return usage("I/O type");
    assert(server.len <= argument_max and example.len <= argument_max);
    var paths: Paths = .{};
    makePaths(&paths) catch |err| {
        std.debug.print("serve_check: directory: {t}\n", .{err});
        return 1;
    };
    // Every path lies inside the check's own directory, so removing them touches nothing else.
    assert(std.mem.startsWith(u8, std.mem.sliceTo(&paths.socket, 0), std.mem.sliceTo(&paths.dir, 0)));
    const checked = check(server, example, version, io, &paths);
    removePaths(&paths);
    checked catch |err| {
        std.debug.print("serve_check: {t}\n", .{err});
        return 1;
    };
    return 0;
}

fn usage(what: []const u8) u8 {
    assert(what.len > 0);
    std.debug.print("serve_check: {s} empty or too long\n", .{what});
    return 1;
}

/// The argument as a NUL-terminated slice, scanning at most `argument_max + 1` bytes, or
/// null when it is empty or longer than that.
fn argument(pointer: [*:0]const u8) ?[:0]const u8 {
    var len: u32 = 0;
    while (len <= argument_max and pointer[len] != 0) : (len += 1) {}
    assert(len <= argument_max + 1);
    if (len == 0 or len > argument_max) return null;
    assert(pointer[len] == 0 and pointer[len - 1] != 0);
    return pointer[0..len :0];
}

/// Makes a fresh 0700 directory under /tmp and fills in the paths inside it.
fn makePaths(paths: *Paths) CheckError!void {
    var random: [8]u8 = undefined;
    if (linux.getrandom(&random, random.len, 0) != random.len) return error.SetupFailed;
    const tag = std.mem.readInt(u64, &random, .little);
    const dir = std.fmt.bufPrintSentinel(&paths.dir, "/tmp/cc-serve-check-{x}", .{tag}, 0) catch return error.SetupFailed;
    _ = std.fmt.bufPrintSentinel(&paths.config, "{s}/config.zon", .{dir}, 0) catch return error.SetupFailed;
    const socket = std.fmt.bufPrintSentinel(&paths.socket, "{s}/app.sock", .{dir}, 0) catch return error.SetupFailed;
    _ = std.fmt.bufPrintSentinel(&paths.lock, "{s}.lock", .{socket}, 0) catch return error.SetupFailed;
    _ = std.fmt.bufPrintSentinel(&paths.secret, "{s}/eve-client-secret", .{dir}, 0) catch return error.SetupFailed;
    _ = std.fmt.bufPrintSentinel(&paths.password, "{s}/valkey-password", .{dir}, 0) catch return error.SetupFailed;
    _ = std.fmt.bufPrintSentinel(&paths.postgres, "{s}/postgres-password", .{dir}, 0) catch return error.SetupFailed;
    _ = std.mem.printSentinel(&paths.token_key, "{s}/token-key", .{dir}, 0) catch return error.SetupFailed;
    if (linux.errno(linux.mkdir(dir, 0o700)) != .SUCCESS) return error.SetupFailed;
    assert(paths.dir[0] == '/' and paths.socket[0] == '/');
    // The server takes a socket path of at most 107 bytes (sun_path less its NUL).
    assert(std.mem.sliceTo(&paths.socket, 0).len <= 107);
}

/// Removes the files `writeConfig` wrote, so it can write them again for the next run.
/// They are the check's own: it made the directory they are in, 0700, and writes each as a
/// new file.
fn removeWritten(paths: *const Paths) void {
    assert(paths.dir[0] == '/');
    assert(std.mem.startsWith(u8, std.mem.sliceTo(&paths.postgres, 0), std.mem.sliceTo(&paths.dir, 0)));
    _ = linux.unlink(&paths.config);
    _ = linux.unlink(&paths.secret);
    _ = linux.unlink(&paths.password);
    _ = linux.unlink(&paths.postgres);
    _ = linux.unlink(&paths.token_key);
}

/// Removes the check's files and directory; what is missing already is skipped.
fn removePaths(paths: *const Paths) void {
    assert(paths.dir[0] == '/');
    assert(std.mem.startsWith(u8, std.mem.sliceTo(&paths.config, 0), std.mem.sliceTo(&paths.dir, 0)));
    removeWritten(paths);
    _ = linux.unlink(&paths.socket);
    _ = linux.unlink(&paths.lock);
    if (linux.errno(linux.rmdir(&paths.dir)) != .SUCCESS) {
        std.debug.print("serve_check: {s}: rmdir failed\n", .{std.mem.sliceTo(&paths.dir, 0)});
    }
}

/// Writes the config, starts the server, talks to it, stops it and checks its exit.
fn check(server: [:0]const u8, example: [:0]const u8, version: []const u8, io: Io, paths: *const Paths) CheckError!void {
    assert(server.len > 0 and example.len > 0);
    assert(version.len > 0);
    const owner = stand_in.Process.start(.{
        .user = "coalition_owner",
        .database = "coalition",
        .password = made_up_postgres_password,
    }, 0) catch return error.SetupFailed;
    const migrated = migrateOn(server, example, paths, owner.port);
    const schema = owner.stop();
    try migrated;
    // The migrate command brought the empty database up before it exited 0.
    if (schema == null or schema.? == 0) {
        std.debug.print("serve_check: the stand-in Postgres's schema is at {?d}, not migrated\n", .{schema});
        return error.ServerFailed;
    }
    const postgres = stand_in.Process.start(.{
        .user = "coalition_app",
        .database = "coalition",
        .password = made_up_postgres_password,
    }, schema.?) catch return error.SetupFailed;
    const served = serveOn(server, example, version, io, paths, postgres.port);
    const left = postgres.stop();
    try served;
    // The server only checked the schema; it changed nothing.
    if (left != schema) {
        std.debug.print("serve_check: the server moved the schema from {?d} to {?d}\n", .{ schema, left });
        return error.ServerFailed;
    }
}

/// Runs the program's migrate command on the check's config, pointed at the owner's
/// stand-in at `port`, with the made-up password file as the owner's, and checks it exits 0.
fn migrateOn(server: [:0]const u8, example: [:0]const u8, paths: *const Paths, port: u16) CheckError!void {
    assert(port > 0);
    assert(server.len > 0);
    try writeConfig(example, paths, port);
    // serveOn writes them again, for the app's stand-in.
    defer removeWritten(paths);
    const argv = [_:null]?[*:0]const u8{ server, "migrate", &paths.config, &paths.postgres };
    const child = try spawnArgv(server, &argv);
    defer _ = linux.close(child.stdout);
    defer _ = linux.close(child.stderr);
    const status = waitExit(child.pid);
    var stderr: [4096]u8 = undefined;
    const stderr_len = readAll(child.stderr, &stderr) catch 0;
    if (status != 0) {
        std.debug.print("serve_check: migrate exited {?d}; its stderr:\n{s}\n", .{ status, stderr[0..stderr_len] });
        return error.ServerFailed;
    }
}

fn serveOn(server: [:0]const u8, example: [:0]const u8, version: []const u8, io: Io, paths: *const Paths, port: u16) CheckError!void {
    assert(port > 0);
    assert(version.len > 0);
    try writeConfig(example, paths, port);
    const child = try spawn(server, &paths.config, io);
    defer _ = linux.close(child.stdout);
    defer _ = linux.close(child.stderr);
    const talked = talk(child, version, &paths.socket);
    if (talked) |_| {} else |_| _ = linux.kill(child.pid, .KILL);
    const status = waitExit(child.pid);
    var stderr: [4096]u8 = undefined;
    const stderr_len = readAll(child.stderr, &stderr) catch 0;
    // A clean start and stop log nothing but the I/O type's line.
    const logged_only = loggedOnly(io, stderr[0..stderr_len]);
    const failed = if (talked) |_| status != 0 else |_| true;
    if (stderr_len > 0 and (failed or !logged_only)) {
        std.debug.print("serve_check: the server's stderr:\n{s}\n", .{stderr[0..stderr_len]});
    }
    try talked;
    const exit = status orelse return error.ServerFailed;
    if (exit != 0) {
        std.debug.print("serve_check: the server exited {d} after SIGTERM\n", .{exit});
        return error.ServerFailed;
    }
    if (!logged_only) return error.ServerFailed;
    var rest: [64]u8 = undefined;
    const extra = readAll(child.stdout, &rest) catch return error.ServerFailed;
    if (extra > 0) {
        std.debug.print("serve_check: stdout after the version line: {s}\n", .{rest[0..extra]});
        return error.ServerFailed;
    }
}

/// Reads the example config, replaces its socket path, its proxy user and its files with
/// the check's own, writes the made-up secrets, and writes the config as a 0600 file in the
/// check's directory.
fn writeConfig(example: [:0]const u8, paths: *const Paths, postgres_port: u16) CheckError!void {
    assert(example.len > 0);
    assert(postgres_port > 0);
    assert(paths.dir[0] == '/');
    var source: [config_size_max]u8 = undefined;
    const fd = try openFile(example, .{ .ACCMODE = .RDONLY, .CLOEXEC = true }, 0);
    const len = len: {
        defer _ = linux.close(fd);
        break :len readAll(fd, &source) catch return error.ConfigUnusable;
    };
    try writeFile(&paths.secret, made_up_secret);
    try writeFile(&paths.password, made_up_password);
    try writeFile(&paths.postgres, made_up_postgres_password ++ "\n");
    try writeFile(&paths.token_key, made_up_token_key);
    var user_field: [64]u8 = undefined;
    const user = std.fmt.bufPrint(&user_field, ".proxy_user = {d},", .{linux.geteuid()}) catch
        return error.ConfigUnusable;
    var port_field: [64]u8 = undefined;
    const port = std.fmt.bufPrint(&port_field, ".postgres_port = {d},", .{postgres_port}) catch
        return error.ConfigUnusable;
    var quoted: [6][128]u8 = undefined;
    const replacements = [_][2][]const u8{
        .{ example_socket_path, try quote(&quoted[0], std.mem.sliceTo(&paths.socket, 0)) },
        .{ example_proxy_user, user },
        .{ example_secret_file, try quote(&quoted[1], std.mem.sliceTo(&paths.secret, 0)) },
        .{ example_password_file, try quote(&quoted[2], std.mem.sliceTo(&paths.password, 0)) },
        .{ example_bundle_file, try quote(&quoted[3], try systemBundle()) },
        .{ example_postgres_port, port },
        .{ example_postgres_file, try quote(&quoted[4], std.mem.sliceTo(&paths.postgres, 0)) },
        .{ example_token_key_file, try quote(&quoted[5], std.mem.sliceTo(&paths.token_key, 0)) },
    };
    // Two buffers, written in turn: each replacement reads the one the last wrote.
    var buffers: [2][config_size_max + 1024]u8 = undefined;
    var text: []const u8 = source[0..len];
    for (replacements, 0..) |pair, index| {
        text = try replaceOnce(text, pair[0], pair[1], &buffers[index % 2]);
    }
    try writeFile(&paths.config, text);
}

/// `text` between double quotes, in `out`.
fn quote(out: []u8, text: []const u8) CheckError![]const u8 {
    assert(text.len > 0);
    assert(out.len > text.len + 2);
    return std.fmt.bufPrint(out, "\"{s}\"", .{text}) catch error.ConfigUnusable;
}

/// The first of `bundle_paths` that exists here.
fn systemBundle() CheckError![]const u8 {
    for (bundle_paths) |path| {
        if (linux.errno(linux.access(path, linux.R_OK)) == .SUCCESS) return path;
    }
    std.debug.print("serve_check: no system CA bundle at any of {d} paths\n", .{bundle_paths.len});
    return error.SetupFailed;
}

/// Writes `bytes` as a new 0600 file at `path`, which the server requires of its config
/// and its secrets.
fn writeFile(path: [*:0]const u8, bytes: []const u8) CheckError!void {
    assert(path[0] == '/');
    assert(bytes.len > 0);
    const flags: linux.O = .{ .ACCMODE = .WRONLY, .CREAT = true, .EXCL = true, .CLOEXEC = true, .NOFOLLOW = true };
    const out = try openFile(path, flags, 0o600);
    defer _ = linux.close(out);
    // The mode bits the umask removes are all outside 0600, but the server refuses any
    // other mode, so it is set explicitly.
    if (linux.errno(linux.fchmod(out, 0o600)) != .SUCCESS) return error.SetupFailed;
    try writeAll(out, bytes);
}

/// Writes `text` into `out` with its one `needle` replaced by `replacement`, and returns the
/// result. `ConfigUnusable` when `needle` isn't there exactly once, or the result won't fit.
fn replaceOnce(text: []const u8, needle: []const u8, replacement: []const u8, out: []u8) CheckError![]const u8 {
    assert(needle.len > 0);
    assert(replacement.len > 0);
    if (std.mem.count(u8, text, needle) != 1) return error.ConfigUnusable;
    const at = std.mem.find(u8, text, needle).?;
    const result = std.fmt.bufPrint(out, "{s}{s}{s}", .{
        text[0..at], replacement, text[at + needle.len ..],
    }) catch return error.ConfigUnusable;
    return result;
}

fn openFile(path: [*:0]const u8, flags: linux.O, mode: linux.mode_t) CheckError!linux.fd_t {
    assert(path[0] != 0);
    const opened = linux.open(path, flags, mode);
    if (linux.errno(opened) != .SUCCESS) return error.SetupFailed;
    return @intCast(opened);
}

/// Starts `server` with the config as its one argument and an empty environment, its
/// stdout and stderr on pipes.
fn spawn(server: [:0]const u8, config: [*:0]const u8, io: Io) CheckError!Child {
    assert(server.len > 0);
    const argv_automatic = [_:null]?[*:0]const u8{ server, config };
    const argv_epoll = [_:null]?[*:0]const u8{ server, "--io=epoll", config };
    const argv: [*:null]const ?[*:0]const u8 = switch (io) {
        .automatic => &argv_automatic,
        .epoll => &argv_epoll,
    };
    // The check's own config, in its own directory under /tmp.
    assert(config[0] == '/');
    return spawnArgv(server, argv);
}

/// Starts `server` with `argv`, its stdout and stderr on pipes, and no environment.
fn spawnArgv(server: [:0]const u8, argv: [*:null]const ?[*:0]const u8) CheckError!Child {
    assert(server.len > 0);
    assert(argv[0] != null);
    var out: [2]linux.fd_t = undefined;
    var err: [2]linux.fd_t = undefined;
    if (linux.errno(linux.pipe2(&out, .{ .CLOEXEC = true })) != .SUCCESS) return error.SetupFailed;
    if (linux.errno(linux.pipe2(&err, .{ .CLOEXEC = true })) != .SUCCESS) return error.SetupFailed;
    const pid_rc = linux.fork();
    if (linux.errno(pid_rc) != .SUCCESS) return error.SetupFailed;
    if (pid_rc == 0) {
        if (linux.errno(linux.dup2(out[1], linux.STDOUT_FILENO)) != .SUCCESS) linux.exit_group(126);
        if (linux.errno(linux.dup2(err[1], linux.STDERR_FILENO)) != .SUCCESS) linux.exit_group(126);
        const envp = [_:null]?[*:0]const u8{};
        _ = linux.execve(server, argv, &envp);
        linux.exit_group(127); // execve returns only when it failed.
    }
    _ = linux.close(out[1]);
    _ = linux.close(err[1]);
    const child: Child = .{ .pid = @intCast(pid_rc), .stdout = out[0], .stderr = err[0] };
    assert(child.pid > 0);
    return child;
}

/// Whether `stderr` is exactly what a clean start and stop on `io` logs: on `epoll`, its
/// line; on `automatic`, nothing where this host's io_uring_setup works, and otherwise the
/// fallback's line with the errno it fails with here (`ringErrno`), so a server that falls
/// back where it shouldn't, or names the wrong errno, fails the check.
fn loggedOnly(io: Io, stderr: []const u8) bool {
    var expected_bytes: [128]u8 = undefined;
    const expected: []const u8 = switch (io) {
        .epoll => logged_epoll,
        .automatic => switch (ringErrno()) {
            .SUCCESS => "",
            else => |err| std.fmt.bufPrint(&expected_bytes, logged_fallback, .{@backingInt(err)}) catch
                return false,
        },
    };
    assert(expected.len == 0 or expected[expected.len - 1] == '\n');
    assert(expected.len < expected_bytes.len);
    if (!std.mem.eql(u8, stderr, expected)) {
        std.debug.print("serve_check: expected the server to log {s}\n", .{if (expected.len == 0) "nothing" else expected});
        return false;
    }
    return true;
}

/// The errno io_uring_setup fails with in this process, `.SUCCESS` when it works, as the
/// server's own start sees it: the check and the server run under the same kernel and the
/// same seccomp filter.
fn ringErrno() linux.E {
    var params = std.mem.zeroes(linux.io_uring_params);
    const rc = linux.io_uring_setup(1, &params);
    const err = linux.errno(rc);
    if (err == .SUCCESS) {
        // The kernel fills in the queue it made, of at least the one entry asked for.
        assert(params.sq_entries >= 1);
        assert(rc <= std.math.maxInt(linux.fd_t));
        _ = linux.close(@intCast(rc));
    }
    return err;
}

/// Waits for the version line, asks for the page on a kept-alive connection, checks the
/// status line, sends SIGTERM and reads the connection to its end.
fn talk(child: Child, version: []const u8, socket: [*:0]const u8) CheckError!void {
    assert(child.pid > 0);
    assert(version.len > 0);
    var line: [128]u8 = undefined;
    const want = "coalition-connection ".len + version.len + 1;
    if (want > line.len) return error.ServerFailed;
    const got = try readSome(child.stdout, line[0..want], @intCast(want));
    const expected = std.fmt.bufPrint(line[want..], "coalition-connection {s}\n", .{version}) catch return error.SetupFailed;
    if (!std.mem.eql(u8, line[0..got], expected)) {
        std.debug.print("serve_check: version line {s}, expected {s}", .{ line[0..got], expected });
        return error.ServerFailed;
    }
    const client = try connect(socket);
    defer _ = linux.close(client);
    try writeAll(client, request);
    var answer: [4096]u8 = undefined;
    const head = try readSome(client, &answer, status_line.len);
    if (head < status_line.len or !std.mem.eql(u8, answer[0..status_line.len], status_line)) {
        std.debug.print("serve_check: the answer began {s}\n", .{answer[0..head]});
        return error.ServerFailed;
    }
    if (linux.errno(linux.kill(child.pid, .TERM)) != .SUCCESS) return error.SetupFailed;
    // The stop closes the kept-alive connection once its answer is out: end of stream.
    _ = try readSome(client, answer[head..], @intCast(answer.len - head));
}

fn connect(socket: [*:0]const u8) CheckError!linux.fd_t {
    assert(socket[0] == '/');
    const rc = linux.socket(linux.AF.UNIX, linux.SOCK.STREAM | linux.SOCK.CLOEXEC, 0);
    if (linux.errno(rc) != .SUCCESS) return error.SetupFailed;
    const fd: linux.fd_t = @intCast(rc);
    var address: linux.sockaddr.un = .{ .path = @splat(0) };
    const path = std.mem.sliceTo(socket, 0);
    if (path.len >= address.path.len) return error.SetupFailed;
    @memcpy(address.path[0..path.len], path);
    if (linux.errno(linux.connect(fd, @ptrCast(&address), @sizeOf(linux.sockaddr.un))) != .SUCCESS) {
        _ = linux.close(fd);
        std.debug.print("serve_check: connect to {s} failed\n", .{path});
        return error.ServerFailed;
    }
    assert(fd > linux.STDERR_FILENO);
    return fd;
}

/// Reads into `buffer` until it holds `want` bytes or the stream ends, waiting at most
/// `wait_ms` for each read. Returns the bytes read.
fn readSome(fd: linux.fd_t, buffer: []u8, want: u32) CheckError!u32 {
    assert(fd >= 0);
    assert(want <= buffer.len);
    var len: u32 = 0;
    var calls: u32 = 0;
    while (len < want and calls < calls_max) : (calls += 1) {
        var poll_fds = [1]linux.pollfd{.{ .fd = fd, .events = linux.POLL.IN }};
        const polled = linux.poll(&poll_fds, poll_fds.len, wait_ms);
        if (linux.errno(polled) == .INTR) continue;
        if (linux.errno(polled) != .SUCCESS) return error.SetupFailed;
        if (polled == 0) {
            std.debug.print("serve_check: nothing from the server in {d} ms\n", .{wait_ms});
            return error.ServerFailed;
        }
        const rc = linux.read(fd, buffer[len..].ptr, buffer.len - len);
        if (linux.errno(rc) == .INTR) continue;
        if (linux.errno(rc) != .SUCCESS) return error.ServerFailed;
        if (rc == 0) break;
        len += @intCast(rc);
    }
    assert(len <= buffer.len);
    return len;
}

/// Reads until end of stream or a full buffer, for a file or a pipe whose writer is gone.
fn readAll(fd: linux.fd_t, buffer: []u8) CheckError!u32 {
    assert(fd >= 0);
    assert(buffer.len > 0);
    return readSome(fd, buffer, @intCast(buffer.len));
}

fn writeAll(fd: linux.fd_t, bytes: []const u8) CheckError!void {
    assert(fd >= 0);
    assert(bytes.len > 0);
    var written: u32 = 0;
    var calls: u32 = 0;
    while (written < bytes.len) : (calls += 1) {
        if (calls == calls_max) return error.SetupFailed;
        const rc = linux.write(fd, bytes[written..].ptr, bytes.len - written);
        switch (linux.errno(rc)) {
            .SUCCESS => written += @intCast(rc),
            .INTR => {},
            else => return error.SetupFailed,
        }
    }
    assert(written == bytes.len);
}

/// Waits for the server to exit and returns its exit status, or null when it ended on a
/// signal or had to be killed.
fn waitExit(pid: linux.pid_t) ?u8 {
    assert(pid > 0);
    var polls: u32 = 0;
    while (polls < exit_polls_max) : (polls += 1) {
        var raw: i32 = 0;
        const rc = linux.waitpid(pid, &raw, linux.W.NOHANG);
        if (linux.errno(rc) == .INTR) continue;
        if (linux.errno(rc) != .SUCCESS) return null;
        if (rc == 0) {
            const pause: linux.timespec = .{ .sec = 0, .nsec = exit_poll_ns };
            _ = linux.nanosleep(&pause, null);
            continue;
        }
        const status: u32 = @bitCast(raw);
        if (!linux.W.IFEXITED(status)) {
            std.debug.print("serve_check: the server ended on signal {d}\n", .{@backingInt(linux.W.TERMSIG(status))});
            return null;
        }
        return linux.W.EXITSTATUS(status);
    }
    assert(polls == exit_polls_max);
    _ = linux.kill(pid, .KILL);
    var raw: i32 = 0;
    _ = linux.waitpid(pid, &raw, 0);
    std.debug.print("serve_check: the server was still running after SIGTERM; killed\n", .{});
    return null;
}
