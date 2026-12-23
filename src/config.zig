//! Config file (roadmap core 8): the settings the server reads once at startup.
//!
//! Job:
//!   Read one ZON file into a fixed buffer, parse it, and check every value against its
//!   limit in src/constants.zig, so a bad file stops the server before it serves anything.
//!
//! Inputs:
//!   The file's path, and a `StartupAllocator` for the file buffer and the parser's scratch
//!   memory. Both are freed again before `load` returns, so startup ends with only the
//!   `Config` value itself.
//!
//! Outputs:
//!   A `Config`, or a named error for each way the file can be wrong. A syntax error is
//!   logged by line and column only, never with the file's text or the parser's message,
//!   because a message can quote what it rejected.
//!
//! Limits (src/constants.zig):
//!   config_file_size_max: the largest file.
//!   config_parse_scratch_size_max: the parser's working memory, a fixed region.
//!   config_socket_path_max: the longest local socket path (Linux `sun_path`).
//!   config_read_attempts_max: read calls for one file.
//!   config_fields_max: the most fields the file may hold.
//!   http_connections_max: the largest connection limit the file may set.
//!   config_file_field_path_max: the longest path of a file the config names.
//!
//! The file holds only what the server needs so far: where the local socket lives, which
//! nginx reaches, how many client connections to accept, the user nginx connects as, the
//! EVE application's client ID and callback URL, the files holding the EVE client secret,
//! the Valkey password and the CA bundle, and Postgres's port on the pod's loopback and the
//! file holding the app role's password, and the file holding the token key (tokens/keys.zig).
//! For example:
//!
//!   .{
//!       .socket_path = "/run/coalition-connection/app.sock",
//!       .connections_max = 1024,
//!       .proxy_user = 101,
//!       .eve_client_id = "0123456789abcdef0123456789abcdef",
//!       .eve_callback_url = "https://auth.example.org/sso/callback",
//!       .eve_client_secret_file = "/run/secrets/eve-client-secret",
//!       .valkey_password_file = "/run/secrets/valkey-password",
//!       .ca_bundle_file = "/etc/pki/tls/certs/ca-bundle.crt",
//!       .postgres_port = 5432,
//!       .postgres_password_file = "/run/secrets/postgres-app-password",
//!       .token_key_file = "/run/secrets/token-key",
//!   }
//!
//! The client ID and callback URL must be ones `sso/authorize.zig` accepts (an https URL).
//! The secrets themselves never sit in the config: only the paths of the files that hold
//! them, which src/secret_file.zig reads. Each path is absolute, at most
//! `config_file_field_path_max` bytes, valid UTF-8 with no NUL or control character.
//!
//! `proxy_user` is the user ID nginx's workers run as, as the server sees it (inside a
//! container, the ID in the server's user namespace). Every connection from any other
//! user is closed as it is accepted (src/io/root.zig, `PeerCheck`), so only nginx can reach
//! the server, and only nginx can hand it a client's address. The "no user" value
//! (4294967295) is refused; the server also refuses the kernel's overflow user at startup
//! (src/overflow_user.zig), since every unmapped user shows as that one.
//!
//! Every field is required but `first_admins` and the mail fields, and unknown fields are
//! refused, so a typo can't silently fall back to a default. Email is off unless
//! `mail_service` names a service ("brevo"); then `mail_sender_address`,
//! `mail_sender_name` and `mail_api_key_file` (the file holding the service's API key) are
//! required, and `mail_daily_max` (the most emails the install sends a day, 300 unless
//! set) may be set. With email off, none of them may be set. `first_admins` names the characters whose person
//! holds every admin permission until permissions come from groups: their IDs in one
//! string, separated by commas ("2112625428, 95465499"), at most
//! `admin_first_admins_max` of them. Without it, or with "", nobody is an admin.
//!
//! The file decides where the server listens, so it must be owned by the server's user or
//! by root, and writable by neither its group nor others; anything else is refused before a
//! byte of it is read. Root may own it because root can already replace the server
//! itself, and a file a container runtime hands in (a secret, a file copied into an image)
//! shows as root's. Anyone who may write the file's directory can still replace it; the
//! directory is the deployment's to guard. The socket path must be valid UTF-8 with no
//! control character in it: no byte below 0x20, no 0x7f and no C1 control (U+0080 to U+009F), any of which a ZON escape could
//! otherwise put into a file name and into every log line that prints the path.
//!
//! Before the standard library's ZON parser sees the file, `prescan` checks it has exactly
//! that shape: one flat struct literal of at most `config_fields_max` fields, each a string
//! or a number, in ASCII outside strings and comments (so no byte-order mark). The parser
//! recurses through nested expressions, and a few kilobytes of `(` alone overflow its
//! stack, so a loop of our own keeps everything it is given shallow and small.

const std = @import("std");
const assert = std.debug.assert;
const linux = std.os.linux;
const constants = @import("constants.zig");
const admin = @import("admin/root.zig");
const mail = @import("mail/root.zig");
const authorize = @import("sso/authorize.zig");

const file_size_max = constants.config_file_size_max;
const scratch_size_max = constants.config_parse_scratch_size_max;
const socket_path_max = constants.config_socket_path_max;
const file_path_max = constants.config_file_field_path_max;
const client_id_max = constants.sso_client_id_size_max;
const callback_url_max = constants.sso_callback_url_size_max;

comptime {
    assert(file_size_max > 0);
    assert(scratch_size_max > file_size_max);
    // The socket path's length is kept in a u8.
    assert(socket_path_max > 0 and socket_path_max <= std.math.maxInt(u8));
    assert(file_path_max > 0 and file_path_max <= std.math.maxInt(u8));
    assert(client_id_max <= std.math.maxInt(u8));
    assert(callback_url_max <= std.math.maxInt(u16));
    assert(constants.config_read_attempts_max > 0);
    assert(constants.config_fields_max > 0);
}

comptime {
    // The memory table's row is exactly what load takes.
    assert(load_bytes == constants.config_load_bytes_max);
}

pub const ReadError = error{
    /// The file could not be opened or is not a regular file: missing, not readable, a
    /// directory, device or FIFO, or the process is out of descriptors or memory; or the
    /// kernel couldn't say its type, mode or owner.
    ConfigUnavailable,
    /// The file belongs to a user other than the one the server runs as and other than
    /// root: someone who could change where it listens.
    ConfigOwnerWrong,
    /// The file is writable by its group or by others, any of whom could change where the
    /// server listens.
    ConfigWritableByOthers,
    /// A file read with `Access.private` that its group or others may read or write: it
    /// holds a secret no other user may see.
    ConfigOpenToOthers,
    /// A read failed part way (an I/O error), or the file took more than
    /// `config_read_attempts_max` read calls (short reads or signals).
    ConfigReadFailed,
    /// The file is larger than `config_file_size_max`.
    ConfigTooLarge,
};

pub const ParseError = error{
    /// Not valid ZON for a `Config`: bad syntax, a missing, unknown or mistyped field.
    ConfigSyntax,
    /// The parser needed more than `config_parse_scratch_size_max` bytes of working memory.
    ConfigTooComplex,
    /// More fields than `config_fields_max`.
    ConfigTooManyFields,
    /// The socket path is the empty string.
    SocketPathEmpty,
    /// The socket path is longer than `config_socket_path_max`.
    SocketPathTooLong,
    /// The socket path doesn't start with `/`, so it would depend on the working directory.
    /// A network address (`0.0.0.0:8080`) or an abstract socket name lands here too: the
    /// server listens only on a local socket file.
    SocketPathNotAbsolute,
    /// The path holds a NUL byte, which would cut it short at the kernel.
    SocketPathHasNul,
    /// The path isn't valid UTF-8, so no log line could show it faithfully.
    SocketPathNotUtf8,
    /// The path holds another control character (a byte below 0x20, 0x7f, or a C1 control
    /// U+0080 to U+009F): a line break or a terminal escape that would reach file names and
    /// log lines.
    SocketPathHasControl,
    /// A connection limit of 0, which would refuse every client.
    ConnectionsZero,
    /// More connections than `http_connections_max`, the table's compile-time size.
    ConnectionsOverMax,
    /// The proxy's user ID is the kernel's "no user" value (-1 as a uid_t), which no
    /// process runs as, so no connection could ever be accepted.
    ProxyUserNone,
    /// The EVE client secret's file path isn't an absolute path of at most
    /// `config_file_field_path_max` bytes of valid UTF-8 with no NUL or control character.
    EveClientSecretFileInvalid,
    /// The same, for the Valkey password's file path.
    ValkeyPasswordFileInvalid,
    /// The same, for the CA bundle's file path.
    CaBundleFileInvalid,
    /// A Postgres port of 0, which no server listens on.
    PostgresPortZero,
    /// The same as the other file paths, for the Postgres password's file path.
    PostgresPasswordFileInvalid,
    /// The same, for the token key's file path.
    TokenKeyFileInvalid,
    /// `mail_service` is neither "none" nor "brevo".
    MailServiceUnknown,
    /// Another mail field is set while `mail_service` is "none" or left out, so the file
    /// says email is off and set up at once.
    MailSettingsWithoutService,
    /// The sender's address isn't one an email may be sent to (src/mail/message.zig).
    MailSenderAddressInvalid,
    /// The sender's name is empty, longer than `mail_sender_name_size_max`, or holds a
    /// control character.
    MailSenderNameInvalid,
    /// The same as the other file paths, for the mail service's API key file.
    MailApiKeyFileInvalid,
    /// A daily cap of 0, or over `mail_daily_limit`.
    MailDailyMaxInvalid,
} || authorize.SettingsError || admin.FirstAdminsError;

pub const LoadError = ReadError || ParseError || error{OutOfMemory};

/// Bytes `load` takes from the startup allocator, and gives back before it returns: the
/// file buffer (one byte past the limit, so an oversized file is seen, plus the parser's
/// sentinel) and the parser's scratch. The memory table's row is this number.
pub const load_bytes: u64 = file_buffer_size + scratch_size_max;

const file_buffer_size: u32 = file_size_max + 2;

/// Where the parser stopped on a syntax error: the first error's line and column, both
/// from 1, and how many errors it found. Zero everywhere when there was none.
pub const SyntaxReport = struct {
    line: u32 = 0,
    column: u32 = 0,
    errors: u32 = 0,
};

