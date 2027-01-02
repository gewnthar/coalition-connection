//! The stockpiles pages (roadmap core 96): what a pilot wants to keep on hand, and how
//! much of it they hold.
//!
//! Job:
//!   `renderIndex` writes `/stockpiles` from its read (src/users/stockpiles_page.zig):
//!   each stockpile with how many things it wants and how many are short, and a form that
//!   makes one. `renderPile` writes `/stockpiles/<id>`: each thing wanted, held, short, a
//!   meter, and apart from held what running jobs will add and when; forms to change a
//!   thing's amounts or take it off; the stockpile's place, its characters and its
//!   alerts; adds by a search (`?find=`), by a pasted list or from a shopping list; a
//!   button that puts what is short on a shopping list; rename and delete. `parseForm`
//!   reads the pages' one POST (`/stockpiles/do`), whose `do` field names the form.
//!   `renderNotice` writes what a form did, with every pasted line it couldn't use;
//!   `renderPick` the choice of stockpile for things another page sent.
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
const stockpiles = @import("../users/stockpiles.zig");
const sp = @import("../users/stockpiles_page.zig");
const paste_mod = @import("../users/shopping_paste.zig");
const lists_page = @import("lists_page.zig");
const fleets_page = @import("fleets_page.zig");

pub const path = "/stockpiles";
/// Where every form of the pages posts.
pub const do_path = "/stockpiles/do";
const pile_prefix = "/stockpiles/";

const Job = sp.Job;
const Writer = html.Writer;
const Error = html.render.Error;

/// Bytes a page may take: it is written into the characters page's buffer, and a page too
/// long for it (names of many escaped bytes) says so.
pub const page_size_max: u32 = constants.login_characters_page_size_max;
pub const notice_size_max: u32 = 64 * 1024;

comptime {
    assert(page_size_max <= constants.login_characters_page_size_max);
    assert(notice_size_max <= page_size_max);
}

// ---- Addresses ---------------------------------------------------------------------------

pub const Target = enum(u8) { piles, pile, do };

/// What `target`'s path names, if it is one of the pages': the stockpiles, one by a plain
/// decimal ID, or the forms' POST.
pub fn targetOf(target: []const u8) ?Target {
    const end = std.mem.findScalar(u8, target, '?') orelse target.len;
    const address = target[0..end];
    assert(end == target.len or target[end] == '?');
    if (std.mem.eql(u8, address, path)) return .piles;
    if (std.mem.eql(u8, address, do_path)) return .do;
    if (!std.mem.startsWith(u8, address, pile_prefix)) return null;
    _ = forms.idOf(address[pile_prefix.len..]) catch return null;
    assert(address.len > pile_prefix.len);
    return .pile;
}

/// A stockpile's page: its ID and a search, empty when none was asked.
pub const View = struct {
    pile: u64 = 0,
    find_len: u8 = 0,
    find: [sp.find_size_max]u8 = undefined,

    pub fn findSlice(view: *const View) []const u8 {
        assert(view.find_len <= sp.find_size_max);
        assert(view.find_len == 0 or view.find_len >= stockpiles.find_size_min);
        return view.find[0..view.find_len];
    }
};

/// The view `target` names; `targetOf` said it is a stockpile's page. A search is trimmed,
/// and one too short, too long or holding a control byte is refused.
pub fn viewOf(target: []const u8, out: *View) error{QueryInvalid}!void {
    const end = std.mem.findScalar(u8, target, '?') orelse target.len;
    assert(std.mem.startsWith(u8, target, pile_prefix));
    out.* = .{ .pile = forms.idOf(target[pile_prefix.len..end]) catch return error.QueryInvalid };
    const query = if (end < target.len) target[end + 1 ..] else "";
    const encoded = try form.value(query, "find") orelse return;
    var buffer: [sp.find_size_max * 2]u8 = undefined;
    const decoded = form.decode(encoded, &buffer) catch return error.QueryInvalid;
    const find = std.mem.trim(u8, decoded, " ");
    if (find.len == 0) return;
    if (find.len < stockpiles.find_size_min or find.len > sp.find_size_max) return error.QueryInvalid;
    if (!std.unicode.utf8ValidateSlice(find)) return error.QueryInvalid;
    if (stockpiles.hasControl(find)) return error.QueryInvalid;
    @memcpy(out.find[0..find.len], find);
    out.find_len = @intCast(find.len);
    assert(out.pile >= 1);
}

// ---- The form ----------------------------------------------------------------------------

/// `pick` carries things from another page and answers a choice of stockpile; `add` puts
/// them on the one chosen; `one` adds one thing a search found.
pub const Do = enum(u8) { make, rename, delete, place, alerts, characters, thing, remove, paste, add, one, from_list, to_list, pick };

pub const things_size_max = lists_page.things_size_max;

pub const Form = struct {
    do: Do,
    pile: u64 = 0,
    list: u64 = 0,
    type_id: u32 = 0,
    wanted: u64 = 0,
    low: ?u64 = null,
    place: ?u64 = null,
    on: bool = false,
    every: bool = true,
    name_len: u8 = 0,
    name: [sp.name_size_max]u8 = undefined,
    /// The ticked characters, as a comma list of IDs.
    ids_len: u16 = 0,
    ids: [sp.ids_size_max]u8 = undefined,
    /// The pasted text, decoded into the caller's buffer.
    paste: []const u8 = "",
    /// A pick's or an add's things.
    wants_count: u16 = 0,
    wants: [sp.adds_max]shopping.Want = undefined,

    pub fn nameSlice(f: *const Form) []const u8 {
        assert(f.name_len <= f.name.len);
        assert(f.do == .make or f.do == .rename);
        return f.name[0..f.name_len];
    }

    /// The job's action for this form. Its slices point into `f` and the paste buffer.
    pub fn action(f: *const Form) sp.Action {
        assert(f.pile >= 1 or f.do == .make or f.do == .pick);
        assert(f.wants_count >= 1 or (f.do != .pick and f.do != .add and f.do != .one));
        return switch (f.do) {
            .make => .{ .make = f.nameSlice() },
            .rename => .{ .rename = .{ .pile = f.pile, .name = f.nameSlice() } },
            .delete => .{ .delete = f.pile },
            .place => .{ .place = .{ .pile = f.pile, .place = f.place } },
            .alerts => .{ .alerts = .{ .pile = f.pile, .on = f.on } },
            .characters => .{ .characters = .{ .pile = f.pile, .every = f.every, .ids = f.ids[0..f.ids_len] } },
            .thing => .{ .thing = .{ .pile = f.pile, .type_id = f.type_id, .wanted = f.wanted, .low = f.low } },
            .remove => .{ .remove = .{ .pile = f.pile, .type_id = f.type_id } },
            .paste => .{ .paste = .{ .pile = f.pile, .text = f.paste } },
            .add, .one => .{ .add = .{ .pile = f.pile, .wants = f.wants[0..f.wants_count] } },
            .from_list => .{ .from_list = .{ .pile = f.pile, .list = f.list } },
            .to_list => .{ .to_list = .{ .pile = f.pile, .list = f.list } },
            .pick => .{ .pick = f.wants[0..f.wants_count] },
        };
    }
};

