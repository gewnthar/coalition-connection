//! The speed test (`zig build speed -- <mode> ...`): the real server, on a filled database
//! (tools/speed_seed.sql) and a real Valkey, loaded through its local socket as nginx would.
//! tools/speed.sh sets the services up, writes the config and runs this.
//!
//! Signing in: `sessions` prints, as Valkey commands, a session for each character the load
//! uses, made with the app's own session code; speed.sh pipes them into valkey-cli. Each
//! session's ID comes from a hash of its character, so the load knows every cookie.
//!
//! Each page gets two runs: 64 kept-alive connections flat out give requests a second; then
//! half that rate on a fixed clock gives p50, p99 and the slowest, counted from when each
//! request was due. One more run holds 4,000 connections open at a low rate. After each run
//! the server's memory and open files are read from /proc: memory grown by more than 2% in
//! the run's second half, any failed request, or an open file still held once the load's
//! connections are closed fails the run. So does a page three times worse than the baseline
//! (tools/speed_baseline.zon). The numbers are printed as a Markdown table and written as
//! JSON. `long` runs the pages' mix at half its flat-out rate for as long as it is told,
//! while the caller restarts Postgres and Valkey; each page must work again within 30
//! seconds of each restart.
//!
//! Modes (`zig build speed` puts the built server's path first):
//!   <server> sessions
//!   <server> run <config> <socket> <seconds> <baseline file | none> <work dir>
//!   <server> long <config> <socket> <seconds> <work dir>
//! With `none` for the baseline, `run` prints a baseline from its numbers after the table.

const std = @import("std");
const assert = std.debug.assert;
const linux = std.os.linux;
const app = @import("coalition_connection");
const session = app.sessions.session;
const commands = app.valkey.commands;
const constants = app.constants;
const stats = @import("speed_stats.zig");
const load_type = @import("speed_load.zig");
const Load = load_type.Load;
const Page = load_type.Page;

/// The site's origin in the config speed.sh writes (the example's).
const origin = "https://auth.example.org";
/// The admin: person 1's first character, named in the config's first_admins. Person 1
/// holds characters 1 to 50, so each of their sessions is an admin's.
const admin_characters: u32 = 50;
const character_base: u32 = 90_000_000;
/// The seed's characters: 1 to 75,000.
const characters_count: u32 = 75_000;

/// The flat-out and fixed-rate runs' connections.
const busy_connections: u32 = 64;
/// The held run: connections, and its rate. Reason: a low rate, so each connection is
/// used every 20 seconds, well inside the server's 75-second idle limit.
const held_connections: u32 = 4000;
const held_per_second: u32 = 200;
/// The long run's connections, shared by the mix. Reason: the most most routes take at once;
/// the few past the smaller ones' limits answer 503 and count only as a moment's outage.
const long_connections: u32 = 16;
/// Seconds of warm-up per page before the runs, so the pools are full when files are counted.
const warm_seconds: u32 = 2;
/// How long the long run's pages may fail after a restart.
const outage_ns_max: u64 = 30 * std.time.ns_per_s;
/// Samples kept per run: one a second. Reason: the long run's hour, with room.
const samples_max: u32 = 4096;
/// Longest run asked for. Reason: the long run's hour, with room.
const seconds_max: u32 = 2 * 3600;

/// The pages, each with the most requests at once its route takes before it answers 503
/// by design (at most the 64 connections).
pub const pages = [_]Page{
    .{ .name = "home", .method = "GET", .target = "/", .status = 200, .connections = busy(constants.login_setups_max) },
    .{ .name = "account", .method = "GET", .target = "/account", .status = 200, .connections = busy(constants.login_accounts_max) },
    .{ .name = "my-characters", .method = "GET", .target = "/my-characters", .status = 200, .connections = busy(constants.login_mines_max) },
    .{ .name = "people", .method = "GET", .target = "/admin/users", .status = 200, .admin = true, .connections = busy(constants.admin_views_max) },
    .{ .name = "people-search", .method = "GET", .target = "/admin/users?name=Pilot+12", .status = 200, .admin = true, .connections = busy(constants.admin_views_max) },
    .{
        .name = "account-save",
        .method = "POST",
        .target = "/account/save",
        .body = "timezone=Europe%2FLondon&mode=none",
        .status = 303,
        .connections = busy(constants.login_accounts_max),
    },
};

fn busy(route_jobs: u32) u32 {
    assert(route_jobs > 0);
    return @min(route_jobs, busy_connections);
}
const held_page = [_]Page{pages[0]};

comptime {
    assert(pages.len <= stats.pages_max - 1);
    assert(held_connections + busy_connections <= load_type.connections_max);
}

const SpeedError = error{ SetupFailed, ServerFailed, RunFailed } || load_type.LoadError;

/// The load's state, too large for the stack.
var the_load: Load = .{};
/// Every session ID, by connection, then the admin's.
var session_ids: [load_type.connections_max]session.Id = undefined;
var admin_ids: [admin_characters]session.Id = undefined;

pub fn main(init: std.process.Init.Minimal) u8 {
    const vector = init.args.vector;
    if (vector.len < 3) return usage();
    const mode = std.mem.sliceTo(vector[2], 0);
    fillSessionIds();
    if (std.mem.eql(u8, mode, "sessions") and vector.len == 3) {
        printSessions() catch return 1;
        return 0;
    }
    // arguments[0] is the config, and so on.
    var arguments: [6][]const u8 = undefined;
    for (vector[3..], 0..) |pointer, index| {
        if (index == arguments.len) return usage();
        arguments[index] = std.mem.sliceTo(pointer, 0);
        if (arguments[index].len == 0 or arguments[index].len > 4096) return usage();
    }
    const count = vector.len - 3;
    const is_run = std.mem.eql(u8, mode, "run") and count == 5;
    const is_long = std.mem.eql(u8, mode, "long") and count == 4;
    if (!is_run and !is_long) return usage();
    const seconds = std.fmt.parseInt(u32, arguments[2], 10) catch return usage();
    if (seconds == 0 or seconds > seconds_max) return usage();
    const setup: Setup = .{
        .server = vector[1],
        .config = vector[3],
        .socket = arguments[1],
        .seconds = seconds,
        .work = arguments[if (is_run) 4 else 3],
    };
    const done = if (is_run) runAll(&setup, arguments[3]) else runLong(&setup);
    done catch |err| {
        std.debug.print("speed: {t}\n", .{err});
        return 1;
    };
    return 0;
}

