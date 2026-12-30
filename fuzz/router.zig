//! Fuzz target for the router (`cc.live.router`), end to end from the request's bytes.
//!
//! Each iteration writes one valid request head: any method the parser takes, HTTP/1.0 or
//! 1.1, a target that is "/" or another path nginx would leave alone (segments of
//! unreserved and sub-delimiter characters, sometimes with a trailing slash), sometimes a
//! query holding '?', '/', '%' and dots, "*" for some OPTIONS, and a few extra fields. The
//! head goes through the parser, the router and the writer, and the written bytes must
//! equal a model's, which knows the answer from what the generator wrote, never from the
//! target's bytes: GET / is the page, HEAD / its head alone, any other method on / is 405
//! naming GET and HEAD, and every other path is 404 with its page, whatever the method,
//! version, query or fields. Each response is written into a buffer of exactly its length, which must
//! fit, and one byte shorter, which must be refused.
//!
//! The run fails with `error.LimitMissed` unless it reached GET and HEAD of the page, each
//! of the five 405 methods, 404 for GET, HEAD and the others, "/" with a query holding a
//! '?' or a '/', "OPTIONS *", HTTP/1.0 and a trailing slash. Every loop is bounded; a
//! failing seed replays exactly.

const std = @import("std");
const assert = std.debug.assert;
const cc = @import("coalition_connection");

const http_request = cc.live.http_request;
const http_response = cc.live.http_response;
const router = cc.live.router;
const Method = http_request.Method;
const not_found = cc.html.layout.not_found;

pub const Error = error{ Mismatch, LimitMissed };

/// The longest head written: the longest method, target and fields below, with room over.
const text_max: u32 = 512;
/// Room for the page's response, the largest the router gives, and some over.
const response_max: u32 = 4096;
const segments_max: u32 = 4;
const segment_len_max: u32 = 8;
const query_len_max: u32 = 16;

/// Bytes a path segment is drawn from: none that the parser refuses in a path ('%', '\\',
/// '#', '?', '/') and none that ends a target (space).
const segment_alphabet = "abzAZ09-._~!$&'()*+,;=:@";
/// Bytes a query is drawn from: escapes, slashes, dots and more '?' are all fine there.
const query_alphabet = "a=&?/%2e.Z9-";

const extra_fields = [_][]const u8{
    "Connection: close\r\n",
    "Connection: keep-alive\r\n",
    "Accept: */*\r\n",
    "X-Real-IP: 192.0.2.1\r\n",
    "User-Agent: fuzz\r\n",
    "Content-Length: 0\r\n",
};
const extra_fields_max: u32 = 3;

const methods = [_]Method{ .get, .head, .post, .put, .delete, .options, .patch };
const method_names = [_][]const u8{ "GET", "HEAD", "POST", "PUT", "DELETE", "OPTIONS", "PATCH" };

comptime {
    assert(methods.len == method_names.len);
    // Every method the parser takes is drawn.
    assert(@typeInfo(Method).@"enum".field_names.len == methods.len);
    assert(response_max <= cc.constants.http_response_size_max);
    assert(text_max <= cc.constants.http_request_size_max);
}

const Counts = struct {
    iterations: u32 = 0,
    page_get: u32 = 0,
    page_head: u32 = 0,
    /// 405s by method, indexed as `methods`.
    not_allowed: [methods.len]u32 = @splat(0),
    not_found_get: u32 = 0,
    not_found_head: u32 = 0,
    not_found_other: u32 = 0,
    root_tricky_query: u32 = 0,
    options_star: u32 = 0,
    http_1_0: u32 = 0,
    trailing_slash: u32 = 0,
};

const Text = struct {
    bytes: [text_max]u8 = undefined,
    len: u32 = 0,

    fn slice(text: *const Text) []const u8 {
        assert(text.len <= text_max);
        return text.bytes[0..text.len];
    }

    fn append(text: *Text, piece: []const u8) void {
        assert(text.len + piece.len <= text_max);
        const before = text.len;
        @memcpy(text.bytes[text.len..][0..piece.len], piece);
        text.len += @intCast(piece.len);
        assert(text.len == before + piece.len);
    }

    fn appendByte(text: *Text, byte: u8) void {
        text.append(&.{byte});
    }
};

/// What the generator wrote, so the model never reads the target to find its answer.
const Drawn = struct {
    method_index: u32,
    /// The path is "/" (with or without a query).
    root: bool,
    star: bool,
    tricky_query: bool,
    trailing_slash: bool,
    http_1_0: bool,
    target_start: u32,
    target_end: u32,
};

