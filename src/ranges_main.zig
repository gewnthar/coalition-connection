//! coalition-connection-ranges: writes the deployment's Cloudflare range files from
//! Cloudflare's two published lists (roadmap core 49).
//!
//!   coalition-connection-ranges <IPv4 list> <IPv6 list> <output directory>
//!
//! The lists are files holding https://www.cloudflare.com/ips-v4 and
//! https://www.cloudflare.com/ips-v6 as downloaded. Both are checked whole
//! (`cloudflare_ranges.parseList`) before anything is written, and then four files are
//! written into the output directory: real-ip.conf and ranges.geo for nginx, and
//! cloudflare-ipv4.xml and cloudflare-ipv6.xml, firewalld's ipsets. Each is written beside
//! its final name first (".<name>.new", a file this run creates itself), flushed to disk,
//! and only once all four are written are they renamed into place, so a refused list or a
//! failed write leaves the files already there as they were. A rename that fails partway
//! (an I/O error on the directory) leaves the files before it new and the rest old, and is
//! reported as such; the next successful run puts them back in step. A run holds an
//! exclusive lock on the output directory, so two runs never share temporary files.
//!
//!   coalition-connection-ranges --check <generated directory> <checked directory>
//!
//! The check mode is for the root step that installs the files a sandboxed run wrote. It
//! reads the four files from the generated directory, refusing a link or anything but a
//! regular file, takes the ranges from the two ipset files, parses them as lists, renders
//! all four files again and requires each to match byte for byte. Only then does it write
//! them into the checked directory, as a run writes its output, so the installer installs
//! the copies it checked rather than files another user can still change.
//!
//! Exit status: 0 when all four files are in place; 1 when a list is refused or a file
//! can't be read or written, with the reason (and a refused list's line) on stderr; 2 for
//! a bad command line. The lists' text is never printed: it came from the network.

const std = @import("std");
const assert = std.debug.assert;
const linux = std.os.linux;
const cc = @import("coalition_connection");
const ranges = cc.cloudflare_ranges;

const exit_success: u8 = 0;
const exit_failure: u8 = 1;
const exit_usage: u8 = 2;

/// The longest path accepted on the command line: Linux's PATH_MAX less its NUL.
const path_max: u32 = 4095;

/// Read or write calls for one file. A regular file of a few KiB moves in one call, or a
/// few more when a signal interrupts; any more means the file is changing under us.
const io_attempts_max: u32 = 8;

const UsageError = error{ ArgumentCount, PathEmpty, PathTooLong, PathIsOption };

pub const GenerateError = error{
    /// A list's file is missing, unreadable, or not a regular file.
    ListUnavailable,
    /// A list's file failed partway through reading.
    ListReadFailed,
    /// A generated file, or its directory, is missing, a link, or not a regular file.
    GeneratedUnavailable,
    /// A run of the generator still holds the generated directory's lock.
    GeneratedBusy,
    /// A generated file failed partway through reading.
    GeneratedReadFailed,
    /// A generated file isn't what the ranges in the ipset files render to.
    GeneratedMismatch,
    /// The output directory can't be opened.
    OutputDirUnavailable,
    /// A new file couldn't be written whole and flushed.
    OutputWriteFailed,
    /// A new file couldn't be moved into place.
    OutputRenameFailed,
    /// All four new files are in place, but the directory couldn't be flushed to disk.
    OutputSyncFailed,
    /// Another run holds the output directory's lock.
    OutputBusy,
} || ranges.ParseError || ranges.RenderError;

const output_count: u32 = 4;

/// The files written, and the names each is written under before it is moved into place.
const output_names = [output_count][:0]const u8{
    "real-ip.conf",
    "ranges.geo",
    "cloudflare-ipv4.xml",
    "cloudflare-ipv6.xml",
};
const temporary_names = [output_count][:0]const u8{
    ".real-ip.conf.new",
    ".ranges.geo.new",
    ".cloudflare-ipv4.xml.new",
    ".cloudflare-ipv6.xml.new",
};

/// Everything a run holds, sized once: both lists' text, both parsed lists and the four
/// files' bytes. The program keeps one in static memory, so it allocates nothing.
pub const Work = struct {
    text_ip4: [ranges.list_size_max + 1]u8 = undefined,
    text_ip6: [ranges.list_size_max + 1]u8 = undefined,
    ip4: ranges.List = .{ .family = .ip4 },
    ip6: ranges.List = .{ .family = .ip6 },
    outputs: [output_count][ranges.output_size_max]u8 = undefined,
    lens: [output_count]u32 = @splat(0),
    /// The check mode's copies of the four generated files, one byte longer than any may be.
    generated: [output_count][ranges.output_size_max + 1]u8 = undefined,
    generated_lens: [output_count]u32 = @splat(0),
    /// What a failed run was doing, for its log line.
    failure: Failure = .{},

    fn output(work: *const Work, index: u32) []const u8 {
        assert(index < output_count);
        assert(work.lens[index] > 0 and work.lens[index] <= ranges.output_size_max);
        return work.outputs[index][0..work.lens[index]];
    }

    fn generatedFile(work: *const Work, index: u32) []const u8 {
        assert(index < output_count);
        assert(work.generated_lens[index] > 0 and work.generated_lens[index] <= ranges.output_size_max);
        return work.generated[index][0..work.generated_lens[index]];
    }
};

/// Where a run failed: the file (a list, the output directory or one of its files), a
/// refused list's line, and the kernel's errno. `generate` fills it in and `main` logs it,
/// so tests can check what a failure names without reading a log. `path` is a slice of the
/// caller's path, which must outlive the `Failure`.
pub const Failure = struct {
    path: []const u8 = "",
    /// The file in the output directory, or "" for a list or the directory itself.
    name: []const u8 = "",
    line: u32 = 0,
    errno: u16 = 0,

    fn set(failure: *Failure, path: []const u8, name: []const u8, errno: linux.E) void {
        assert(path.len > 0);
        assert(failure.path.len == 0);
        failure.* = .{ .path = path, .name = name, .errno = @backingInt(errno) };
    }
};

var work_static: Work = .{};

const usage_check = "usage: coalition-connection-ranges --check <generated directory> <checked directory>";

pub fn main(init: std.process.Init.Minimal) u8 {
    const vector = init.args.vector;
    if (vector.len >= 2 and isCheckFlag(vector[1])) return mainCheck(vector[2..]);
    if (vector.len != 4) {
        std.log.err("usage: coalition-connection-ranges <IPv4 list> <IPv6 list> <output directory> ({t})", .{
            error.ArgumentCount,
        });
        return exit_usage;
    }
    var paths: [3][:0]const u8 = undefined;
    for (&paths, vector[1..4]) |*path, argument| {
        path.* = pathArgument(argument) catch |err| {
            std.log.err("usage: coalition-connection-ranges <IPv4 list> <IPv6 list> <output directory> ({t})", .{err});
            return exit_usage;
        };
    }
    assert(paths[0].len > 0 and paths[1].len > 0 and paths[2].len > 0);
    assert(work_static.failure.path.len == 0);
    generate(&work_static, paths[0], paths[1], paths[2]) catch |err| {
        logFailure(err, &work_static.failure);
        return exit_failure;
    };
    return exit_success;
}