pub const Config = struct {
    socket_path_bytes: [socket_path_max]u8,
    socket_path_len: u8,
    connections_max: u32,
    /// The user ID nginx connects as: the only peer the server accepts.
    proxy_user: linux.uid_t,
    /// The EVE application's client ID and callback URL, as registered on EVE's developer
    /// site; `authorize.Settings.init` accepts both.
    eve_client_id_bytes: [client_id_max]u8,
    eve_client_id_len: u8,
    eve_callback_url_bytes: [callback_url_max]u8,
    eve_callback_url_len: u16,
    /// Files read once at startup: the EVE client secret, the Valkey password and the CA
    /// bundle the outgoing workers check certificates against.
    eve_client_secret_file: FilePath,
    valkey_password_file: FilePath,
    ca_bundle_file: FilePath,
    /// Postgres's port on 127.0.0.1, and the file holding the app role's password.
    postgres_port: u16,
    postgres_password_file: FilePath,
    /// The token key file (tokens/keys.zig): the keys pilots' stored tokens are sealed with.
    token_key_file: FilePath,
    /// The first admins (src/admin/root.zig): characters whose person holds every admin
    /// permission. None unless the file names some.
    first_admins: admin.FirstAdmins,
    /// Email (src/mail/): off unless the file names a service.
    mail: Mail,

    pub fn socketPath(self: *const Config) []const u8 {
        assert(self.socket_path_len > 0);
        assert(self.socket_path_len <= socket_path_max);
        return self.socket_path_bytes[0..self.socket_path_len];
    }

    pub fn eveClientId(self: *const Config) []const u8 {
        assert(self.eve_client_id_len > 0);
        assert(self.eve_client_id_len <= client_id_max);
        return self.eve_client_id_bytes[0..self.eve_client_id_len];
    }

    pub fn eveCallbackUrl(self: *const Config) []const u8 {
        assert(self.eve_callback_url_len > "https://".len);
        assert(self.eve_callback_url_len <= callback_url_max);
        return self.eve_callback_url_bytes[0..self.eve_callback_url_len];
    }
};

/// The mail settings. With `service` none, every other field is empty.
pub const Mail = struct {
    service: mail.Service = .none,
    sender_address_bytes: [mail.message.recipient_size_max]u8 = @splat(0),
    sender_address_len: u8 = 0,
    sender_name_bytes: [constants.mail_sender_name_size_max]u8 = @splat(0),
    sender_name_len: u8 = 0,
    api_key_file: ?FilePath = null,
    /// The most emails the install sends a day.
    daily_max: u32 = constants.mail_daily_default,

    pub fn senderAddress(self: *const Mail) []const u8 {
        assert(self.service != .none);
        assert(self.sender_address_len >= 3);
        return self.sender_address_bytes[0..self.sender_address_len];
    }

    pub fn senderName(self: *const Mail) []const u8 {
        assert(self.service != .none);
        assert(self.sender_name_len > 0);
        return self.sender_name_bytes[0..self.sender_name_len];
    }
};

/// An absolute file path, NUL-terminated for the kernel.
pub const FilePath = struct {
    bytes: [file_path_max + 1]u8,
    len: u8,

    pub fn path(self: *const FilePath) [:0]const u8 {
        assert(self.len > 1 and self.bytes[0] == '/');
        assert(self.bytes[self.len] == 0);
        return self.bytes[0..self.len :0];
    }
};

/// The file's shape, as the ZON parser sees it. The strings are slices into the parser's
/// scratch memory, so they are checked and copied into a `Config` before that memory goes.
const FileFields = struct {
    socket_path: []const u8,
    connections_max: u32,
    proxy_user: linux.uid_t,
    eve_client_id: []const u8,
    eve_callback_url: []const u8,
    eve_client_secret_file: []const u8,
    valkey_password_file: []const u8,
    ca_bundle_file: []const u8,
    postgres_port: u16,
    postgres_password_file: []const u8,
    token_key_file: []const u8,
    first_admins: []const u8 = "",
    mail_service: []const u8 = "none",
    mail_sender_address: []const u8 = "",
    mail_sender_name: []const u8 = "",
    mail_api_key_file: []const u8 = "",
    mail_daily_max: ?u32 = null,
};

/// Reads and parses the config file at `path`, using `startup` for the file buffer and the
/// parser's scratch memory and freeing both before it returns.
pub fn load(startup: std.mem.Allocator, path: [:0]const u8) LoadError!Config {
    assert(path.len > 0);
    const buffer = try startup.alloc(u8, file_buffer_size);
    defer startup.free(buffer);
    const scratch = try startup.alloc(u8, scratch_size_max);
    defer startup.free(scratch);

    const source = try readFile(path, buffer);
    // The source is the start of the buffer, and the parser's sentinel follows it.
    assert(source.ptr == buffer.ptr and buffer[source.len] == 0);
    var report: SyntaxReport = .{};
    const config = parse(source, scratch, &report) catch |err| {
        if (err == error.ConfigSyntax) {
            assert(report.errors > 0);
            std.log.err("config {s}:{d}:{d}: not a valid config ({d} errors)", .{
                path, report.line, report.column, report.errors,
            });
        }
        return err;
    };
    assert(report.errors == 0);
    return config;
}

/// Who besides the owner may read a file: `shared` lets its group and others read it (a
/// config); `private` refuses any bit for them (a key file), with `ConfigOpenToOthers`.
pub const Access = enum { shared, private };

/// Reads the whole file at `path` into `buffer`, NUL-terminated. `buffer` must hold
/// `file_buffer_size` bytes: room to see one byte too many, and the sentinel.
pub fn readFile(path: [:0]const u8, buffer: []u8) ReadError![:0]const u8 {
    assert(path.len > 0);
    assert(buffer.len == file_buffer_size);
    return readFileAs(path, buffer, linux.geteuid(), .shared);
}

/// `readFile` for a file holding a secret: refused with `ConfigOpenToOthers` when its group
/// or others have any bit at all.
pub fn readPrivateFile(path: [:0]const u8, buffer: []u8) ReadError![:0]const u8 {
    assert(path.len > 0);
    assert(buffer.len == file_buffer_size);
    return readFileAs(path, buffer, linux.geteuid(), .private);
}

/// `readFile` for a server running as `server_uid`, so tests can check the owner rule
/// against a user other than their own without changing who they run as.
fn readFileAs(path: [:0]const u8, buffer: []u8, server_uid: linux.uid_t, access: Access) ReadError![:0]const u8 {
    assert(path.len > 0);
    assert(buffer.len == file_buffer_size);
    assert(server_uid != uid_none);
    // Non-blocking, so a FIFO at the path can't stall startup in open.
    const flags: linux.O = .{ .ACCMODE = .RDONLY, .CLOEXEC = true, .NOCTTY = true, .NONBLOCK = true };
    const open_rc = linux.open(path, flags, 0);
    const fd: linux.fd_t = switch (linux.errno(open_rc)) {
        .SUCCESS => @intCast(open_rc),
        else => return error.ConfigUnavailable,
    };
    defer _ = linux.close(fd);
    try checkFile(fd, server_uid, access);

    const room = buffer[0 .. file_size_max + 1];
    const len = try readAll(fd, room);
    assert(len <= room.len);
    if (len > file_size_max) return error.ConfigTooLarge;
    buffer[len] = 0;
    return buffer[0..len :0];
}

/// Checks the open file `fd`: a regular file (not a directory, FIFO, socket or device, any
/// of which could block or never end), owned by `server_uid` (the server's effective user
/// ID, the one it acts as) or by root, and writable by neither its group nor others
/// (`fileVerdict`); for `Access.private`, neither readable. The checks run on the
/// descriptor, so the file checked is the file read.
fn checkFile(fd: linux.fd_t, server_uid: linux.uid_t, access: Access) ReadError!void {
    assert(fd >= 0);
    assert(server_uid != uid_none);
    var status: linux.Statx = undefined;
    const rc = linux.statx(fd, "", linux.AT.EMPTY_PATH, .{ .TYPE = true, .MODE = true, .UID = true }, &status);
    if (linux.errno(rc) != .SUCCESS) return error.ConfigUnavailable;
    if (!status.mask.TYPE or !status.mask.MODE or !status.mask.UID) return error.ConfigUnavailable;
    // The kernel filled in the type it said it did.
    assert(status.mode & linux.S.IFMT != 0);
    if (!linux.S.ISREG(status.mode)) return error.ConfigUnavailable;
    switch (fileVerdict(status.mode, status.uid, server_uid, access)) {
        .ok => {},
        .owner_wrong => {
            std.log.info("config: owned by user {d}; only root or user {d}, the server's, may own it", .{ status.uid, server_uid });
            return error.ConfigOwnerWrong;
        },
        .writable => {
            std.log.info("config: mode {o} lets its group or others write it", .{status.mode & 0o7777});
            return error.ConfigWritableByOthers;
        },
        .open => {
            std.log.info("config: mode {o} lets its group or others read a private file", .{status.mode & 0o7777});
            return error.ConfigOpenToOthers;
        },
    }
}

/// The user ID of root, the one owner besides the server's user that a config file may have.
const root_uid: linux.uid_t = 0;

/// The kernel's "no user" value (-1 as a uid_t), which no process runs as.
const uid_none: linux.uid_t = std.math.maxInt(linux.uid_t);

/// What a config file's owner and mode allow. Pure, so tests can check owners a test can't
/// make (another user; root, when the test isn't root).
const FileVerdict = enum { ok, owner_wrong, writable, open };

/// `mode` is the file's type and mode, `uid` its owner and `server_uid` the server's user.
/// Only the server's user or root may own it: the one already acts as the server, and the
/// other can replace it. A private file may have no bit at all for its group or others.
fn fileVerdict(mode: u32, uid: linux.uid_t, server_uid: linux.uid_t, access: Access) FileVerdict {
    assert(linux.S.ISREG(mode));
    assert(server_uid != uid_none);
    const owner_ok = uid == server_uid or uid == root_uid;
    const verdict: FileVerdict = if (!owner_ok)
        .owner_wrong
    else if (mode & (linux.S.IWGRP | linux.S.IWOTH) != 0)
        .writable
    else if (access == .private and (mode & 0o077) != 0)
        .open
    else
        .ok;
    // The owner is judged first: another user's file is refused for its owner, never for
    // its mode, so the log names the problem that matters. Write bits come before read
    // bits, so a shared file's verdict never depends on the private rule.
    assert(verdict != .writable or owner_ok);
    assert(verdict != .open or owner_ok);
    return verdict;
}