fn writeSegment(random: std.Random, text: *Text) void {
    const len = random.intRangeAtMost(u32, 1, segment_len_max);
    const start = text.len;
    var index: u32 = 0;
    while (index < len) : (index += 1) {
        text.appendByte(segment_alphabet[random.uintLessThan(u32, segment_alphabet.len)]);
    }
    // "." and ".." are dot segments, which the parser refuses: make them ordinary.
    const segment = text.bytes[start..text.len];
    if (std.mem.eql(u8, segment, ".") or std.mem.eql(u8, segment, "..")) text.appendByte('a');
    assert(text.len > start);
}

/// Writes a target and says what it is. The path is "/" about two times in five.
fn writeTarget(random: std.Random, text: *Text, method_index: u32, drawn: *Drawn) void {
    drawn.target_start = text.len;
    defer drawn.target_end = text.len;
    if (methods[method_index] == .options and random.uintLessThan(u8, 4) == 0) {
        text.append("*");
        drawn.star = true;
        return;
    }
    text.append("/");
    drawn.root = random.uintLessThan(u8, 5) < 2;
    if (!drawn.root) {
        const count = random.intRangeAtMost(u32, 1, segments_max);
        var index: u32 = 0;
        while (index < count) : (index += 1) {
            if (index > 0) text.append("/");
            writeSegment(random, text);
        }
        if (random.uintLessThan(u8, 4) == 0) {
            text.append("/");
            drawn.trailing_slash = true;
        }
    }
    if (random.boolean()) {
        text.append("?");
        const len = random.uintAtMost(u32, query_len_max);
        var index: u32 = 0;
        while (index < len) : (index += 1) {
            const byte = query_alphabet[random.uintLessThan(u32, query_alphabet.len)];
            if (byte == '?' or byte == '/') drawn.tricky_query = true;
            text.appendByte(byte);
        }
    }
}

fn writeRequest(random: std.Random, text: *Text) Drawn {
    var drawn: Drawn = .{
        .method_index = random.uintLessThan(u32, methods.len),
        .root = false,
        .star = false,
        .tricky_query = false,
        .trailing_slash = false,
        .http_1_0 = random.uintLessThan(u8, 4) == 0,
        .target_start = 0,
        .target_end = 0,
    };
    text.append(method_names[drawn.method_index]);
    text.append(" ");
    writeTarget(random, text, drawn.method_index, &drawn);
    text.append(if (drawn.http_1_0) " HTTP/1.0\r\n" else " HTTP/1.1\r\n");
    // HTTP/1.1 needs exactly one Host; HTTP/1.0 may carry one.
    if (!drawn.http_1_0 or random.boolean()) text.append("Host: a\r\n");
    const extras = random.uintAtMost(u32, extra_fields_max);
    var index: u32 = 0;
    var used: [extra_fields.len]bool = @splat(false);
    while (index < extras) : (index += 1) {
        const pick = random.uintLessThan(u32, extra_fields.len);
        // Content-Length twice is refused; any field at most once keeps the head valid.
        if (used[pick]) continue;
        used[pick] = true;
        text.append(extra_fields[pick]);
    }
    text.append("\r\n");
    assert(drawn.target_end > drawn.target_start);
    assert(!(drawn.root and drawn.star));
    return drawn;
}

/// The head of an answer with a page of `body_len` bytes, which HEAD names and omits.
fn appendPageHead(out: *Text, status: []const u8, body_len: usize) void {
    assert(status.len > 0);
    assert(body_len > 0);
    out.append("HTTP/1.1 ");
    out.append(status);
    out.append("\r\nContent-Type: text/html; charset=utf-8\r\nContent-Length: ");
    var digits: [10]u8 = undefined;
    const written = std.fmt.printInt(&digits, body_len, 10, .lower, .{});
    out.append(digits[0..written]);
    out.append("\r\n\r\n");
}

/// The body the response must carry: the page or the not-found page, none for HEAD or a 405.
fn expectedBody(drawn: *const Drawn) []const u8 {
    assert(drawn.method_index < methods.len);
    const method = methods[drawn.method_index];
    if (method == .head) return "";
    const result = if (!drawn.root) not_found else if (method == .get) router.page else "";
    assert(result.len <= response_max);
    return result;
}