pub const FormError = forms.FormError || error{
    /// A stockpile's name that is empty, too long or holds a control byte.
    NameInvalid,
    /// An amount of 0, past the limit or not plain digits; a type ID past int4; a lower
    /// level at or past what is wanted.
    AmountInvalid,
    /// Things that are none, too many, or not each a type, a dash and an amount.
    ThingsInvalid,
    /// A character's ID that isn't one, or more than a person has.
    CharactersInvalid,
};

/// The form `body` holds: `do`, then the fields that form names. Others are ignored. A
/// paste is decoded into `paste_buffer`. Parsed in place: a form is some 8 KiB.
pub fn parseForm(body: []const u8, paste_buffer: *[sp.paste_size_max]u8, result: *Form) FormError!void {
    assert(body.len <= constants.http_request_size_max);
    result.* = .{ .do = try forms.choiceField(Do, body, "do") };
    if (result.do != .make and result.do != .pick) result.pile = try forms.idField(body, "pile");
    switch (result.do) {
        .make, .rename => try nameField(body, result),
        .delete => {},
        .place => result.place = try optionalId(body, "place"),
        .alerts => result.on = try yesNo(body, "alerts", "on", "off"),
        .characters => try charactersField(body, result),
        .thing, .remove, .one => try thingFields(body, result),
        .paste => result.paste = try forms.textField(body, "paste", paste_buffer),
        .from_list, .to_list => result.list = try forms.idField(body, "list"),
        .pick, .add => {
            var buffer: [things_size_max]u8 = undefined;
            const text = forms.textField(body, "things", &buffer) catch return error.ThingsInvalid;
            result.wants_count = try lists_page.parseThings(text, &result.wants);
        },
    }
    assert(result.do == .make or result.do == .pick or result.pile >= 1);
    assert(result.paste.len <= sp.paste_size_max);
}

/// A thing's type, and for a change its wanted and lower level, or for a search's add its
/// amount.
fn thingFields(body: []const u8, out: *Form) FormError!void {
    assert(out.do == .thing or out.do == .remove or out.do == .one);
    assert(out.pile >= 1);
    const id = try forms.idField(body, "type");
    if (id > shopping.type_id_max) return error.AmountInvalid;
    out.type_id = @intCast(id);
    if (out.do == .remove) return;
    out.wanted = try amountField(body, "wanted");
    if (out.do == .one) {
        out.wants[0] = .{ .type_id = out.type_id, .quantity = out.wanted };
        out.wants_count = 1;
        return;
    }
    out.low = try optionalAmount(body, "low");
    if (out.low) |low| if (low >= out.wanted) return error.AmountInvalid;
}

fn amountField(body: []const u8, comptime name: []const u8) FormError!u64 {
    const text = (form.value(body, name) catch return error.FieldInvalid) orelse return error.FieldInvalid;
    const amount = forms.idOf(text) catch return error.AmountInvalid;
    if (amount > sp.quantity_max) return error.AmountInvalid;
    // A plain decimal ID is never zero.
    assert(amount >= 1);
    assert(text.len >= 1);
    return amount;
}

/// An amount, or none when the field is empty or missing.
fn optionalAmount(body: []const u8, comptime name: []const u8) FormError!?u64 {
    const text = (form.value(body, name) catch return error.FieldInvalid) orelse return null;
    if (text.len == 0) return null;
    const amount = try amountField(body, name);
    assert(amount >= 1);
    return amount;
}

/// An ID, or none (anywhere) when the field is empty or missing.
fn optionalId(body: []const u8, comptime name: []const u8) FormError!?u64 {
    const text = (form.value(body, name) catch return error.FieldInvalid) orelse return null;
    if (text.len == 0) return null;
    const id = forms.idOf(text) catch return error.IdInvalid;
    assert(id >= 1);
    return id;
}

fn yesNo(body: []const u8, comptime name: []const u8, comptime yes: []const u8, comptime no: []const u8) FormError!bool {
    comptime assert(!std.mem.eql(u8, yes, no));
    const text = (form.value(body, name) catch return error.FieldInvalid) orelse return error.FieldInvalid;
    if (std.mem.eql(u8, text, yes)) return true;
    if (std.mem.eql(u8, text, no)) return false;
    return error.ChoiceInvalid;
}

/// `every=yes` or `every=no`, and each ticked character as a field `c` of its ID, kept as
/// a comma list. `c` may be named many times, so it is read here rather than by `form`.
fn charactersField(body: []const u8, out: *Form) FormError!void {
    assert(out.do == .characters and out.ids_len == 0);
    out.every = try yesNo(body, "every", "yes", "no");
    var pairs = std.mem.splitScalar(u8, body, '&');
    var count: u32 = 0;
    var seen: u32 = 0;
    while (pairs.next()) |pair| : (seen += 1) {
        assert(seen <= body.len);
        if (!std.mem.startsWith(u8, pair, "c=")) continue;
        if (count == sp.characters_max) return error.CharactersInvalid;
        const id = forms.idOf(pair[2..]) catch return error.CharactersInvalid;
        if (count > 0) {
            out.ids[out.ids_len] = ',';
            out.ids_len += 1;
        }
        comptime assert(sp.characters_max * (fits.decimalMax(i64) + 1) <= sp.ids_size_max);
        const printed = std.fmt.bufPrint(out.ids[out.ids_len..], "{d}", .{id}) catch unreachable;
        out.ids_len += @intCast(printed.len);
        count += 1;
    }
    // Only some characters, and none ticked, counts nobody: refused, as it never fills.
    if (!out.every and count == 0) return error.CharactersInvalid;
    assert(out.ids_len <= sp.ids_size_max);
}