fn usage() u8 {
    std.debug.print(
        \\usage: speed <server> sessions
        \\       speed <server> run <config> <socket> <seconds> <baseline file | none> <work dir>
        \\       speed <server> long <config> <socket> <seconds> <work dir>
        \\
    , .{});
    return 1;
}

const Setup = struct {
    server: [*:0]const u8,
    config: [*:0]const u8,
    socket: []const u8,
    seconds: u32,
    work: []const u8,
};

// ---- Sessions -----------------------------------------------------------------------------

/// The character connection `index` signs in as: spread over the seed's 75,000 from
/// character 1,001, so the first connections are people with two or three characters, as
/// most are. Past 2,000 connections a few land on the twenty with fifty, as they would.
fn characterOf(index: u32) u32 {
    assert(index < load_type.connections_max);
    const character = character_base + 1 + (1000 + index * 37) % characters_count;
    assert(character > character_base and character <= character_base + characters_count);
    return character;
}

/// The person who holds a seeded character, as tools/speed_seed.sql gives them out:
/// characters 1 to 1,000 go fifty each to people 1 to 20, the rest round people 21 to 25,000.
fn personOf(character: u32) u32 {
    assert(character > character_base and character <= character_base + characters_count);
    const number = character - character_base;
    const person = if (number <= 1000) 1 + (number - 1) / 50 else 21 + (number - 1001) % 24980;
    assert(person >= 1 and person <= 25_000);
    return person;
}

/// A source of "random" bytes that hands out the SHA-256 of a character's number, so the
/// session's ID is the same on every run and the load can name its cookie.
const HashedBytes = struct {
    character: u32,

    pub fn randomBytes(self: *HashedBytes, out: []u8) app.io.RandomError!void {
        assert(out.len == std.crypto.hash.sha2.Sha256.digest_length);
        assert(self.character > character_base);
        var text: [48]u8 = undefined;
        const seed = std.fmt.bufPrint(&text, "coalition-connection speed {d}", .{self.character}) catch unreachable;
        std.crypto.hash.sha2.Sha256.hash(seed, out[0..32], .{});
    }
};

fn idOf(character: u32) session.Id {
    assert(character > character_base);
    var source: HashedBytes = .{ .character = character };
    const id = session.newId(HashedBytes, &source) catch unreachable; // HashedBytes never fails.
    assert(session.isBase64Url(&id));
    return id;
}

fn fillSessionIds() void {
    for (&session_ids, 0..) |*id, index| id.* = idOf(characterOf(@intCast(index)));
    for (&admin_ids, 0..) |*id, index| id.* = idOf(character_base + 1 + @as(u32, @intCast(index)));
    assert(!std.mem.eql(u8, &session_ids[0], &session_ids[1]));
    assert(!std.mem.eql(u8, &admin_ids[0], &session_ids[0]));
}

/// Prints a SET for every session the load uses, as the app makes them at login.
fn printSessions() SpeedError!void {
    var out: Out = .{};
    var index: u32 = 0;
    while (index < load_type.connections_max + admin_characters) : (index += 1) {
        const character = if (index < load_type.connections_max)
            characterOf(index)
        else
            character_base + 1 + (index - load_type.connections_max);
        const id = if (index < load_type.connections_max) &session_ids[index] else &admin_ids[index - load_type.connections_max];
        try out.append(try sessionCommand(id, character));
        if (out.len > out.bytes.len / 2) try out.flush(linux.STDOUT_FILENO);
    }
    try out.flush(linux.STDOUT_FILENO);
    assert(out.len == 0);
}

/// The Valkey command that starts a session under `id` for the person who holds
/// `character`, signed in with it, encoded: a session names the person's user ID and the
/// character's name.
fn sessionCommand(id: *const session.Id, character: u32) SpeedError![]const u8 {
    assert(character > character_base);
    const Static = struct {
        var key: session.Key = undefined;
        var value: session.ValueText = undefined;
        var name: [32]u8 = undefined;
        var encoded: [512]u8 = undefined;
    };
    Static.key = session.keyFor(id);
    const name = std.fmt.bufPrint(&Static.name, "Pilot {d}", .{character - character_base}) catch unreachable;
    const command = session.create(&Static.key, personOf(character), name, &Static.value);
    const len = commands.encode(&Static.encoded, command) catch return error.SetupFailed;
    assert(len > 0 and len <= Static.encoded.len);
    return Static.encoded[0..len];
}

// ---- Requests -----------------------------------------------------------------------------

fn writeRequest(_: *const anyopaque, page: *const Page, connection: u32, out: *[load_type.request_size_max]u8) u32 {
    assert(connection < load_type.connections_max);
    assert(page.method.len > 0 and page.target[0] == '/');
    const id = if (page.admin) &admin_ids[connection % admin_characters] else &session_ids[connection];
    const common = "Host: auth.example.org\r\nX-Real-IP: 127.0.0.1\r\nCookie: " ++ session.cookie_name ++ "=";
    const written = if (page.body.len == 0)
        std.fmt.bufPrint(out, "{s} {s} HTTP/1.1\r\n" ++ common ++ "{s}\r\n\r\n", .{ page.method, page.target, id })
    else
        std.fmt.bufPrint(out, "{s} {s} HTTP/1.1\r\n" ++ common ++ "{s}\r\nOrigin: " ++ origin ++
            "\r\nContent-Type: application/x-www-form-urlencoded\r\nContent-Length: {d}\r\n\r\n{s}", .{
            page.method, page.target, id, page.body.len, page.body,
        });
    // The longest request, the POST, is under 400 bytes; the buffer holds 1 KiB.
    const request = written catch unreachable;
    assert(std.mem.endsWith(u8, request, page.body));
    return @intCast(request.len);
}