/// The check mode: `arguments` are what follows "--check".
fn mainCheck(arguments: []const [*:0]const u8) u8 {
    if (arguments.len != 2) {
        std.log.err(usage_check ++ " ({t})", .{error.ArgumentCount});
        return exit_usage;
    }
    var paths: [2][:0]const u8 = undefined;
    for (&paths, arguments) |*path, argument| {
        path.* = pathArgument(argument) catch |err| {
            std.log.err(usage_check ++ " ({t})", .{err});
            return exit_usage;
        };
    }
    assert(paths[0].len > 0 and paths[1].len > 0);
    assert(paths[0].ptr != paths[1].ptr);
    check(&work_static, paths[0], paths[1]) catch |err| {
        logFailure(err, &work_static.failure);
        return exit_failure;
    };
    return exit_success;
}

/// Whether `argument` is exactly "--check". The comparison stops at the first byte that
/// differs, so it never reads past the argument's NUL.
fn isCheckFlag(argument: [*:0]const u8) bool {
    const flag = "--check";
    var matched: u32 = 0;
    for (flag) |byte| {
        if (argument[matched] != byte) break;
        matched += 1;
    }
    // The scan stopped at the first difference, never past a NUL.
    assert(matched <= flag.len);
    assert(matched == flag.len or argument[matched] != flag[matched]);
    return matched == flag.len and argument[flag.len] == 0;
}

/// One line on stderr saying what failed, where and why.
fn logFailure(err: GenerateError, failure: *const Failure) void {
    assert(failure.path.len > 0);
    assert(failure.line == 0 or failure.name.len == 0);
    const separator: []const u8 = if (failure.name.len > 0) "/" else "";
    if (failure.line > 0 or err == error.ListEmpty or err == error.ListTooLong) {
        std.log.err("{s}: line {d}: {t}: the files in place are unchanged", .{ failure.path, failure.line, err });
    } else if (err == error.OutputRenameFailed) {
        std.log.err("{s}{s}{s}: {t} (errno {d}): the files before it are new and the rest old, so they may disagree until the next run", .{
            failure.path, separator, failure.name, err, failure.errno,
        });
    } else if (err == error.OutputSyncFailed) {
        std.log.err("{s}: {t} (errno {d}): the new files are in place but may not survive a crash", .{
            failure.path, err, failure.errno,
        });
    } else {
        std.log.err("{s}{s}{s}: {t} (errno {d}): the files in place are unchanged", .{
            failure.path, separator, failure.name, err, failure.errno,
        });
    }
}

/// One path argument. The scan for its end reads at most `path_max + 1` bytes, all inside
/// the argument, since it stops at the first NUL.
fn pathArgument(argument: [*:0]const u8) UsageError![:0]const u8 {
    var len: u32 = 0;
    while (len <= path_max and argument[len] != 0) : (len += 1) {}
    if (len > path_max) return error.PathTooLong;
    if (len == 0) return error.PathEmpty;
    if (argument[0] == '-') return error.PathIsOption;
    const path = argument[0..len :0];
    // The scan stopped at the argument's end, inside the limit.
    assert(path[path.len - 1] != 0 and path.len <= path_max);
    assert(std.mem.findScalar(u8, path, 0) == null);
    return path;
}

/// Reads and checks both lists, renders the four files and puts them in place in
/// `output_dir`, or changes nothing there and logs why.
pub fn generate(work: *Work, path_ip4: [:0]const u8, path_ip6: [:0]const u8, output_dir: [:0]const u8) GenerateError!void {
    assert(path_ip4.len > 0 and path_ip6.len > 0 and output_dir.len > 0);
    work.ip4 = .{ .family = .ip4 };
    work.ip6 = .{ .family = .ip6 };
    work.failure = .{};
    try loadList(path_ip4, &work.text_ip4, &work.ip4, &work.failure);
    try loadList(path_ip6, &work.text_ip6, &work.ip6, &work.failure);
    try render(work, output_dir);
    const dir_rc = linux.open(output_dir, .{ .ACCMODE = .RDONLY, .DIRECTORY = true, .CLOEXEC = true }, 0);
    if (linux.errno(dir_rc) != .SUCCESS) {
        work.failure.set(output_dir, "", linux.errno(dir_rc));
        return error.OutputDirUnavailable;
    }
    const dir: linux.fd_t = @intCast(dir_rc);
    defer _ = linux.close(dir);
    try writeOutputs(work, dir, output_dir, &work.failure);
    assert(work.ip4.len >= 1 and work.ip6.len >= 1);
    assert(work.failure.path.len == 0);
}

/// Reads the list at `path` into `text` and parses it into `list`; a refused list's
/// `failure` names the line.
fn loadList(path: [:0]const u8, text: []u8, list: *ranges.List, failure: *Failure) GenerateError!void {
    assert(text.len == ranges.list_size_max + 1);
    assert(list.len == 0);
    const bytes = try readList(path, text, failure);
    var report: ranges.Report = .{};
    ranges.parseList(bytes, list.family, list, &report) catch |err| {
        failure.set(path, "", .SUCCESS);
        failure.line = report.line;
        return err;
    };
    assert(list.len >= 1);
}

/// Reads the regular file at `path` into `buffer`, which holds one byte more than any list
/// may, so a longer file is seen as too long rather than cut short.
fn readList(path: [:0]const u8, buffer: []u8, failure: *Failure) GenerateError![]const u8 {
    assert(path.len > 0);
    assert(buffer.len == ranges.list_size_max + 1);
    // Non-blocking, so a FIFO at the path can't stall the run in open.
    const flags: linux.O = .{ .ACCMODE = .RDONLY, .CLOEXEC = true, .NOCTTY = true, .NONBLOCK = true };
    const rc = linux.open(path, flags, 0);
    if (linux.errno(rc) != .SUCCESS) {
        failure.set(path, "", linux.errno(rc));
        return error.ListUnavailable;
    }
    const fd: linux.fd_t = @intCast(rc);
    defer _ = linux.close(fd);
    var status: linux.Statx = undefined;
    const stat_rc = linux.statx(fd, "", linux.AT.EMPTY_PATH, .{ .TYPE = true }, &status);
    if (linux.errno(stat_rc) != .SUCCESS or !status.mask.TYPE or !linux.S.ISREG(status.mode)) {
        failure.set(path, "", linux.errno(stat_rc));
        return error.ListUnavailable;
    }
    var read_errno: linux.E = .SUCCESS;
    const len = readAll(fd, buffer, &read_errno) catch |err| {
        failure.set(path, "", read_errno);
        return err;
    };
    assert(len <= buffer.len);
    return buffer[0..len];
}