fn nameField(body: []const u8, out: *Form) FormError!void {
    assert(out.name_len == 0);
    assert(out.do == .make or out.do == .rename);
    var buffer: [sp.name_size_max * 2]u8 = undefined;
    const raw = std.mem.trim(u8, try forms.textField(body, "name", &buffer), " ");
    if (raw.len == 0 or raw.len > sp.name_size_max) return error.NameInvalid;
    if (!std.unicode.utf8ValidateSlice(raw)) return error.NameInvalid;
    if (stockpiles.hasControl(raw)) return error.NameInvalid;
    @memcpy(out.name[0..raw.len], raw);
    out.name_len = @intCast(raw.len);
}

// ---- Words -------------------------------------------------------------------------------

fn head(comptime title: []const u8) []const u8 {
    return "<!doctype html>\n<html lang=\"en\">\n<head>\n<meta charset=\"utf-8\">\n" ++
        "<meta name=\"viewport\" content=\"width=device-width, initial-scale=1\">\n" ++
        html.layout.style_link ++ "<title>" ++ title ++ " - Coalition Connection</title>\n</head>\n<body>\n" ++
        html.layout.nav;
}

const m = html.markup;
const index_head = m(head("Stockpiles") ++ "<h1>Stockpiles</h1>\n");
const pile_head = m(head("Stockpile") ++ "<h1>");
const notice_head = m(head("Stockpiles") ++ "<h1>Stockpiles</h1>\n");
const too_long = m(head("Stockpile") ++ "<p>This stockpile has more to show than the page can hold.</p>\n</body>\n</html>\n");
const body_end = m("</body>\n</html>\n");
const p_start = m("<p>");
const p_end = m("</p>\n");
const ul_start = m("<ul>\n");
const ul_end = m("</ul>\n");
const li_start = m("<li>");
const li_end = m("</li>\n");
const link_end = m("</a>");
const title_end = m("</h1>\n");
const hangars_note = m("<p>Held counts the items in your characters&#39; own hangars, containers and ships, as the inventory page reads them. Corporation hangars come with a later release.</p>\n");
const make_form = m(std.fmt.comptimePrint(
    \\<h2>A new stockpile</h2>
    \\<form method="post" action="/stockpiles/do"><input type="hidden" name="do" value="make">
    \\<p><label>Name <input name="name" maxlength="{d}" required></label>
    \\<button type="submit">Make it</button></p></form>
    \\<p>You may keep {d} stockpiles of at most {d} things each. Only you see them.</p>
    \\
, .{ sp.name_size_max, sp.piles_max, sp.things_max }));
/// A form of the stockpile's own: its start, the stockpile's ID, then the rest.
const pile_form = m("<form method=\"post\" action=\"/stockpiles/do\"><input type=\"hidden\" name=\"pile\"");

// ---- The stockpiles ----------------------------------------------------------------------

/// Renders `/stockpiles` from the ended read.
pub fn renderIndex(buffer: []u8, job: *const Job) []const u8 {
    assert(buffer.len >= page_size_max);
    assert(job.done and job.failure == null and job.action == .index);
    var writer: Writer = .init(buffer);
    // Thirty names escaped at six bytes a byte and their lines fit in far less.
    comptime assert(index_head.trusted_bytes.len + sp.piles_max * (sp.name_size_max * 6 + 160) + 1024 <= page_size_max);
    writeIndex(&writer, job) catch unreachable;
    return writer.written();
}

fn writeIndex(writer: *Writer, job: *const Job) Error!void {
    assert(writer.len == 0);
    assert(job.piles_count <= sp.piles_max);
    try writer.raw(index_head);
    if (job.piles_count == 0) try writer.raw(m("<p>You have no stockpiles yet.</p>\n"));
    if (job.piles_count > 0) try writer.raw(ul_start);
    for (job.pilesSlice()) |*pile| {
        var digits: [96]u8 = undefined;
        try writer.raw(li_start);
        try writer.numberedLink(pile_prefix, pile.id);
        try writer.text(pile.name.slice());
        try writer.raw(link_end);
        try writer.text(fits.print(&digits, ": {d} things, {d} short", .{ pile.things, pile.short }));
        if (pile.place) |place| try writer.text(fits.print(&digits, ", in place {d}", .{place}));
        if (pile.alerts) try writer.text(", alerts on");
        try writer.raw(li_end);
    }
    if (job.piles_count > 0) try writer.raw(ul_end);
    try writer.raw(make_form);
    try writer.raw(hangars_note);
    try writer.raw(body_end);
}

// ---- A stockpile -------------------------------------------------------------------------

/// Renders `/stockpiles/<id>` from the ended read of a stockpile that is the person's.
pub fn renderPile(buffer: []u8, job: *const Job) []const u8 {
    assert(buffer.len >= page_size_max);
    assert(job.done and job.failure == null and job.action == .pile and job.head != null);
    var writer: Writer = .init(buffer);
    writePile(&writer, job) catch {
        @memcpy(buffer[0..too_long.trusted_bytes.len], too_long.trusted_bytes);
        return buffer[0..too_long.trusted_bytes.len];
    };
    assert(writer.len > 0);
    return writer.written();
}

fn writePile(writer: *Writer, job: *const Job) Error!void {
    assert(writer.len == 0);
    assert(job.head != null);
    const pile = job.action.pile.pile;
    const pile_head_row = &job.head.?;
    try writer.raw(pile_head);
    try writer.text(pile_head_row.name.slice());
    try writer.raw(title_end);
    try writer.raw(m("<p><a href=\"/stockpiles\">Back to your stockpiles</a></p>\n"));
    try writeThings(writer, job, pile);
    try writeAdds(writer, job, pile);
    try writeAlerts(writer, pile, pile_head_row.alerts);
    try writePlace(writer, pile, pile_head_row.place);
    try writeCharacters(writer, job, pile, pile_head_row.every);
    try writer.raw(m("<h2>This stockpile</h2>\n"));
    try writeIdForm(writer, pile, m(std.fmt.comptimePrint(
        "<input type=\"hidden\" name=\"do\" value=\"rename\"><label>Rename to <input name=\"name\" maxlength=\"{d}\" required></label> <button type=\"submit\">Rename</button></form>\n",
        .{sp.name_size_max},
    )));
    try writeIdForm(writer, pile, m("<input type=\"hidden\" name=\"do\" value=\"delete\"><button type=\"submit\">Delete this stockpile</button></form>\n"));
    try writer.raw(hangars_note);
    try writer.raw(body_end);
}