const request_writer: load_type.RequestWriter = .{ .context = &session_ids, .write = writeRequest };

// ---- The server ---------------------------------------------------------------------------

/// The server child: its pid and the read end of its stdout. Its stderr goes to
/// server.log in the work folder, which a long run's restarts fill past any pipe.
const Server = struct {
    pid: linux.pid_t,
    stdout: linux.fd_t,
};

/// Raises the open-files limit to its hard limit, for the held run's connections here and
/// in the server, which inherits it.
fn raiseFileLimit() SpeedError!void {
    var limit: linux.rlimit = undefined;
    if (linux.errno(linux.getrlimit(.NOFILE, &limit)) != .SUCCESS) return error.SetupFailed;
    limit.cur = limit.max;
    if (linux.errno(linux.setrlimit(.NOFILE, &limit)) != .SUCCESS) return error.SetupFailed;
    if (limit.cur < held_connections + 2 * busy_connections + 64) {
        std.debug.print("speed: the open-files limit, {d}, is too low for the held run\n", .{limit.cur});
        return error.SetupFailed;
    }
}

/// Starts the server on the config, with no environment, and waits for its version line.
fn startServer(setup: *const Setup) SpeedError!Server {
    assert(setup.server[0] != 0 and setup.work.len > 0);
    if (setup.config[0] != '/') {
        std.debug.print("speed: the config's path must be absolute\n", .{});
        return error.SetupFailed;
    }
    var log_path: [4200]u8 = undefined;
    const log = std.fmt.bufPrintSentinel(&log_path, "{s}/server.log", .{setup.work}, 0) catch return error.SetupFailed;
    const log_rc = linux.open(log, .{ .ACCMODE = .WRONLY, .CREAT = true, .APPEND = true, .CLOEXEC = true }, 0o600);
    if (linux.errno(log_rc) != .SUCCESS) return error.SetupFailed;
    const log_fd: linux.fd_t = @intCast(log_rc);
    defer _ = linux.close(log_fd);
    var out: [2]linux.fd_t = undefined;
    if (linux.errno(linux.pipe2(&out, .{ .CLOEXEC = true })) != .SUCCESS) return error.SetupFailed;
    const pid_rc = linux.fork();
    if (linux.errno(pid_rc) != .SUCCESS) return error.SetupFailed;
    if (pid_rc == 0) {
        if (linux.errno(linux.dup2(out[1], linux.STDOUT_FILENO)) != .SUCCESS) linux.exit_group(126);
        if (linux.errno(linux.dup2(log_fd, linux.STDERR_FILENO)) != .SUCCESS) linux.exit_group(126);
        const argv = [_:null]?[*:0]const u8{ setup.server, setup.config };
        const envp = [_:null]?[*:0]const u8{};
        _ = linux.execve(setup.server, &argv, &envp);
        linux.exit_group(127); // execve returns only when it failed.
    }
    _ = linux.close(out[1]);
    const server: Server = .{ .pid = @intCast(pid_rc), .stdout = out[0] };
    errdefer _ = stopServer(server);
    try waitReady(server);
    return server;
}

/// Waits up to 30 seconds for the server's version line.
fn waitReady(server: Server) SpeedError!void {
    assert(server.pid > 0);
    var line: [128]u8 = undefined;
    var len: u32 = 0;
    var reads: u32 = 0;
    while (reads < 64 and std.mem.findScalar(u8, line[0..len], '\n') == null) : (reads += 1) {
        var poll_fds = [1]linux.pollfd{.{ .fd = server.stdout, .events = linux.POLL.IN }};
        const polled = linux.poll(&poll_fds, 1, 30_000);
        if (linux.errno(polled) == .INTR) continue;
        if (linux.errno(polled) != .SUCCESS or polled == 0) return error.ServerFailed;
        const rc = linux.read(server.stdout, line[len..].ptr, line.len - len);
        if (linux.errno(rc) != .SUCCESS or rc == 0) return error.ServerFailed;
        len += @intCast(rc);
        if (len == line.len) return error.ServerFailed;
    }
    if (!std.mem.startsWith(u8, line[0..len], "coalition-connection ")) {
        std.debug.print("speed: the server did not start; see server.log in the work folder\n", .{});
        return error.ServerFailed;
    }
    assert(len <= line.len);
}

/// Writes long-started in the work folder.
fn writeMarker(work: []const u8) SpeedError!void {
    assert(work.len > 0);
    var path: [4200]u8 = undefined;
    const name = std.fmt.bufPrintSentinel(&path, "{s}/long-started", .{work}, 0) catch return error.SetupFailed;
    const rc = linux.open(name, .{ .ACCMODE = .WRONLY, .CREAT = true, .TRUNC = true, .CLOEXEC = true }, 0o644);
    if (linux.errno(rc) != .SUCCESS) return error.SetupFailed;
    assert(rc <= std.math.maxInt(linux.fd_t));
    _ = linux.close(@intCast(rc));
}

/// Sends SIGTERM and waits up to 30 seconds for the exit; true when it exited 0.
fn stopServer(server: Server) bool {
    assert(server.pid > 0);
    defer _ = linux.close(server.stdout);
    _ = linux.kill(server.pid, .TERM);
    var polls: u32 = 0;
    while (polls < 3000) : (polls += 1) {
        var raw: i32 = 0;
        const rc = linux.waitpid(server.pid, &raw, linux.W.NOHANG);
        if (linux.errno(rc) == .INTR) continue;
        if (linux.errno(rc) != .SUCCESS) return false;
        if (rc == 0) {
            const pause: linux.timespec = .{ .sec = 0, .nsec = 10 * std.time.ns_per_ms };
            _ = linux.nanosleep(&pause, null);
            continue;
        }
        const status: u32 = @bitCast(raw);
        return linux.W.IFEXITED(status) and linux.W.EXITSTATUS(status) == 0;
    }
    assert(polls == 3000);
    _ = linux.kill(server.pid, .KILL);
    var raw: i32 = 0;
    _ = linux.waitpid(server.pid, &raw, 0);
    return false;
}

// ---- /proc --------------------------------------------------------------------------------