/// The bytes the response's head must be, built from what was drawn.
fn expected(drawn: *const Drawn, out: *Text) void {
    const method = methods[drawn.method_index];
    if (!drawn.root) {
        appendPageHead(out, "404 Not Found", not_found.len);
        return;
    }
    switch (method) {
        .get, .head => {
            appendPageHead(out, "200 OK", router.page.len);
        },
        .post, .put, .delete, .options, .patch => {
            out.append("HTTP/1.1 405 Method Not Allowed\r\nAllow: GET, HEAD\r\nContent-Length: 0\r\n\r\n");
        },
    }
}

fn tally(counts: *Counts, drawn: *const Drawn) void {
    const method = methods[drawn.method_index];
    if (drawn.star) counts.options_star += 1;
    if (drawn.http_1_0) counts.http_1_0 += 1;
    if (drawn.trailing_slash) counts.trailing_slash += 1;
    if (drawn.root and drawn.tricky_query) counts.root_tricky_query += 1;
    if (drawn.root) {
        switch (method) {
            .get => counts.page_get += 1,
            .head => counts.page_head += 1,
            else => counts.not_allowed[drawn.method_index] += 1,
        }
    } else switch (method) {
        .get => counts.not_found_get += 1,
        .head => counts.not_found_head += 1,
        else => counts.not_found_other += 1,
    }
}

var response_buffer: [response_max]u8 = undefined;

fn step(random: std.Random, counts: *Counts) Error!void {
    var text: Text = .{};
    const drawn = writeRequest(random, &text);

    var scan: http_request.HeadScan = .{};
    const request = http_request.parse(text.slice(), &scan) catch return error.Mismatch;
    if (request.head_len != text.len) return error.Mismatch;
    if (request.method != methods[drawn.method_index]) return error.Mismatch;
    const target = text.bytes[drawn.target_start..drawn.target_end];
    if (!std.mem.eql(u8, request.target, target)) return error.Mismatch;

    const response = router.route(&request);
    // The router never closes; the caller does.
    if (response.close) return error.Mismatch;

    var model: Text = .{};
    expected(&drawn, &model);
    const want_body: []const u8 = expectedBody(&drawn);
    const want_len: u32 = model.len + @as(u32, @intCast(want_body.len));
    assert(want_len <= response_max);

    const exact = response_buffer[0..want_len];
    const len = http_response.write(exact, response) catch return error.Mismatch;
    if (len != want_len) return error.Mismatch;
    if (!std.mem.eql(u8, exact[0..model.len], model.slice())) return error.Mismatch;
    if (!std.mem.eql(u8, exact[model.len..], want_body)) return error.Mismatch;
    // One byte short is refused, never cut.
    const short = response_buffer[0 .. want_len - 1];
    if (http_response.write(short, response)) |_| return error.Mismatch else |err| {
        if (err != error.ResponseTooLarge) return error.Mismatch;
    }
    tally(counts, &drawn);
}

fn reachedAll(counts: *const Counts) bool {
    for (methods, counts.not_allowed) |method, seen| {
        const page_method = method == .get or method == .head;
        // Only the page's methods never get a 405.
        if (page_method and seen != 0) return false;
        if (!page_method and seen == 0) return false;
    }
    return counts.page_get > 0 and counts.page_head > 0 and counts.not_found_get > 0 and
        counts.not_found_head > 0 and counts.not_found_other > 0 and counts.root_tricky_query > 0 and
        counts.options_star > 0 and counts.http_1_0 > 0 and counts.trailing_slash > 0;
}

pub fn run(seed: u64) Error!void {
    var prng = std.Random.DefaultPrng.init(seed ^ 0x0a7e_5eed_2b0f_7e11);
    const random = prng.random();
    var counts: Counts = .{};
    while (counts.iterations < cc.constants.fuzz_iterations_max) : (counts.iterations += 1) {
        step(random, &counts) catch |err| {
            std.debug.print("fuzz router: seed={d} failed at iteration {d}\n", .{ seed, counts.iterations });
            return err;
        };
    }
    assert(counts.iterations == cc.constants.fuzz_iterations_max);
    std.debug.print("fuzz router: seed={d} page get={d} head={d} 404 get={d} head={d} other={d} root query={d} star={d} http/1.0={d}\n", .{
        seed,                  counts.page_get,        counts.page_head,         counts.not_found_get,
        counts.not_found_head, counts.not_found_other, counts.root_tricky_query, counts.options_star,
        counts.http_1_0,
    });
    if (!reachedAll(&counts)) return error.LimitMissed;
}