/// A form of the stockpile's own, with its fields `rest` after the ID.
fn writeIdForm(writer: *Writer, pile: u64, comptime rest: html.Markup) Error!void {
    assert(pile >= 1);
    assert(writer.len > 0);
    var digits: [fits.decimalMax(u64)]u8 = undefined;
    try writer.raw(pile_form);
    try writer.attribute("value", fits.print(&digits, "{d}", .{pile}));
    try writer.raw(m(">"));
    try writer.raw(rest);
}

fn writeThings(writer: *Writer, job: *const Job, pile: u64) Error!void {
    assert(pile >= 1);
    assert(job.things_count <= sp.things_max);
    if (job.things_count == 0) return writer.raw(m("<p>Nothing in this stockpile yet: add things below.</p>\n"));
    var short: u32 = 0;
    for (job.thingsSlice()) |*thing| short += @intFromBool(thing.short() > 0);
    var digits: [64]u8 = undefined;
    try writer.raw(p_start);
    try writer.text(fits.print(&digits, "{d} things, {d} short.", .{ job.things_count, short }));
    try writer.raw(p_end);
    try writer.raw(m(
        \\<table>
        \\<tr><th>Thing</th><th>Wanted</th><th>Held</th><th>Short</th><th></th><th>Running jobs will add</th><th>Alert below</th><th>Change</th><th></th></tr>
        \\
    ));
    for (job.thingsSlice()) |*thing| try writeThing(writer, pile, thing);
    try writer.raw(m("</table>\n<p>Running jobs are shown apart from held: EVE delivers them where the job was started, which may be elsewhere.</p>\n"));
    if (short > 0 and job.lists_count > 0) try writeListPick(writer, job, pile, .to_list);
    if (short > 0 and job.lists_count == 0) try writer.raw(m("<p>To put what is short on a shopping list, <a href=\"/lists\">make a list</a> first.</p>\n"));
}

fn writeThing(writer: *Writer, pile: u64, thing: *const sp.Thing) Error!void {
    assert(pile >= 1 and thing.wanted >= 1);
    assert(thing.held <= sp.quantity_max + 1);
    var digits: [fits.decimalMax(u64) * 2 + 64]u8 = undefined;
    try writer.raw(m("<tr><td>"));
    try writer.text(if (thing.name.len > 0) thing.name.slice() else fits.print(&digits, "Type {d}", .{thing.type_id}));
    try writer.raw(m("</td><td>"));
    try lists_page.writeCount(writer, thing.wanted);
    try writer.raw(m("</td><td>"));
    try lists_page.writeCount(writer, thing.held);
    try writer.raw(m("</td><td>"));
    try lists_page.writeCount(writer, thing.short());
    try writer.raw(m("</td><td><meter min=\"0\""));
    try writer.attribute("max", fits.print(&digits, "{d}", .{thing.wanted}));
    try writer.attribute("value", fits.print(&digits, "{d}", .{@min(thing.held, thing.wanted)}));
    try writer.raw(m("></meter></td><td>"));
    if (thing.coming > 0) {
        try lists_page.writeCount(writer, thing.coming);
        const at = thing.ends_at orelse -1;
        if (at >= 0) {
            try writer.text(", the first by ");
            try fleets_page.writeTime(writer, at);
        }
    }
    try writer.raw(m("</td><td>"));
    if (thing.low) |low| try lists_page.writeCount(writer, low) else try writer.text("wanted");
    if (thing.told) try writer.text(" (told)");
    try writer.raw(m("</td><td>"));
    try writeIdForm(writer, pile, m("<input type=\"hidden\" name=\"do\" value=\"thing\"><input type=\"hidden\" name=\"type\""));
    try writer.attribute("value", fits.print(&digits, "{d}", .{thing.type_id}));
    try writer.raw(m("><label>Wanted <input name=\"wanted\" inputmode=\"numeric\" size=\"10\" required"));
    try writer.attribute("value", fits.print(&digits, "{d}", .{thing.wanted}));
    try writer.raw(m("></label> <label>Alert below <input name=\"low\" inputmode=\"numeric\" size=\"10\""));
    try writer.attribute("value", if (thing.low) |low| fits.print(&digits, "{d}", .{low}) else "");
    try writer.raw(m("></label> <button type=\"submit\">Set</button></form></td><td>"));
    try writeIdForm(writer, pile, m("<input type=\"hidden\" name=\"do\" value=\"remove\"><input type=\"hidden\" name=\"type\""));
    try writer.attribute("value", fits.print(&digits, "{d}", .{thing.type_id}));
    try writer.raw(m("><button type=\"submit\">Take off</button></form></td></tr>\n"));
}

/// A choice of the person's shopping lists: to add one's things, or to put what is short
/// on one.
fn writeListPick(writer: *Writer, job: *const Job, pile: u64, comptime do: Do) Error!void {
    comptime assert(do == .to_list or do == .from_list);
    assert(job.lists_count >= 1 and pile >= 1);
    const words = if (do == .to_list) "Put what is short on the shopping list " else "Add everything on the shopping list ";
    try writeIdForm(writer, pile, m("<input type=\"hidden\" name=\"do\" value=\"" ++ @tagName(do) ++ "\"><p><label>" ++ words ++ "<select name=\"list\" required>\n"));
    var digits: [fits.decimalMax(u64)]u8 = undefined;
    for (job.listsSlice()) |*list| {
        try writer.raw(m("<option"));
        try writer.attribute("value", fits.print(&digits, "{d}", .{list.id}));
        try writer.raw(m(">"));
        try writer.text(list.name.slice());
        try writer.raw(m("</option>\n"));
    }
    try writer.raw(m("</select></label> <button type=\"submit\">" ++ (if (do == .to_list) "Put on the list" else "Add") ++ "</button></p></form>\n"));
}