/// Samples of the server's resident memory, one a second, for the current run.
const Probe = struct {
    pid: linux.pid_t,
    samples: [samples_max]u64 = undefined,
    count: u32 = 0,
    failed: bool = false,

    fn sample(context: *anyopaque) void {
        const probe: *Probe = @ptrCast(@alignCast(context));
        assert(probe.pid > 0);
        if (probe.count == samples_max) return;
        const kib = residentKib(probe.pid) catch {
            probe.failed = true;
            return;
        };
        probe.samples[probe.count] = kib;
        probe.count += 1;
        assert(probe.count <= samples_max);
    }

    fn sampler(probe: *Probe) load_type.Sampler {
        assert(probe.pid > 0);
        probe.count = 0;
        probe.failed = false;
        return .{ .context = probe, .sample = sample };
    }
};

/// VmRSS from /proc/<pid>/status, in KiB.
fn residentKib(pid: linux.pid_t) SpeedError!u64 {
    assert(pid > 0);
    var path: [64]u8 = undefined;
    const name = std.fmt.bufPrintSentinel(&path, "/proc/{d}/status", .{pid}, 0) catch unreachable;
    var text: [8192]u8 = undefined;
    const len = try readFile(name, &text);
    const field = "\nVmRSS:";
    const at = std.mem.find(u8, text[0..len], field) orelse return error.ServerFailed;
    const rest = text[at + field.len .. len];
    const end = std.mem.find(u8, rest, " kB") orelse return error.ServerFailed;
    const kib = std.fmt.parseInt(u64, std.mem.trim(u8, rest[0..end], " \t"), 10) catch return error.ServerFailed;
    if (kib == 0) return error.ServerFailed;
    return kib;
}

/// The server's open files: the entries of /proc/<pid>/fd.
fn openFiles(pid: linux.pid_t) SpeedError!u32 {
    assert(pid > 0);
    var path: [64]u8 = undefined;
    const name = std.fmt.bufPrintSentinel(&path, "/proc/{d}/fd", .{pid}, 0) catch unreachable;
    const rc = linux.open(name, .{ .ACCMODE = .RDONLY, .DIRECTORY = true, .CLOEXEC = true }, 0);
    if (linux.errno(rc) != .SUCCESS) return error.ServerFailed;
    const dir: linux.fd_t = @intCast(rc);
    defer _ = linux.close(dir);
    var count: u32 = 0;
    var buffer: [16 * 1024]u8 align(8) = undefined;
    var calls: u32 = 0;
    // Bound: 16 KiB holds over 500 entries a call; the server has at most a few thousand.
    while (calls < 1024) : (calls += 1) {
        const got = linux.getdents64(dir, &buffer, buffer.len);
        if (linux.errno(got) != .SUCCESS) return error.ServerFailed;
        if (got == 0) break;
        var at: usize = 0;
        while (at < got) {
            const entry: *align(1) const linux.dirent64 = @ptrCast(&buffer[at]);
            // Every entry but . and .. is an open file.
            if (buffer[at + @offsetOf(linux.dirent64, "name")] != '.') count += 1;
            if (entry.reclen == 0) return error.ServerFailed;
            at += entry.reclen;
        }
    }
    assert(calls < 1024);
    return count;
}

fn readFile(path: [*:0]const u8, buffer: []u8) SpeedError!u32 {
    assert(path[0] != 0);
    assert(buffer.len > 0);
    const rc = linux.open(path, .{ .ACCMODE = .RDONLY, .CLOEXEC = true }, 0);
    if (linux.errno(rc) != .SUCCESS) return error.SetupFailed;
    const fd: linux.fd_t = @intCast(rc);
    defer _ = linux.close(fd);
    var len: u32 = 0;
    var reads: usize = 0;
    // Bound: /proc hands out about a page a read.
    const reads_max = buffer.len / 1024 + 64;
    while (reads < reads_max and len < buffer.len) : (reads += 1) {
        const got = linux.read(fd, buffer[len..].ptr, buffer.len - len);
        if (linux.errno(got) == .INTR) continue;
        if (linux.errno(got) != .SUCCESS) return error.SetupFailed;
        if (got == 0) return len;
        len += @intCast(got);
    }
    return error.SetupFailed; // Too large, or never ended.
}

/// The server's sockets for the load's connections: its open files that are sockets bound
/// to the listening path in /proc/<pid>/net/unix, less the listening socket itself. The
/// server's other files (its pools, its outgoing connections, its logs) come and go on
/// their own, so only these show a connection the load ended that the server still holds.
fn heldConnections(pid: linux.pid_t, socket_path: []const u8) SpeedError!u32 {
    assert(pid > 0);
    assert(socket_path.len > 0 and socket_path[0] == '/');
    const inodes = try socketInodes(pid, socket_path);
    var path: [64]u8 = undefined;
    const name = std.fmt.bufPrintSentinel(&path, "/proc/{d}/fd", .{pid}, 0) catch unreachable;
    const rc = linux.open(name, .{ .ACCMODE = .RDONLY, .DIRECTORY = true, .CLOEXEC = true }, 0);
    if (linux.errno(rc) != .SUCCESS) return error.ServerFailed;
    const dir: linux.fd_t = @intCast(rc);
    defer _ = linux.close(dir);
    var held: u32 = 0;
    var buffer: [16 * 1024]u8 align(8) = undefined;
    var calls: u32 = 0;
    // Bound: 16 KiB holds over 500 entries a call; the server has at most a few thousand.
    while (calls < 1024) : (calls += 1) {
        const got = linux.getdents64(dir, &buffer, buffer.len);
        if (linux.errno(got) != .SUCCESS) return error.ServerFailed;
        if (got == 0) break;
        var at: usize = 0;
        while (at < got) {
            const entry: *align(1) const linux.dirent64 = @ptrCast(&buffer[at]);
            if (entry.reclen == 0) return error.ServerFailed;
            const entry_name: [*:0]const u8 = @ptrCast(&buffer[at + @offsetOf(linux.dirent64, "name")]);
            if (entry_name[0] != '.' and isListed(inodes, socketInode(dir, entry_name))) held += 1;
            at += entry.reclen;
        }
    }
    assert(calls < 1024);
    // The listening socket is bound to the path too, and always held.
    if (held == 0) return error.ServerFailed;
    return held - 1;
}

