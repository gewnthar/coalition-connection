//! The shopping lists pages (roadmap core 94): a pilot's named lists of things to buy.
//!
//! Job:
//!   `renderIndex` writes `/lists` from its read (src/users/shopping_page.zig): each list
//!   with how many things it holds, and a form that makes one. `renderList` writes
//!   `/lists/<id>`: each thing with how many are wanted, held, missing, their m³ and their
//!   worth at EVE's average price, with sums; forms to change an amount or take a thing
//!   off, to rename, copy or delete the list, and to add a pasted list; and the list twice
//!   for EVE's Multibuy, all and missing. A switch (`?hide=held`) leaves out what is held.
//!   `parseForm` reads the pages' one POST (`/lists/do`), whose `do` field names the form.
//!   `renderNotice` writes what a form did, with every pasted line it couldn't use.
//!
//! Inputs:
//!   The ended job; a form's body and a page's address (untrusted, checked by name).
//!
//! Outputs:
//!   Pages, every name escaped.
//!
//! Limits (src/constants.zig): the job's.

const std = @import("std");
const assert = std.debug.assert;
const constants = @import("../constants.zig");
const fits = @import("../fits.zig");
const html = @import("../html/root.zig");
const forms = @import("../admin/group_forms.zig");
const form = @import("form.zig");
const shopping = @import("../users/shopping.zig");
const sp = @import("../users/shopping_page.zig");
const paste_mod = @import("../users/shopping_paste.zig");

pub const path = "/lists";
/// Where every form of the pages posts.
pub const do_path = "/lists/do";
const list_prefix = "/lists/";

const Job = sp.Job;
const Writer = html.Writer;
const Error = html.render.Error;

/// Bytes a page may take: it is written into the characters page's buffer, and a list too
/// long for it (names of many escaped bytes) says so.
pub const page_size_max: u32 = constants.login_characters_page_size_max;
pub const notice_size_max: u32 = 64 * 1024;

comptime {
    assert(page_size_max <= constants.login_characters_page_size_max);
    assert(sp.lists_max <= std.math.maxInt(u8));
}

// ---- Addresses ---------------------------------------------------------------------------

pub const Target = enum(u8) { lists, list, do };

/// What `target`'s path names, if it is one of the pages': the lists, a list by a plain
/// decimal ID, or the forms' POST.
pub fn targetOf(target: []const u8) ?Target {
    const end = std.mem.findScalar(u8, target, '?') orelse target.len;
    const address = target[0..end];
    assert(end <= target.len);
    if (std.mem.eql(u8, address, path)) return .lists;
    if (std.mem.eql(u8, address, do_path)) return .do;
    if (!std.mem.startsWith(u8, address, list_prefix)) return null;
    _ = forms.idOf(address[list_prefix.len..]) catch return null;
    assert(address.len > list_prefix.len);
    return .list;
}

/// A list's page: its ID and whether what is held is left out.
pub const View = struct { list: u64, hide_held: bool };

/// The view `target` names; `targetOf` said it is a list's page.
pub fn viewOf(target: []const u8) error{QueryInvalid}!View {
    const end = std.mem.findScalar(u8, target, '?') orelse target.len;
    assert(std.mem.startsWith(u8, target, list_prefix));
    const list = forms.idOf(target[list_prefix.len..end]) catch return error.QueryInvalid;
    const query = if (end < target.len) target[end + 1 ..] else "";
    const hide = try form.value(query, "hide");
    if (hide != null and !std.mem.eql(u8, hide.?, "held")) return error.QueryInvalid;
    assert(list >= 1);
    return .{ .list = list, .hide_held = hide != null };
}

// ---- The form ----------------------------------------------------------------------------

pub const Do = enum(u8) { make, copy, rename, delete, amount, remove, paste };

pub const Form = struct {
    do: Do,
    list: u64 = 0,
    type_id: u32 = 0,
    quantity: u64 = 0,
    name_len: u8 = 0,
    name: [sp.name_size_max]u8 = undefined,
    /// The pasted text, decoded into the caller's buffer.
    paste: []const u8 = "",

    pub fn nameSlice(f: *const Form) []const u8 {
        assert(f.name_len <= f.name.len);
        assert(f.do == .make or f.do == .copy or f.do == .rename);
        return f.name[0..f.name_len];
    }

    /// The job's action for this form. Its slices point into `f` and the paste buffer.
    pub fn action(f: *const Form) sp.Action {
        assert(f.list >= 1 or f.do == .make);
        assert(f.type_id >= 1 or (f.do != .amount and f.do != .remove));
        return switch (f.do) {
            .make => .{ .make = f.nameSlice() },
            .copy => .{ .copy = .{ .list = f.list, .name = f.nameSlice() } },
            .rename => .{ .rename = .{ .list = f.list, .name = f.nameSlice() } },
            .delete => .{ .delete = f.list },
            .amount => .{ .amount = .{ .list = f.list, .type_id = f.type_id, .quantity = f.quantity } },
            .remove => .{ .remove = .{ .list = f.list, .type_id = f.type_id } },
            .paste => .{ .paste = .{ .list = f.list, .text = f.paste } },
        };
    }
};