/// Reads from `fd` until end of file or until `room` is full, and returns the bytes read.
/// On a failed read, `errno` says why (`.IO` when reads stop making progress).
fn readAll(fd: linux.fd_t, room: []u8, errno: *linux.E) GenerateError!u32 {
    assert(fd >= 0);
    assert(room.len > 0 and room.len <= std.math.maxInt(u32));
    assert(errno.* == .SUCCESS);
    var len: u32 = 0;
    var attempts: u32 = 0;
    while (len < room.len) : (attempts += 1) {
        if (attempts == io_attempts_max) {
            errno.* = .IO;
            return error.ListReadFailed;
        }
        const rest = room[len..];
        const rc = linux.read(fd, rest.ptr, rest.len);
        switch (linux.errno(rc)) {
            .SUCCESS => {
                if (rc == 0) break; // End of file.
                assert(rc <= rest.len); // read never reports more than it was given.
                len += @intCast(rc);
            },
            .INTR => {},
            else => |failed| {
                errno.* = failed;
                return error.ListReadFailed;
            },
        }
    }
    assert(attempts <= io_attempts_max);
    assert(len <= room.len);
    return len;
}

/// Renders the four files from both lists, in `output_names`' order. A file too large for
/// its buffer can't happen within the lists' limits (`ranges.output_size_max`), and is
/// reported against the output directory if it ever does.
fn render(work: *Work, output_dir: [:0]const u8) GenerateError!void {
    assert(work.ip4.len >= 1 and work.ip6.len >= 1);
    assert(work.ip4.family == .ip4 and work.ip6.family == .ip6);
    const files = [output_count][]const u8{
        ranges.renderRealIp(&work.ip4, &work.ip6, &work.outputs[0]) catch |err| return renderFailed(work, output_dir, 0, err),
        ranges.renderGeo(&work.ip4, &work.ip6, &work.outputs[1]) catch |err| return renderFailed(work, output_dir, 1, err),
        ranges.renderIpset(&work.ip4, &work.outputs[2]) catch |err| return renderFailed(work, output_dir, 2, err),
        ranges.renderIpset(&work.ip6, &work.outputs[3]) catch |err| return renderFailed(work, output_dir, 3, err),
    };
    for (files, &work.lens, 0..) |file, *len, index| {
        // Each file was rendered at the start of its own buffer.
        assert(file.ptr == &work.outputs[index]);
        len.* = @intCast(file.len);
    }
    // Every file has its header, at least one range and its ending.
    assert(std.mem.allEqual(bool, &.{ work.lens[0] > 0, work.lens[1] > 0, work.lens[2] > 0, work.lens[3] > 0 }, true));
}

fn renderFailed(work: *Work, output_dir: [:0]const u8, index: u32, err: ranges.RenderError) GenerateError {
    assert(index < output_count);
    assert(work.failure.path.len == 0);
    work.failure.set(output_dir, output_names[index], .SUCCESS);
    return err;
}

/// Writes each file under its temporary name, then renames all four into place, then
/// flushes the directory, so the renames last too. Holds an exclusive lock on the
/// directory throughout, so a second run can't touch this run's temporary files. A failed
/// write removes the temporary files this run made and leaves the old files as they were.
/// A failed rename is reported as such: the files renamed already are new, the rest old.
fn writeOutputs(work: *const Work, dir: linux.fd_t, dir_path: [:0]const u8, failure: *Failure) GenerateError!void {
    assert(dir >= 0);
    assert(failure.path.len == 0);
    const lock_rc = linux.flock(dir, std.posix.LOCK.EX | std.posix.LOCK.NB);
    if (linux.errno(lock_rc) != .SUCCESS) {
        failure.set(dir_path, "", linux.errno(lock_rc));
        return error.OutputBusy;
    }
    // Closing the directory releases the lock.
    for (temporary_names, 0..) |name, index| {
        const errno = writeFile(dir, name, work.output(@intCast(index)));
        if (errno != .SUCCESS) {
            failure.set(dir_path, name, errno);
            // This one and those before it are this run's; a file left at this name that
            // isn't, which its unlink refused, stays where it is.
            removeTemporaries(dir, 0, @intCast(index + 1));
            return error.OutputWriteFailed;
        }
    }
    for (temporary_names, output_names, 0..) |from, to, index| {
        const rc = linux.renameat(dir, from, dir, to);
        if (linux.errno(rc) != .SUCCESS) {
            failure.set(dir_path, to, linux.errno(rc));
            // The temporary files from this one on are still there, and this run's.
            removeTemporaries(dir, @intCast(index), output_count);
            return error.OutputRenameFailed;
        }
    }
    const sync_rc = linux.fsync(dir);
    if (linux.errno(sync_rc) != .SUCCESS) {
        failure.set(dir_path, "", linux.errno(sync_rc));
        return error.OutputSyncFailed;
    }
    assert(failure.path.len == 0);
}

/// Removes the temporary files from `first` up to `end`, which this run made and are still
/// under their temporary names. One whose write failed before it was made is skipped.
fn removeTemporaries(dir: linux.fd_t, first: u32, end: u32) void {
    assert(dir >= 0);
    assert(first < end and end <= output_count);
    for (temporary_names[first..end]) |name| _ = linux.unlinkat(dir, name, 0);
}

/// Writes `bytes` as the new file `name` in `dir`, mode 0644, and flushes it to disk. A
/// file left under that name by a run that died is unlinked first (the directory lock
/// keeps live runs out); then the file is created with O_EXCL and O_NOFOLLOW, so the
/// bytes go into a file this run made, never through a link to another. Returns the
/// errno of the call that failed, `.SUCCESS` when the file is written whole, or `.IO`
/// when writes stop making progress.
fn writeFile(dir: linux.fd_t, name: [:0]const u8, bytes: []const u8) linux.E {
    assert(dir >= 0);
    assert(name[0] == '.' and bytes.len > 0);
    const unlinked = linux.errno(linux.unlinkat(dir, name, 0));
    if (unlinked != .SUCCESS and unlinked != .NOENT) return unlinked;
    const flags: linux.O = .{
        .ACCMODE = .WRONLY,
        .CREAT = true,
        .EXCL = true,
        .CLOEXEC = true,
        .NOFOLLOW = true,
        .NOCTTY = true,
    };
    const rc = linux.openat(dir, name, flags, 0o644);
    if (linux.errno(rc) != .SUCCESS) return linux.errno(rc);
    const fd: linux.fd_t = @intCast(rc);
    defer _ = linux.close(fd);
    // nginx reads these as another user: the umask must not take away their read bits.
    const mode_rc = linux.fchmod(fd, 0o644);
    if (linux.errno(mode_rc) != .SUCCESS) return linux.errno(mode_rc);
    var written: u32 = 0;
    var attempts: u32 = 0;
    while (written < bytes.len) : (attempts += 1) {
        if (attempts == io_attempts_max) return .IO;
        const rest = bytes[written..];
        const write_rc = linux.write(fd, rest.ptr, rest.len);
        switch (linux.errno(write_rc)) {
            .SUCCESS => {
                assert(write_rc <= rest.len);
                written += @intCast(write_rc);
            },
            .INTR => {},
            else => |errno| return errno,
        }
    }
    assert(written == bytes.len);
    return linux.errno(linux.fsync(fd));
}