/// The inode of the socket an fd entry links to ("socket:[N]"), or 0 for any other file.
fn socketInode(dir: linux.fd_t, entry: [*:0]const u8) u64 {
    assert(dir >= 0);
    assert(entry[0] != 0);
    var target: [64]u8 = undefined;
    const rc = linux.readlinkat(dir, entry, &target, target.len);
    if (linux.errno(rc) != .SUCCESS) return 0; // Closed meanwhile.
    const link = target[0..rc];
    if (!std.mem.startsWith(u8, link, "socket:[") or !std.mem.endsWith(u8, link, "]")) return 0;
    return std.fmt.parseInt(u64, link["socket:[".len .. link.len - 1], 10) catch 0;
}

fn isListed(inodes: []const u64, inode: u64) bool {
    assert(inodes.len <= inodes_max);
    if (inode == 0) return false;
    for (inodes) |listed| {
        if (listed == inode) return true;
    }
    return false;
}

/// The most sockets bound to the path. Reason: the held run's connections and the
/// listening socket, with room.
const inodes_max: u32 = 2 * load_type.connections_max;

/// The inodes of the unix sockets bound to `socket_path`, from /proc/<pid>/net/unix: each
/// line is "Num RefCount Protocol Flags Type St Inode Path".
fn socketInodes(pid: linux.pid_t, socket_path: []const u8) SpeedError![]const u64 {
    assert(pid > 0);
    assert(socket_path.len > 0);
    const Static = struct {
        // Each line is under 200 bytes; the load's and the server's sockets fit.
        var text: [4 * 1024 * 1024]u8 = undefined;
        var inodes: [inodes_max]u64 = undefined;
    };
    var path: [64]u8 = undefined;
    const name = std.fmt.bufPrintSentinel(&path, "/proc/{d}/net/unix", .{pid}, 0) catch unreachable;
    const len = try readFile(name, &Static.text);
    var count: u32 = 0;
    var lines = std.mem.splitScalar(u8, Static.text[0..len], '\n');
    var seen: u32 = 0;
    while (lines.next()) |line| : (seen += 1) {
        if (seen > len) break; // Bound: no more lines than bytes.
        if (!std.mem.endsWith(u8, line, socket_path)) continue;
        var fields = std.mem.tokenizeScalar(u8, line, ' ');
        var field: u32 = 0;
        // The inode is the seventh field.
        while (field < 6) : (field += 1) _ = fields.next() orelse return error.ServerFailed;
        const inode = std.fmt.parseInt(u64, fields.next() orelse return error.ServerFailed, 10) catch
            return error.ServerFailed;
        if (count == inodes_max) return error.ServerFailed;
        Static.inodes[count] = inode;
        count += 1;
    }
    assert(count <= inodes_max);
    return Static.inodes[0..count];
}

/// Waits up to 5 seconds for the server to let go of every connection the load closed;
/// the number it still holds when it gave up otherwise.
fn settledConnections(pid: linux.pid_t, socket_path: []const u8) SpeedError!u32 {
    assert(pid > 0);
    assert(socket_path.len > 0);
    var tries: u32 = 0;
    var held: u32 = 0;
    while (tries < 50) : (tries += 1) {
        held = try heldConnections(pid, socket_path);
        if (held == 0) return 0;
        const pause: linux.timespec = .{ .sec = 0, .nsec = 100 * std.time.ns_per_ms };
        _ = linux.nanosleep(&pause, null);
    }
    return held;
}

// ---- Runs ---------------------------------------------------------------------------------

/// One line of the report: a page's flat-out rate, its fixed-rate run's latencies, the
/// failures in both, the server's memory and open files after, and why it failed, if it did.
const Row = struct {
    name: []const u8 = "",
    requests_per_second: u32 = 0,
    p50_us: u64 = 0,
    p99_us: u64 = 0,
    slowest_us: u64 = 0,
    failed: u64 = 0,
    resident_kib: u64 = 0,
    open_files: u32 = 0,
    problem: [192]u8 = @splat(0),
    problem_len: u32 = 0,

    fn complain(row: *Row, comptime format: []const u8, arguments: anytype) void {
        assert(row.name.len > 0);
        if (row.problem_len > 0) return; // The first problem is the one reported.
        const written = std.fmt.bufPrint(&row.problem, format, arguments) catch row.problem[0..0];
        row.problem_len = @intCast(written.len);
        assert(row.problem_len <= row.problem.len);
    }
};

const rows_max: u32 = pages.len + 1;

/// What every run checks: the server, its socket path, and the per-run duration.
const Context = struct {
    probe: *Probe,
    socket: []const u8,
    duration_ns: u64,
    /// The long run's restarts fail requests: there only a long outage fails the run.
    tolerate_failures: bool = false,
};

fn runAll(setup: *const Setup, baseline_path: []const u8) SpeedError!void {
    assert(setup.seconds > 0);
    assert(baseline_path.len > 0);
    const Scratch = struct {
        var source: [stats.baseline_scratch_size:0]u8 = undefined;
        var parse: [stats.baseline_scratch_size]u8 = undefined;
    };
    const baseline: ?stats.Baseline = if (std.mem.eql(u8, baseline_path, "none")) null else baseline: {
        var path: [4200]u8 = undefined;
        const name = std.fmt.bufPrintSentinel(&path, "{s}", .{baseline_path}, 0) catch return error.SetupFailed;
        const len = try readFile(name, Scratch.source[0 .. Scratch.source.len - 1]);
        Scratch.source[len] = 0;
        break :baseline stats.parseBaseline(Scratch.source[0..len :0], &Scratch.parse) catch |err| {
            std.debug.print("speed: {s}: {t}\n", .{ baseline_path, err });
            return error.SetupFailed;
        };
    };
    try raiseFileLimit();
    var rows: [rows_max]Row = @splat(.{});
    const server = try startServer(setup);
    var probe: Probe = .{ .pid = server.pid };
    const measured = measureAll(setup, &probe, &rows);
    const stopped = stopServer(server);
    try measured;
    if (!stopped) {
        std.debug.print("speed: the server did not exit 0 on SIGTERM\n", .{});
        return error.ServerFailed;
    }
    if (baseline) |base| compareAll(base, &rows);
    try report(setup, &rows, baseline == null);
}