pub const FormError = forms.FormError || error{
    /// A list's name that is empty, too long or holds a control byte.
    NameInvalid,
    /// An amount of 0, past the limit or not plain digits; a type ID past int4.
    AmountInvalid,
};

/// The form `body` holds: `do`, then the fields that form names. Others are ignored. A
/// paste is decoded into `paste_buffer`.
pub fn parseForm(body: []const u8, paste_buffer: *[sp.paste_size_max]u8) FormError!Form {
    assert(body.len <= constants.http_request_size_max);
    var result: Form = .{ .do = try forms.choiceField(Do, body, "do") };
    if (result.do != .make) result.list = try forms.idField(body, "list");
    switch (result.do) {
        .make, .copy, .rename => try nameField(body, &result),
        .delete => {},
        .amount, .remove => {
            const id = try forms.idField(body, "type");
            if (id > shopping.type_id_max) return error.AmountInvalid;
            result.type_id = @intCast(id);
            if (result.do == .amount) {
                const text = (form.value(body, "amount") catch return error.FieldInvalid) orelse return error.FieldInvalid;
                result.quantity = forms.idOf(text) catch return error.AmountInvalid;
                if (result.quantity > shopping.quantity_max) return error.AmountInvalid;
            }
        },
        .paste => result.paste = try forms.textField(body, "paste", paste_buffer),
    }
    assert(result.do == .make or result.list >= 1);
    assert(result.paste.len <= sp.paste_size_max);
    return result;
}

fn nameField(body: []const u8, out: *Form) FormError!void {
    assert(out.name_len == 0);
    var buffer: [sp.name_size_max * 2]u8 = undefined;
    const raw = std.mem.trim(u8, try forms.textField(body, "name", &buffer), " ");
    if (raw.len == 0 or raw.len > sp.name_size_max) return error.NameInvalid;
    if (!std.unicode.utf8ValidateSlice(raw)) return error.NameInvalid;
    for (raw) |byte| if (byte < 0x20 or byte == 0x7f) return error.NameInvalid;
    @memcpy(out.name[0..raw.len], raw);
    out.name_len = @intCast(raw.len);
    assert(out.name_len >= 1);
}

// ---- Words -------------------------------------------------------------------------------

fn head(comptime title: []const u8) []const u8 {
    return "<!doctype html>\n<html lang=\"en\">\n<head>\n<meta charset=\"utf-8\">\n" ++
        "<meta name=\"viewport\" content=\"width=device-width, initial-scale=1\">\n" ++
        html.layout.style_link ++ "<title>" ++ title ++ " - Coalition Connection</title>\n</head>\n<body>\n" ++
        html.layout.nav;
}