/// Reads from `fd` until end of file or until `room` is full, and returns the bytes read.
fn readAll(fd: linux.fd_t, room: []u8) ReadError!u32 {
    assert(fd >= 0);
    assert(room.len > 0 and room.len <= std.math.maxInt(u32));
    var len: u32 = 0;
    var attempts: u32 = 0;
    while (len < room.len) : (attempts += 1) {
        if (attempts == constants.config_read_attempts_max) return error.ConfigReadFailed;
        const rest = room[len..];
        const rc = linux.read(fd, rest.ptr, rest.len);
        switch (linux.errno(rc)) {
            .SUCCESS => {
                if (rc == 0) break; // End of file.
                assert(rc <= rest.len); // read never reports more than it was given.
                len += @intCast(rc);
            },
            .INTR => {},
            // EIO and the rest: the file can't be read whole.
            else => return error.ConfigReadFailed,
        }
    }
    assert(attempts <= constants.config_read_attempts_max);
    assert(len <= room.len);
    return len;
}

/// Parses `source` into a `Config`, with `scratch` as the parser's only memory. On a syntax
/// error `report` says where; it is left untouched otherwise.
pub fn parse(source: [:0]const u8, scratch: []u8, report: *SyntaxReport) ParseError!Config {
    assert(source.len <= file_size_max);
    // Tests pass a smaller region to reach ConfigTooComplex.
    assert(scratch.len > 0 and scratch.len <= scratch_size_max);
    assert(report.errors == 0);
    try prescan(source, report);
    // The parser's scratch and its results share one fixed region, freed as a whole when
    // this returns: nothing it allocates outlives the call.
    var fixed: std.heap.FixedBufferAllocator = .init(scratch);
    var diagnostics: std.zon.parse.Diagnostics = undefined;
    const fields = std.zon.parse.fromSlice(FileFields, .{
        .gpa = fixed.allocator(),
        .arena = fixed.allocator(),
        .source = source,
        .diagnostics = &diagnostics,
    }) catch |err| switch (err) {
        error.OutOfMemory => return error.ConfigTooComplex,
        error.ParseZon => {
            reportSyntax(&diagnostics, report);
            return error.ConfigSyntax;
        },
    };
    // The path the parser returns lives in the scratch region, and is copied out by check.
    assert(@intFromPtr(fields.socket_path.ptr) >= @intFromPtr(scratch.ptr) or fields.socket_path.len == 0);
    return check(fields);
}

/// The prescan's place in the file. It reads the one shape a config file may have, a flat
/// struct literal of `.name = value` fields whose values are strings or numbers, with
/// spaces, tabs, line breaks and `//` comments between tokens.
const Shape = struct {
    source: [:0]const u8,
    index: u32 = 0,
    line: u32 = 1,
    line_start: u32 = 0,
    report: *SyntaxReport,

    fn peek(shape: *const Shape) u8 {
        assert(shape.index <= shape.source.len);
        // Past the end, the sentinel 0 reads as a byte no rule accepts.
        const byte = shape.source[shape.index];
        assert(shape.index < shape.source.len or byte == 0);
        return byte;
    }

    fn fail(shape: *const Shape) ParseError {
        assert(shape.index >= shape.line_start);
        assert(shape.report.errors == 0);
        shape.report.* = .{ .line = shape.line, .column = shape.index - shape.line_start + 1, .errors = 1 };
        return error.ConfigSyntax;
    }

    fn expect(shape: *Shape, byte: u8) ParseError!void {
        assert(byte != 0);
        if (shape.peek() != byte) return shape.fail();
        shape.index += 1;
        assert(shape.source[shape.index - 1] == byte);
    }

    fn newline(shape: *Shape) void {
        assert(shape.source[shape.index] == '\n');
        shape.index += 1;
        shape.line += 1;
        shape.line_start = shape.index;
        assert(shape.source[shape.line_start - 1] == '\n');
    }

    /// Skips spaces, tabs, line breaks (LF, or CR LF) and `//` comments.
    fn skipSpace(shape: *Shape) ParseError!void {
        const len: u32 = @intCast(shape.source.len);
        assert(shape.index <= len);
        const index_before = shape.index;
        while (shape.index < len) {
            const byte = shape.peek();
            if (byte == ' ' or byte == '\t') {
                shape.index += 1;
            } else if (byte == '\n') {
                shape.newline();
            } else if (byte == '\r') {
                if (shape.source[shape.index + 1] != '\n') return shape.fail();
                shape.index += 1;
            } else if (byte == '/' and shape.source[shape.index + 1] == '/') {
                try shape.skipComment();
            } else break;
        }
        assert(shape.index >= index_before and shape.index <= len);
    }

    /// Skips a `//` comment up to its line break. A comment may hold any byte but control
    /// characters other than tab, which the ZON tokenizer refuses there too. Doc comments
    /// (`///` and `//!`) are tokens to the tokenizer, not space, so they are refused.
    fn skipComment(shape: *Shape) ParseError!void {
        const len: u32 = @intCast(shape.source.len);
        assert(shape.peek() == '/');
        const third = shape.source[shape.index + 2];
        const doc = third == '!' or (third == '/' and shape.source[shape.index + 3] != '/');
        if (doc) return shape.fail();
        shape.index += 2;
        while (shape.index < len) : (shape.index += 1) {
            const byte = shape.peek();
            if (byte == '\n') break;
            if (byte == '\r' and shape.source[shape.index + 1] == '\n') continue;
            if (comment_refused[byte]) return shape.fail();
        }
        // Stopped at the line break or the end of the file.
        assert(shape.peek() == '\n' or shape.index == len);
    }

    /// A field name: a letter or `_`, then letters, digits and `_`.
    fn name(shape: *Shape) ParseError!void {
        const start = shape.index;
        switch (shape.peek()) {
            'a'...'z', 'A'...'Z', '_' => shape.index += 1,
            else => return shape.fail(),
        }
        const len: u32 = @intCast(shape.source.len);
        while (shape.index < len) : (shape.index += 1) {
            if (!word_bytes[shape.peek()]) break;
        }
        assert(shape.index > start);
        assert(!word_bytes[shape.peek()]); // Stopped at the first byte past the name.
    }

    /// A string on one line, or a number: a digit, then digits, letters and `_` (the parser
    /// checks which numbers are real). No `.`, so the tokenizer always sees one number token
    /// and never a field-access chain. No other value is ever needed.
    fn value(shape: *Shape) ParseError!void {
        const start = shape.index;
        const len: u32 = @intCast(shape.source.len);
        switch (shape.peek()) {
            '"' => try shape.string(),
            '0'...'9' => while (shape.index < len) : (shape.index += 1) {
                if (!word_bytes[shape.peek()]) break;
            },
            else => return shape.fail(),
        }
        assert(shape.index > start);
        // A string ends past its closing quote; a number at its first byte past the token.
        assert(shape.source[shape.index - 1] == '"' or !word_bytes[shape.peek()]);
    }

    fn string(shape: *Shape) ParseError!void {
        const len: u32 = @intCast(shape.source.len);
        assert(shape.peek() == '"'); // value checked the opening quote.
        try shape.expect('"');
        while (shape.index < len) : (shape.index += 1) {
            const byte = shape.peek();
            if (byte == '"') break;
            if (string_refused[byte]) return shape.fail();
            // An escape takes the next byte too, which must not end the line.
            if (byte == '\\') {
                shape.index += 1;
                if (shape.index == len or string_refused[shape.peek()]) return shape.fail();
            }
        }
        try shape.expect('"');
        assert(shape.source[shape.index - 1] == '"');
    }
};

/// Bytes no comment may hold: control characters other than tab, and DEL. The ZON
/// tokenizer refuses them there too.
const comment_refused: [256]bool = table: {
    var table: [256]bool = @splat(false);
    for (0..0x20) |byte| table[byte] = byte != '\t';
    table[0x7f] = true;
    break :table table;
};

/// Bytes no string may hold: every control character, tab included, and DEL, as the ZON
/// tokenizer has it.
const string_refused: [256]bool = table: {
    var table: [256]bool = @splat(false);
    for (0..0x20) |byte| table[byte] = true;
    table[0x7f] = true;
    break :table table;
};

/// Bytes a field name or a number may continue with: letters, digits and `_`.
const word_bytes: [256]bool = table: {
    var table: [256]bool = @splat(false);
    for ('a'..'z' + 1) |byte| table[byte] = true;
    for ('A'..'Z' + 1) |byte| table[byte] = true;
    for ('0'..'9' + 1) |byte| table[byte] = true;
    table['_'] = true;
    break :table table;
};

/// Refuses, before the ZON parser runs, anything but a flat struct literal of at most
/// `config_fields_max` fields with string or number values. The standard library's parser
/// recurses through nested expressions and recovers from errors inside containers, so a
/// few kilobytes of the wrong input overflow its stack; this loop of our own keeps every
/// input it accepts shallow and small.
fn prescan(source: [:0]const u8, report: *SyntaxReport) ParseError!void {
    assert(source.len <= file_size_max);
    assert(report.errors == 0);
    var shape: Shape = .{ .source = source, .report = report };
    try shape.skipSpace();
    try shape.expect('.');
    try shape.expect('{');
    var fields: u32 = 0;
    while (fields <= constants.config_fields_max) {
        try shape.skipSpace();
        if (shape.peek() == '}') break;
        if (fields == constants.config_fields_max) return error.ConfigTooManyFields;
        try shape.expect('.');
        try shape.name();
        try shape.skipSpace();
        try shape.expect('=');
        try shape.skipSpace();
        try shape.value();
        fields += 1;
        try shape.skipSpace();
        if (shape.peek() != ',') break;
        shape.index += 1;
    }
    assert(fields <= constants.config_fields_max);
    try shape.expect('}');
    try shape.skipSpace();
    if (shape.index != source.len) return shape.fail();
    assert(report.errors == 0);
}

/// Copies where the parser stopped into `report`, without any of the file's text.
fn reportSyntax(diagnostics: *const std.zon.parse.Diagnostics, report: *SyntaxReport) void {
    // The parser reports at least one error whenever it fails with ParseZon.
    assert(diagnostics.errors.len > 0);
    assert(report.errors == 0);
    const first = diagnostics.errors[0];
    report.* = .{
        .line = saturate(first.loc.line) +| 1,
        .column = saturate(first.loc.column) +| 1,
        .errors = saturate(diagnostics.errors.len),
    };
    assert(report.errors > 0 and report.line > 0);
}

fn saturate(value: usize) u32 {
    const result: u32 = std.math.cast(u32, value) orelse std.math.maxInt(u32);
    assert(result <= value);
    assert(result == value or result == std.math.maxInt(u32));
    return result;
}