fn measureAll(setup: *const Setup, probe: *Probe, rows: *[rows_max]Row) SpeedError!void {
    assert(probe.pid > 0);
    assert(setup.seconds > 0);
    try the_load.init(setup.socket);
    try warm(probe);
    const context: Context = .{
        .probe = probe,
        .socket = setup.socket,
        .duration_ns = @as(u64, setup.seconds) * std.time.ns_per_s,
    };
    for (&pages, 0..) |*page, index| {
        rows[index] = try measurePage(&context, page[0..1]);
    }
    const held = try the_load.run(.{
        .connections = held_connections,
        .per_second = held_per_second,
        .duration_ns = context.duration_ns,
    }, &held_page, request_writer, probe.sampler());
    var row: Row = .{ .name = "held-4000", .requests_per_second = held_per_second };
    try fill(&context, &row, held);
    rows[pages.len] = row;
}

/// Asks for every page for a moment, so the server's pools are open before anything is
/// measured. A page that fails here stops the run: the setup is wrong.
fn warm(probe: *Probe) SpeedError!void {
    assert(probe.pid > 0);
    assert(probe.count == 0);
    for (&pages) |*page| {
        const result = try the_load.run(.{
            .connections = page.connections,
            .per_second = 0,
            .duration_ns = @as(u64, warm_seconds) * std.time.ns_per_s,
        }, page[0..1], request_writer, probe.sampler());
        if (result.failed > 0 or result.answered == 0) {
            std.debug.print("speed: the warm-up failed {d} times; the first: {s}\n", .{
                result.failed, result.first_failure[0..result.first_failure_len],
            });
            return error.RunFailed;
        }
    }
}

/// A page's two runs: flat out for its rate, then half that rate on the fixed clock.
fn measurePage(context: *const Context, page: []const Page) SpeedError!Row {
    assert(page.len == 1);
    assert(context.duration_ns > 0);
    var row: Row = .{ .name = page[0].name };
    const flat = try the_load.run(.{
        .connections = page[0].connections,
        .per_second = 0,
        .duration_ns = context.duration_ns,
    }, page, request_writer, context.probe.sampler());
    row.requests_per_second = stats.perSecond(flat.answered, flat.elapsed_ns);
    try fill(context, &row, flat);
    const failed_flat = row.failed;
    const fixed = try the_load.run(.{
        .connections = page[0].connections,
        .per_second = @max(row.requests_per_second / 2, 1),
        .duration_ns = context.duration_ns,
    }, page, request_writer, context.probe.sampler());
    try fill(context, &row, fixed);
    row.failed += failed_flat;
    return row;
}

/// Takes a run's latencies, failures, memory and open files into its row, and notes what
/// fails it.
fn fill(context: *const Context, row: *Row, result: *const load_type.Result) SpeedError!void {
    assert(row.name.len > 0);
    assert(context.socket.len > 0);
    const probe = context.probe;
    row.p50_us = result.latencies.percentile(500);
    row.p99_us = result.latencies.percentile(990);
    row.slowest_us = result.latencies.slowest_us;
    row.failed = result.failed;
    if (result.failed > 0 and !context.tolerate_failures) {
        row.complain("{d} failed; the first: {s}", .{ result.failed, result.first_failure[0..result.first_failure_len] });
    }
    if (result.answered == 0) row.complain("nothing answered", .{});
    if (probe.failed or probe.count == 0) row.complain("the server's memory could not be read", .{});
    if (probe.count > 0) {
        const middle = probe.samples[probe.count / 2];
        row.resident_kib = probe.samples[probe.count - 1];
        if (probe.count >= 4 and stats.memoryGrew(middle, row.resident_kib)) {
            row.complain("memory grew from {d} to {d} KiB in the run's second half", .{ middle, row.resident_kib });
        }
    }
    const held = try settledConnections(probe.pid, context.socket);
    if (held > 0) row.complain("the server still holds {d} connections after the load", .{held});
    row.open_files = try openFiles(probe.pid);
}

/// Notes each page three times worse than the baseline, or missing from it.
fn compareAll(baseline: stats.Baseline, rows: *[rows_max]Row) void {
    assert(baseline.pages.len > 0);
    assert(rows[0].name.len > 0);
    for (rows) |*row| {
        const base = stats.find(baseline, row.name) orelse {
            row.complain("not in the baseline", .{});
            continue;
        };
        const run: stats.PageNumbers = .{
            .name = row.name,
            .requests_per_second = row.requests_per_second,
            .p50_us = row.p50_us,
            .p99_us = row.p99_us,
        };
        switch (stats.compare(base, run)) {
            .none => {},
            .rate => row.complain("{d} requests a second, a third of the baseline's {d} or less", .{ run.requests_per_second, base.requests_per_second }),
            .p50 => row.complain("p50 {d} us, three times the baseline's {d} or more", .{ run.p50_us, base.p50_us }),
            .p99 => row.complain("p99 {d} us, three times the baseline's {d} or more", .{ run.p99_us, base.p99_us }),
        }
    }
}

/// The long run: the pages' mix flat out for a rate, then at half that rate for the time
/// asked, while the caller restarts Postgres and Valkey.
fn runLong(setup: *const Setup) SpeedError!void {
    assert(setup.seconds > 0);
    try raiseFileLimit();
    var rows: [rows_max]Row = @splat(.{});
    const server = try startServer(setup);
    var probe: Probe = .{ .pid = server.pid };
    const measured = measureLong(setup, &probe, &rows[0]);
    const stopped = stopServer(server);
    try measured;
    if (!stopped) {
        std.debug.print("speed: the server did not exit 0 on SIGTERM\n", .{});
        return error.ServerFailed;
    }
    try report(setup, rows[0..1], false);
}