const index_head = html.markup(head("Shopping lists") ++ "<h1>Shopping lists</h1>\n");
const list_head = html.markup(head("Shopping list") ++ "<h1>");
const notice_head = html.markup(head("Shopping lists") ++ "<h1>Shopping lists</h1>\n");
const too_long = html.markup(head("Shopping list") ++ "<p>This list has more to show than the page can hold.</p>\n</body>\n</html>\n");
const body_end = html.markup("</body>\n</html>\n");
const no_lists = html.markup("<p>You have no lists yet.</p>\n");
const lists_start = html.markup("<ul>\n");
const lists_end = html.markup("</ul>\n");
const item_start = html.markup("<li>");
const item_end = html.markup("</li>\n");
const link_end = html.markup("</a>");
const make_form = html.markup(std.fmt.comptimePrint(
    \\<h2>A new list</h2>
    \\<form method="post" action="/lists/do"><input type="hidden" name="do" value="make">
    \\<p><label>Name <input name="name" maxlength="{d}" required></label>
    \\<button type="submit">Make it</button></p></form>
    \\<p>You may keep {d} lists of at most {d} things each. Only you see them.</p>
    \\
, .{ sp.name_size_max, sp.lists_max, sp.things_max }));
const title_end = html.markup("</h1>\n");
const list_form_start = html.markup("<form method=\"post\" action=\"/lists/do\"><input type=\"hidden\" name=\"list\"");
const rename_end = html.markup(std.fmt.comptimePrint(
    "><input type=\"hidden\" name=\"do\" value=\"rename\"><label>Rename to <input name=\"name\" maxlength=\"{d}\" required></label> <button type=\"submit\">Rename</button></form>\n",
    .{sp.name_size_max},
));
const copy_end = html.markup(std.fmt.comptimePrint(
    "><input type=\"hidden\" name=\"do\" value=\"copy\"><label>Copy as <input name=\"name\" maxlength=\"{d}\" required></label> <button type=\"submit\">Copy</button></form>\n",
    .{sp.name_size_max},
));
const delete_end = html.markup("><input type=\"hidden\" name=\"do\" value=\"delete\"><button type=\"submit\">Delete this list</button></form>\n");
const paste_end = html.markup(std.fmt.comptimePrint(
    \\><input type="hidden" name="do" value="paste"><h2>Add a pasted list</h2>
    \\<p>A name and an amount on each line, as EVE's Multibuy and inventory copy them. Lines that
    \\name nothing known are shown back.</p>
    \\<p><textarea name="paste" rows="8" cols="50" maxlength="{d}" required></textarea></p>
    \\<p><button type="submit">Add</button></p></form>
    \\
, .{sp.paste_size_max}));
const hide_link = html.markup("<p>Showing everything. <a href=\"?hide=held\">Leave out what you hold</a></p>\n");
const show_link = html.markup("<p>Leaving out what you hold. <a href=\"?\">Show everything</a></p>\n");
const no_things = html.markup("<p>Nothing on this list yet.</p>\n");
const table_start = html.markup(
    \\<table>
    \\<tr><th>Thing</th><th>Wanted</th><th>Held</th><th>Missing</th><th>m³</th><th>Worth</th><th>Change</th><th></th></tr>
    \\
);
const row_start = html.markup("<tr><td>");
const cell = html.markup("</td><td>");
const amount_start = html.markup("</td><td><form method=\"post\" action=\"/lists/do\"><input type=\"hidden\" name=\"do\" value=\"amount\"><input type=\"hidden\" name=\"list\"");
const type_start = html.markup("><input type=\"hidden\" name=\"type\"");
const amount_input = html.markup("><input name=\"amount\" inputmode=\"numeric\" size=\"10\" required");
const amount_end = html.markup("> <button type=\"submit\">Set</button></form></td><td><form method=\"post\" action=\"/lists/do\"><input type=\"hidden\" name=\"do\" value=\"remove\"><input type=\"hidden\" name=\"list\"");
const remove_end = html.markup("><button type=\"submit\">Take off</button></form></td></tr>\n");
const sums_start = html.markup("<tr><th>All</th><td></td><td></td><td></td><td>");
const sums_end = html.markup("</td><td></td><td></td></tr>\n</table>\n");
const missing_start = html.markup("<p>What is missing: ");
const missing_end = html.markup(".</p>\n");
const unknown_note = html.markup("<p>A thing without a price reads no worth, and the sums leave it out.</p>\n");
const multibuy_all = html.markup("<p><label>Everything, for EVE&#39;s Multibuy<br><textarea readonly rows=\"6\" cols=\"40\">");
const multibuy_missing = html.markup("<p><label>What is missing, for EVE&#39;s Multibuy<br><textarea readonly rows=\"6\" cols=\"40\">");
const multibuy_end = html.markup("</textarea></label></p>\n");
const back_lists = html.markup("<p><a href=\"/lists\">Back to your lists</a></p>\n");
const back_list_end = html.markup("</a></p>\n");
const p_start = html.markup("<p>");
const p_end = html.markup("</p>\n");
const lines_start = html.markup("<ul>\n");

// ---- The lists ---------------------------------------------------------------------------

/// Renders `/lists` from the ended read.
pub fn renderIndex(buffer: []u8, job: *const Job) []const u8 {
    assert(buffer.len >= page_size_max);
    assert(job.done and job.failure == null and job.action == .index);
    var writer: Writer = .init(buffer);
    // Fifty names escaped at six bytes a byte and their lines fit in far less.
    comptime assert(index_head.trusted_bytes.len + sp.lists_max * (sp.name_size_max * 6 + 96) + 1024 <= page_size_max);
    writeIndex(&writer, job) catch unreachable;
    return writer.written();
}