/// The check mode: reads the four files `generate` wrote into `generated_dir`, requires
/// each to be exactly what the ranges in the two ipset files render to, and only then
/// writes them into `checked_dir` as `generate` would. A file that is a link or not a
/// regular file is refused before it is read; on any refusal `checked_dir` is untouched.
pub fn check(work: *Work, generated_dir: [:0]const u8, checked_dir: [:0]const u8) GenerateError!void {
    assert(generated_dir.len > 0 and checked_dir.len > 0);
    work.ip4 = .{ .family = .ip4 };
    work.ip6 = .{ .family = .ip6 };
    work.failure = .{};
    work.generated_lens = @splat(0);
    try readGenerated(work, generated_dir);
    try loadEntries(work, generated_dir, 2, &work.text_ip4, &work.ip4);
    try loadEntries(work, generated_dir, 3, &work.text_ip6, &work.ip6);
    try render(work, generated_dir);
    for (output_names, 0..) |name, index| {
        if (!std.mem.eql(u8, work.output(@intCast(index)), work.generatedFile(@intCast(index)))) {
            work.failure.set(generated_dir, name, .SUCCESS);
            return error.GeneratedMismatch;
        }
    }
    // What is written next is byte for byte what was read.
    assert(std.mem.eql(u32, &work.lens, &work.generated_lens));
    const dir_rc = linux.open(checked_dir, .{ .ACCMODE = .RDONLY, .DIRECTORY = true, .CLOEXEC = true }, 0);
    if (linux.errno(dir_rc) != .SUCCESS) {
        work.failure.set(checked_dir, "", linux.errno(dir_rc));
        return error.OutputDirUnavailable;
    }
    const dir: linux.fd_t = @intCast(dir_rc);
    defer _ = linux.close(dir);
    try writeOutputs(work, dir, checked_dir, &work.failure);
    assert(work.failure.path.len == 0);
}

/// Reads the four generated files from `dir_path` into `work.generated`, holding a shared
/// lock on the directory, so a generator still writing there (it holds the exclusive lock)
/// is refused rather than read halfway.
fn readGenerated(work: *Work, dir_path: [:0]const u8) GenerateError!void {
    assert(dir_path.len > 0);
    assert(work.failure.path.len == 0);
    const dir_rc = linux.open(dir_path, .{ .ACCMODE = .RDONLY, .DIRECTORY = true, .CLOEXEC = true }, 0);
    if (linux.errno(dir_rc) != .SUCCESS) {
        work.failure.set(dir_path, "", linux.errno(dir_rc));
        return error.GeneratedUnavailable;
    }
    const dir: linux.fd_t = @intCast(dir_rc);
    defer _ = linux.close(dir);
    const lock_rc = linux.flock(dir, std.posix.LOCK.SH | std.posix.LOCK.NB);
    if (linux.errno(lock_rc) != .SUCCESS) {
        work.failure.set(dir_path, "", linux.errno(lock_rc));
        return error.GeneratedBusy;
    }
    // Closing the directory releases the lock.
    for (output_names, &work.generated, &work.generated_lens) |name, *buffer, *len| {
        len.* = try readGeneratedFile(dir, dir_path, name, buffer, &work.failure);
    }
    for (work.generated_lens) |len| assert(len > 0 and len <= ranges.output_size_max);
}

/// Reads the generated file `name` in `dir` into `buffer` and returns its length. The open
/// refuses a symbolic link (ELOOP) and the check after it anything but a regular file; an
/// empty file, or one longer than any the generator writes, doesn't match.
fn readGeneratedFile(
    dir: linux.fd_t,
    dir_path: [:0]const u8,
    name: [:0]const u8,
    buffer: *[ranges.output_size_max + 1]u8,
    failure: *Failure,
) GenerateError!u32 {
    assert(dir >= 0);
    assert(failure.path.len == 0);
    const flags: linux.O = .{ .ACCMODE = .RDONLY, .CLOEXEC = true, .NOCTTY = true, .NONBLOCK = true, .NOFOLLOW = true };
    const rc = linux.openat(dir, name, flags, 0);
    if (linux.errno(rc) != .SUCCESS) {
        failure.set(dir_path, name, linux.errno(rc));
        return error.GeneratedUnavailable;
    }
    const fd: linux.fd_t = @intCast(rc);
    defer _ = linux.close(fd);
    var status: linux.Statx = undefined;
    const stat_rc = linux.statx(fd, "", linux.AT.EMPTY_PATH, .{ .TYPE = true }, &status);
    if (linux.errno(stat_rc) != .SUCCESS or !status.mask.TYPE or !linux.S.ISREG(status.mode)) {
        failure.set(dir_path, name, linux.errno(stat_rc));
        return error.GeneratedUnavailable;
    }
    var read_errno: linux.E = .SUCCESS;
    const len = readAll(fd, buffer, &read_errno) catch {
        failure.set(dir_path, name, read_errno);
        return error.GeneratedReadFailed;
    };
    if (len == 0 or len == buffer.len) {
        failure.set(dir_path, name, .SUCCESS);
        return error.GeneratedMismatch;
    }
    return len;
}

/// Collects the ranges of the generated ipset file `index`, one from each `  <entry>`
/// line, into `text` as a list, and parses it into `list`. Other lines are skipped here:
/// the comparison with the rendered files refuses any line that doesn't belong.
fn loadEntries(work: *Work, dir_path: [:0]const u8, index: u32, text: []u8, list: *ranges.List) GenerateError!void {
    assert(work.generated_lens[index] > 0);
    assert(list.len == 0 and work.failure.path.len == 0);
    const open_tag = "  <entry>";
    const close_tag = "</entry>";
    const xml = work.generatedFile(index);
    var len: u32 = 0;
    var at: u32 = 0;
    var lines: u32 = 0;
    // Each pass moves `at` past one line's newline, so there are at most `xml.len` passes.
    while (at < xml.len) : (lines += 1) {
        assert(lines < xml.len);
        const end: u32 = @intCast(std.mem.findScalarPos(u8, xml, at, '\n') orelse xml.len);
        const line = xml[at..end];
        at = end + 1;
        if (line.len < open_tag.len + close_tag.len) continue;
        if (!std.mem.startsWith(u8, line, open_tag) or !std.mem.endsWith(u8, line, close_tag)) continue;
        const range = line[open_tag.len .. line.len - close_tag.len];
        if (range.len >= text.len - len) {
            work.failure.set(dir_path, output_names[index], .SUCCESS);
            return error.GeneratedMismatch;
        }
        @memcpy(text[len..][0..range.len], range);
        text[len + range.len] = '\n';
        len += @intCast(range.len + 1);
    }
    var report: ranges.Report = .{};
    ranges.parseList(text[0..len], list.family, list, &report) catch {
        work.failure.set(dir_path, output_names[index], .SUCCESS);
        return error.GeneratedMismatch;
    };
    assert(list.len >= 1 and len <= ranges.list_size_max);
}

const testing = std.testing;