fn measureLong(setup: *const Setup, probe: *Probe, row: *Row) SpeedError!void {
    assert(probe.pid > 0);
    assert(setup.seconds > 0);
    try the_load.init(setup.socket);
    try warm(probe);
    const context: Context = .{
        .probe = probe,
        .socket = setup.socket,
        .duration_ns = @as(u64, setup.seconds) * std.time.ns_per_s,
        .tolerate_failures = true,
    };
    const flat = try the_load.run(.{
        .connections = long_connections,
        .per_second = 0,
        .duration_ns = 10 * std.time.ns_per_s,
    }, &pages, request_writer, probe.sampler());
    const rate = @max(stats.perSecond(flat.answered, flat.elapsed_ns) / 2, 1);
    // The marker the workflow times its restarts from: the measured hour starts now.
    try writeMarker(setup.work);
    const result = try the_load.run(.{
        .connections = long_connections,
        .per_second = rate,
        .duration_ns = context.duration_ns,
    }, &pages, request_writer, probe.sampler());
    row.* = .{ .name = "long-mix", .requests_per_second = rate };
    try fill(&context, row, result);
    if (result.longest_outage_ns > outage_ns_max) {
        row.complain("pages failed for {d} s in a row", .{result.longest_outage_ns / std.time.ns_per_s});
    }
    std.debug.print("speed: long run: {d} answered, {d} failed, longest outage {d} ms\n", .{
        result.answered, result.failed, result.longest_outage_ns / std.time.ns_per_ms,
    });
}

// ---- The report ---------------------------------------------------------------------------

/// Prints the Markdown table (and a baseline, when asked), writes speed.json in the work
/// folder, and fails when any row has a problem.
fn report(setup: *const Setup, rows: []const Row, print_baseline: bool) SpeedError!void {
    assert(rows.len > 0 and rows.len <= rows_max);
    assert(setup.work.len > 0);
    const Static = struct {
        var out: Out = .{};
    };
    const out = &Static.out;
    out.len = 0;
    try table(out, rows);
    if (print_baseline) try baselineText(out, rows);
    try out.flush(linux.STDOUT_FILENO);
    try json(out, rows);
    var path: [4200]u8 = undefined;
    const name = std.fmt.bufPrintSentinel(&path, "{s}/speed.json", .{setup.work}, 0) catch return error.SetupFailed;
    const rc = linux.open(name, .{ .ACCMODE = .WRONLY, .CREAT = true, .TRUNC = true, .CLOEXEC = true }, 0o644);
    if (linux.errno(rc) != .SUCCESS) return error.SetupFailed;
    const fd: linux.fd_t = @intCast(rc);
    defer _ = linux.close(fd);
    try out.flush(fd);
    var failed: u32 = 0;
    for (rows) |*row| {
        if (row.problem_len == 0) continue;
        std.debug.print("speed: {s}: {s}\n", .{ row.name, row.problem[0..row.problem_len] });
        failed += 1;
    }
    if (failed > 0) return error.RunFailed;
}

fn table(out: *Out, rows: []const Row) SpeedError!void {
    assert(rows.len > 0);
    assert(out.len == 0);
    try out.append("| Run | Requests/s | p50 ms | p99 ms | Slowest ms | Failed | Memory MiB | Open files | |\n");
    try out.append("|---|--:|--:|--:|--:|--:|--:|--:|---|\n");
    for (rows) |*row| {
        try out.print("| {s} | {d} | {d}.{d:0>3} | {d}.{d:0>3} | {d}.{d:0>3} | {d} | {d} | {d} | {s} |\n", .{
            row.name,              row.requests_per_second,
            row.p50_us / 1000,     row.p50_us % 1000,
            row.p99_us / 1000,     row.p99_us % 1000,
            row.slowest_us / 1000, row.slowest_us % 1000,
            row.failed,            row.resident_kib / 1024,
            row.open_files,        if (row.problem_len == 0) "ok" else "FAILED",
        });
    }
}

/// The rows as tools/speed_baseline.zon holds them.
fn baselineText(out: *Out, rows: []const Row) SpeedError!void {
    assert(rows.len > 0);
    assert(rows.len <= stats.pages_max);
    try out.append("\n.{ .pages = .{\n");
    for (rows) |*row| {
        try out.print("    .{{ .name = \"{s}\", .requests_per_second = {d}, .p50_us = {d}, .p99_us = {d} }},\n", .{
            row.name, row.requests_per_second, row.p50_us, row.p99_us,
        });
    }
    try out.append("} }\n");
}

fn json(out: *Out, rows: []const Row) SpeedError!void {
    assert(rows.len > 0);
    assert(out.len == 0);
    try out.append("{\"runs\":[");
    for (rows, 0..) |*row, index| {
        if (index > 0) try out.append(",");
        try out.print("{{\"name\":\"{s}\",\"requests_per_second\":{d},\"p50_us\":{d},\"p99_us\":{d}," ++
            "\"slowest_us\":{d},\"failed\":{d},\"resident_kib\":{d},\"open_files\":{d},\"ok\":{}}}", .{
            row.name,             row.requests_per_second, row.p50_us,       row.p99_us,
            row.slowest_us,       row.failed,              row.resident_kib, row.open_files,
            row.problem_len == 0,
        });
    }
    try out.append("]}\n");
}

/// Text built up in a fixed buffer, then written out whole.
const Out = struct {
    bytes: [64 * 1024]u8 = undefined,
    len: u32 = 0,

    fn append(out: *Out, text: []const u8) SpeedError!void {
        assert(out.len <= out.bytes.len);
        if (text.len > out.bytes.len - out.len) return error.SetupFailed;
        @memcpy(out.bytes[out.len..][0..text.len], text);
        out.len += @intCast(text.len);
    }

    fn print(out: *Out, comptime format: []const u8, arguments: anytype) SpeedError!void {
        assert(out.len <= out.bytes.len);
        const written = std.fmt.bufPrint(out.bytes[out.len..], format, arguments) catch return error.SetupFailed;
        out.len += @intCast(written.len);
    }

    fn flush(out: *Out, fd: linux.fd_t) SpeedError!void {
        assert(fd >= 0);
        assert(out.len <= out.bytes.len);
        var written: u32 = 0;
        var calls: u32 = 0;
        while (written < out.len and calls < 1024) : (calls += 1) {
            const rc = linux.write(fd, out.bytes[written..out.len].ptr, out.len - written);
            switch (linux.errno(rc)) {
                .SUCCESS => written += @intCast(rc),
                .INTR, .AGAIN => {},
                else => return error.SetupFailed,
            }
        }
        if (written < out.len) return error.SetupFailed;
        out.len = 0;
    }
};