fn writeIndex(writer: *Writer, job: *const Job) Error!void {
    assert(writer.len == 0);
    assert(job.lists_count <= sp.lists_max);
    try writer.raw(index_head);
    if (job.lists_count == 0) try writer.raw(no_lists);
    if (job.lists_count > 0) try writer.raw(lists_start);
    for (job.listsSlice()) |*list| {
        var digits: [24]u8 = undefined;
        try writer.raw(item_start);
        try writer.numberedLink(list_prefix, list.id);
        try writer.text(list.nameSlice());
        try writer.raw(link_end);
        try writer.text(fits.print(&digits, ": {d} things", .{list.things}));
        try writer.raw(item_end);
    }
    if (job.lists_count > 0) try writer.raw(lists_end);
    try writer.raw(make_form);
    try writer.raw(body_end);
}

// ---- A list ------------------------------------------------------------------------------

/// Sums of a list: m³ in millionths and worth in cents, of all and of what is missing,
/// and whether a thing had no price.
const Sums = struct {
    volume: u128 = 0,
    worth: u128 = 0,
    missing_volume: u128 = 0,
    missing_worth: u128 = 0,
    unpriced: bool = false,
};

fn missingOf(thing: *const sp.Thing) u64 {
    assert(thing.quantity >= 1);
    const missing = thing.quantity -| thing.held;
    assert(missing <= thing.quantity);
    return missing;
}

fn sumsOf(job: *const Job, hide_held: bool) Sums {
    assert(job.action == .list);
    assert(job.things_count <= sp.things_max);
    var sums: Sums = .{};
    for (job.thingsSlice()) |*thing| {
        const missing = missingOf(thing);
        if (hide_held and missing == 0) continue;
        const volume: u128 = thing.volume orelse 0;
        sums.volume += volume * thing.quantity;
        sums.missing_volume += volume * missing;
        if (thing.price) |price| {
            sums.worth += @as(u128, price) * thing.quantity;
            sums.missing_worth += @as(u128, price) * missing;
        } else sums.unpriced = true;
    }
    // Each sum of at most 500 amounts times a price or a volume fits 128 bits.
    comptime assert(@as(u256, sp.things_max) * shopping.quantity_max * std.math.maxInt(i64) < std.math.maxInt(u128));
    comptime assert(sp.volume_max < std.math.maxInt(i64));
    assert(sums.missing_volume <= sums.volume and sums.missing_worth <= sums.worth);
    return sums;
}

/// Renders `/lists/<id>` from the ended read: `view.list` is the person's.
pub fn renderList(buffer: []u8, job: *const Job, hide_held: bool) []const u8 {
    assert(buffer.len >= page_size_max);
    assert(job.done and job.failure == null and job.action == .list);
    var writer: Writer = .init(buffer);
    writeList(&writer, job, hide_held) catch {
        @memcpy(buffer[0..too_long.trusted_bytes.len], too_long.trusted_bytes);
        return buffer[0..too_long.trusted_bytes.len];
    };
    assert(writer.len > 0);
    return writer.written();
}

fn writeList(writer: *Writer, job: *const Job, hide_held: bool) Error!void {
    const list = job.listOf(job.action.list).?;
    assert(writer.len == 0);
    assert(job.things_count <= sp.things_max);
    try writer.raw(list_head);
    try writer.text(list.nameSlice());
    try writer.raw(title_end);
    if (hide_held) try writer.raw(show_link) else try writer.raw(hide_link);
    if (job.things_count == 0) try writer.raw(no_things);
    if (job.things_count > 0) {
        try writer.raw(table_start);
        for (job.thingsSlice()) |*thing| {
            if (hide_held and missingOf(thing) == 0) continue;
            try writeThing(writer, list.id, thing);
        }
        const sums = sumsOf(job, hide_held);
        try writer.raw(sums_start);
        try writeVolume(writer, sums.volume);
        try writer.raw(cell);
        try writeIsk(writer, sums.worth);
        try writer.raw(sums_end);
        try writer.raw(missing_start);
        try writeVolume(writer, sums.missing_volume);
        try writer.text(", ");
        try writeIsk(writer, sums.missing_worth);
        try writer.raw(missing_end);
        if (sums.unpriced) try writer.raw(unknown_note);
        try writeMultibuy(writer, job);
    }
    try writeListForms(writer, list.id);
    try writer.raw(back_lists);
    try writer.raw(body_end);
}