/// A directory of a test's own under /tmp, removed with everything the tests put in it.
const TestDir = struct {
    path_bytes: [64:0]u8 = @splat(0),
    /// The full paths of the directory's ips-v4 and ips-v6, which a run's `Failure` may
    /// name after the run.
    list_paths: [2][96]u8 = undefined,
    fd: linux.fd_t,

    var count: u32 = 0;

    fn init() !TestDir {
        count += 1;
        var dir: TestDir = .{ .fd = -1 };
        const pid = linux.getpid();
        _ = try std.fmt.bufPrint(&dir.path_bytes, "/tmp/cc-ranges-test-{d}-{d}", .{ pid, count });
        try testing.expectEqual(linux.E.SUCCESS, linux.errno(linux.mkdir(dir.path(), 0o700)));
        const rc = linux.open(dir.path(), .{ .ACCMODE = .RDONLY, .DIRECTORY = true, .CLOEXEC = true }, 0);
        try testing.expectEqual(linux.E.SUCCESS, linux.errno(rc));
        dir.fd = @intCast(rc);
        return dir;
    }

    fn path(dir: *const TestDir) [:0]const u8 {
        const result = std.mem.sliceTo(&dir.path_bytes, 0);
        assert(std.mem.startsWith(u8, result, "/tmp/cc-ranges-test-"));
        return result;
    }

    /// Writes `bytes` as `name` in the directory.
    fn put(dir: *const TestDir, name: [:0]const u8, bytes: []const u8) !void {
        assert(dir.fd >= 0);
        const flags: linux.O = .{ .ACCMODE = .WRONLY, .CREAT = true, .TRUNC = true, .CLOEXEC = true };
        const rc = linux.openat(dir.fd, name, flags, 0o600);
        try testing.expectEqual(linux.E.SUCCESS, linux.errno(rc));
        const fd: linux.fd_t = @intCast(rc);
        defer _ = linux.close(fd);
        try testing.expectEqual(bytes.len, linux.write(fd, bytes.ptr, bytes.len));
    }

    /// The file `name` in the directory, read into `buffer`, or null if there is none.
    fn get(dir: *const TestDir, name: [:0]const u8, buffer: []u8) !?[]const u8 {
        assert(dir.fd >= 0);
        const rc = linux.openat(dir.fd, name, .{ .ACCMODE = .RDONLY, .CLOEXEC = true, .NOFOLLOW = true }, 0);
        if (linux.errno(rc) == .NOENT) return null;
        try testing.expectEqual(linux.E.SUCCESS, linux.errno(rc));
        const fd: linux.fd_t = @intCast(rc);
        defer _ = linux.close(fd);
        const len = linux.read(fd, buffer.ptr, buffer.len);
        try testing.expectEqual(linux.E.SUCCESS, linux.errno(len));
        return buffer[0..len];
    }

    /// The full path of `name` in the directory.
    fn join(dir: *const TestDir, name: []const u8, buffer: []u8) ![:0]const u8 {
        return std.fmt.bufPrintSentinel(buffer, "{s}/{s}", .{ dir.path(), name }, 0);
    }

    /// Removes every file a test may have made, then the directory.
    fn deinit(dir: *TestDir) void {
        assert(dir.fd >= 0);
        const names = output_names ++ temporary_names ++ [_][:0]const u8{ "ips-v4", "ips-v6", "elsewhere" };
        for (names) |name| _ = linux.unlinkat(dir.fd, name, 0);
        _ = linux.close(dir.fd);
        assert(linux.errno(linux.rmdir(dir.path())) == .SUCCESS);
        dir.fd = -1;
    }
};

const list_ip4 = "173.245.48.0/20\n103.21.244.0/22\n104.16.0.0/13\n";
const list_ip6 = "2400:cb00::/32\n2a06:98c0::/29\n";

var test_work: Work = .{};

/// Runs `generate` on the directory's ips-v4 and ips-v6, writing into the directory.
fn generateIn(dir: *TestDir) !void {
    const ip4 = try dir.join("ips-v4", &dir.list_paths[0]);
    const ip6 = try dir.join("ips-v6", &dir.list_paths[1]);
    return generate(&test_work, ip4, ip6, dir.path());
}

/// Asserts the directory holds exactly the four files `list_ip4` and `list_ip6` make, and
/// no temporary file.
fn expectOutputs(dir: *const TestDir) !void {
    var ip4: ranges.List = .{ .family = .ip4 };
    var ip6: ranges.List = .{ .family = .ip6 };
    var report: ranges.Report = .{};
    try ranges.parseList(list_ip4, .ip4, &ip4, &report);
    try ranges.parseList(list_ip6, .ip6, &ip6, &report);
    var want: [ranges.output_size_max]u8 = undefined;
    var got: [ranges.output_size_max]u8 = undefined;
    try testing.expectEqualStrings(try ranges.renderRealIp(&ip4, &ip6, &want), (try dir.get(output_names[0], &got)).?);
    try testing.expectEqualStrings(try ranges.renderGeo(&ip4, &ip6, &want), (try dir.get(output_names[1], &got)).?);
    try testing.expectEqualStrings(try ranges.renderIpset(&ip4, &want), (try dir.get(output_names[2], &got)).?);
    try testing.expectEqualStrings(try ranges.renderIpset(&ip6, &want), (try dir.get(output_names[3], &got)).?);
    for (temporary_names) |name| try testing.expectEqual(null, try dir.get(name, &got));
}

test "ranges: generate writes the four files from both lists, readable by others" {
    var dir: TestDir = try .init();
    defer dir.deinit();
    try dir.put("ips-v4", list_ip4);
    try dir.put("ips-v6", list_ip6);
    // A umask that would leave the files to their owner alone.
    const umask_before = linux.syscall1(.umask, 0o077);
    defer _ = linux.syscall1(.umask, umask_before);
    try generateIn(&dir);
    try expectOutputs(&dir);
    var status: linux.Statx = undefined;
    const rc = linux.statx(dir.fd, output_names[0], 0, .{ .MODE = true }, &status);
    try testing.expectEqual(linux.E.SUCCESS, linux.errno(rc));
    try testing.expectEqual(@as(u32, 0o644), status.mode & 0o7777);
    // A second run replaces the files with the same bytes.
    try generateIn(&dir);
    try expectOutputs(&dir);
}

test "ranges: a refused list leaves the files in place as they were" {
    var dir: TestDir = try .init();
    defer dir.deinit();
    try dir.put("ips-v4", list_ip4);
    try dir.put("ips-v6", list_ip6);
    try generateIn(&dir);
    // An empty list, an error page, a catch-all and a blank line in the middle.
    const bad = [_][]const u8{ "", "<html>", "0.0.0.0/0\n", "192.0.2.0/24\n\n192.0.2.128/25\n" };
    const errors = [_]GenerateError{ error.ListEmpty, error.RangeInvalid, error.PrefixTooWide, error.LineEmpty };
    const lines = [_]u32{ 0, 1, 1, 2 };
    for (bad, errors, lines) |text, err, line| {
        try dir.put("ips-v4", text);
        try testing.expectError(err, generateIn(&dir));
        try testing.expect(std.mem.endsWith(u8, test_work.failure.path, "/ips-v4"));
        try testing.expectEqual(line, test_work.failure.line);
        try expectOutputs(&dir);
    }
    try dir.put("ips-v4", list_ip4);
    try dir.put("ips-v6", "2400:cb00::/32\n2400:cb00::/32\n");
    try testing.expectError(error.RangeOverlap, generateIn(&dir));
    try testing.expect(std.mem.endsWith(u8, test_work.failure.path, "/ips-v6"));
    try testing.expectEqual(@as(u32, 2), test_work.failure.line);
    try expectOutputs(&dir);
}