// ---- Tests --------------------------------------------------------------------------------

const testing = std.testing;

test {
    _ = stats;
    _ = load_type;
}

test "each connection's session is a seeded character's, and the same on every run" {
    try testing.expectEqual(character_base + 1001, characterOf(0));
    try testing.expectEqual(character_base + 1038, characterOf(1));
    var index: u32 = 0;
    while (index < load_type.connections_max) : (index += 1) {
        const character = characterOf(index);
        try testing.expect(character > character_base and character <= character_base + characters_count);
    }
    const id = idOf(character_base + 7);
    try testing.expectEqualSlices(u8, &id, &idOf(character_base + 7));
    try testing.expect(!std.mem.eql(u8, &id, &idOf(character_base + 8)));
}

test "a session command is the app's SET of the character and its seeded name" {
    const id = idOf(character_base + 12);
    const command = try sessionCommand(&id, character_base + 12);
    const key = session.keyFor(&id);
    try testing.expect(std.mem.startsWith(u8, command, "*5\r\n$3\r\nSET\r\n"));
    try testing.expect(std.mem.find(u8, command, &key) != null);
    try testing.expect(std.mem.find(u8, command, "$10\r\n1 Pilot 12\r\n") != null);
    try testing.expectEqual(@as(u32, 1), personOf(character_base + 50));
    try testing.expectEqual(@as(u32, 2), personOf(character_base + 51));
    try testing.expectEqual(@as(u32, 20), personOf(character_base + 1000));
    try testing.expectEqual(@as(u32, 21), personOf(character_base + 1001));
    try testing.expectEqual(@as(u32, 25_000), personOf(character_base + 25_980));
    try testing.expectEqual(@as(u32, 21), personOf(character_base + 25_981));
}

test "requests carry the session's cookie, and the form is one the account page takes" {
    fillSessionIds();
    var out: [load_type.request_size_max]u8 = undefined;
    const home_len = writeRequest(&session_ids, &pages[0], 3, &out);
    const home = out[0..home_len];
    try testing.expect(std.mem.startsWith(u8, home, "GET / HTTP/1.1\r\n"));
    try testing.expect(std.mem.endsWith(u8, home, "\r\n\r\n"));
    // The server finds the session's ID in the request's own Cookie field.
    const field = "\r\nCookie: ";
    const at = std.mem.find(u8, home, field).? + field.len;
    const end = std.mem.findPos(u8, home, at, "\r\n").?;
    const cookie = (try session.idFromCookies(home[at..end])).?;
    try testing.expectEqualSlices(u8, &session_ids[3], &cookie);
    const people_len = writeRequest(&session_ids, &pages[3], 53, &out);
    try testing.expect(std.mem.find(u8, out[0..people_len], &admin_ids[3]) != null);
    const save = pages[5];
    const save_len = writeRequest(&session_ids, &save, 0, &out);
    try testing.expect(std.mem.find(u8, out[0..save_len], "Origin: " ++ origin ++ "\r\n") != null);
    try testing.expect(std.mem.endsWith(u8, out[0..save_len], "\r\n\r\n" ++ save.body));
    _ = try app.live.account_page.parseForm(save.body);
}

test "the table and the baseline show every row, and a failed one says so" {
    var rows: [2]Row = .{
        .{ .name = "home", .requests_per_second = 3000, .p50_us = 1234, .p99_us = 56_789, .slowest_us = 100_000, .resident_kib = 20480, .open_files = 30 },
        .{ .name = "account", .requests_per_second = 900, .p50_us = 5, .p99_us = 9 },
    };
    rows[1].complain("{d} failed", .{3});
    var out: Out = .{};
    try table(&out, &rows);
    const text = out.bytes[0..out.len];
    try testing.expect(std.mem.find(u8, text, "| home | 3000 | 1.234 | 56.789 | 100.000 | 0 | 20 | 30 | ok |") != null);
    try testing.expect(std.mem.find(u8, text, "| account | 900 | 0.005 | 0.009 | 0.000 | 0 | 0 | 0 | FAILED |") != null);
    out.len = 0;
    try baselineText(&out, &rows);
    // What it prints parses as a baseline again.
    var source: [4096:0]u8 = undefined;
    @memcpy(source[0..out.len], out.bytes[0..out.len]);
    source[out.len] = 0;
    var scratch: [stats.baseline_scratch_size]u8 = undefined;
    const baseline = try stats.parseBaseline(source[0..out.len :0], &scratch);
    try testing.expectEqual(@as(u64, 56_789), stats.find(baseline, "home").?.p99_us);
}

test "a page missing from the baseline, or three times worse, fails its row" {
    var rows: [rows_max]Row = @splat(.{});
    for (&rows, 0..) |*row, index| {
        row.* = .{ .name = if (index < pages.len) pages[index].name else "held-4000", .requests_per_second = 100, .p50_us = 10, .p99_us = 20 };
    }
    const baseline: stats.Baseline = .{ .pages = &.{
        .{ .name = "home", .requests_per_second = 300, .p50_us = 10, .p99_us = 20 },
        .{ .name = "account", .requests_per_second = 299, .p50_us = 10, .p99_us = 20 },
    } };
    compareAll(baseline, &rows);
    try testing.expect(rows[0].problem_len > 0);
    try testing.expect(std.mem.startsWith(u8, rows[0].problem[0..rows[0].problem_len], "100 requests a second"));
    try testing.expectEqual(@as(u32, 0), rows[1].problem_len);
    try testing.expectEqualStrings("not in the baseline", rows[2].problem[0..rows[2].problem_len]);
}
