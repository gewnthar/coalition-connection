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
const book_type = @import("../industry/book.zig");
const by_hand = @import("../industry/by_hand.zig");
const cost = @import("../industry/cost.zig");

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

/// `pick` carries things from another page and answers a choice of list; `add` puts them
/// on the list chosen.
pub const Do = enum(u8) { make, copy, rename, delete, amount, remove, paste, pick, add, runs, invent };

/// The most runs one form asks materials for, and the most tries or successes of an
/// invention. Reason: far past any job a pilot starts, and every amount stays in 64 bits.
pub const runs_max: u32 = 1_000_000;
pub const tries_max: u32 = 100_000;

/// What the choice of list says about where its things came from: a blueprint's runs
/// beyond a copy's runs left, or an invention's tries.
pub const Note = struct {
    runs: u32 = 0,
    /// A copy's runs left, or 0 for an original.
    left: u32 = 0,
    tries: u32 = 0,
    decryptor: u32 = 0,
};

/// Bytes of a form's `things`: each thing's type, a dash, its amount and a dot. Only
/// digits, dashes and dots, so a browser sends them as they are.
pub const things_size_max: u32 = sp.adds_max * (std.fmt.count("{d}-{d}.", .{ shopping.type_id_max, shopping.quantity_max }));

pub const Form = struct {
    do: Do,
    list: u64 = 0,
    type_id: u32 = 0,
    quantity: u64 = 0,
    name_len: u8 = 0,
    name: [sp.name_size_max]u8 = undefined,
    /// The pasted text, decoded into the caller's buffer.
    paste: []const u8 = "",
    /// A pick's or an add's things.
    wants_count: u16 = 0,
    wants: [sp.adds_max]shopping.Want = undefined,
    /// A blueprint's runs: the thing it makes and its material efficiency.
    product: u32 = 0,
    material: u8 = 0,
    /// An invention's chance in parts per million, how many, and whether they are
    /// successes rather than tries; its things are those of one try.
    ppm: u32 = 0,
    count: u32 = 0,
    successes: bool = false,
    note: Note = .{},

    pub fn nameSlice(f: *const Form) []const u8 {
        assert(f.name_len <= f.name.len);
        assert(f.do == .make or f.do == .copy or f.do == .rename);
        return f.name[0..f.name_len];
    }

    /// The job's action for this form. Its slices point into `f` and the paste buffer.
    pub fn action(f: *const Form) sp.Action {
        assert(f.list >= 1 or f.do == .make or f.do == .pick);
        assert(f.type_id >= 1 or (f.do != .amount and f.do != .remove));
        assert(f.wants_count >= 1 or (f.do != .pick and f.do != .add));
        assert(f.do != .runs and f.do != .invent);
        return switch (f.do) {
            .make => .{ .make = f.nameSlice() },
            .copy => .{ .copy = .{ .list = f.list, .name = f.nameSlice() } },
            .rename => .{ .rename = .{ .list = f.list, .name = f.nameSlice() } },
            .delete => .{ .delete = f.list },
            .amount => .{ .amount = .{ .list = f.list, .type_id = f.type_id, .quantity = f.quantity } },
            .remove => .{ .remove = .{ .list = f.list, .type_id = f.type_id } },
            .paste => .{ .paste = .{ .list = f.list, .text = f.paste } },
            .pick => .{ .pick = f.wants[0..f.wants_count] },
            .add => .{ .add = .{ .list = f.list, .wants = f.wants[0..f.wants_count] } },
            // `expand` makes these a pick before any job is asked.
            .runs, .invent => unreachable,
        };
    }
};

pub const FormError = forms.FormError || error{
    /// A list's name that is empty, too long or holds a control byte.
    NameInvalid,
    /// An amount of 0, past the limit or not plain digits; a type ID past int4.
    AmountInvalid,
    /// Things that are none, too many, or not each a type, a dash and an amount.
    ThingsInvalid,
};

/// The form `body` holds: `do`, then the fields that form names. Others are ignored. A
/// paste is decoded into `paste_buffer`. Parsed in place: a form is some 8 KiB.
pub fn parseForm(body: []const u8, paste_buffer: *[sp.paste_size_max]u8, result: *Form) FormError!void {
    assert(body.len <= constants.http_request_size_max);
    result.* = .{ .do = try forms.choiceField(Do, body, "do") };
    if (result.do == .runs or result.do == .invent) {
        try parseMaking(body, result);
        return;
    }
    if (result.do != .make and result.do != .pick) result.list = try forms.idField(body, "list");
    switch (result.do) {
        .make, .copy, .rename => try nameField(body, result),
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
        .runs, .invent => unreachable,
        .pick, .add => {
            var buffer: [things_size_max]u8 = undefined;
            const text = forms.textField(body, "things", &buffer) catch return error.ThingsInvalid;
            result.wants_count = try parseThings(text, &result.wants);
        },
    }
    assert(result.do == .make or result.do == .pick or result.list >= 1);
    assert(result.paste.len <= sp.paste_size_max);
}