fn writeThing(writer: *Writer, list: u64, thing: *const sp.Thing) Error!void {
    assert(list >= 1);
    assert(thing.type_id >= 1);
    var digits: [fits.decimalMax(u64)]u8 = undefined;
    try writer.raw(row_start);
    try writeName(writer, thing);
    try writer.raw(cell);
    try writeCount(writer, thing.quantity);
    try writer.raw(cell);
    try writeCount(writer, thing.held);
    try writer.raw(cell);
    try writeCount(writer, missingOf(thing));
    try writer.raw(cell);
    if (thing.volume) |volume| try writeVolume(writer, @as(u128, volume) * thing.quantity) else try writer.text("unknown");
    try writer.raw(cell);
    if (thing.price) |price| try writeIsk(writer, @as(u128, price) * thing.quantity) else try writer.text("no price");
    try writer.raw(amount_start);
    try writer.attribute("value", fits.print(&digits, "{d}", .{list}));
    try writer.raw(type_start);
    try writer.attribute("value", fits.print(&digits, "{d}", .{thing.type_id}));
    try writer.raw(amount_input);
    try writer.attribute("value", fits.print(&digits, "{d}", .{thing.quantity}));
    try writer.raw(amount_end);
    try writer.attribute("value", fits.print(&digits, "{d}", .{list}));
    try writer.raw(type_start);
    try writer.attribute("value", fits.print(&digits, "{d}", .{thing.type_id}));
    try writer.raw(remove_end);
}

/// A thing's name, or its type ID when the static data lost it.
fn writeName(writer: *Writer, thing: *const sp.Thing) Error!void {
    assert(thing.type_id >= 1);
    assert(writer.len > 0);
    if (thing.name_len > 0) return writer.text(thing.nameSlice());
    var digits: [32]u8 = undefined;
    try writer.text(fits.print(&digits, "Type {d}", .{thing.type_id}));
}

fn writeListForms(writer: *Writer, list: u64) Error!void {
    assert(list >= 1);
    assert(writer.len > 0);
    var digits: [fits.decimalMax(u64)]u8 = undefined;
    const id = fits.print(&digits, "{d}", .{list});
    try writer.raw(list_form_start);
    try writer.attribute("value", id);
    try writer.raw(paste_end);
    inline for (.{ rename_end, copy_end, delete_end }) |end| {
        try writer.raw(p_start);
        try writer.raw(list_form_start);
        try writer.attribute("value", id);
        try writer.raw(end);
        try writer.raw(p_end);
    }
}

/// The list twice as lines of a name, a tab and an amount, as EVE's Multibuy takes them:
/// once for everything, once for what is missing. No script: select and copy.
fn writeMultibuy(writer: *Writer, job: *const Job) Error!void {
    assert(job.things_count > 0);
    assert(writer.len > 0);
    inline for ([2]bool{ false, true }) |missing_only| {
        try writer.raw(if (missing_only) multibuy_missing else multibuy_all);
        for (job.thingsSlice()) |*thing| {
            const amount = if (missing_only) missingOf(thing) else thing.quantity;
            if (amount == 0 or thing.name_len == 0) continue;
            var buffer: [32]u8 = undefined;
            try writer.text(thing.nameSlice());
            try writer.text(fits.print(&buffer, "\t{d}\n", .{amount}));
        }
        try writer.raw(multibuy_end);
    }
}

/// A whole number with a comma every three digits.
fn writeCount(writer: *Writer, value: u128) Error!void {
    assert(writer.len > 0);
    var digits: [fits.decimalMax(u128)]u8 = undefined;
    const plain = fits.print(&digits, "{d}", .{value});
    var grouped: [fits.decimalMax(u128) * 2]u8 = undefined;
    var len: u32 = 0;
    for (plain, 0..) |digit, index| {
        if (index > 0 and (plain.len - index) % 3 == 0) {
            grouped[len] = ',';
            len += 1;
        }
        grouped[len] = digit;
        len += 1;
    }
    assert(len >= plain.len);
    try writer.text(grouped[0..len]);
}

fn writeHundredths(writer: *Writer, value: u128) Error!void {
    assert(writer.len > 0);
    try writeCount(writer, value / 100);
    var buffer: [4]u8 = undefined;
    const decimals = fits.print(&buffer, ".{d:0>2}", .{@as(u7, @intCast(value % 100))});
    assert(decimals.len == 3);
    try writer.text(decimals);
}