/// The index of the first control character in the UTF-8 string `bytes`: a byte below 0x20,
/// 0x7f, or a C1 control U+0080 to U+009F (encoded 0xc2 0x80 to 0xc2 0x9f), or null.
fn findControl(bytes: []const u8) ?u32 {
    assert(bytes.len <= @max(socket_path_max, file_path_max));
    // Valid UTF-8, so a 0xc2 byte always leads a two-byte character and never ends the string.
    assert(std.unicode.utf8ValidateSlice(bytes));
    for (bytes, 0..) |byte, index| {
        if (byte < 0x20 or byte == 0x7f) return @intCast(index);
        if (byte == 0xc2 and bytes[index + 1] >= 0x80 and bytes[index + 1] <= 0x9f) return @intCast(index);
    }
    return null;
}

/// Checks the mail fields: all empty with no service, all set and valid with one.
fn checkMail(fields: *const FileFields) ParseError!Mail {
    const service = std.meta.stringToEnum(mail.Service, fields.mail_service) orelse return error.MailServiceUnknown;
    if (service == .none) {
        const others_set = fields.mail_sender_address.len > 0 or fields.mail_sender_name.len > 0 or
            fields.mail_api_key_file.len > 0 or fields.mail_daily_max != null;
        if (others_set) return error.MailSettingsWithoutService;
        return .{};
    }
    // The sender's parts pass the same checks as a message's address and subject.
    const probe: mail.Message = .{ .recipient = fields.mail_sender_address, .subject = fields.mail_sender_name, .text = "-" };
    probe.check() catch |err| return switch (err) {
        error.RecipientInvalid => error.MailSenderAddressInvalid,
        error.SubjectInvalid, error.TextInvalid => error.MailSenderNameInvalid,
    };
    if (fields.mail_sender_name.len > constants.mail_sender_name_size_max) return error.MailSenderNameInvalid;
    const key_file = filePath(fields.mail_api_key_file) orelse return error.MailApiKeyFileInvalid;
    const daily_max = fields.mail_daily_max orelse constants.mail_daily_default;
    if (daily_max == 0 or daily_max > constants.mail_daily_limit) return error.MailDailyMaxInvalid;
    var settings: Mail = .{ .service = service, .api_key_file = key_file, .daily_max = daily_max };
    settings.sender_address_len = @intCast(fields.mail_sender_address.len);
    @memcpy(settings.sender_address_bytes[0..settings.sender_address_len], fields.mail_sender_address);
    settings.sender_name_len = @intCast(fields.mail_sender_name.len);
    @memcpy(settings.sender_name_bytes[0..settings.sender_name_len], fields.mail_sender_name);
    assert(std.mem.eql(u8, settings.senderAddress(), fields.mail_sender_address));
    assert(std.mem.eql(u8, settings.senderName(), fields.mail_sender_name));
    return settings;
}

/// Checks each field against its limit and copies the strings out of the parser's memory.
fn check(fields: FileFields) ParseError!Config {
    try checkSocketPath(fields.socket_path);
    if (fields.connections_max == 0) return error.ConnectionsZero;
    if (fields.connections_max > constants.http_connections_max) return error.ConnectionsOverMax;
    if (fields.proxy_user == uid_none) return error.ProxyUserNone;
    // Checked in the order the file lists them, so the first bad one is named.
    _ = try authorize.Settings.init(fields.eve_client_id, fields.eve_callback_url);
    const secret_file = filePath(fields.eve_client_secret_file) orelse return error.EveClientSecretFileInvalid;
    const password_file = filePath(fields.valkey_password_file) orelse return error.ValkeyPasswordFileInvalid;
    const bundle_file = filePath(fields.ca_bundle_file) orelse return error.CaBundleFileInvalid;
    if (fields.postgres_port == 0) return error.PostgresPortZero;
    const postgres_file = filePath(fields.postgres_password_file) orelse return error.PostgresPasswordFileInvalid;
    const key_file = filePath(fields.token_key_file) orelse return error.TokenKeyFileInvalid;
    const first_admins = try admin.FirstAdmins.parse(fields.first_admins);
    const mail_settings = try checkMail(&fields);

    const path = fields.socket_path;
    var config: Config = .{
        .socket_path_bytes = @splat(0),
        .socket_path_len = @intCast(path.len),
        .connections_max = fields.connections_max,
        .proxy_user = fields.proxy_user,
        .eve_client_id_bytes = @splat(0),
        .eve_client_id_len = @intCast(fields.eve_client_id.len),
        .eve_callback_url_bytes = @splat(0),
        .eve_callback_url_len = @intCast(fields.eve_callback_url.len),
        .eve_client_secret_file = secret_file,
        .valkey_password_file = password_file,
        .ca_bundle_file = bundle_file,
        .postgres_port = fields.postgres_port,
        .postgres_password_file = postgres_file,
        .token_key_file = key_file,
        .first_admins = first_admins,
        .mail = mail_settings,
    };
    @memcpy(config.socket_path_bytes[0..path.len], path);
    @memcpy(config.eve_client_id_bytes[0..fields.eve_client_id.len], fields.eve_client_id);
    @memcpy(config.eve_callback_url_bytes[0..fields.eve_callback_url.len], fields.eve_callback_url);
    assert(std.mem.eql(u8, config.socketPath(), path));
    assert(std.mem.eql(u8, config.eveCallbackUrl(), fields.eve_callback_url));
    assert(config.connections_max > 0 and config.connections_max <= constants.http_connections_max);
    assert(config.proxy_user != uid_none);
    return config;
}

fn checkSocketPath(path: []const u8) ParseError!void {
    if (path.len == 0) return error.SocketPathEmpty;
    if (path.len > socket_path_max) return error.SocketPathTooLong;
    if (path[0] != '/') return error.SocketPathNotAbsolute;
    if (std.mem.findScalar(u8, path, 0) != null) return error.SocketPathHasNul;
    if (!std.unicode.utf8ValidateSlice(path)) return error.SocketPathNotUtf8;
    if (findControl(path) != null) return error.SocketPathHasControl;
    // Only valid UTF-8 reaches the control check, which reads one byte past a lead byte.
    assert(std.unicode.utf8ValidateSlice(path));
    assert(path.len <= socket_path_max);
}

/// `text` as a `FilePath`, or null unless it is an absolute path of at most
/// `config_file_field_path_max` bytes of valid UTF-8 with no NUL or control character, and
/// more than the root directory.
fn filePath(text: []const u8) ?FilePath {
    if (text.len < 2 or text.len > file_path_max or text[0] != '/') return null;
    if (std.mem.findScalar(u8, text, 0) != null) return null;
    if (!std.unicode.utf8ValidateSlice(text)) return null;
    if (findControl(text) != null) return null;
    var result: FilePath = .{ .bytes = @splat(0), .len = @intCast(text.len) };
    @memcpy(result.bytes[0..text.len], text);
    assert(std.mem.eql(u8, result.path(), text));
    assert(result.bytes[text.len] == 0);
    return result;
}

const testing = std.testing;
const StartupAllocator = @import("startup_allocator.zig").StartupAllocator;

const valid_source =
    \\.{
    \\    .socket_path = "/run/coalition-connection/app.sock",
    \\    .connections_max = 1024,
    \\    .proxy_user = 101,
    \\    .eve_client_id = "0123456789abcdef0123456789abcdef",
    \\    .eve_callback_url = "https://auth.example.org/sso/callback",
    \\    .eve_client_secret_file = "/run/secrets/eve-client-secret",
    \\    .valkey_password_file = "/run/secrets/valkey-password",
    \\    .ca_bundle_file = "/etc/pki/tls/certs/ca-bundle.crt",
    \\    .postgres_port = 5432,
    \\    .postgres_password_file = "/run/secrets/postgres-app-password",
    \\    .token_key_file = "/run/secrets/token-key",
    \\}
;

/// The fields after the first three, for tests whose cases differ only in those three.
const test_rest = ".eve_client_id = \"0123456789abcdef0123456789abcdef\", " ++
    ".eve_callback_url = \"https://auth.example.org/sso/callback\", " ++
    ".eve_client_secret_file = \"/run/secrets/eve-client-secret\", " ++
    ".valkey_password_file = \"/run/secrets/valkey-password\", " ++
    ".ca_bundle_file = \"/etc/pki/tls/certs/ca-bundle.crt\", " ++
    ".postgres_port = 5432, .postgres_password_file = \"/run/secrets/postgres-app-password\", " ++
    ".token_key_file = \"/run/secrets/token-key\"";

/// The test's scratch region, as large as the server's.
var test_scratch: [scratch_size_max]u8 = undefined;

fn parseTest(source: [:0]const u8) ParseError!Config {
    assert(source.len <= file_size_max);
    var report: SyntaxReport = .{};
    const result = parse(source, &test_scratch, &report);
    const syntax = if (result) |_| false else |err| err == error.ConfigSyntax;
    // A report is written exactly when the answer is a syntax error.
    assert(syntax == (report.errors > 0));
    return result;
}

test "config: a valid file parses to its values" {
    const config = try parseTest(valid_source);
    try testing.expectEqualStrings("/run/coalition-connection/app.sock", config.socketPath());
    try testing.expectEqual(@as(u32, 1024), config.connections_max);
    try testing.expectEqual(@as(linux.uid_t, 101), config.proxy_user);
}

test "config: email is off by default, and set up only as a whole" {
    const off = try parseTest(valid_source);
    try testing.expectEqual(mail.Service.none, off.mail.service);
    try testing.expectEqual(@as(?FilePath, null), off.mail.api_key_file);
    const head = ".{ .socket_path = \"/run/app.sock\", .connections_max = 1, .proxy_user = 101, " ++ test_rest;
    const service = ", .mail_service = \"brevo\", .mail_sender_name = \"Auth\", .mail_api_key_file = \"/run/secrets/mail-api-key\"";
    const on = try parseTest(head ++ service ++ ", .mail_sender_address = \"auth@example.org\" }");
    try testing.expectEqual(mail.Service.brevo, on.mail.service);
    try testing.expectEqualStrings("auth@example.org", on.mail.senderAddress());
    try testing.expectEqualStrings("Auth", on.mail.senderName());
    try testing.expectEqualStrings("/run/secrets/mail-api-key", on.mail.api_key_file.?.path());
    try testing.expectEqual(@as(u32, 300), on.mail.daily_max);
    const capped = try parseTest(head ++ service ++ ", .mail_sender_address = \"a@b\", .mail_daily_max = 50 }");
    try testing.expectEqual(@as(u32, 50), capped.mail.daily_max);
    const address = ", .mail_sender_address = \"auth@example.org\"";
    try testing.expectError(error.MailServiceUnknown, parseTest(head ++ ", .mail_service = \"smtp\" }"));
    try testing.expectError(error.MailSettingsWithoutService, parseTest(head ++ address ++ " }"));
    try testing.expectError(error.MailSettingsWithoutService, parseTest(head ++ ", .mail_daily_max = 5 }"));
    try testing.expectError(error.MailSenderAddressInvalid, parseTest(head ++ service ++ ", .mail_sender_address = \"auth\" }"));
    try testing.expectError(error.MailSenderNameInvalid, parseTest(head ++ ", .mail_service = \"brevo\", .mail_sender_name = \"\", .mail_api_key_file = \"/k\"" ++ address ++ " }"));
    try testing.expectError(error.MailApiKeyFileInvalid, parseTest(head ++ ", .mail_service = \"brevo\", .mail_sender_name = \"A\", .mail_api_key_file = \"k\"" ++ address ++ " }"));
    try testing.expectError(error.MailDailyMaxInvalid, parseTest(head ++ service ++ address ++ ", .mail_daily_max = 0 }"));
    try testing.expectError(error.MailDailyMaxInvalid, parseTest(head ++ service ++ address ++ ", .mail_daily_max = 100001 }"));
}