/// A blueprint's runs (`product`, `me`, `runs`, `left`) or an invention's tries or
/// successes (`things` for one try, `ppm`, `count`, `by`, `decryptor`).
fn parseMaking(body: []const u8, out: *Form) FormError!void {
    assert(out.do == .runs or out.do == .invent);
    assert(out.wants_count == 0);
    if (out.do == .runs) {
        const product = try forms.idField(body, "product");
        if (product > shopping.type_id_max) return error.AmountInvalid;
        out.product = @intCast(product);
        out.material = @intCast(try numberField(body, "me", cost.efficiency_max));
        out.note.runs = @intCast(try numberField(body, "runs", runs_max));
        out.note.left = @intCast(try numberField(body, "left", std.math.maxInt(i32)));
        if (out.note.runs == 0) return error.AmountInvalid;
    } else {
        var buffer: [things_size_max]u8 = undefined;
        const text = forms.textField(body, "things", &buffer) catch return error.ThingsInvalid;
        out.wants_count = try parseThings(text, &out.wants);
        out.ppm = @intCast(try numberField(body, "ppm", 1_000_000));
        out.count = @intCast(try numberField(body, "count", tries_max));
        out.note.decryptor = @intCast(try numberField(body, "decryptor", shopping.type_id_max));
        const by = (form.value(body, "by") catch return error.FieldInvalid) orelse return error.FieldInvalid;
        out.successes = std.mem.eql(u8, by, "successes");
        if (!out.successes and !std.mem.eql(u8, by, "tries")) return error.FieldInvalid;
        if (out.ppm == 0 or out.count == 0) return error.AmountInvalid;
        if (out.note.decryptor != 0 and by_hand.decryptorOf(out.note.decryptor) == null) return error.ThingsInvalid;
    }
    assert(out.do != .runs or out.note.runs >= 1);
    assert(out.do != .invent or out.wants_count >= 1);
}

/// A field of plain digits, 0 allowed, at most `max`.
fn numberField(body: []const u8, comptime name: []const u8, max: u64) FormError!u64 {
    assert(max >= 1 and max <= std.math.maxInt(i64));
    const text = (form.value(body, name) catch return error.FieldInvalid) orelse return error.FieldInvalid;
    if (text.len == 0 or text.len > 19) return error.AmountInvalid;
    for (text) |byte| if (!std.ascii.isDigit(byte)) return error.AmountInvalid;
    const value = std.fmt.parseUnsigned(u64, text, 10) catch return error.AmountInvalid;
    if (value > max) return error.AmountInvalid;
    assert(value <= max);
    return value;
}

pub const ExpandError = error{
    /// The book isn't filled yet, or makes nothing of the product.
    RecipeUnknown,
    /// An amount past what a list takes, or more things than one add.
    AmountInvalid,
};

/// Makes a blueprint's runs or an invention's tries the pick of their things: the
/// materials at the blueprint's efficiency from `book`, or each try's things, and a
/// decryptor for each, times the tries. Any other form is left as it is.
pub fn expand(f: *Form, book: ?*const book_type.Book) ExpandError!void {
    assert(f.wants_count <= sp.adds_max);
    if (f.do == .runs) try expandRuns(f, book orelse return error.RecipeUnknown);
    if (f.do == .invent) try expandTries(f);
    assert(f.do != .runs and f.do != .invent);
}

fn expandRuns(f: *Form, book: *const book_type.Book) ExpandError!void {
    assert(f.do == .runs and f.note.runs >= 1);
    assert(f.material <= cost.efficiency_max);
    const recipe = book.recipeOf(f.product) orelse return error.RecipeUnknown;
    if (recipe.activity == .planet) return error.RecipeUnknown;
    const inputs = book.inputsOf(recipe);
    if (inputs.len > sp.adds_max) return error.AmountInvalid;
    var count: u16 = 0;
    for (inputs) |input| {
        const amount = cost.materialAmount(f.note.runs, input.quantity, .{ .efficiency = f.material }) catch
            return error.AmountInvalid;
        if (amount == 0) continue;
        if (amount > shopping.quantity_max or input.type_id > shopping.type_id_max) return error.AmountInvalid;
        f.wants[count] = .{ .type_id = input.type_id, .quantity = amount };
        count += 1;
    }
    if (count == 0) return error.RecipeUnknown;
    f.wants_count = count;
    f.do = .pick;
}