fn writeIsk(writer: *Writer, cents: u128) Error!void {
    assert(writer.len > 0);
    try writeHundredths(writer, cents);
    try writer.text(" ISK");
}

/// Millionths of a m³ as m³ with two decimals, rounded up so a size is never shown as 0,
/// as the Build page writes them.
fn writeVolume(writer: *Writer, micro: u128) Error!void {
    assert(writer.len > 0);
    const hundredths = micro / 10_000 + @intFromBool(micro % 10_000 != 0);
    assert(hundredths >= micro / 10_000);
    try writeHundredths(writer, hundredths);
    try writer.text(" m³");
}

// ---- What a form did ---------------------------------------------------------------------

/// Renders what the form's ended job did.
pub fn renderNotice(buffer: []u8, job: *const Job) []const u8 {
    assert(buffer.len >= notice_size_max);
    assert(job.done and job.failure == null);
    var writer: Writer = .init(buffer);
    writeNotice(&writer, job) catch {
        @memcpy(buffer[0..too_long.trusted_bytes.len], too_long.trusted_bytes);
        return buffer[0..too_long.trusted_bytes.len];
    };
    assert(writer.len > 0);
    return writer.written();
}

fn writeNotice(writer: *Writer, job: *const Job) Error!void {
    assert(writer.len == 0);
    assert(job.action != .index and job.action != .list);
    try writer.raw(notice_head);
    try writer.raw(p_start);
    try writer.text(noticeText(job));
    if (job.name_len > 0 and job.number != null and job.number.? > 0) {
        try writer.text(" Name: ");
        try writer.text(job.nameSlice());
    }
    try writer.raw(p_end);
    if (job.action == .paste and job.added != null and job.added.?.refusal == null) try writeLines(writer, job);
    if (job.action == .add and job.added != null and job.unmatched.count() > 0) {
        var digits: [96]u8 = undefined;
        try writer.raw(p_start);
        try writer.text(fits.print(&digits, "{d} things aren't known to the static data and weren't added.", .{job.unmatched.count()}));
        try writer.raw(p_end);
    }
    const back = backOf(job);
    if (back) |list| {
        try writer.raw(p_start);
        try writer.numberedLink(list_prefix, list);
        try writer.text("Back to the list");
        try writer.raw(back_list_end);
    }
    try writer.raw(back_lists);
    try writer.raw(body_end);
}

/// The list a notice leads back to: the one the form changed or made, if it is there.
fn backOf(job: *const Job) ?u64 {
    assert(job.done);
    const number = job.number orelse 0;
    const list: u64 = switch (job.action) {
        .index, .list, .delete => return null,
        .make, .copy => return if (number > 0) @intCast(number) else null,
        .rename => |r| r.list,
        .amount => |a| a.list,
        .remove => |r| r.list,
        .paste => |p| p.list,
        .add => |a| a.list,
    };
    assert(list >= 1);
    if (job.added) |added| if (added.refusal == .not_owner) return null;
    return if (job.number == 0) null else list;
}

fn noticeText(job: *const Job) []const u8 {
    assert(job.done and job.failure == null);
    assert(job.added != null or (job.action != .paste and job.action != .add));
    const number = job.number orelse 0;
    const gone = "That list isn't yours, or it was deleted.";
    const full = std.fmt.comptimePrint("You keep {d} lists, the most one person may: delete one first.", .{sp.lists_max});
    return switch (job.action) {
        .index, .list => unreachable, // Their reads are written, never told.
        .make => if (number > 0) "Made the list." else full,
        .copy => if (number > 0) "Copied the list." else if (number == -1) full else gone,
        .rename => if (number == 1) "Renamed the list." else gone,
        .delete => if (number == 1) "Deleted the list." else gone,
        .amount => if (number == 1) "Changed the amount." else "That thing isn't on the list, or the list isn't yours.",
        .remove => if (number == 1) "Took it off the list." else "That thing isn't on the list, or the list isn't yours.",
        .paste, .add => addedText(job.added.?),
    };
}

fn addedText(added: sp.Added) []const u8 {
    assert(added.after >= -2);
    assert(added.refusal == null or added.put == 0);
    const refusal = added.refusal orelse return if (added.put == 0) "Nothing was added." else "Added to the list.";
    return switch (refusal) {
        .not_owner => "That list isn't yours, or it was deleted.",
        .too_much => std.fmt.comptimePrint(
            "Nothing was added: the list would hold more than {d} things, or an amount past {d}.",
            .{ sp.things_max, shopping.quantity_max },
        ),
    };
}