test "config: the first admins are optional, empty by default, and checked by name" {
    // valid_source names none: nobody is an admin.
    try testing.expectEqual(@as(u8, 0), (try parseTest(valid_source)).first_admins.count);
    const head = ".{ .socket_path = \"/run/app.sock\", .connections_max = 1, .proxy_user = 101, " ++ test_rest;
    const named = try parseTest(head ++ ", .first_admins = \"2112625428, 95465499\" }");
    try testing.expectEqual(@as(u8, 2), named.first_admins.count);
    try testing.expect(named.first_admins.contains(95465499));
    try testing.expect(!named.first_admins.contains(95465498));
    try testing.expectEqual(@as(u8, 0), (try parseTest(head ++ ", .first_admins = \"\" }")).first_admins.count);
    try testing.expectError(error.FirstAdminInvalid, parseTest(head ++ ", .first_admins = \"95465499, x\" }"));
    try testing.expectError(error.FirstAdminDuplicate, parseTest(head ++ ", .first_admins = \"7, 7\" }"));
    const sixteen = "1, 2, 3, 4, 5, 6, 7, 8, 9, 10, 11, 12, 13, 14, 15, 16";
    try testing.expectEqual(@as(u8, 16), (try parseTest(head ++ ", .first_admins = \"" ++ sixteen ++ "\" }")).first_admins.count);
    try testing.expectError(error.FirstAdminsTooMany, parseTest(head ++ ", .first_admins = \"" ++ sixteen ++ ", 17\" }"));
    // A number, not a string, is mistyped.
    try testing.expectError(error.ConfigSyntax, parseTest(head ++ ", .first_admins = 95465499 }"));
}

test "config: the proxy's user may be any user ID but the \"no user\" value" {
    const cases = [_]struct { source: [:0]const u8, user: linux.uid_t }{
        .{ .source = ".{ .socket_path = \"/run/app.sock\", .connections_max = 1, .proxy_user = 0, " ++ test_rest ++ " }", .user = 0 },
        .{ .source = ".{ .socket_path = \"/run/app.sock\", .connections_max = 1, .proxy_user = 4294967294, " ++ test_rest ++ " }", .user = uid_none - 1 },
    };
    for (cases) |case| try testing.expectEqual(case.user, (try parseTest(case.source)).proxy_user);
    const none = ".{ .socket_path = \"/run/app.sock\", .connections_max = 1, .proxy_user = 4294967295, " ++ test_rest ++ " }";
    try testing.expectError(error.ProxyUserNone, parseTest(none));
    // The connection limit is checked before the proxy's user, so both wrong names the first.
    const both = ".{ .socket_path = \"/run/app.sock\", .connections_max = 0, .proxy_user = 4294967295, " ++ test_rest ++ " }";
    try testing.expectError(error.ConnectionsZero, parseTest(both));
}

test "config: limits at their maximum are accepted" {
    const a_run: [socket_path_max - 1]u8 = @splat('a');
    const path = "/" ++ a_run;
    const source = std.fmt.comptimePrint(".{{ .socket_path = \"{s}\", .connections_max = {d}, .proxy_user = 101, " ++ test_rest ++ " }}", .{
        path, constants.http_connections_max,
    });
    const config = try parseTest(source);
    try testing.expectEqualStrings(path, config.socketPath());
    try testing.expectEqual(constants.http_connections_max, config.connections_max);
}

test "config: each bad value has its own error" {
    const a_run: [socket_path_max]u8 = @splat('a');
    const cases = [_]struct { source: [:0]const u8, expected: ParseError }{
        .{ .source = ".{ .socket_path = \"\", .connections_max = 1, .proxy_user = 101, " ++ test_rest ++ " }", .expected = error.SocketPathEmpty },
        .{ .source = ".{ .socket_path = \"run/app.sock\", .connections_max = 1, .proxy_user = 101, " ++ test_rest ++ " }", .expected = error.SocketPathNotAbsolute },
        .{ .source = ".{ .socket_path = \"/run/a\\x00b\", .connections_max = 1, .proxy_user = 101, " ++ test_rest ++ " }", .expected = error.SocketPathHasNul },
        .{ .source = ".{ .socket_path = \"/run/a\\nb\", .connections_max = 1, .proxy_user = 101, " ++ test_rest ++ " }", .expected = error.SocketPathHasControl },
        .{ .source = ".{ .socket_path = \"/run/\\x1b[2J\", .connections_max = 1, .proxy_user = 101, " ++ test_rest ++ " }", .expected = error.SocketPathHasControl },
        .{ .source = ".{ .socket_path = \"/run/a\\x7f\", .connections_max = 1, .proxy_user = 101, " ++ test_rest ++ " }", .expected = error.SocketPathHasControl },
        .{ .source = ".{ .socket_path = \"/run/a\\x1f\", .connections_max = 1, .proxy_user = 101, " ++ test_rest ++ " }", .expected = error.SocketPathHasControl },
        .{ .source = ".{ .socket_path = \"/run/a\\tb\", .connections_max = 1, .proxy_user = 101, " ++ test_rest ++ " }", .expected = error.SocketPathHasControl },
        .{ .source = ".{ .socket_path = \"/run/a\\rb\", .connections_max = 1, .proxy_user = 101, " ++ test_rest ++ " }", .expected = error.SocketPathHasControl },
        .{ .source = ".{ .socket_path = \"/run/\\u{9b}2J\", .connections_max = 1, .proxy_user = 101, " ++ test_rest ++ " }", .expected = error.SocketPathHasControl },
        .{ .source = ".{ .socket_path = \"/run/a\\u{85}b\", .connections_max = 1, .proxy_user = 101, " ++ test_rest ++ " }", .expected = error.SocketPathHasControl },
        .{ .source = ".{ .socket_path = \"/run/\\x9b2J\", .connections_max = 1, .proxy_user = 101, " ++ test_rest ++ " }", .expected = error.SocketPathNotUtf8 },
        .{ .source = ".{ .socket_path = \"/run/\\xff\", .connections_max = 1, .proxy_user = 101, " ++ test_rest ++ " }", .expected = error.SocketPathNotUtf8 },
        // A lead byte with nothing after it: refused before findControl looks past it.
        .{ .source = ".{ .socket_path = \"/run/a\\xc2\", .connections_max = 1, .proxy_user = 101, " ++ test_rest ++ " }", .expected = error.SocketPathNotUtf8 },
        .{ .source = ".{ .socket_path = \"/run/app.sock\", .connections_max = 0, .proxy_user = 101, " ++ test_rest ++ " }", .expected = error.ConnectionsZero },
        .{
            .source = std.fmt.comptimePrint(".{{ .socket_path = \"/run/app.sock\", .connections_max = {d}, .proxy_user = 101, " ++ test_rest ++ " }}", .{
                constants.http_connections_max + 1,
            }),
            .expected = error.ConnectionsOverMax,
        },
        .{
            .source = ".{ .socket_path = \"/" ++ a_run ++ "\", .connections_max = 1, .proxy_user = 101, " ++ test_rest ++ " }",
            .expected = error.SocketPathTooLong,
        },
    };
    for (cases) |case| try testing.expectError(case.expected, parseTest(case.source));
}

/// A file with the first three fields valid and the other five as given.
fn eveSource(
    comptime client_id: []const u8,
    comptime callback_url: []const u8,
    comptime secret_file: []const u8,
    comptime password_file: []const u8,
    comptime bundle_file: []const u8,
) [:0]const u8 {
    return ".{ .socket_path = \"/run/app.sock\", .connections_max = 1, .proxy_user = 101, " ++
        ".eve_client_id = \"" ++ client_id ++ "\", .eve_callback_url = \"" ++ callback_url ++ "\", " ++
        ".eve_client_secret_file = \"" ++ secret_file ++ "\", .valkey_password_file = \"" ++ password_file ++ "\", " ++
        ".ca_bundle_file = \"" ++ bundle_file ++ "\", " ++
        ".postgres_port = 5432, .postgres_password_file = \"/run/secrets/postgres-app-password\", " ++
        ".token_key_file = \"/run/secrets/token-key\" }";
}

test "config: the EVE fields and the file paths reach the config as written" {
    const config = try parseTest(valid_source);
    try testing.expectEqualStrings("0123456789abcdef0123456789abcdef", config.eveClientId());
    try testing.expectEqualStrings("https://auth.example.org/sso/callback", config.eveCallbackUrl());
    try testing.expectEqualStrings("/run/secrets/eve-client-secret", config.eve_client_secret_file.path());
    try testing.expectEqualStrings("/run/secrets/valkey-password", config.valkey_password_file.path());
    try testing.expectEqualStrings("/etc/pki/tls/certs/ca-bundle.crt", config.ca_bundle_file.path());
    try testing.expectEqual(@as(u16, 5432), config.postgres_port);
    try testing.expectEqualStrings("/run/secrets/postgres-app-password", config.postgres_password_file.path());
    try testing.expectEqualStrings("/run/secrets/token-key", config.token_key_file.path());
    // The longest client ID and path are taken whole.
    const id: [client_id_max]u8 = @splat('a');
    const long: [file_path_max - 1]u8 = @splat('b');
    const at_max = try parseTest(comptime eveSource(&id, "https://a.example/cb", "/" ++ long, "/p", "/c"));
    try testing.expectEqualStrings(&id, at_max.eveClientId());
    try testing.expectEqualStrings("/" ++ long, at_max.eve_client_secret_file.path());
}