fn expandTries(f: *Form) ExpandError!void {
    assert(f.do == .invent and f.wants_count >= 1);
    assert(f.ppm >= 1 and f.ppm <= 1_000_000 and f.count >= 1);
    var ppm: u64 = f.ppm;
    if (by_hand.decryptorOf(f.note.decryptor)) |decryptor| {
        ppm = @min(1_000_000, @max(1, ppm * decryptor.chance_bp / by_hand.whole_bp));
    }
    // Successes at the chance: the tries they take on average, rounded up.
    const tries: u64 = if (f.successes) (@as(u64, f.count) * 1_000_000 + ppm - 1) / ppm else f.count;
    if (tries > std.math.maxInt(u32)) return error.AmountInvalid;
    for (f.wants[0..f.wants_count]) |*want| {
        want.quantity = std.math.mul(u64, want.quantity, tries) catch return error.AmountInvalid;
        if (want.quantity > shopping.quantity_max) return error.AmountInvalid;
    }
    if (f.note.decryptor != 0) {
        if (f.wants_count == sp.adds_max or tries > shopping.quantity_max) return error.AmountInvalid;
        f.wants[f.wants_count] = .{ .type_id = f.note.decryptor, .quantity = tries };
        f.wants_count += 1;
    }
    f.note.tries = @intCast(tries);
    f.do = .pick;
}

/// Reads `text`, things as `writeThings` writes them, into `out`; answers how many. The
/// same type twice adds up when it is put.
pub fn parseThings(text: []const u8, out: *[sp.adds_max]shopping.Want) error{ThingsInvalid}!u16 {
    assert(out.len == sp.adds_max);
    if (text.len == 0 or text.len > things_size_max) return error.ThingsInvalid;
    var count: u16 = 0;
    var entries = std.mem.splitScalar(u8, if (text[text.len - 1] == '.') text[0 .. text.len - 1] else text, '.');
    // Each entry takes at least two bytes, so the loop ends within the text.
    while (entries.next()) |entry| {
        if (count == sp.adds_max) return error.ThingsInvalid;
        const dash = std.mem.findScalar(u8, entry, '-') orelse return error.ThingsInvalid;
        const type_id = forms.idOf(entry[0..dash]) catch return error.ThingsInvalid;
        const quantity = forms.idOf(entry[dash + 1 ..]) catch return error.ThingsInvalid;
        if (type_id > shopping.type_id_max or quantity > shopping.quantity_max) return error.ThingsInvalid;
        out[count] = .{ .type_id = @intCast(type_id), .quantity = quantity };
        count += 1;
    }
    assert(count >= 1 and count <= sp.adds_max);
    assert(out[count - 1].quantity >= 1);
    return count;
}