/// A paste's lines that weren't added: those that can't be read, and those that name
/// nothing known, each by its number and its text.
fn writeLines(writer: *Writer, job: *const Job) Error!void {
    assert(job.action == .paste);
    assert(job.paste.count <= sp.adds_max);
    var unreadable: u32 = 0;
    for (job.paste.slice()) |*line| unreadable += @intFromBool(!line.readable());
    if (unreadable > 0) {
        try writer.raw(html.markup("<p>These lines couldn't be read: a name and then an amount, as EVE copies them.</p>\n"));
        try writer.raw(lines_start);
        for (job.paste.slice()) |*line| if (!line.readable()) try writeLine(writer, job, line);
        try writer.raw(lists_end);
    }
    if (job.unmatched.count() > 0) {
        try writer.raw(html.markup("<p>These lines name nothing known, and weren't added:</p>\n"));
        try writer.raw(lines_start);
        for (0..job.sent_count) |place| {
            if (job.unmatched.isSet(place)) try writeLine(writer, job, job.sentLine(@intCast(place)));
        }
        try writer.raw(lists_end);
    }
}

fn writeLine(writer: *Writer, job: *const Job, line: *const paste_mod.Line) Error!void {
    assert(line.number >= 1);
    assert(job.action == .paste);
    var digits: [24]u8 = undefined;
    try writer.raw(item_start);
    try writer.text(fits.print(&digits, "Line {d}: ", .{line.number}));
    try writer.text(job.paste.nameOf(job.textSlice(), line));
    try writer.raw(item_end);
}

// ---- Tests -------------------------------------------------------------------------------

const testing = std.testing;

test "lists page: only its own paths are its targets, and a view is read strictly" {
    try testing.expectEqual(Target.lists, targetOf("/lists").?);
    try testing.expectEqual(Target.lists, targetOf("/lists?x=1").?);
    try testing.expectEqual(Target.do, targetOf("/lists/do").?);
    try testing.expectEqual(Target.list, targetOf("/lists/12?hide=held").?);
    for ([_][]const u8{ "/lists/", "/lists/0", "/lists/x", "/lists/1/2", "/listsx", "/lists/-1", "/list" }) |target| {
        try testing.expect(targetOf(target) == null);
    }
    try testing.expectEqual(View{ .list = 12, .hide_held = true }, try viewOf("/lists/12?hide=held"));
    try testing.expectEqual(View{ .list = 12, .hide_held = false }, try viewOf("/lists/12"));
    try testing.expectError(error.QueryInvalid, viewOf("/lists/12?hide=all"));
}

test "lists page: each form is read by name, and its fields checked" {
    var paste: [sp.paste_size_max]u8 = undefined;
    const made = try parseForm("do=make&name=+Rorqual+fuel+", &paste);
    try testing.expectEqualStrings("Rorqual fuel", made.nameSlice());
    const amount = try parseForm("do=amount&list=3&type=34&amount=1000", &paste);
    try testing.expectEqual(@as(u64, 1000), amount.action().amount.quantity);
    const pasted = try parseForm("do=paste&list=3&paste=Tritanium%0910%0D%0APyerite+x+3", &paste);
    try testing.expectEqualStrings("Tritanium\t10\r\nPyerite x 3", pasted.action().paste.text);
    try testing.expectError(error.NameInvalid, parseForm("do=make&name=+", &paste));
    try testing.expectError(error.NameInvalid, parseForm("do=make&name=a%09b", &paste));
    try testing.expectError(error.AmountInvalid, parseForm("do=amount&list=3&type=34&amount=0", &paste));
    try testing.expectError(error.AmountInvalid, parseForm("do=amount&list=3&type=34&amount=1000000000001", &paste));
    try testing.expectError(error.AmountInvalid, parseForm("do=remove&list=3&type=2147483648", &paste));
    try testing.expectError(error.FieldInvalid, parseForm("do=delete", &paste));
    try testing.expectError(error.ChoiceInvalid, parseForm("do=drop&list=3", &paste));
}

fn testThing(job: *Job, type_id: u32, name: []const u8, quantity: u64, held: u64, volume: ?u64, price: ?u64) void {
    const thing = &job.things[job.things_count];
    thing.* = .{ .type_id = type_id, .quantity = quantity, .held = held, .volume = volume, .price = price, .name_len = @intCast(name.len), .name = undefined };
    @memcpy(thing.name[0..name.len], name);
    job.things_count += 1;
}