test "config: a bad EVE field or file path is refused by name, the first in file order" {
    const ok = "https://a.example/cb";
    const long: [file_path_max]u8 = @splat('b');
    const id_long: [client_id_max + 1]u8 = @splat('a');
    const cases = [_]struct { source: [:0]const u8, expected: ParseError }{
        .{ .source = comptime eveSource("", ok, "/s", "/p", "/c"), .expected = error.ClientIdEmpty },
        .{ .source = comptime eveSource(&id_long, ok, "/s", "/p", "/c"), .expected = error.ClientIdTooLong },
        .{ .source = comptime eveSource("a b", ok, "/s", "/p", "/c"), .expected = error.ClientIdInvalid },
        .{ .source = comptime eveSource("a", "http://a.example/cb", "/s", "/p", "/c"), .expected = error.CallbackUrlNotHttps },
        .{ .source = comptime eveSource("a", "https://a.example/cb#x", "/s", "/p", "/c"), .expected = error.CallbackUrlHasFragment },
        .{ .source = comptime eveSource("a", ok, "", "/p", "/c"), .expected = error.EveClientSecretFileInvalid },
        .{ .source = comptime eveSource("a", ok, "/", "/p", "/c"), .expected = error.EveClientSecretFileInvalid },
        .{ .source = comptime eveSource("a", ok, "run/s", "/p", "/c"), .expected = error.EveClientSecretFileInvalid },
        .{ .source = comptime eveSource("a", ok, "/" ++ long, "/p", "/c"), .expected = error.EveClientSecretFileInvalid },
        .{ .source = comptime eveSource("a", ok, "/a\\x00b", "/p", "/c"), .expected = error.EveClientSecretFileInvalid },
        .{ .source = comptime eveSource("a", ok, "/a\\nb", "/p", "/c"), .expected = error.EveClientSecretFileInvalid },
        .{ .source = comptime eveSource("a", ok, "/\\xff", "/p", "/c"), .expected = error.EveClientSecretFileInvalid },
        .{ .source = comptime eveSource("a", ok, "/s", "p", "/c"), .expected = error.ValkeyPasswordFileInvalid },
        .{ .source = comptime eveSource("a", ok, "/s", "/p", "c"), .expected = error.CaBundleFileInvalid },
        // Each pair of neighbours bad at once: the one the file lists first is named.
        .{ .source = comptime eveSource("", "http://a.example/cb", "/s", "/p", "/c"), .expected = error.ClientIdEmpty },
        .{ .source = comptime eveSource("a", "http://a.example/cb", "s", "/p", "/c"), .expected = error.CallbackUrlNotHttps },
        .{ .source = comptime eveSource("a", ok, "s", "p", "/c"), .expected = error.EveClientSecretFileInvalid },
        .{ .source = comptime eveSource("a", ok, "/s", "p", "c"), .expected = error.ValkeyPasswordFileInvalid },
    };
    for (cases) |case| try testing.expectError(case.expected, parseTest(case.source));
}

test "config: Postgres's port and password file are checked after the others, in file order" {
    const head = ".{ .socket_path = \"/run/app.sock\", .connections_max = 1, .proxy_user = 101, " ++
        ".eve_client_id = \"a\", .eve_callback_url = \"https://a.example/cb\", " ++
        ".eve_client_secret_file = \"/s\", .valkey_password_file = \"/p\", .ca_bundle_file = \"/c\", ";
    const port_top = try parseTest(head ++ ".postgres_port = 65535, .postgres_password_file = \"/q\", .token_key_file = \"/k\" }");
    try testing.expectEqual(@as(u16, 65535), port_top.postgres_port);
    try testing.expectEqualStrings("/q", port_top.postgres_password_file.path());
    try testing.expectError(error.PostgresPortZero, parseTest(head ++ ".postgres_port = 0, .postgres_password_file = \"/q\", .token_key_file = \"/k\" }"));
    try testing.expectError(error.PostgresPasswordFileInvalid, parseTest(head ++ ".postgres_port = 1, .postgres_password_file = \"q\", .token_key_file = \"/k\" }"));
    try testing.expectError(error.PostgresPortZero, parseTest(head ++ ".postgres_port = 0, .postgres_password_file = \"q\", .token_key_file = \"/k\" }"));
    // A port past u16 is no port at all, and either field missing is refused as any field is.
    try testing.expectError(error.ConfigSyntax, parseTest(head ++ ".postgres_port = 65536, .postgres_password_file = \"/q\", .token_key_file = \"/k\" }"));
    try testing.expectError(error.ConfigSyntax, parseTest(head ++ ".postgres_password_file = \"/q\", .token_key_file = \"/k\" }"));
    try testing.expectError(error.ConfigSyntax, parseTest(head ++ ".postgres_port = 5432 }"));
    // The token key's file comes last: checked as the other paths are, after Postgres's.
    try testing.expectEqualStrings("/k", port_top.token_key_file.path());
    try testing.expectError(error.TokenKeyFileInvalid, parseTest(head ++ ".postgres_port = 1, .postgres_password_file = \"/q\", .token_key_file = \"k\" }"));
    try testing.expectError(error.TokenKeyFileInvalid, parseTest(head ++ ".postgres_port = 1, .postgres_password_file = \"/q\", .token_key_file = \"/\" }"));
    try testing.expectError(error.PostgresPasswordFileInvalid, parseTest(head ++ ".postgres_port = 1, .postgres_password_file = \"q\", .token_key_file = \"k\" }"));
    try testing.expectError(error.ConfigSyntax, parseTest(head ++ ".postgres_port = 1, .postgres_password_file = \"/q\" }"));
}

test "config: printable ASCII and UTF-8 pass the control check; every control is found" {
    try testing.expectEqual(@as(?u32, null), findControl("/run/a b~!\x20\x7e"));
    try testing.expectEqual(@as(?u32, null), findControl("/run/caf\xc3\xa9.sock"));
    // U+00A0, the first character past the C1 range, and a three-byte character.
    try testing.expectEqual(@as(?u32, null), findControl("/run/\xc2\xa0\xe2\x82\xac"));
    try testing.expectEqual(@as(?u32, 5), findControl("/run/\x1b[2J"));
    try testing.expectEqual(@as(?u32, 1), findControl("/\x7f"));
    try testing.expectEqual(@as(?u32, 2), findControl("/a\x1fb"));
    try testing.expectEqual(@as(?u32, 5), findControl("/run/\xc2\x80"));
    try testing.expectEqual(@as(?u32, 1), findControl("/\xc2\x9fb"));
    const config = try parseTest(".{ .socket_path = \"/run/caf\\u{e9}.sock\", .connections_max = 1, .proxy_user = 101, " ++ test_rest ++ " }");
    try testing.expectEqualStrings("/run/caf\xc3\xa9.sock", config.socketPath());
}

test "config: a network address in place of the socket path is SocketPathNotAbsolute" {
    // The server listens only on a local socket, so the field takes a path and nothing else.
    const sources = [_][:0]const u8{
        ".{ .socket_path = \"0.0.0.0:8080\", .connections_max = 1, .proxy_user = 101, " ++ test_rest ++ " }",
        ".{ .socket_path = \"127.0.0.1:8080\", .connections_max = 1, .proxy_user = 101, " ++ test_rest ++ " }",
        ".{ .socket_path = \"[::]:443\", .connections_max = 1, .proxy_user = 101, " ++ test_rest ++ " }",
        ".{ .socket_path = \"localhost:8080\", .connections_max = 1, .proxy_user = 101, " ++ test_rest ++ " }",
        ".{ .socket_path = \"tcp://0.0.0.0:80\", .connections_max = 1, .proxy_user = 101, " ++ test_rest ++ " }",
        ".{ .socket_path = \"unix:/run/app.sock\", .connections_max = 1, .proxy_user = 101, " ++ test_rest ++ " }",
        ".{ .socket_path = \"\\x00app\", .connections_max = 1, .proxy_user = 101, " ++ test_rest ++ " }",
    };
    for (sources) |source| try testing.expectError(error.SocketPathNotAbsolute, parseTest(source));
}

test "config: bad syntax, missing, unknown and mistyped fields are syntax errors" {
    const sources = [_][:0]const u8{
        "",
        ".{ .socket_path = \"/run/app.sock\", .connections_max = 1",
        ".{ .socket_path = \"/run/app.sock\" }",
        ".{ .connections_max = 1, .proxy_user = 101, " ++ test_rest ++ " }",
        ".{ .socket_path = \"/run/app.sock\", .connections_max = 1 }",
        ".{ .socket_path = \"/run/app.sock\", .connections_max = 1, .proxy_user = -1 }",
        ".{ .socket_path = \"/run/app.sock\", .connections_max = 1, .proxy_user = 4294967296, " ++ test_rest ++ " }",
        ".{ .socket_path = \"/run/app.sock\", .connections_max = 1, .proxy_user = \"nginx\" }",
        ".{ .socket_path = \"/run/app.sock\", .connections_max = 1, .proxy_user = 101, " ++ test_rest ++ ", .port = 80 }",
        ".{ .socket_path = 7, .connections_max = 1, .proxy_user = 101, " ++ test_rest ++ " }",
        ".{ .socket_path = \"/run/app.sock\", .connections_max = -1, .proxy_user = 101, " ++ test_rest ++ " }",
        ".{ .socket_path = \"/run/app.sock\", .connections_max = 4294967296, .proxy_user = 101, " ++ test_rest ++ " }",
        ".{ .socket_path = \"/run/app.sock\", .connections_max = 1.5, .proxy_user = 101, " ++ test_rest ++ " }",
    };
    for (sources) |source| try testing.expectError(error.ConfigSyntax, parseTest(source));
}

test "config: a syntax error reports its line and column" {
    var report: SyntaxReport = .{};
    const source = ".{\n    .socket_path = \"/run/app.sock\",\n    .connections_max = 1,\n    .proxy_user = 101,\n    " ++
        test_rest ++ ",\n    .port = 80,\n}";
    try testing.expectError(error.ConfigSyntax, parse(source, &test_scratch, &report));
    // The fields after the first three share line 5; the unknown one is on line 6.
    try testing.expectEqual(@as(u32, 6), report.line);
    try testing.expect(report.column > 0);
    try testing.expect(report.errors > 0);
}

test "config: too little scratch memory is ConfigTooComplex, not a crash" {
    var small: [64]u8 = undefined;
    var report: SyntaxReport = .{};
    try testing.expectError(error.ConfigTooComplex, parse(valid_source, &small, &report));
    try testing.expectEqual(@as(u32, 0), report.errors);
}