/// Writes `wants` as a form's `things` into `out`: `<type>-<amount>.` each.
pub fn writeThings(wants: []const shopping.Want, out: *[things_size_max]u8) []const u8 {
    assert(wants.len <= sp.adds_max);
    var len: u32 = 0;
    for (wants) |want| {
        assert(want.type_id >= 1 and want.type_id <= shopping.type_id_max);
        assert(want.quantity >= 1 and want.quantity <= shopping.quantity_max);
        // Each entry fits its share of the buffer, as things_size_max counts it.
        comptime assert(sp.adds_max * std.fmt.count("{d}-{d}.", .{ shopping.type_id_max, shopping.quantity_max }) <= things_size_max);
        const printed = std.fmt.bufPrint(out[len..], "{d}-{d}.", .{ want.type_id, want.quantity }) catch unreachable;
        len += @intCast(printed.len);
    }
    assert(len <= things_size_max);
    return out[0..len];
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
        try writeHauling(writer, &sums);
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
pub fn writeCount(writer: *Writer, value: u128) Error!void {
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

const hauling_head = html.markup("<h3>Hauling</h3>\n<p>To copy into a hauler&#39;s form: m³ rounded up to whole, and worth in whole ISK, as the sums above read.</p>\n");
const hauling_row = html.markup("<p><label>m³ <input readonly size=\"14\"");
const hauling_worth = html.markup("></label> <label>Worth, ISK <input readonly size=\"18\"");
const hauling_row_end = html.markup("></label></p>\n");
const hauling_links = html.markup(
    \\<p>Haulers: <a href="https://red-frog.org" rel="noreferrer">Red Frog Freight</a> and
    \\<a href="https://www.pushx.net" rel="noreferrer">PushX</a>. These are only links: the app
    \\sends them nothing.</p>
    \\
);
const over_start = html.markup("<p class=\"note\">");
const over_end = html.markup(std.fmt.comptimePrint(": a high-sec contract there takes at most {d} m³ and {d} ISK of collateral, as its site gave them on 2026-12-31.</p>\n", .{ by_hand.red_frog_highsec_m3, by_hand.red_frog_highsec_collateral_isk }));

/// The sums of m³ and worth ready to copy, for everything and for what is missing, beside
/// links to the haulers, and a note where either is over Red Frog's limits.
fn writeHauling(writer: *Writer, sums: *const Sums) Error!void {
    assert(sums.missing_volume <= sums.volume and sums.missing_worth <= sums.worth);
    assert(writer.len > 0);
    try writer.raw(hauling_head);
    inline for (.{ "Everything", "What is missing" }, .{ false, true }) |label, missing| {
        const micro = if (missing) sums.missing_volume else sums.volume;
        const cents = if (missing) sums.missing_worth else sums.worth;
        // Rounded up, so a hauler is never told less than there is.
        const m3 = micro / 1_000_000 + @intFromBool(micro % 1_000_000 != 0);
        const isk = cents / 100 + @intFromBool(cents % 100 != 0);
        var digits: [48]u8 = undefined;
        try writer.raw(html.markup("<p>" ++ label ++ ":</p>\n"));
        try writer.raw(hauling_row);
        try writer.attribute("value", fits.print(&digits, "{d}", .{m3}));
        try writer.raw(hauling_worth);
        try writer.attribute("value", fits.print(&digits, "{d}", .{isk}));
        try writer.raw(hauling_row_end);
        const over_m3 = m3 > by_hand.red_frog_highsec_m3;
        const over_isk = isk > by_hand.red_frog_highsec_collateral_isk;
        if (over_m3 or over_isk) {
            try writer.raw(over_start);
            try writer.text(label);
            try writer.text(if (over_m3 and over_isk) " is over Red Frog's limits in m³ and in worth" else if (over_m3) " is over Red Frog's limit in m³" else " is over Red Frog's limit in worth");
            try writer.raw(over_end);
        }
    }
    try writer.raw(hauling_links);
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
// ---- Things from another page -------------------------------------------------------

const pick_head = html.markup(head("Add to a shopping list") ++ "<h1>Add to a shopping list</h1>\n");
const pick_none = html.markup("<p>You have no lists yet. <a href=\"/lists\">Make one</a>, then come back and add again.</p>\n");
const pick_start = html.markup("<form method=\"post\" action=\"/lists/do\"><input type=\"hidden\" name=\"do\" value=\"add\"><input type=\"hidden\" name=\"things\"");
const pick_select = html.markup("><p><label>List <select name=\"list\" required>\n");
const option_start = html.markup("<option");
const option_middle = html.markup(">");
const option_end = html.markup("</option>\n");
const pick_end = html.markup("</select></label> <button type=\"submit\">Add</button></p></form>\n");
/// What another page writes to send things here: the form's start, then `things`.
const send_start = html.markup("<form method=\"post\" action=\"/lists/do\"><input type=\"hidden\" name=\"do\" value=\"pick\"><input type=\"hidden\" name=\"things\"");
const send_middle = html.markup("><button type=\"submit\">");
const send_end = html.markup("</button></form>\n");

const send_too_long = html.markup("<p>These are too many to send to a list at once: paste the Multibuy box into a list instead.</p>\n");
/// The most bytes of things a sending form carries. Reason: the whole request, headers
/// included, must fit `http_request_size_max`.
pub const send_size_max: u32 = 12 * 1024;

comptime {
    assert(send_size_max + 2048 <= constants.http_request_size_max);
}

/// Writes a form that sends `wants` to be added to a list the person then picks, with the
/// button's words `label`, or says they are too many. It is a form of its own: write it
/// outside any other.
pub fn writeSendForm(writer: *Writer, comptime label: []const u8, wants: []const shopping.Want) Error!void {
    assert(wants.len >= 1);
    assert(writer.context == .text);
    if (wants.len > sp.adds_max) return writer.raw(send_too_long);
    var buffer: [things_size_max]u8 = undefined;
    const things = writeThings(wants, &buffer);
    if (things.len > send_size_max) return writer.raw(send_too_long);
    try writer.raw(send_start);
    try writer.attribute("value", things);
    try writer.raw(send_middle);
    try writer.raw(html.markup(label));
    try writer.raw(send_end);
}

/// Renders the choice of list for things another page sent.
pub fn renderPick(buffer: []u8, job: *const Job, note: *const Note) []const u8 {
    assert(buffer.len >= notice_size_max);
    assert(job.done and job.failure == null and job.action == .pick);
    var writer: Writer = .init(buffer);
    // Fifty escaped names and the things fit.
    comptime assert(pick_head.trusted_bytes.len + sp.lists_max * (sp.name_size_max * 6 + 64) + things_size_max + 1024 <= notice_size_max);
    writePick(&writer, job, note) catch unreachable;
    return writer.written();
}

fn writePick(writer: *Writer, job: *const Job, note: *const Note) Error!void {
    assert(writer.len == 0);
    assert(job.wants_count >= 1);
    var digits: [128]u8 = undefined;
    try writer.raw(pick_head);
    try writer.raw(p_start);
    try writer.text(fits.print(&digits, "{d} things to add. The same thing twice adds up.", .{job.wants_count}));
    try writer.raw(p_end);
    try writeNote(writer, note);
    if (job.lists_count == 0) {
        try writer.raw(pick_none);
        return writer.raw(body_end);
    }
    var things: [things_size_max]u8 = undefined;
    try writer.raw(pick_start);
    try writer.attribute("value", writeThings(job.wantsSlice(), &things));
    try writer.raw(pick_select);
    for (job.listsSlice()) |*list| {
        try writer.raw(option_start);
        try writer.attribute("value", fits.print(&digits, "{d}", .{list.id}));
        try writer.raw(option_middle);
        try writer.text(list.nameSlice());
        try writer.text(fits.print(&digits, " ({d} things)", .{list.things}));
        try writer.raw(option_end);
    }
    try writer.raw(pick_end);
    try writer.raw(body_end);
}

/// Where the things came from: a blueprint's runs, and whether the copy has that many
/// left; or an invention's tries, with a decryptor for each.
fn writeNote(writer: *Writer, note: *const Note) Error!void {
    assert(writer.context == .text);
    assert(note.runs == 0 or note.tries == 0);
    var digits: [160]u8 = undefined;
    if (note.runs > 0) {
        try writer.raw(p_start);
        try writer.text(fits.print(&digits, "The materials for {d} runs, at the blueprint's material efficiency, with no structure's saving.", .{note.runs}));
        if (note.left > 0 and note.runs > note.left) {
            try writer.text(fits.print(&digits, " Note: this copy has only {d} runs left.", .{note.left}));
        }
        try writer.raw(p_end);
    }
    if (note.tries > 0) {
        try writer.raw(p_start);
        try writer.text(fits.print(&digits, "What {d} tries at inventing take", .{note.tries}));
        try writer.text(if (note.decryptor != 0) ", with a decryptor for each." else ".");
        try writer.raw(p_end);
    }
}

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
        .index, .list, .pick, .delete => return null,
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
        .index, .list, .pick => unreachable, // Their reads are written, never told.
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

/// Whether `body` is refused, parsed into a form of the test's own.
fn refuses(body: []const u8, paste_buffer: *[sp.paste_size_max]u8) FormError!void {
    assert(body.len > 0);
    var parsed: Form = undefined;
    try parseForm(body, paste_buffer, &parsed);
    assert(parsed.do != .runs or parsed.note.runs >= 1);
}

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
    var made_form: Form = undefined;
    try parseForm("do=make&name=+Rorqual+fuel+", &paste, &made_form);
    const made = &made_form;
    try testing.expectEqualStrings("Rorqual fuel", made.nameSlice());
    var amount_form: Form = undefined;
    try parseForm("do=amount&list=3&type=34&amount=1000", &paste, &amount_form);
    const amount = &amount_form;
    try testing.expectEqual(@as(u64, 1000), amount.action().amount.quantity);
    var pasted_form: Form = undefined;
    try parseForm("do=paste&list=3&paste=Tritanium%0910%0D%0APyerite+x+3", &paste, &pasted_form);
    const pasted = &pasted_form;
    try testing.expectEqualStrings("Tritanium\t10\r\nPyerite x 3", pasted.action().paste.text);
    try testing.expectError(error.NameInvalid, refuses("do=make&name=+", &paste));
    try testing.expectError(error.NameInvalid, refuses("do=make&name=a%09b", &paste));
    try testing.expectError(error.AmountInvalid, refuses("do=amount&list=3&type=34&amount=0", &paste));
    try testing.expectError(error.AmountInvalid, refuses("do=amount&list=3&type=34&amount=1000000000001", &paste));
    try testing.expectError(error.AmountInvalid, refuses("do=remove&list=3&type=2147483648", &paste));
    try testing.expectError(error.FieldInvalid, refuses("do=delete", &paste));
    try testing.expectError(error.ChoiceInvalid, refuses("do=drop&list=3", &paste));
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
    // Hauling: whole m³ and ISK rounded up, links that send nothing, and no limit passed.
    try testing.expect(std.mem.find(u8, page, "<p>Everything:</p>\n<p><label>m³ <input readonly size=\"14\" value=\"10\"></label> <label>Worth, ISK <input readonly size=\"18\" value=\"4500\">") != null);
    try testing.expect(std.mem.find(u8, page, "<p>What is missing:</p>\n<p><label>m³ <input readonly size=\"14\" value=\"4\"></label> <label>Worth, ISK <input readonly size=\"18\" value=\"1800\">") != null);
    try testing.expect(std.mem.find(u8, page, "<a href=\"https://red-frog.org\" rel=\"noreferrer\">") != null);
    try testing.expect(std.mem.find(u8, page, "<a href=\"https://www.pushx.net\" rel=\"noreferrer\">") != null);
    try testing.expect(std.mem.find(u8, page, "high-sec contract there") == null);
    try testing.expect(!html.layout.formsNest(page));
    try testing.expect(std.mem.find(u8, page, html.layout.nav) != null);
    const hidden = renderList(buffer, job, true);
    try testing.expect(std.mem.find(u8, hidden, "Odd&lt;i&gt;</td>") == null);
    try testing.expect(std.mem.find(u8, hidden, "<a href=\"?\">Show everything</a>") != null);
}

test "lists page: hauling says when a list is over Red Frog's limits, by each, rounded up" {
    var buffer: [4096]u8 = undefined;
    var writer: Writer = .init(&buffer);
    try writer.raw(p_start);
    // 845,000 m³ and a millionth over; 1.5 billion ISK exactly is within.
    const limit_micro: u128 = @as(u128, by_hand.red_frog_highsec_m3) * 1_000_000;
    const limit_cents: u128 = @as(u128, by_hand.red_frog_highsec_collateral_isk) * 100;
    const sums: Sums = .{ .volume = limit_micro + 1, .worth = limit_cents + 1, .missing_volume = limit_micro, .missing_worth = limit_cents };
    try writeHauling(&writer, &sums);
    const text = writer.written();
    try testing.expect(std.mem.find(u8, text, "value=\"845001\"></label> <label>Worth, ISK <input readonly size=\"18\" value=\"1500000001\">") != null);
    try testing.expect(std.mem.find(u8, text, "Everything is over Red Frog&#39;s limits in m³ and in worth: a high-sec contract there takes at most 845000 m³ and 1500000000 ISK of collateral") != null);
    try testing.expect(std.mem.find(u8, text, "What is missing is over") == null);
    try testing.expect(std.mem.find(u8, text, "value=\"845000\"></label> <label>Worth, ISK <input readonly size=\"18\" value=\"1500000000\">") != null);
    // Over one limit alone names only that one.
    var only: Writer = .init(&buffer);
    try only.raw(p_start);
    try writeHauling(&only, &.{ .volume = 1, .worth = limit_cents + 100 });
    try testing.expect(std.mem.find(u8, only.written(), "Everything is over Red Frog&#39;s limit in worth:") != null);
    try testing.expect(std.mem.find(u8, only.written(), "value=\"1\"></label>") != null);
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

test "lists page: things from another page are read strictly, and written back the same" {
    var paste: [sp.paste_size_max]u8 = undefined;
    var picked_form: Form = undefined;
    try parseForm("do=pick&things=34-1000.35-5.34-2.", &paste, &picked_form);
    const picked = &picked_form;
    const wants = picked.action().pick;
    try testing.expectEqual(@as(usize, 3), wants.len);
    try testing.expectEqual(@as(u32, 35), wants[1].type_id);
    try testing.expectEqual(@as(u64, 2), wants[2].quantity);
    var added_form: Form = undefined;
    try parseForm("do=add&list=7&things=34-1000", &paste, &added_form);
    const added = &added_form;
    try testing.expectEqual(@as(u64, 7), added.action().add.list);
    try testing.expectEqual(@as(u64, 1000), added.action().add.wants[0].quantity);
    // An add names its list; a pick doesn't need one.
    try testing.expectError(error.FieldInvalid, refuses("do=add&things=34-1", &paste));
    var out: [sp.adds_max]shopping.Want = undefined;
    for ([_][]const u8{ "", ".", "34", "34-", "-5", "34-0", "0-5", "34-5..35-1", "34-5-6", "2147483648-1", "34-1000000000001", "34-+5", "34-05" }) |bad| {
        try testing.expectError(error.ThingsInvalid, parseThings(bad, &out));
    }
    try testing.expectError(error.ThingsInvalid, refuses("do=pick", &paste));
    // The most things, then one more.
    var many: [things_size_max + 16]u8 = undefined;
    var len: usize = 0;
    for (0..sp.adds_max) |_| {
        @memcpy(many[len..][0..5], "34-1.");
        len += 5;
    }
    try testing.expectEqual(@as(u16, sp.adds_max), try parseThings(many[0..len], &out));
    @memcpy(many[len..][0..4], "35-1");
    try testing.expectError(error.ThingsInvalid, parseThings(many[0 .. len + 4], &out));
    // Written and read back, at the largest values.
    const sent = [_]shopping.Want{ .{ .type_id = shopping.type_id_max, .quantity = shopping.quantity_max }, .{ .type_id = 34, .quantity = 1 } };
    var text: [things_size_max]u8 = undefined;
    const written = writeThings(&sent, &text);
    try testing.expectEqualStrings("2147483647-1000000000000.34-1.", written);
    try testing.expectEqual(@as(u16, 2), try parseThings(written, &out));
    try testing.expectEqual(shopping.quantity_max, out[0].quantity);
}

test "lists page: the choice of list carries the things, and none means make one first" {
    const job = try testing.allocator.create(Job);
    defer testing.allocator.destroy(job);
    const buffer = try testing.allocator.alloc(u8, notice_size_max);
    defer testing.allocator.free(buffer);
    const wants = [_]shopping.Want{ .{ .type_id = 34, .quantity = 28_800 }, .{ .type_id = 35, .quantity = 5_400 } };
    try job.init(5, .{ .pick = &wants });
    job.done = true;
    const none = renderPick(buffer, job, &.{});
    try testing.expect(std.mem.find(u8, none, "2 things to add.") != null);
    try testing.expect(std.mem.find(u8, none, "<a href=\"/lists\">Make one</a>") != null);
    try testing.expect(std.mem.endsWith(u8, none, "</html>\n"));
    job.lists[0] = .{ .id = 3, .things = 2, .name_len = 6, .name = undefined };
    @memcpy(job.lists[0].name[0..6], "<Fuel>");
    job.lists_count = 1;
    const page = renderPick(buffer, job, &.{});
    try testing.expect(std.mem.find(u8, page, "value=\"add\"><input type=\"hidden\" name=\"things\" value=\"34-28800.35-5400.\">") != null);
    try testing.expect(std.mem.find(u8, page, "<option value=\"3\">&lt;Fuel&gt; (2 things)</option>") != null);
    try testing.expect(std.mem.find(u8, page, html.layout.nav) != null);
    try testing.expect(!html.layout.formsNest(page));
    // The form another page writes sends them here to pick.
    var writer: Writer = .init(buffer);
    try writeSendForm(&writer, "Add to a list", &wants);
    try testing.expectEqualStrings("<form method=\"post\" action=\"/lists/do\"><input type=\"hidden\" name=\"do\" value=\"pick\"><input type=\"hidden\" name=\"things\" value=\"34-28800.35-5400.\"><button type=\"submit\">Add to a list</button></form>\n", writer.written());
    // Too many to send: it says so, and writes no form.
    const most = try testing.allocator.alloc(shopping.Want, sp.adds_max + 1);
    defer testing.allocator.free(most);
    for (most) |*want| want.* = .{ .type_id = shopping.type_id_max, .quantity = shopping.quantity_max };
    inline for ([_]usize{ sp.adds_max + 1, sp.adds_max }) |count| {
        writer = .init(buffer);
        try writeSendForm(&writer, "Add", most[0..count]);
        try testing.expect(std.mem.startsWith(u8, writer.written(), "<p>These are too many"));
    }
    // An add's notice names how it went, as a paste's does.
    try job.init(5, .{ .add = .{ .list = 3, .wants = &wants } });
    job.added = .{ .after = 2, .put = 2, .refusal = null };
    job.sent_count = 2;
    job.done = true;
    try testing.expect(std.mem.find(u8, renderNotice(buffer, job), "Added to the list.") != null);
}

const making = struct {
    var book: book_type.Book = .{};
    var paste: [sp.paste_size_max]u8 = undefined;
};

test "lists page: a blueprint's runs are its materials at its efficiency, with a note past a copy's runs" {
    const book = &making.book;
    book.clear();
    _ = try book.addRecipe(&.{ .product = 587, .source = 688, .activity = .manufacturing, .per_run = 1, .time = 60, .inputs = "34:32000,35:6000,38:1", .skills = "" });
    var f_form: Form = undefined;
    try parseForm("do=runs&product=587&me=10&left=5&runs=7", &making.paste, &f_form);
    const f = &f_form;
    try testing.expectEqual(Do.runs, f.do);
    // The book isn't filled yet: nothing is known of the product.
    try testing.expectError(error.RecipeUnknown, expand(f, null));
    try expand(f, book);
    try testing.expectEqual(Do.pick, f.do);
    try testing.expectEqual(@as(u16, 3), f.wants_count);
    try testing.expectEqual(shopping.Want{ .type_id = 34, .quantity = 201_600 }, f.wants[0]);
    try testing.expectEqual(shopping.Want{ .type_id = 35, .quantity = 37_800 }, f.wants[1]);
    // Never less than one a run.
    try testing.expectEqual(shopping.Want{ .type_id = 38, .quantity = 7 }, f.wants[2]);
    const job = try testing.allocator.create(Job);
    defer testing.allocator.destroy(job);
    const buffer = try testing.allocator.alloc(u8, notice_size_max);
    defer testing.allocator.free(buffer);
    try job.init(5, f.action());
    job.done = true;
    const page = renderPick(buffer, job, &f.note);
    try testing.expect(std.mem.find(u8, page, "The materials for 7 runs, at the blueprint&#39;s material efficiency") != null);
    try testing.expect(std.mem.find(u8, page, "Note: this copy has only 5 runs left.") != null);
    // Within the copy's runs, or an original: no note.
    var within_form: Form = undefined;
    try parseForm("do=runs&product=587&me=0&left=0&runs=7", &making.paste, &within_form);
    const within = &within_form;
    try expand(within, book);
    try testing.expectEqual(@as(u64, 224_000), within.wants[0].quantity);
    const plain = renderPick(buffer, job, &within.note);
    try testing.expect(std.mem.find(u8, plain, "Note:") == null);
    // What nothing makes, or a form past its limits, is refused.
    var unknown_form: Form = undefined;
    try parseForm("do=runs&product=999&me=0&left=0&runs=1", &making.paste, &unknown_form);
    const unknown = &unknown_form;
    try testing.expectError(error.RecipeUnknown, expand(unknown, book));
    try testing.expectError(error.AmountInvalid, refuses("do=runs&product=587&me=11&left=0&runs=1", &making.paste));
    try testing.expectError(error.AmountInvalid, refuses("do=runs&product=587&me=0&left=0&runs=0", &making.paste));
    try testing.expectError(error.AmountInvalid, refuses("do=runs&product=587&me=0&left=0&runs=1000001", &making.paste));
    try testing.expectError(error.AmountInvalid, refuses("do=runs&product=587&me=-1&left=0&runs=1", &making.paste));
    try testing.expectError(error.FieldInvalid, refuses("do=runs&product=587&me=0&runs=1", &making.paste));
    // Too many runs for a list's amount.
    _ = try book.addRecipe(&.{ .product = 588, .source = 689, .activity = .manufacturing, .per_run = 1, .time = 60, .inputs = "34:2000000", .skills = "" });
    var huge_form: Form = undefined;
    try parseForm("do=runs&product=588&me=0&left=0&runs=1000000", &making.paste, &huge_form);
    const huge = &huge_form;
    try testing.expectError(error.AmountInvalid, expand(huge, book));
}

test "lists page: an invention's tries or successes take each try's things, and a decryptor each" {
    var tries_form: Form = undefined;
    try parseForm("do=invent&things=20410-2.20411-2.&ppm=340000&count=5&by=tries&decryptor=0", &making.paste, &tries_form);
    const tries = &tries_form;
    try expand(tries, null);
    try testing.expectEqual(Do.pick, tries.do);
    try testing.expectEqual(@as(u16, 2), tries.wants_count);
    try testing.expectEqual(@as(u64, 10), tries.wants[0].quantity);
    try testing.expectEqual(@as(u32, 5), tries.note.tries);
    // Ten successes at 34%: 29.4 tries on average, so 30.
    var wanted_form: Form = undefined;
    try parseForm("do=invent&things=20410-2.20411-2.&ppm=340000&count=10&by=successes&decryptor=0", &making.paste, &wanted_form);
    const wanted = &wanted_form;
    try expand(wanted, null);
    try testing.expectEqual(@as(u32, 30), wanted.note.tries);
    try testing.expectEqual(@as(u64, 60), wanted.wants[1].quantity);
    // An Attainment Decryptor makes it 61.2%: 16.3 tries, so 17, and one decryptor each.
    var decrypted_form: Form = undefined;
    try parseForm("do=invent&things=20410-2.20411-2.&ppm=340000&count=10&by=successes&decryptor=34202", &making.paste, &decrypted_form);
    const decrypted = &decrypted_form;
    try expand(decrypted, null);
    try testing.expectEqual(@as(u32, 17), decrypted.note.tries);
    try testing.expectEqual(@as(u16, 3), decrypted.wants_count);
    try testing.expectEqual(shopping.Want{ .type_id = 34202, .quantity = 17 }, decrypted.wants[2]);
    try testing.expectEqual(@as(u64, 34), decrypted.wants[0].quantity);
    // A chance can't pass certainty: a Parity Decryptor on 80% is one try a success.
    var certain_form: Form = undefined;
    try parseForm("do=invent&things=20410-1.&ppm=800000&count=3&by=successes&decryptor=34204", &making.paste, &certain_form);
    const certain = &certain_form;
    try expand(certain, null);
    try testing.expectEqual(@as(u32, 3), certain.note.tries);
    // What isn't a decryptor, a missing choice, and no chance are refused.
    try testing.expectError(error.ThingsInvalid, refuses("do=invent&things=20410-1.&ppm=1&count=1&by=tries&decryptor=34", &making.paste));
    try testing.expectError(error.FieldInvalid, refuses("do=invent&things=20410-1.&ppm=1&count=1&by=both&decryptor=0", &making.paste));
    try testing.expectError(error.AmountInvalid, refuses("do=invent&things=20410-1.&ppm=0&count=1&by=tries&decryptor=0", &making.paste));
    try testing.expectError(error.AmountInvalid, refuses("do=invent&things=20410-1.&ppm=1&count=100001&by=tries&decryptor=0", &making.paste));
}