test "ranges: a missing list, a directory or a FIFO is ListUnavailable, and nothing is written" {
    var dir: TestDir = try .init();
    defer dir.deinit();
    try dir.put("ips-v6", list_ip6);
    try testing.expectError(error.ListUnavailable, generateIn(&dir));
    try testing.expectEqual(@backingInt(linux.E.NOENT), test_work.failure.errno);
    try testing.expect(std.mem.endsWith(u8, test_work.failure.path, "/ips-v4"));
    try testing.expectError(error.ListUnavailable, generate(&test_work, "/", "/", dir.path()));
    try testing.expectEqualStrings("/", test_work.failure.path);
    var fds: [2]linux.fd_t = undefined;
    try testing.expectEqual(linux.E.SUCCESS, linux.errno(linux.pipe2(&fds, .{ .CLOEXEC = true })));
    defer _ = linux.close(fds[0]);
    defer _ = linux.close(fds[1]);
    var fifo: [32:0]u8 = @splat(0);
    _ = try std.fmt.bufPrint(&fifo, "/proc/self/fd/{d}", .{fds[0]});
    try testing.expectError(error.ListUnavailable, generate(&test_work, std.mem.sliceTo(&fifo, 0), "/", dir.path()));
    var got: [64]u8 = undefined;
    for (output_names) |name| try testing.expectEqual(null, try dir.get(name, &got));
}

test "ranges: a list one byte past the largest is ListTooLong" {
    var dir: TestDir = try .init();
    defer dir.deinit();
    const long: [ranges.list_size_max + 1]u8 = @splat('1');
    try dir.put("ips-v4", &long);
    try dir.put("ips-v6", list_ip6);
    try testing.expectError(error.ListTooLong, generateIn(&dir));
}

test "ranges: a missing output directory is OutputDirUnavailable" {
    var dir: TestDir = try .init();
    defer dir.deinit();
    try dir.put("ips-v4", list_ip4);
    try dir.put("ips-v6", list_ip6);
    const ip4 = try dir.join("ips-v4", &dir.list_paths[0]);
    const ip6 = try dir.join("ips-v6", &dir.list_paths[1]);
    try testing.expectError(error.OutputDirUnavailable, generate(&test_work, ip4, ip6, "/nonexistent/ranges"));
    try testing.expectEqualStrings("/nonexistent/ranges", test_work.failure.path);
    try testing.expectEqual(@backingInt(linux.E.NOENT), test_work.failure.errno);
}

test "ranges: a link left at a temporary name is replaced, never written through" {
    var dir: TestDir = try .init();
    defer dir.deinit();
    try dir.put("ips-v4", list_ip4);
    try dir.put("ips-v6", list_ip6);
    try dir.put("elsewhere", "untouched");
    try testing.expectEqual(linux.E.SUCCESS, linux.errno(linux.fchmodat(dir.fd, "elsewhere", 0o600)));
    // A symbolic link and a hard link to another file, as a run that died, or someone
    // else, might leave them.
    try testing.expectEqual(linux.E.SUCCESS, linux.errno(linux.symlinkat("elsewhere", dir.fd, temporary_names[2])));
    try testing.expectEqual(linux.E.SUCCESS, linux.errno(linux.linkat(dir.fd, "elsewhere", dir.fd, temporary_names[1], 0)));
    try generateIn(&dir);
    try expectOutputs(&dir);
    var got: [ranges.output_size_max]u8 = undefined;
    try testing.expectEqualStrings("untouched", (try dir.get("elsewhere", &got)).?);
    var status: linux.Statx = undefined;
    const rc = linux.statx(dir.fd, "elsewhere", 0, .{ .MODE = true, .NLINK = true }, &status);
    try testing.expectEqual(linux.E.SUCCESS, linux.errno(rc));
    try testing.expectEqual(@as(u32, 0o600), status.mode & 0o7777);
    try testing.expectEqual(@as(u32, 1), status.nlink);
}

test "ranges: a failed write removes this run's temporary files and changes nothing" {
    var dir: TestDir = try .init();
    defer dir.deinit();
    try dir.put("ips-v4", list_ip4);
    try dir.put("ips-v6", list_ip6);
    try generateIn(&dir);
    // A directory at the third temporary name can't be unlinked as a file or replaced.
    try testing.expectEqual(linux.E.SUCCESS, linux.errno(linux.mkdirat(dir.fd, temporary_names[2], 0o700)));
    defer _ = linux.unlinkat(dir.fd, temporary_names[2], linux.AT.REMOVEDIR);
    try dir.put("ips-v6", "2400:cb00::/32\n");
    try testing.expectError(error.OutputWriteFailed, generateIn(&dir));
    try testing.expectEqualStrings(temporary_names[2], test_work.failure.name);
    try testing.expectEqual(@backingInt(linux.E.ISDIR), test_work.failure.errno);
    var got: [64]u8 = undefined;
    try testing.expectEqual(null, try dir.get(temporary_names[0], &got));
    try testing.expectEqual(null, try dir.get(temporary_names[1], &got));
    try testing.expectEqual(null, try dir.get(temporary_names[3], &got));
    // The files from the first run stand.
    try testing.expectEqual(linux.E.SUCCESS, linux.errno(linux.unlinkat(dir.fd, temporary_names[2], linux.AT.REMOVEDIR)));
    try dir.put("ips-v6", list_ip6);
    try expectOutputs(&dir);
}

test "ranges: a failed rename is OutputRenameFailed, naming the file, with no temporary file left" {
    var dir: TestDir = try .init();
    defer dir.deinit();
    try dir.put("ips-v4", list_ip4);
    try dir.put("ips-v6", list_ip6);
    // A directory where ranges.geo goes: renaming a file over it fails.
    try testing.expectEqual(linux.E.SUCCESS, linux.errno(linux.mkdirat(dir.fd, output_names[1], 0o700)));
    defer _ = linux.unlinkat(dir.fd, output_names[1], linux.AT.REMOVEDIR);
    try testing.expectError(error.OutputRenameFailed, generateIn(&dir));
    try testing.expectEqualStrings(output_names[1], test_work.failure.name);
    try testing.expectEqual(@backingInt(linux.E.ISDIR), test_work.failure.errno);
    var got: [ranges.output_size_max]u8 = undefined;
    for (temporary_names) |name| try testing.expectEqual(null, try dir.get(name, &got));
    // The file before it was renamed into place; the ones after it were not.
    try testing.expect((try dir.get(output_names[0], &got)) != null);
    try testing.expectEqual(null, try dir.get(output_names[2], &got));
}

test "ranges: a run while another holds the directory's lock is OutputBusy" {
    var dir: TestDir = try .init();
    defer dir.deinit();
    try dir.put("ips-v4", list_ip4);
    try dir.put("ips-v6", list_ip6);
    try testing.expectEqual(linux.E.SUCCESS, linux.errno(linux.flock(dir.fd, std.posix.LOCK.EX)));
    try testing.expectError(error.OutputBusy, generateIn(&dir));
    try testing.expectEqual(@backingInt(linux.E.AGAIN), test_work.failure.errno);
    var got: [64]u8 = undefined;
    for (output_names) |name| try testing.expectEqual(null, try dir.get(name, &got));
    try testing.expectEqual(linux.E.SUCCESS, linux.errno(linux.flock(dir.fd, std.posix.LOCK.UN)));
    try generateIn(&dir);
    try expectOutputs(&dir);
}