test "config: comments, tabs, CR LF and strings holding any printable byte are accepted" {
    const source = "// The local socket nginx reaches: (any [text] {here} is fine) -!\r\n" ++
        ".{\r\n\t.socket_path = \"/run/a (b) [c] {d} \\\"e\\\" \\\\ !\", // trailing note\n" ++
        "\t.connections_max = 8 , .proxy_user=0, " ++ test_rest ++ "}\n// done";
    const config = try parseTest(source);
    try testing.expectEqualStrings("/run/a (b) [c] {d} \"e\" \\ !", config.socketPath());
    try testing.expectEqual(@as(linux.uid_t, 0), config.proxy_user);
}

test "config: anything but the flat shape is a syntax error at its own place" {
    const cases = [_]struct { source: [:0]const u8, line: u32, column: u32 }{
        .{ .source = ".{\n  .socket_path = \"/run/app.sock\",\n  .connections_max = (1),\n}", .line = 3, .column = 22 },
        .{ .source = "// a comment line\n.{ .connections_max = -1 }", .line = 2, .column = 23 },
        .{ .source = ".{ .a = .{} }", .line = 1, .column = 9 },
        .{ .source = ".{ .a = 1 } / x", .line = 1, .column = 13 },
        .{ .source = ".{ .a = true }", .line = 1, .column = 9 },
        .{ .source = ".{ a = 1 }", .line = 1, .column = 4 },
        .{ .source = "struct { }", .line = 1, .column = 1 },
        .{ .source = ".{ .a = \"x\n\" }", .line = 1, .column = 11 },
        .{ .source = ".{ .a = \"x\\\n\" }", .line = 1, .column = 12 },
        .{ .source = ".{ .a = 1 }\r.", .line = 1, .column = 12 },
        .{ .source = ".{ .a = 1 } // bell \x07", .line = 1, .column = 21 },
        .{ .source = ".{ .a = 1 }}", .line = 1, .column = 12 },
        .{ .source = ".{ .a = 1 .b = 2 }", .line = 1, .column = 11 },
        // A dot in a number would let the tokenizer see a chain of field accesses.
        .{ .source = ".{ .a = 1.a.a }", .line = 1, .column = 10 },
        .{ .source = ".{ .a = 1.5 }", .line = 1, .column = 10 },
        // Doc comments are tokens, not space; four slashes are a plain comment again.
        .{ .source = "/// doc\n.{}", .line = 1, .column = 1 },
        .{ .source = ".{} //! doc", .line = 1, .column = 5 },
        .{ .source = "//// plain\n.{ .a = \"\t\" }", .line = 2, .column = 10 },
    };
    for (cases) |case| {
        var report: SyntaxReport = .{};
        try testing.expectError(error.ConfigSyntax, parse(case.source, &test_scratch, &report));
        try testing.expectEqual(SyntaxReport{ .line = case.line, .column = case.column, .errors = 1 }, report);
    }
}

test "config: inputs that overflow the ZON parser's stack are refused before it runs" {
    // Each of these, filling the file, sends the standard library's recursive parser
    // thousands of levels deep; the escaped line break hid the rest from an earlier,
    // looser prescan, and the parser's error recovery inside `struct` then reached it.
    const fills = [_][]const u8{ "(", "struct{\"\\\nconst a=", "try ", "comptime ", ".{.a=" };
    for (fills) |fill| {
        var source: [file_size_max:0]u8 = undefined;
        @memcpy(source[0..fill.len], fill);
        @memset(source[fill.len..], fill[fill.len - 1]);
        source[file_size_max] = 0;
        var report: SyntaxReport = .{};
        try testing.expectError(error.ConfigSyntax, parse(&source, &test_scratch, &report));
        try testing.expect(report.errors == 1);
    }
}

/// Test helper: prints at `len` in `buffer` and returns the new length.
fn printAt(buffer: []u8, len: u32, comptime format: []const u8, args: anytype) !u32 {
    assert(len <= buffer.len);
    const written = try std.fmt.bufPrint(buffer[len..], format, args);
    const new_len = len + @as(u32, @intCast(written.len));
    assert(new_len <= buffer.len);
    return new_len;
}

test "config: more fields than the limit is ConfigTooManyFields; at the limit it reaches the parser" {
    var source: [file_size_max:0]u8 = undefined;
    var len = try printAt(&source, 0, ".{{", .{});
    var field: u32 = 0;
    while (field < constants.config_fields_max) : (field += 1) {
        len = try printAt(&source, len, " .f{d} = 1,", .{field});
    }
    const at_limit_len = len;
    len = try printAt(&source, len, " }}", .{});
    source[len] = 0;
    // Sixteen unknown fields: the parser refuses them, which proves the prescan let them by.
    try testing.expectError(error.ConfigSyntax, parseTest(source[0..len :0]));
    len = try printAt(&source, at_limit_len, " .x = 1 }}", .{});
    source[len] = 0;
    try testing.expectError(error.ConfigTooManyFields, parseTest(source[0..len :0]));
}

test "config: the largest files the prescan accepts fit the scratch region" {
    // The heaviest shapes for the parser: the most fields with the longest names, one
    // string of nothing but escapes, and one number of thousands of digits.
    var source: [file_size_max:0]u8 = undefined;
    const shapes = [_]struct { head: []const u8, fill: u8, tail: []const u8 }{
        .{ .head = ".{ .socket_path = \"", .fill = 'a', .tail = "\", .connections_max = 1, .proxy_user = 101, " ++ test_rest ++ " }" },
        .{ .head = ".{ .socket_path = \"/", .fill = 0, .tail = "\", .connections_max = 1, .proxy_user = 101, " ++ test_rest ++ " }" },
        .{ .head = ".{ .socket_path = \"/r\", .connections_max = 1", .fill = '0', .tail = " }" },
        .{ .head = ".{ .", .fill = 'n', .tail = " = 1 }" },
    };
    for (shapes) |shape| {
        @memcpy(source[0..shape.head.len], shape.head);
        const fill_end = file_size_max - shape.tail.len;
        if (shape.fill == 0) {
            // \x41 escapes, four bytes each.
            var index: u32 = @intCast(shape.head.len);
            while (index + 4 <= fill_end) : (index += 4) @memcpy(source[index..][0..4], "\\x41");
            @memset(source[index..fill_end], 'b');
        } else @memset(source[shape.head.len..fill_end], shape.fill);
        @memcpy(source[fill_end..file_size_max], shape.tail);
        source[file_size_max] = 0;
        const result = parseTest(&source);
        if (result) |_| {} else |err| try testing.expect(err != error.ConfigTooComplex);
    }
    // Sixteen fields with names as long as the file allows.
    var len: u32 = 2;
    @memcpy(source[0..2], ".{");
    const name_len: u32 = (file_size_max - 8 - constants.config_fields_max * 8) / constants.config_fields_max;
    var field: u32 = 0;
    while (field < constants.config_fields_max) : (field += 1) {
        source[len] = '.';
        @memset(source[len + 1 ..][0..name_len], 'a' + @as(u8, @intCast(field)));
        len += 1 + name_len;
        @memcpy(source[len..][0..5], " = 1,");
        len += 5;
    }
    source[len] = '}';
    source[len + 1] = 0;
    const result = parseTest(source[0 .. len + 1 :0]);
    try testing.expectError(error.ConfigSyntax, result);
}

/// A file holding `bytes`, with no name on disk: a memfd, read back through its
/// /proc/self/fd path. The caller closes `fd`.
const TestFile = struct {
    fd: linux.fd_t,
    path_bytes: [32:0]u8,

    fn init(bytes: []const u8) !TestFile {
        const rc = linux.memfd_create("config-test", linux.MFD.CLOEXEC);
        try testing.expectEqual(linux.E.SUCCESS, linux.errno(rc));
        var file: TestFile = .{ .fd = @intCast(rc), .path_bytes = @splat(0) };
        errdefer _ = linux.close(file.fd);
        // A memfd starts 0777; a config file is writable by its owner alone.
        try testing.expectEqual(linux.E.SUCCESS, linux.errno(linux.fchmod(file.fd, 0o600)));
        if (bytes.len > 0) {
            const written = linux.write(file.fd, bytes.ptr, bytes.len);
            try testing.expectEqual(linux.E.SUCCESS, linux.errno(written));
            try testing.expectEqual(bytes.len, written);
        }
        _ = try std.fmt.bufPrint(&file.path_bytes, "/proc/self/fd/{d}", .{file.fd});
        return file;
    }

    fn path(file: *const TestFile) [:0]const u8 {
        assert(file.fd >= 0);
        const result = std.mem.sliceTo(&file.path_bytes, 0);
        assert(std.mem.startsWith(u8, result, "/proc/self/fd/"));
        return result;
    }

    fn deinit(file: *TestFile) void {
        assert(file.fd >= 0);
        assert(linux.errno(linux.close(file.fd)) == .SUCCESS);
        file.* = undefined;
    }
};

var test_buffer: [file_buffer_size]u8 = undefined;

test "config: readFile returns the whole file, NUL-terminated" {
    var file = try TestFile.init(valid_source);
    defer file.deinit();
    const source = try readFile(file.path(), &test_buffer);
    try testing.expectEqualStrings(valid_source, source);
    try testing.expectEqual(@as(u8, 0), source.ptr[source.len]);
}

test "config: a file of exactly the largest size is read; one byte more is ConfigTooLarge" {
    const largest: [file_size_max + 1]u8 = @splat(' ');
    var exact = try TestFile.init(largest[0..file_size_max]);
    defer exact.deinit();
    try testing.expectEqual(@as(usize, file_size_max), (try readFile(exact.path(), &test_buffer)).len);
    var over = try TestFile.init(&largest);
    defer over.deinit();
    try testing.expectError(error.ConfigTooLarge, readFile(over.path(), &test_buffer));
}

test "config: a missing file, a directory, a device or a FIFO is ConfigUnavailable" {
    try testing.expectError(error.ConfigUnavailable, readFile("/nonexistent/config.zon", &test_buffer));
    try testing.expectError(error.ConfigUnavailable, readFile("/", &test_buffer));
    // An endless device would fill the buffer and look merely too large.
    try testing.expectError(error.ConfigUnavailable, readFile("/dev/zero", &test_buffer));
    var fds: [2]linux.fd_t = undefined;
    try testing.expectEqual(linux.E.SUCCESS, linux.errno(linux.pipe2(&fds, .{ .CLOEXEC = true })));
    defer _ = linux.close(fds[0]);
    defer _ = linux.close(fds[1]);
    var path_bytes: [32:0]u8 = @splat(0);
    _ = try std.fmt.bufPrint(&path_bytes, "/proc/self/fd/{d}", .{fds[0]});
    const path = std.mem.sliceTo(&path_bytes, 0);
    try testing.expectError(error.ConfigUnavailable, readFile(path, &test_buffer));
}