fn writeAdds(writer: *Writer, job: *const Job, pile: u64) Error!void {
    assert(pile >= 1);
    assert(job.found_count <= sp.found_max);
    var digits: [fits.decimalMax(u64)]u8 = undefined;
    try writer.raw(m("<h2>Add things</h2>\n<form method=\"get\"><p><label>Search by name <input name=\"find\""));
    try writer.attribute("value", job.findSlice());
    try writer.raw(m(std.fmt.comptimePrint(" minlength=\"{d}\" maxlength=\"{d}\" required></label> <button type=\"submit\">Search</button></p></form>\n", .{ stockpiles.find_size_min, sp.find_size_max })));
    if (job.find_len > 0 and job.found_count == 0) try writer.raw(m("<p>Nothing known has that in its name.</p>\n"));
    if (job.found_count > 0) try writer.raw(ul_start);
    for (job.foundSlice()) |*found| {
        try writer.raw(li_start);
        try writeIdForm(writer, pile, m("<input type=\"hidden\" name=\"do\" value=\"one\"><input type=\"hidden\" name=\"type\""));
        try writer.attribute("value", fits.print(&digits, "{d}", .{found.type_id}));
        try writer.raw(m(">"));
        try writer.text(found.name.slice());
        try writer.raw(m(" <label>Wanted <input name=\"wanted\" inputmode=\"numeric\" size=\"10\" value=\"1\" required></label> <button type=\"submit\">Add</button></form>"));
        try writer.raw(li_end);
    }
    if (job.found_count > 0) try writer.raw(ul_end);
    if (job.found_more) try writer.raw(m(std.fmt.comptimePrint("<p>More matched than the {d} shown: search for more of the name.</p>\n", .{sp.found_max})));
    try writeIdForm(writer, pile, m(std.fmt.comptimePrint(
        \\<input type="hidden" name="do" value="paste"><h3>A pasted list</h3>
        \\<p>A name and an amount on each line, as EVE&#39;s Multibuy and inventory copy them. The same thing twice adds up; lines that name nothing known are shown back.</p>
        \\<p><textarea name="paste" rows="8" cols="50" maxlength="{d}" required></textarea></p>
        \\<p><button type="submit">Add</button></p></form>
        \\
    , .{sp.paste_size_max})));
    if (job.lists_count > 0) try writeListPick(writer, job, pile, .from_list);
    try writer.raw(m("<p>A part of a build tree can be added from a thing&#39;s <a href=\"/build\">Build</a> page.</p>\n"));
}

fn writeAlerts(writer: *Writer, pile: u64, on: bool) Error!void {
    assert(pile >= 1);
    assert(writer.len > 0);
    try writer.raw(m(std.fmt.comptimePrint(
        \\<h2>Alerts</h2>
        \\<p>One alert when a thing falls below what is wanted, or below its own lower level; the next for it only once it was full again. Several things short at once are one message. It is judged only when every character that counts has a whole inventory read newer than the last judgment, so a failed or partial read never tells of a shortage. Checked every {d} minutes. Alerts come only while Stockpiles is ticked on the <a href="/notifications">notifications page</a>, which also chooses email or Discord, and only for characters whose Inventory is read, as My characters shows.</p>
        \\
    , .{constants.stockpile_judge_gap_s / 60})));
    if (on) {
        try writer.raw(m("<p>Alerts are on for this stockpile.</p>\n"));
        return writeIdForm(writer, pile, m("<input type=\"hidden\" name=\"do\" value=\"alerts\"><input type=\"hidden\" name=\"alerts\" value=\"off\"><button type=\"submit\">Turn alerts off</button></form>\n"));
    }
    try writer.raw(m("<p>Alerts are off for this stockpile.</p>\n"));
    try writeIdForm(writer, pile, m("<input type=\"hidden\" name=\"do\" value=\"alerts\"><input type=\"hidden\" name=\"alerts\" value=\"on\"><button type=\"submit\">Turn alerts on</button></form>\n"));
}

fn writePlace(writer: *Writer, pile: u64, place: ?u64) Error!void {
    assert(pile >= 1);
    assert(place == null or place.? >= 1);
    var digits: [fits.decimalMax(u64) + 32]u8 = undefined;
    try writer.raw(m("<h2>Where</h2>\n"));
    try writer.raw(p_start);
    try writer.text(if (place) |id| fits.print(&digits, "Only what is in place {d} counts.", .{id}) else "What is anywhere counts.");
    try writer.raw(p_end);
    try writeIdForm(writer, pile, m("<input type=\"hidden\" name=\"do\" value=\"place\"><p><label>Station or structure ID <input name=\"place\" inputmode=\"numeric\" size=\"14\""));
    try writer.attribute("value", if (place) |id| fits.print(&digits, "{d}", .{id}) else "");
    try writer.raw(m("></label> <button type=\"submit\">Set</button> Leave it empty for anywhere. The inventory page names each place and its ID.</p></form>\n"));
}

fn writeCharacters(writer: *Writer, job: *const Job, pile: u64, every: bool) Error!void {
    assert(pile >= 1);
    assert(job.characters_count <= sp.characters_max);
    var digits: [fits.decimalMax(u64)]u8 = undefined;
    try writer.raw(m("<h2>Which characters count</h2>\n"));
    try writeIdForm(writer, pile, m("<input type=\"hidden\" name=\"do\" value=\"characters\"><p><label><input type=\"radio\" name=\"every\" value=\"yes\""));
    if (every) try writer.raw(m(" checked"));
    try writer.raw(m("> Every character of yours</label><br><label><input type=\"radio\" name=\"every\" value=\"no\""));
    if (!every) try writer.raw(m(" checked"));
    try writer.raw(m("> Only those ticked:</label></p>\n<ul>\n"));
    for (job.charactersSlice()) |*character| {
        try writer.raw(m("<li><label><input type=\"checkbox\" name=\"c\""));
        try writer.attribute("value", fits.print(&digits, "{d}", .{character.id}));
        if (!every and character.counts) try writer.raw(m(" checked"));
        try writer.raw(m("> "));
        try writer.text(character.name.slice());
        try writer.raw(m("</label></li>\n"));
    }
    try writer.raw(m("</ul>\n<p><button type=\"submit\">Save</button></p></form>\n"));
}

// ---- Things from another page ------------------------------------------------------------

const send_start = m("<form method=\"post\" action=\"/stockpiles/do\"><input type=\"hidden\" name=\"do\" value=\"pick\"><input type=\"hidden\" name=\"things\"");