test "ranges: generate writes deploy/ci's files from its lists, each under its own name" {
    var dir: TestDir = try .init();
    defer dir.deinit();
    try dir.put("ips-v4", @embedFile("ci_ips_v4"));
    try dir.put("ips-v6", @embedFile("ci_ips_v6"));
    try generateIn(&dir);
    const goldens = [output_count][]const u8{
        @embedFile("ci_real_ip"),    @embedFile("ci_ranges_geo"),
        @embedFile("ci_ipset_ipv4"), @embedFile("ci_ipset_ipv6"),
    };
    var got: [ranges.output_size_max]u8 = undefined;
    for (output_names, goldens) |name, golden| {
        try testing.expectEqualStrings(golden, (try dir.get(name, &got)).?);
    }
}

test "ranges: pathArgument refuses an empty path, an option and a path past path_max" {
    try testing.expectEqualStrings("/tmp/x", try pathArgument("/tmp/x"));
    try testing.expectError(error.PathEmpty, pathArgument(""));
    try testing.expectError(error.PathIsOption, pathArgument("--help"));
    const longest: [path_max:0]u8 = @splat('a');
    try testing.expectEqual(@as(usize, path_max), (try pathArgument(&longest)).len);
    const over: [path_max + 1:0]u8 = @splat('a');
    try testing.expectError(error.PathTooLong, pathArgument(&over));
}

test "ranges: deploy/ci's range files are exactly what its two lists generate" {
    // CI runs nginx -t on these files, so this keeps them the generator's own output.
    var ip4: ranges.List = .{ .family = .ip4 };
    var ip6: ranges.List = .{ .family = .ip6 };
    var report: ranges.Report = .{};
    try ranges.parseList(@embedFile("ci_ips_v4"), .ip4, &ip4, &report);
    try ranges.parseList(@embedFile("ci_ips_v6"), .ip6, &ip6, &report);
    var buffer: [ranges.output_size_max]u8 = undefined;
    try testing.expectEqualStrings(@embedFile("ci_real_ip"), try ranges.renderRealIp(&ip4, &ip6, &buffer));
    try testing.expectEqualStrings(@embedFile("ci_ranges_geo"), try ranges.renderGeo(&ip4, &ip6, &buffer));
    try testing.expectEqualStrings(@embedFile("ci_ipset_ipv4"), try ranges.renderIpset(&ip4, &buffer));
    try testing.expectEqualStrings(@embedFile("ci_ipset_ipv6"), try ranges.renderIpset(&ip6, &buffer));
}

/// Generates into `from` and checks it into `to`, which must then hold the same files.
fn generateAndCheck(from: *TestDir, to: *const TestDir) !void {
    try from.put("ips-v4", list_ip4);
    try from.put("ips-v6", list_ip6);
    try generateIn(from);
    try check(&test_work, from.path(), to.path());
    try expectOutputs(to);
}

/// Asserts that checking `from` into `to` fails with `err`, naming `name` in `from`, and
/// leaves `to` without any of the four files.
fn expectCheckRefused(from: *const TestDir, to: *const TestDir, err: GenerateError, name: []const u8) !void {
    try testing.expectError(err, check(&test_work, from.path(), to.path()));
    try testing.expectEqualStrings(from.path(), test_work.failure.path);
    try testing.expectEqualStrings(name, test_work.failure.name);
    var got: [64]u8 = undefined;
    for (output_names ++ temporary_names) |output| try testing.expectEqual(null, try to.get(output, &got));
}

test "ranges: check passes the generator's files and writes them into the checked directory" {
    var from: TestDir = try .init();
    defer from.deinit();
    var to: TestDir = try .init();
    defer to.deinit();
    try generateAndCheck(&from, &to);
    // Checking again replaces the copies with the same bytes.
    try check(&test_work, from.path(), to.path());
    try expectOutputs(&to);
    try expectOutputs(&from);
}

test "ranges: check refuses a generated file edited after generation, and writes nothing" {
    var from: TestDir = try .init();
    defer from.deinit();
    var to: TestDir = try .init();
    defer to.deinit();
    try generateAndCheck(&from, &to);
    for (output_names) |name| _ = linux.unlinkat(to.fd, name, 0);
    var original: [output_count][ranges.output_size_max]u8 = undefined;
    var original_lens: [output_count]usize = undefined;
    for (output_names, &original, &original_lens) |name, *buffer, *len| {
        len.* = (try from.get(name, buffer)).?.len;
    }
    // A catch-all nginx would accept; a reserved range; a Cloudflare range that is valid
    // but listed only in the ipset, so another file disagrees; a truncated file.
    const edits = [_]struct { index: u32, extra: []const u8, err_name: []const u8 }{
        .{ .index = 0, .extra = "set_real_ip_from 0.0.0.0/0;\n", .err_name = output_names[0] },
        .{ .index = 1, .extra = "0.0.0.0/0 1;\n", .err_name = output_names[1] },
        .{ .index = 2, .extra = "  <entry>10.0.0.0/8</entry>\n", .err_name = output_names[2] },
        .{ .index = 3, .extra = "  <entry>2c0f:f248::/32</entry>\n", .err_name = output_names[0] },
    };
    var edited: [ranges.output_size_max]u8 = undefined;
    for (edits) |edit| {
        const before = original[edit.index][0..original_lens[edit.index]];
        const text = try std.fmt.bufPrint(&edited, "{s}{s}", .{ before, edit.extra });
        try from.put(output_names[edit.index], text);
        try expectCheckRefused(&from, &to, error.GeneratedMismatch, edit.err_name);
        try from.put(output_names[edit.index], before[0 .. before.len - 1]);
        try expectCheckRefused(&from, &to, error.GeneratedMismatch, output_names[edit.index]);
        try from.put(output_names[edit.index], "");
        try expectCheckRefused(&from, &to, error.GeneratedMismatch, output_names[edit.index]);
        try from.put(output_names[edit.index], before);
    }
    try check(&test_work, from.path(), to.path());
    try expectOutputs(&to);
}