test "config: a file writable by its group or others is ConfigWritableByOthers" {
    for ([_]u32{ 0o666, 0o620, 0o602, 0o622, 0o777 }) |mode| {
        var file = try TestFile.init(valid_source);
        defer file.deinit();
        try testing.expectEqual(linux.E.SUCCESS, linux.errno(linux.fchmod(file.fd, mode)));
        try testing.expectError(error.ConfigWritableByOthers, readFile(file.path(), &test_buffer));
    }
    // Readable by everyone is fine, and so is read-only for the owner.
    for ([_]u32{ 0o644, 0o400, 0o755 }) |mode| {
        var file = try TestFile.init(valid_source);
        defer file.deinit();
        try testing.expectEqual(linux.E.SUCCESS, linux.errno(linux.fchmod(file.fd, mode)));
        try testing.expectEqualStrings(valid_source, try readFile(file.path(), &test_buffer));
    }
}

/// A user id that isn't this process's, nor root's: the "other user" of the owner tests.
fn foreignUser() linux.uid_t {
    const user = linux.geteuid();
    const foreign: linux.uid_t = if (user == 65534) 65533 else 65534;
    assert(foreign != user and foreign != root_uid);
    return foreign;
}

test "config: only the server's user or root may own the file, and the owner is judged first" {
    const file: u32 = linux.S.IFREG | 0o600;
    const writable: u32 = linux.S.IFREG | 0o620;
    const cases = [_]struct { mode: u32, file: linux.uid_t, server: linux.uid_t, verdict: FileVerdict }{
        .{ .mode = file, .file = 1000, .server = 1000, .verdict = .ok },
        .{ .mode = file, .file = root_uid, .server = 1000, .verdict = .ok },
        .{ .mode = file, .file = root_uid, .server = root_uid, .verdict = .ok },
        .{ .mode = file, .file = 1001, .server = 1000, .verdict = .owner_wrong },
        .{ .mode = file, .file = 65534, .server = 1000, .verdict = .owner_wrong },
        .{ .mode = file, .file = 1000, .server = root_uid, .verdict = .owner_wrong },
        .{ .mode = file, .file = 65534, .server = root_uid, .verdict = .owner_wrong },
        // The largest uid, and the one next to root's, are other users too.
        .{ .mode = file, .file = uid_none, .server = 1000, .verdict = .owner_wrong },
        .{ .mode = file, .file = 1, .server = 1000, .verdict = .owner_wrong },
        // A writable file is refused for its mode only when its owner may own it.
        .{ .mode = writable, .file = 1000, .server = 1000, .verdict = .writable },
        .{ .mode = writable, .file = root_uid, .server = 1000, .verdict = .writable },
        .{ .mode = writable, .file = 1001, .server = 1000, .verdict = .owner_wrong },
    };
    for (cases) |case| try testing.expectEqual(case.verdict, fileVerdict(case.mode, case.file, case.server, .shared));
}

test "config: a private file may have no bit for its group or others; a shared one may be read" {
    const Case = struct { mode: u32, file: linux.uid_t, shared: FileVerdict, private: FileVerdict };
    const cases = [_]Case{
        .{ .mode = 0o600, .file = 1000, .shared = .ok, .private = .ok },
        .{ .mode = 0o400, .file = root_uid, .shared = .ok, .private = .ok },
        .{ .mode = 0o640, .file = 1000, .shared = .ok, .private = .open },
        .{ .mode = 0o604, .file = 1000, .shared = .ok, .private = .open },
        .{ .mode = 0o610, .file = 1000, .shared = .ok, .private = .open },
        .{ .mode = 0o601, .file = 1000, .shared = .ok, .private = .open },
        // Write bits and a wrong owner are judged first, the same for both.
        .{ .mode = 0o660, .file = 1000, .shared = .writable, .private = .writable },
        .{ .mode = 0o644, .file = 1001, .shared = .owner_wrong, .private = .owner_wrong },
    };
    for (cases) |case| {
        const mode = linux.S.IFREG | case.mode;
        try testing.expectEqual(case.shared, fileVerdict(mode, case.file, 1000, .shared));
        try testing.expectEqual(case.private, fileVerdict(mode, case.file, 1000, .private));
    }
    for ([_]u32{ 0o640, 0o604 }) |mode| {
        var file = try TestFile.init(valid_source);
        defer file.deinit();
        try testing.expectEqual(linux.E.SUCCESS, linux.errno(linux.fchmod(file.fd, mode)));
        try testing.expectError(error.ConfigOpenToOthers, readPrivateFile(file.path(), &test_buffer));
        try testing.expectEqualStrings(valid_source, try readFile(file.path(), &test_buffer));
    }
    var file = try TestFile.init(valid_source);
    defer file.deinit();
    try testing.expectEqual(linux.E.SUCCESS, linux.errno(linux.fchmod(file.fd, 0o600)));
    try testing.expectEqualStrings(valid_source, try readPrivateFile(file.path(), &test_buffer));
}

test "config: a root-owned file passes the checks for a server running as another user" {
    // /etc/passwd, a regular file mode 0644, is owned by root, or, where root is a
    // namespace's only user, by the overflow user. Only its owner and mode are checked
    // here, so its size doesn't matter.
    const flags: linux.O = .{ .ACCMODE = .RDONLY, .CLOEXEC = true };
    const opened = linux.open("/etc/passwd", flags, 0);
    try testing.expectEqual(linux.E.SUCCESS, linux.errno(opened));
    const fd: linux.fd_t = @intCast(opened);
    defer _ = linux.close(fd);
    var status: linux.Statx = undefined;
    const rc = linux.statx(fd, "", linux.AT.EMPTY_PATH, .{ .UID = true, .MODE = true }, &status);
    try testing.expectEqual(linux.E.SUCCESS, linux.errno(rc));
    try testing.expect(status.mask.UID and status.mask.MODE);
    try testing.expect(status.mode & (linux.S.IWGRP | linux.S.IWOTH) == 0);
    const server = foreignUser();
    if (status.uid == root_uid) {
        try checkFile(fd, server, .shared);
    } else {
        // The overflow user owns it: the server, as another user still, refuses it.
        try testing.expect(status.uid != server);
        try testing.expectError(error.ConfigOwnerWrong, checkFile(fd, server, .shared));
    }
}

test "config: a file another user owns is ConfigOwnerWrong, and its owner's server reads it" {
    var file = try TestFile.init(valid_source);
    defer file.deinit();
    const self_uid = linux.geteuid();
    const foreign = foreignUser();
    if (self_uid == root_uid) {
        // Root's file is read by a server running as another user...
        try testing.expectEqualStrings(valid_source, try readFileAs(file.path(), &test_buffer, foreign, .shared));
        // ...and given away, it becomes another user's. A user namespace that maps root
        // alone has no other user to give a file to; the verdict table covers that case.
        const chowned = linux.errno(linux.fchown(file.fd, foreign, foreign));
        if (chowned == .INVAL) return;
        try testing.expectEqual(linux.E.SUCCESS, chowned);
    }
    const owner: linux.uid_t = if (self_uid == root_uid) foreign else self_uid;
    // A server running as neither the owner nor root refuses the file.
    const other: linux.uid_t = if (owner == 65533) 65532 else 65533;
    try testing.expect(other != owner and other != root_uid);
    try testing.expectError(error.ConfigOwnerWrong, readFileAs(file.path(), &test_buffer, other, .shared));
    // The same file is read by a server running as its owner.
    try testing.expectEqualStrings(valid_source, try readFileAs(file.path(), &test_buffer, owner, .shared));
}

test "config: an I/O error part way through is ConfigReadFailed" {
    // The kernel calls /proc/self/mem a regular file, but reading address 0 fails with EIO.
    try testing.expectError(error.ConfigReadFailed, readFile("/proc/self/mem", &test_buffer));
}

test "config: a file that needs more read calls than the bound is ConfigReadFailed" {
    // Each read of a packet socket returns one packet, here one byte, so the bound runs
    // out long before the room does.
    var fds: [2]linux.fd_t = undefined;
    const rc = linux.socketpair(linux.AF.UNIX, linux.SOCK.SEQPACKET | linux.SOCK.CLOEXEC, 0, &fds);
    try testing.expectEqual(linux.E.SUCCESS, linux.errno(rc));
    defer _ = linux.close(fds[0]);
    defer _ = linux.close(fds[1]);
    var packet: u32 = 0;
    while (packet <= constants.config_read_attempts_max) : (packet += 1) {
        try testing.expectEqual(@as(usize, 1), linux.write(fds[1], "x", 1));
    }
    try testing.expectError(error.ConfigReadFailed, readAll(fds[0], test_buffer[0 .. file_size_max + 1]));
}

test "config: an empty file reads as empty and parses as a syntax error" {
    var file = try TestFile.init("");
    defer file.deinit();
    const source = try readFile(file.path(), &test_buffer);
    try testing.expectEqual(@as(usize, 0), source.len);
    try testing.expectError(error.ConfigSyntax, parseTest(source));
}

test "config: load reads and checks a file, then frees everything it allocated" {
    var file = try TestFile.init(valid_source);
    defer file.deinit();
    var startup = StartupAllocator.init(testing.allocator, load_bytes);
    const config = try load(startup.allocator(), file.path());
    try testing.expectEqual(@as(u64, 0), startup.bytes_live);
    startup.finishStartup();
    try testing.expectEqualStrings("/run/coalition-connection/app.sock", config.socketPath());
    try testing.expectEqual(@as(u32, 1024), config.connections_max);

    // A budget one byte short of the file buffer and scratch fails before reading anything.
    var short = StartupAllocator.init(testing.allocator, load_bytes - 1);
    try testing.expectError(error.OutOfMemory, load(short.allocator(), file.path()));
    try testing.expectEqual(@as(u64, 0), short.bytes_live);
}

test "config: load of a file with a bad value frees everything too" {
    var file = try TestFile.init(".{ .socket_path = \"/run/app.sock\", .connections_max = 0, .proxy_user = 101, " ++ test_rest ++ " }");
    defer file.deinit();
    var startup = StartupAllocator.init(testing.allocator, load_bytes);
    try testing.expectError(error.ConnectionsZero, load(startup.allocator(), file.path()));
    try testing.expectEqual(@as(u64, 0), startup.bytes_live);
}