test "lists page: a list's sums, its switch, Multibuy and its forms, none nested" {
    const job = try testing.allocator.create(Job);
    defer testing.allocator.destroy(job);
    try job.init(5, .{ .list = 3 });
    job.lists[0] = .{ .id = 3, .things = 2, .name_len = 7, .name = undefined };
    @memcpy(job.lists[0].name[0..7], "<Fuel&>");
    job.lists_count = 1;
    testThing(job, 34, "Tritanium", 1000, 600, 10_000, 450);
    testThing(job, 99, "Odd<i>", 2, 5, null, null);
    job.done = true;
    const buffer = try testing.allocator.alloc(u8, page_size_max);
    defer testing.allocator.free(buffer);
    const page = renderList(buffer, job, false);
    try testing.expect(std.mem.find(u8, page, "&lt;Fuel&amp;&gt;") != null);
    try testing.expect(std.mem.find(u8, page, "<td>Tritanium</td><td>1,000</td><td>600</td><td>400</td><td>10.00 m³</td><td>4,500.00 ISK</td>") != null);
    try testing.expect(std.mem.find(u8, page, "Odd&lt;i&gt;</td><td>2</td><td>5</td><td>0</td><td>unknown</td><td>no price") != null);
    try testing.expect(std.mem.find(u8, page, "What is missing: 4.00 m³, 1,800.00 ISK.") != null);
    try testing.expect(std.mem.find(u8, page, "Tritanium\t1000\nOdd&lt;i&gt;\t2\n</textarea>") != null);
    try testing.expect(std.mem.find(u8, page, "Multibuy<br><textarea readonly rows=\"6\" cols=\"40\">Tritanium\t400\n</textarea>") != null);
    try testing.expect(std.mem.find(u8, page, "the sums leave it out") != null);
    try testing.expect(!html.layout.formsNest(page));
    try testing.expect(std.mem.find(u8, page, html.layout.nav) != null);
    const hidden = renderList(buffer, job, true);
    try testing.expect(std.mem.find(u8, hidden, "Odd&lt;i&gt;</td>") == null);
    try testing.expect(std.mem.find(u8, hidden, "<a href=\"?\">Show everything</a>") != null);
}

test "lists page: the lists, and a paste's notice shows back every line it didn't use" {
    const job = try testing.allocator.create(Job);
    defer testing.allocator.destroy(job);
    const buffer = try testing.allocator.alloc(u8, page_size_max);
    defer testing.allocator.free(buffer);
    try job.init(5, .index);
    job.done = true;
    try testing.expect(std.mem.find(u8, renderIndex(buffer, job), "You have no lists yet.") != null);
    job.lists[0] = .{ .id = 3, .things = 2, .name_len = 4, .name = undefined };
    @memcpy(job.lists[0].name[0..4], "Fuel");
    job.lists_count = 1;
    try testing.expect(std.mem.find(u8, renderIndex(buffer, job), "<li><a href=\"/lists/3\">Fuel</a>: 2 things</li>") != null);
    try job.init(5, .{ .paste = .{ .list = 3, .text = "Tritanium\t10\nbad\t1.5\nNo<thing> 4\n" } });
    var names: [shopping.names_size_max]u8 = undefined;
    _ = try shopping.addNamedParameters(5, 3, job.textSlice(), &job.paste, &names, &job.amounts, &job.sent, &job.sent_count);
    job.unmatched.set(1);
    job.added = .{ .after = 1, .put = 1, .refusal = null };
    job.done = true;
    const notice = renderNotice(buffer, job);
    try testing.expect(std.mem.find(u8, notice, "Added to the list.") != null);
    try testing.expect(std.mem.find(u8, notice, "<li>Line 2: bad</li>") != null);
    try testing.expect(std.mem.find(u8, notice, "<li>Line 3: No&lt;thing&gt;</li>") != null);
    try testing.expect(std.mem.find(u8, notice, "<a href=\"/lists/3\">Back to the list</a>") != null);
    job.added = .{ .after = -2, .put = 0, .refusal = .not_owner };
    const refused = renderNotice(buffer, job);
    try testing.expect(std.mem.find(u8, refused, "That list isn&#39;t yours") != null);
    try testing.expect(std.mem.find(u8, refused, "Line 3") == null);
    try testing.expect(std.mem.find(u8, refused, "Back to the list") == null);
}