test "ranges: check refuses a generated file swapped for a link, missing or not a regular file" {
    var from: TestDir = try .init();
    defer from.deinit();
    var to: TestDir = try .init();
    defer to.deinit();
    try generateAndCheck(&from, &to);
    for (output_names) |name| _ = linux.unlinkat(to.fd, name, 0);
    // A link to a file with the very bytes the generator wrote: refused for being a link.
    var bytes: [ranges.output_size_max]u8 = undefined;
    try from.put("elsewhere", (try from.get(output_names[1], &bytes)).?);
    try testing.expectEqual(linux.E.SUCCESS, linux.errno(linux.unlinkat(from.fd, output_names[1], 0)));
    try testing.expectEqual(linux.E.SUCCESS, linux.errno(linux.symlinkat("elsewhere", from.fd, output_names[1])));
    try expectCheckRefused(&from, &to, error.GeneratedUnavailable, output_names[1]);
    try testing.expectEqual(@backingInt(linux.E.LOOP), test_work.failure.errno);
    try testing.expectEqual(linux.E.SUCCESS, linux.errno(linux.unlinkat(from.fd, output_names[1], 0)));
    try expectCheckRefused(&from, &to, error.GeneratedUnavailable, output_names[1]);
    try testing.expectEqual(@backingInt(linux.E.NOENT), test_work.failure.errno);
    try testing.expectEqual(linux.E.SUCCESS, linux.errno(linux.mkdirat(from.fd, output_names[1], 0o700)));
    defer _ = linux.unlinkat(from.fd, output_names[1], linux.AT.REMOVEDIR);
    try expectCheckRefused(&from, &to, error.GeneratedUnavailable, output_names[1]);
}

test "ranges: check refuses a missing generated or checked directory" {
    var from: TestDir = try .init();
    defer from.deinit();
    var to: TestDir = try .init();
    defer to.deinit();
    try generateAndCheck(&from, &to);
    try testing.expectError(error.GeneratedUnavailable, check(&test_work, "/nonexistent/generated", to.path()));
    try testing.expectEqualStrings("/nonexistent/generated", test_work.failure.path);
    try testing.expectEqual(@backingInt(linux.E.NOENT), test_work.failure.errno);
    try testing.expectError(error.OutputDirUnavailable, check(&test_work, from.path(), "/nonexistent/checked"));
    try testing.expectEqualStrings("/nonexistent/checked", test_work.failure.path);
}

test "ranges: check refuses a directory a generator still holds locked" {
    var from: TestDir = try .init();
    defer from.deinit();
    var to: TestDir = try .init();
    defer to.deinit();
    try generateAndCheck(&from, &to);
    for (output_names) |name| _ = linux.unlinkat(to.fd, name, 0);
    try testing.expectEqual(linux.E.SUCCESS, linux.errno(linux.flock(from.fd, std.posix.LOCK.EX)));
    try expectCheckRefused(&from, &to, error.GeneratedBusy, "");
    try testing.expectEqual(@backingInt(linux.E.AGAIN), test_work.failure.errno);
    try testing.expectEqual(linux.E.SUCCESS, linux.errno(linux.flock(from.fd, std.posix.LOCK.UN)));
    try check(&test_work, from.path(), to.path());
    try expectOutputs(&to);
}

test "ranges: isCheckFlag matches only --check" {
    try testing.expect(isCheckFlag("--check"));
    const others = [_][*:0]const u8{ "", "-", "--chec", "--checks", "--check=", "check", "/tmp/x" };
    for (others) |argument| try testing.expect(!isCheckFlag(argument));
}

/// A Unix SEQPACKET socketpair: each read returns one packet, at most, so a test can make
/// `readAll` see exactly as many short reads as it sends packets.
const PacketPair = struct {
    reader: linux.fd_t,
    writer: linux.fd_t,

    fn init() !PacketPair {
        var fds: [2]linux.fd_t = undefined;
        const flags = linux.SOCK.SEQPACKET | linux.SOCK.CLOEXEC;
        try testing.expectEqual(linux.E.SUCCESS, linux.errno(linux.socketpair(linux.AF.UNIX, flags, 0, &fds)));
        return .{ .reader = fds[0], .writer = fds[1] };
    }

    /// Sends `count` one-byte packets, '0', '1', ... in turn.
    fn send(pair: *const PacketPair, count: u32) !void {
        assert(count <= 10);
        var index: u32 = 0;
        while (index < count) : (index += 1) {
            const byte: [1]u8 = .{'0' + @as(u8, @intCast(index))};
            try testing.expectEqual(@as(usize, 1), linux.write(pair.writer, &byte, byte.len));
        }
    }

    /// Closes the writing end, so a read past the packets sent reports end of file.
    fn closeWriter(pair: *PacketPair) void {
        assert(pair.writer >= 0);
        _ = linux.close(pair.writer);
        pair.writer = -1;
    }

    fn deinit(pair: *PacketPair) void {
        if (pair.writer >= 0) _ = linux.close(pair.writer);
        _ = linux.close(pair.reader);
    }
};

test "ranges: readAll takes short reads up to its bound, then end of file" {
    var pair: PacketPair = try .init();
    defer pair.deinit();
    // One read fewer than the bound brings bytes; the last read the bound allows sees end
    // of file.
    comptime assert(io_attempts_max == 8); // The bytes checked below are seven packets.
    try pair.send(io_attempts_max - 1);
    pair.closeWriter();
    var room: [64]u8 = @splat(0);
    var errno: linux.E = .SUCCESS;
    const len = try readAll(pair.reader, &room, &errno);
    try testing.expectEqual(io_attempts_max - 1, len);
    try testing.expectEqualStrings("0123456", room[0..len]);
    try testing.expectEqual(linux.E.SUCCESS, errno);
}

test "ranges: readAll fails as ListReadFailed with EIO when the bound runs out before end of file" {
    var pair: PacketPair = try .init();
    defer pair.deinit();
    // Every read the bound allows brings a byte, so end of file is never seen.
    try pair.send(io_attempts_max);
    pair.closeWriter();
    var room: [64]u8 = @splat(0);
    var errno: linux.E = .SUCCESS;
    try testing.expectError(error.ListReadFailed, readAll(pair.reader, &room, &errno));
    try testing.expectEqual(linux.E.IO, errno);
}

test "ranges: readAll stops at a full buffer without reading on" {
    var pair: PacketPair = try .init();
    defer pair.deinit();
    // The writer stays open: one more read would find nothing and fail as EAGAIN.
    var flags_rc = linux.fcntl(pair.reader, linux.F.GETFL, 0);
    flags_rc |= @as(u32, @bitCast(linux.O{ .NONBLOCK = true }));
    try testing.expectEqual(linux.E.SUCCESS, linux.errno(linux.fcntl(pair.reader, linux.F.SETFL, flags_rc)));
    try pair.send(3);
    var room: [3]u8 = @splat(0);
    var errno: linux.E = .SUCCESS;
    try testing.expectEqual(@as(u32, 3), try readAll(pair.reader, &room, &errno));
    try testing.expectEqualStrings("012", &room);
    try testing.expectEqual(linux.E.SUCCESS, errno);
}

test "ranges: readAll names the errno of a read that fails" {
    var pair: PacketPair = try .init();
    defer pair.deinit();
    var flags_rc = linux.fcntl(pair.reader, linux.F.GETFL, 0);
    flags_rc |= @as(u32, @bitCast(linux.O{ .NONBLOCK = true }));
    try testing.expectEqual(linux.E.SUCCESS, linux.errno(linux.fcntl(pair.reader, linux.F.SETFL, flags_rc)));
    // Two bytes come, then a read finds nothing with the writer still open.
    try pair.send(2);
    var room: [8]u8 = @splat(0);
    var errno: linux.E = .SUCCESS;
    try testing.expectError(error.ListReadFailed, readAll(pair.reader, &room, &errno));
    try testing.expectEqual(linux.E.AGAIN, errno);
}