/// Writes a form that sends `wants` to a stockpile the person then picks, with the
/// button's words `label`, or says they are too many. It is a form of its own: write it
/// outside any other.
pub fn writeSendForm(writer: *Writer, comptime label: []const u8, wants: []const shopping.Want) Error!void {
    assert(wants.len >= 1);
    assert(writer.context == .text);
    const too_many = m("<p>These are too many to send to a stockpile at once: paste them into one instead.</p>\n");
    if (wants.len > sp.adds_max) return writer.raw(too_many);
    var buffer: [things_size_max]u8 = undefined;
    const things = lists_page.writeThings(wants, &buffer);
    if (things.len > lists_page.send_size_max) return writer.raw(too_many);
    try writer.raw(send_start);
    try writer.attribute("value", things);
    try writer.raw(m("><button type=\"submit\">"));
    try writer.raw(m(label));
    try writer.raw(m("</button></form>\n"));
}

/// Renders the choice of stockpile for things another page sent.
pub fn renderPick(buffer: []u8, job: *const Job) []const u8 {
    assert(buffer.len >= notice_size_max);
    assert(job.done and job.failure == null and job.action == .pick);
    var writer: Writer = .init(buffer);
    // Thirty escaped names and the things fit.
    comptime assert(4096 + sp.piles_max * (sp.name_size_max * 6 + 64) + things_size_max + 1024 <= notice_size_max);
    writePick(&writer, job) catch unreachable;
    return writer.written();
}

fn writePick(writer: *Writer, job: *const Job) Error!void {
    assert(writer.len == 0);
    assert(job.wants_count >= 1);
    var digits: [96]u8 = undefined;
    try writer.raw(m(head("Add to a stockpile") ++ "<h1>Add to a stockpile</h1>\n"));
    try writer.raw(p_start);
    try writer.text(fits.print(&digits, "{d} things to add, each wanted in the amount shown. The same thing twice adds up.", .{job.wants_count}));
    try writer.raw(p_end);
    if (job.piles_count == 0) {
        try writer.raw(m("<p>You have no stockpiles yet. <a href=\"/stockpiles\">Make one</a>, then come back and add again.</p>\n"));
        return writer.raw(body_end);
    }
    var things: [things_size_max]u8 = undefined;
    try writer.raw(m("<form method=\"post\" action=\"/stockpiles/do\"><input type=\"hidden\" name=\"do\" value=\"add\"><input type=\"hidden\" name=\"things\""));
    try writer.attribute("value", lists_page.writeThings(job.wantsSlice(), &things));
    try writer.raw(m("><p><label>Stockpile <select name=\"pile\" required>\n"));
    for (job.pilesSlice()) |*pile| {
        try writer.raw(m("<option"));
        try writer.attribute("value", fits.print(&digits, "{d}", .{pile.id}));
        try writer.raw(m(">"));
        try writer.text(pile.name.slice());
        try writer.text(fits.print(&digits, " ({d} things)", .{pile.things}));
        try writer.raw(m("</option>\n"));
    }
    try writer.raw(m("</select></label> <button type=\"submit\">Add</button></p></form>\n"));
    try writer.raw(body_end);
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
    assert(job.action != .index and job.action != .pile and job.action != .pick);
    try writer.raw(notice_head);
    try writer.raw(p_start);
    try writer.text(noticeText(job));
    try writer.raw(p_end);
    if (job.action == .paste and job.added != null and job.added.?.refusal == null) try writeLines(writer, job);
    if (job.action == .add and job.added != null and job.unmatched.count() > 0) {
        var digits: [96]u8 = undefined;
        try writer.raw(p_start);
        try writer.text(fits.print(&digits, "{d} things aren't known to the static data and weren't added.", .{job.unmatched.count()}));
        try writer.raw(p_end);
    }
    if (job.action == .to_list and job.added != null and job.added.?.refusal == null) {
        try writer.raw(p_start);
        try writer.numberedLink("/lists/", job.action.to_list.list);
        try writer.text("See the shopping list");
        try writer.raw(m("</a></p>\n"));
    }
    if (backOf(job)) |pile| {
        try writer.raw(p_start);
        try writer.numberedLink(pile_prefix, pile);
        try writer.text("Back to the stockpile");
        try writer.raw(m("</a></p>\n"));
    }
    try writer.raw(m("<p><a href=\"/stockpiles\">Back to your stockpiles</a></p>\n"));
    try writer.raw(body_end);
}

/// The stockpile a notice leads back to: the one the form changed or made, if it is there.
fn backOf(job: *const Job) ?u64 {
    assert(job.done);
    const number = job.number orelse 0;
    if (job.action == .make) return if (number > 0) @intCast(number) else null;
    if (job.action == .delete) return null;
    const pile = job.action.pileOf() orelse return null;
    assert(pile >= 1);
    if (job.added) |added| if (added.refusal == .not_owner) return null;
    return if (job.number == 0) null else pile;
}

fn noticeText(job: *const Job) []const u8 {
    assert(job.done and job.failure == null);
    assert(job.added != null or (job.action != .paste and job.action != .add and job.action != .from_list and job.action != .to_list));
    const number = job.number orelse 0;
    const gone = "That stockpile isn't yours, or it was deleted.";
    const not_there = "That thing isn't in the stockpile, or the stockpile isn't yours.";
    return switch (job.action) {
        .index, .pile, .pick => unreachable, // Their reads are written, never told.
        .make => if (number > 0) "Made the stockpile." else std.fmt.comptimePrint("You keep {d} stockpiles, the most one person may: delete one first.", .{sp.piles_max}),
        .rename => if (number == 1) "Renamed the stockpile." else gone,
        .delete => if (number == 1) "Deleted the stockpile." else gone,
        .place => if (number == 1) "Changed where the stockpile is." else gone,
        .alerts => |a| if (number != 1) gone else if (a.on) "Alerts are on for this stockpile." else "Alerts are off for this stockpile.",
        .characters => if (number == 1) "Changed which characters count." else gone,
        .thing => if (number == 1) "Changed the amounts." else not_there,
        .remove => if (number == 1) "Took it off the stockpile." else not_there,
        .paste, .add, .from_list => addedText(job.added.?, false),
        .to_list => addedText(job.added.?, true),
    };
}

fn addedText(added: sp.Added, to_list: bool) []const u8 {
    assert(added.after >= -2);
    assert(added.refusal == null or added.put == 0);
    const refusal = added.refusal orelse return if (added.put == 0)
        (if (to_list) "Nothing is short, so nothing was put on the list." else "Nothing was added.")
    else if (to_list) "Put what is short on the shopping list." else "Added to the stockpile.";
    return switch (refusal) {
        .not_owner => if (to_list) "That stockpile or list isn't yours, or it was deleted." else "That stockpile or list isn't yours, or it was deleted.",
        .too_much => if (to_list) std.fmt.comptimePrint(
            "Nothing was put on the list: it would hold more than {d} things, or an amount past {d}.",
            .{ shopping.things_max, shopping.quantity_max },
        ) else std.fmt.comptimePrint(
            "Nothing was added: the stockpile would want more than {d} things, or an amount past {d}.",
            .{ sp.things_max, sp.quantity_max },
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
        try writer.raw(m("<p>These lines couldn't be read: a name and then an amount, as EVE copies them.</p>\n"));
        try writer.raw(ul_start);
        for (job.paste.slice()) |*line| if (!line.readable()) try writeLine(writer, job, line);
        try writer.raw(ul_end);
    }
    if (job.unmatched.count() > 0) {
        try writer.raw(m("<p>These lines name nothing known, and weren't added:</p>\n"));
        try writer.raw(ul_start);
        for (0..job.sent_count) |place| {
            if (job.unmatched.isSet(place)) try writeLine(writer, job, job.sentLine(@intCast(place)));
        }
        try writer.raw(ul_end);
    }
}

fn writeLine(writer: *Writer, job: *const Job, line: *const paste_mod.Line) Error!void {
    assert(line.number >= 1);
    assert(job.action == .paste);
    var digits: [24]u8 = undefined;
    try writer.raw(li_start);
    try writer.text(fits.print(&digits, "Line {d}: ", .{line.number}));
    try writer.text(job.paste.nameOf(job.textSlice(), line));
    try writer.raw(li_end);
}

// ---- Tests -------------------------------------------------------------------------------

const testing = std.testing;

fn refuses(body: []const u8, paste_buffer: *[sp.paste_size_max]u8) FormError!void {
    assert(body.len > 0);
    var parsed: Form = undefined;
    try parseForm(body, paste_buffer, &parsed);
    assert(parsed.do == .make or parsed.do == .pick or parsed.pile >= 1);
}

test "stockpiles page: only its own paths are its targets, and a view is read strictly" {
    try testing.expectEqual(Target.piles, targetOf("/stockpiles").?);
    try testing.expectEqual(Target.do, targetOf("/stockpiles/do").?);
    try testing.expectEqual(Target.pile, targetOf("/stockpiles/12?find=trit").?);
    for ([_][]const u8{ "/stockpiles/", "/stockpiles/0", "/stockpiles/x", "/stockpiles/1/2", "/stockpilesx", "/stockpile" }) |target| {
        try testing.expect(targetOf(target) == null);
    }
    var view: View = .{};
    try viewOf("/stockpiles/12?find=+Trit%C3%A1+", &view);
    try testing.expectEqual(@as(u64, 12), view.pile);
    try testing.expectEqualStrings("Trit\xc3\xa1", view.findSlice());
    try viewOf("/stockpiles/12?find=", &view);
    try testing.expectEqualStrings("", view.findSlice());
    for ([_][]const u8{ "/stockpiles/12?find=a", "/stockpiles/12?find=%09ab", "/stockpiles/12?find=ab%C2%85", "/stockpiles/12?find=%ff%fe", "/stockpiles/12?find=a&find=b", "/stockpiles/12?find=%zz" }) |target| {
        try testing.expectError(error.QueryInvalid, viewOf(target, &view));
    }
    const long: [65]u8 = @splat('a');
    try testing.expectError(error.QueryInvalid, viewOf("/stockpiles/12?find=" ++ long, &view));
}

test "stockpiles page: each form is read by name, and its fields checked" {
    var paste: [sp.paste_size_max]u8 = undefined;
    const f = try testing.allocator.create(Form);
    defer testing.allocator.destroy(f);
    try parseForm("do=make&name=+Doctrine+", &paste, f);
    try testing.expectEqualStrings("Doctrine", f.action().make);
    try parseForm("do=thing&pile=3&type=34&wanted=1000&low=", &paste, f);
    try testing.expectEqual(@as(?u64, null), f.action().thing.low);
    try parseForm("do=thing&pile=3&type=34&wanted=1000&low=999", &paste, f);
    try testing.expectEqual(@as(?u64, 999), f.action().thing.low);
    try parseForm("do=one&pile=3&type=34&wanted=5", &paste, f);
    try testing.expectEqual(@as(u64, 5), f.action().add.wants[0].quantity);
    try parseForm("do=place&pile=3&place=", &paste, f);
    try testing.expectEqual(@as(?u64, null), f.action().place.place);
    try parseForm("do=place&pile=3&place=60003760", &paste, f);
    try testing.expectEqual(@as(?u64, 60003760), f.action().place.place);
    try parseForm("do=alerts&pile=3&alerts=on", &paste, f);
    try testing.expect(f.action().alerts.on);
    try parseForm("do=characters&pile=3&every=no&c=90000001&c=90000002", &paste, f);
    try testing.expectEqualStrings("90000001,90000002", f.action().characters.ids);
    try parseForm("do=characters&pile=3&every=yes", &paste, f);
    try testing.expect(f.action().characters.every);
    try parseForm("do=to_list&pile=3&list=4", &paste, f);
    try testing.expectEqual(@as(u64, 4), f.action().to_list.list);
    try testing.expectError(error.AmountInvalid, refuses("do=thing&pile=3&type=34&wanted=10&low=10", &paste));
    try testing.expectError(error.AmountInvalid, refuses("do=thing&pile=3&type=34&wanted=0", &paste));
    try testing.expectError(error.AmountInvalid, refuses("do=one&pile=3&type=34&wanted=1000000000001", &paste));
    try testing.expectError(error.AmountInvalid, refuses("do=remove&pile=3&type=2147483648", &paste));
    try testing.expectError(error.CharactersInvalid, refuses("do=characters&pile=3&every=no", &paste));
    try testing.expectError(error.CharactersInvalid, refuses("do=characters&pile=3&every=no&c=0", &paste));
    try testing.expectError(error.ChoiceInvalid, refuses("do=alerts&pile=3&alerts=yes", &paste));
    try testing.expectError(error.IdInvalid, refuses("do=place&pile=3&place=-4", &paste));
    try testing.expectError(error.NameInvalid, refuses("do=rename&pile=3&name=a%09b", &paste));
    // A C1 control, which the name's CHECK refuses, is refused here first.
    try testing.expectError(error.NameInvalid, refuses("do=rename&pile=3&name=a%C2%9Fb", &paste));
    try testing.expectError(error.NameInvalid, refuses("do=make&name=%C2%80", &paste));
    try testing.expectError(error.FieldInvalid, refuses("do=delete", &paste));
    try testing.expectError(error.ChoiceInvalid, refuses("do=drop&pile=3", &paste));
}

test "stockpiles page: a page of many characters' ticks is refused past a person's characters" {
    var paste: [sp.paste_size_max]u8 = undefined;
    var body: [8 * 1024]u8 = undefined;
    var writer: std.Io.Writer = .fixed(&body);
    try writer.writeAll("do=characters&pile=3&every=no");
    for (0..sp.characters_max) |at| try writer.print("&c={d}", .{90000000 + at});
    const f = try testing.allocator.create(Form);
    defer testing.allocator.destroy(f);
    try parseForm(writer.buffered(), &paste, f);
    try testing.expectEqual(@as(usize, sp.characters_max), std.mem.count(u8, f.action().characters.ids, ",") + 1);
    try writer.writeAll("&c=1");
    try testing.expectError(error.CharactersInvalid, refuses(writer.buffered(), &paste));
}

fn testJob(action: sp.Action) !*Job {
    const job = try testing.allocator.create(Job);
    try job.init(5, action);
    job.done = true;
    return job;
}

test "stockpiles page: a stockpile's page shows each thing, its meter and its forms, in one form each" {
    const job = try testJob(.{ .pile = .{ .pile = 3, .find = "trit" } });
    defer testing.allocator.destroy(job);
    job.head = .{ .place = 60003760, .every = false, .alerts = true, .name = .{} };
    job.head.?.name.set("Doctrine <b>");
    job.things[0] = .{ .type_id = 34, .wanted = 1000, .low = 100, .held = 600, .coming = 50, .ends_at = 1798761600, .told = true, .name = .{} };
    job.things[0].name.set("Tritanium");
    job.things[1] = .{ .type_id = 99, .wanted = 1, .low = null, .held = 3, .coming = 0, .ends_at = null, .told = false, .name = .{} };
    job.things_count = 2;
    job.characters[0] = .{ .id = 90000001, .counts = true, .name = .{} };
    job.characters[0].name.set("Able");
    job.characters_count = 1;
    job.lists[0] = .{ .id = 4, .name = .{} };
    job.lists[0].name.set("Fuel");
    job.lists_count = 1;
    job.found[0] = .{ .type_id = 34, .name = .{} };
    job.found[0].name.set("Tritanium");
    job.found_count = 1;
    const buffer = try testing.allocator.alloc(u8, page_size_max);
    defer testing.allocator.free(buffer);
    const page = renderPile(buffer, job);
    const has = struct {
        fn in(text: []const u8, part: []const u8) bool {
            return std.mem.find(u8, text, part) != null;
        }
    }.in;
    try testing.expect(has(page, "<h1>Doctrine &lt;b&gt;</h1>"));
    try testing.expect(has(page, "<td>Tritanium</td><td>1,000</td><td>600</td><td>400</td><td><meter min=\"0\" max=\"1000\" value=\"600\"></meter></td><td>50, the first by 2027-01-01 00:00 EVE time</td><td>100 (told)</td>"));
    try testing.expect(has(page, "<td>Type 99</td><td>1</td><td>3</td><td>0</td><td><meter min=\"0\" max=\"1\" value=\"1\"></meter>"));
    try testing.expect(has(page, "value=\"to_list\""));
    try testing.expect(has(page, "value=\"from_list\""));
    try testing.expect(has(page, "<input name=\"find\" value=\"trit\""));
    try testing.expect(has(page, "value=\"one\"><input type=\"hidden\" name=\"type\" value=\"34\">Tritanium"));
    try testing.expect(has(page, "Only what is in place 60003760 counts."));
    try testing.expect(has(page, "name=\"c\" value=\"90000001\" checked> Able"));
    try testing.expect(has(page, "Alerts are on for this stockpile.") and has(page, "value=\"off\""));
    try testing.expect(has(page, "Corporation hangars come with a later release."));
    try testing.expect(has(page, html.layout.nav));
    try testing.expect(!html.layout.formsNest(page));
}

test "stockpiles page: the index, a pick and a notice" {
    const job = try testJob(.index);
    defer testing.allocator.destroy(job);
    job.piles[0] = .{ .id = 3, .place = null, .alerts = true, .things = 4, .short = 1, .name = .{} };
    job.piles[0].name.set("Doctrine");
    job.piles_count = 1;
    const buffer = try testing.allocator.alloc(u8, page_size_max);
    defer testing.allocator.free(buffer);
    var page = renderIndex(buffer, job);
    try testing.expect(std.mem.find(u8, page, "<a href=\"/stockpiles/3\">Doctrine</a>: 4 things, 1 short, alerts on") != null);
    const pile = job.piles[0];
    try job.init(5, .{ .pick = &.{.{ .type_id = 34, .quantity = 10 }} });
    job.done = true;
    job.piles[0] = pile;
    job.piles_count = 1;
    page = renderPick(buffer, job);
    try testing.expect(std.mem.find(u8, page, "name=\"things\" value=\"34-10.\"><p><label>Stockpile <select name=\"pile\" required>\n<option value=\"3\">Doctrine (4 things)") != null);
    try testing.expect(!html.layout.formsNest(page));
    try job.init(5, .{ .to_list = .{ .pile = 3, .list = 4 } });
    job.done = true;
    job.added = .{ .after = 2, .put = 2, .refusal = null };
    page = renderNotice(buffer, job);
    try testing.expect(std.mem.find(u8, page, "Put what is short on the shopping list.") != null);
    try testing.expect(std.mem.find(u8, page, "<a href=\"/lists/4\">See the shopping list</a>") != null);
    try testing.expect(std.mem.find(u8, page, "<a href=\"/stockpiles/3\">Back to the stockpile</a>") != null);
    try job.init(5, .{ .alerts = .{ .pile = 3, .on = true } });
    job.done = true;
    job.number = 0;
    page = renderNotice(buffer, job);
    try testing.expect(std.mem.find(u8, page, "That stockpile isn&#39;t yours, or it was deleted.") != null);
    try testing.expect(std.mem.find(u8, page, "Back to the stockpile") == null);
}
