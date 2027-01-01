//! The contact email's pages (roadmap core 66, the pages): its section on the account page,
//! the page a confirmation link opens, the page that says how a form went, the
//! confirmation email's words, and the privacy page.
//!
//! Job:
//!   Read the three forms a browser posts (a new address, a removal, a confirmation) and
//!   write each page. The account page's section shows the pilot's own addresses, the only
//!   place an address is ever shown. A confirmation link opens a page with a Confirm
//!   button, because mail scanners open links by themselves: only the button's POST
//!   confirms. The email's link is built from the site's own origin, never a request's Host.
//!
//! Inputs:
//!   Form bodies, untrusted: every check is a named error. Addresses opened from storage,
//!   already checked by src/users/contact.zig.
//!
//! Outputs:
//!   A checked address or token from a form; each page or the email's text in the caller's
//!   buffer.
//!
//! Limits: `section_size_max`, `confirm_page_size_max`, `notice_page_size_max`,
//! `privacy_page_size_max`, `mail_text_size_max`, each checked against its buffer.

const std = @import("std");
const assert = std.debug.assert;
const constants = @import("../constants.zig");
const html = @import("../html/root.zig");
const contact = @import("../users/contact.zig");
const form = @import("form.zig");
const account_page = @import("account_page.zig");
const unsubscribe = @import("../mail/unsubscribe.zig");

/// Where the account page's forms post a new address and a removal.
pub const set_path = "/account/contact";
pub const remove_path = "/account/contact/remove";
/// Where the account page's choices post.
pub const choices_path = "/account/contact/choices";
/// The page a confirmation link opens, and where its button posts.
pub const confirm_page_path = "/contact";
pub const confirm_path = "/contact/confirm";
/// The privacy page.
pub const privacy_path = "/privacy";

const escape = html.render.escape_expansion_max;

pub const FormError = error{
    /// A field the form always sends is missing, named twice, or badly escaped.
    FieldInvalid,
    /// An address the rules refuse (src/users/contact.zig).
    AddressInvalid,
    /// A removal without its box ticked.
    NotConfirmed,
    /// A token that isn't one a link carries.
    TokenInvalid,
};

/// The address a set form names.
pub fn parseSetForm(body: []const u8) FormError!contact.Address {
    assert(body.len <= constants.http_request_size_max);
    const encoded = (form.value(body, "address") catch return error.FieldInvalid) orelse return error.FieldInvalid;
    var buffer: [contact.address_size_max]u8 = undefined;
    defer std.crypto.secureZero(u8, &buffer);
    const text = form.decode(encoded, &buffer) catch return error.AddressInvalid;
    // A browser's email input trims outer spaces; a pasted address may keep them.
    const trimmed = std.mem.trim(u8, text, " ");
    const address = contact.parseAddress(trimmed) catch return error.AddressInvalid;
    assert(address.len == trimmed.len);
    return address;
}

/// A removal: its "confirm=yes" box must be ticked.
pub fn parseRemoveForm(body: []const u8) FormError!void {
    assert(body.len <= constants.http_request_size_max);
    const confirm = (form.value(body, "confirm") catch return error.FieldInvalid) orelse return error.NotConfirmed;
    if (!std.mem.eql(u8, confirm, "yes")) return error.NotConfirmed;
}

/// The choices a choices form names: each box sends "on" when ticked and nothing when not.
pub fn parseChoicesForm(body: []const u8) FormError!contact.Choices {
    assert(body.len <= constants.http_request_size_max);
    var choices: contact.Choices = .{};
    inline for (.{ "leadership", "alerts" }) |name| {
        const value = form.value(body, name) catch return error.FieldInvalid;
        if (value) |text| {
            if (!std.mem.eql(u8, text, "on")) return error.FieldInvalid;
            @field(choices, name) = true;
        }
    }
    // An empty form turns both off.
    assert(body.len > 0 or !(choices.leadership or choices.alerts));
    return choices;
}

/// The token in a confirmation form's body, or a link's query: its `t` field.
pub fn parseToken(fields: []const u8) FormError![contact.token_length]u8 {
    assert(fields.len <= constants.http_request_size_max);
    // Base64url's alphabet needs no escape: an escaped token isn't one a link carries.
    const text = (form.value(fields, "t") catch return error.FieldInvalid) orelse return error.TokenInvalid;
    const token = contact.decodeToken(text) orelse return error.TokenInvalid;
    assert(token.len == contact.token_length);
    return token;
}

// ---- The email -------------------------------------------------------------------------

pub const subject = "Confirm your contact email for Coalition Connection";

const text_head = "Someone asked to use this address as their contact email on ";
const text_link = ".\n\nIf it was you, open this link while logged in there as the pilot who asked, and press Confirm:\n";
const text_tail = "\n\nThe link works once, for 24 hours. If it wasn't you, ignore this email: nothing changes, " ++
    "and this address is not used.\n";

/// The longest text: the fixed parts, the origin twice at its longest, the path and token.
pub const mail_text_size_max: u32 = text_head.len + 2 * constants.sso_callback_url_size_max + text_link.len +
    confirm_page_path.len + "?t=".len + contact.token_text_length + text_tail.len;

comptime {
    assert(mail_text_size_max <= constants.mail_text_size_max);
    assert(subject.len <= constants.mail_subject_size_max);
    assert(contact.token_hours == 24);
}

/// Writes the confirmation email's text for the site at `origin` ("https://host") and
/// the token's link text into `out`.
pub fn confirmationText(out: *[mail_text_size_max]u8, origin: []const u8, token: *const contact.TokenText) []const u8 {
    assert(std.mem.startsWith(u8, origin, "https://"));
    assert(origin.len <= constants.sso_callback_url_size_max);
    comptime assert(text_head.len + 2 * constants.sso_callback_url_size_max + text_link.len + confirm_page_path.len +
        "?t=".len + @typeInfo(contact.TokenText).array.len + text_tail.len <= mail_text_size_max);
    const written = std.fmt.bufPrint(out, text_head ++ "{s}" ++ text_link ++ "{s}" ++ confirm_page_path ++ "?t={s}" ++ text_tail, .{
        origin, origin, token,
    }) catch unreachable;
    assert(std.mem.find(u8, written, token) != null);
    return written;
}

// ---- The account page's section ----------------------------------------------------------

/// What the section shows: the pilot's own addresses, opened.
pub const View = struct {
    confirmed: ?[]const u8 = null,
    pending: ?[]const u8 = null,
    /// When the pending address's link ends, in Unix seconds.
    pending_ends: i64 = 0,
    /// Whether anything is stored to remove: an address shown, or one that can't be (a
    /// pending one whose link has ended, or a row that won't open).
    removable: bool = false,
    /// The choices, shown only while an address is confirmed.
    choices: ?contact.Choices = null,
};

const section_start = html.markup(
    \\<h2>Contact email</h2>
    \\<p>An address to reach you outside the game. Only you see it, here; leaders and admins never do.
    \\A new address is used only once you confirm it from the email we send there.</p>
    \\
);
const confirmed_start = html.markup("<p>Your address: <strong>");
const confirmed_end = html.markup("</strong></p>\n");
const confirmed_none = html.markup("<p>You have no confirmed address.</p>\n");
const pending_start = html.markup("<p>Waiting for you to confirm: <strong>");
const pending_middle = html.markup("</strong>. Open the link we sent there, while logged in here, before ");
const pending_end = html.markup(" UTC.</p>\n");
const set_form = html.markup(
    \\<form method="post" action="
++ set_path ++
    \\">
    \\<p><label for="contact_address">New address</label> <input type="email" id="contact_address" name="address" maxlength="254" required>
    \\<button type="submit">Send a confirmation link</button></p>
    \\<p>At most three confirmation emails a day.</p>
    \\</form>
    \\
);
const remove_form = html.markup(
    \\<form method="post" action="
++ remove_path ++
    \\">
    \\<p><label><input type="checkbox" name="confirm" value="yes" required> Remove my addresses</label>
    \\<button type="submit">Remove</button></p>
    \\</form>
    \\
);

const choices_start = html.markup(
    \\<form method="post" action="
++ choices_path ++
    \\">
    \\<p>Email me at this address about:</p>
    \\
);
const leadership_box = html.markup("<p><label><input type=\"checkbox\" name=\"leadership\" value=\"on\"");
const leadership_label = html.markup("> Messages from leadership</label></p>\n");
const alerts_box = html.markup("<p><label><input type=\"checkbox\" name=\"alerts\" value=\"on\"");
const alerts_label = html.markup("> Alerts: the kinds you choose by email on <a href=\"/notifications\">your notifications page</a>, " ++
    "at most one email an hour</label></p>\n");
const box_checked = html.markup(" checked");
const choices_end = html.markup(
    \\<p><button type="submit">Save choices</button> Every such email has a link to stop them.</p>
    \\</form>
    \\
);
const choices_size_max: u32 = choices_start.trusted_bytes.len + leadership_box.trusted_bytes.len +
    leadership_label.trusted_bytes.len + alerts_box.trusted_bytes.len + alerts_label.trusted_bytes.len +
    2 * box_checked.trusted_bytes.len + choices_end.trusted_bytes.len;

/// The longest section: both addresses at their longest, every byte escaped, and every form.
pub const section_size_max: u32 = section_start.trusted_bytes.len + confirmed_start.trusted_bytes.len +
    contact.address_size_max * escape + confirmed_end.trusted_bytes.len + pending_start.trusted_bytes.len +
    contact.address_size_max * escape + pending_middle.trusted_bytes.len + account_page.moment_size +
    pending_end.trusted_bytes.len + set_form.trusted_bytes.len + remove_form.trusted_bytes.len + choices_size_max;

comptime {
    assert(confirmed_none.trusted_bytes.len <= confirmed_start.trusted_bytes.len + confirmed_end.trusted_bytes.len);
    assert(contact.confirmations_daily_max == 3 and contact.address_size_max == 254);
}

/// Writes the section: the confirmed address or none, the pending one with when its link
/// ends, the form for a new address, and the removal when there is anything to remove.
pub fn renderSection(writer: *html.Writer, view: *const View) html.render.Error!void {
    assert(view.confirmed == null or view.confirmed.?.len <= contact.address_size_max);
    assert(view.pending == null or view.pending_ends > 0);
    // What is shown is stored, so it can be removed.
    assert(view.removable or (view.confirmed == null and view.pending == null));
    const start = writer.len;
    try writer.raw(section_start);
    if (view.confirmed) |address| {
        try writer.raw(confirmed_start);
        try writer.text(address);
        try writer.raw(confirmed_end);
    } else {
        try writer.raw(confirmed_none);
    }
    if (view.pending) |address| {
        var moment: [account_page.moment_size]u8 = undefined;
        try writer.raw(pending_start);
        try writer.text(address);
        try writer.raw(pending_middle);
        try writer.text(account_page.formatMoment(&moment, view.pending_ends));
        try writer.raw(pending_end);
    }
    if (view.choices) |choices| try renderChoices(writer, choices);
    try writer.raw(set_form);
    if (view.removable) try writer.raw(remove_form);
    assert(writer.len - start <= section_size_max);
}

/// The choices form, each box ticked as stored.
fn renderChoices(writer: *html.Writer, choices: contact.Choices) html.render.Error!void {
    const start = writer.len;
    try writer.raw(choices_start);
    try writer.raw(leadership_box);
    if (choices.leadership) try writer.raw(box_checked);
    try writer.raw(leadership_label);
    try writer.raw(alerts_box);
    if (choices.alerts) try writer.raw(box_checked);
    try writer.raw(alerts_label);
    try writer.raw(choices_end);
    assert(writer.len - start <= choices_size_max);
    assert(writer.len > start);
}

// ---- The confirmation page ---------------------------------------------------------------

const page_head = html.markup(
    \\<!doctype html>
    \\<html lang="en">
    \\<head>
    \\<meta charset="utf-8">
    \\<meta name="viewport" content="width=device-width, initial-scale=1">
    \\
++ html.layout.style_link ++
    \\<meta name="referrer" content="strict-origin">
    \\
);
const confirm_start = html.markup(
    \\<title>Confirm your contact email - Coalition Connection</title>
    \\</head>
    \\<body>
    \\<h1>Confirm your contact email</h1>
    \\<p>Press Confirm while logged in here as the pilot who asked for this address. The link works once.</p>
    \\<form method="post" action="
++ confirm_path ++
    \\">
    \\<input type="hidden" name="t"
);
const confirm_end = html.markup(
    \\>
    \\<p><button type="submit">Confirm</button></p>
    \\</form>
    \\<p><a href="/">Home</a></p>
    \\</body>
    \\</html>
    \\
);

pub const confirm_page_size_max: u32 = page_head.trusted_bytes.len + confirm_start.trusted_bytes.len +
    " value=\"\"".len + contact.token_text_length + confirm_end.trusted_bytes.len;

/// Writes the page a confirmation link opens: the token in a hidden field, and the button.
pub fn renderConfirm(buffer: []u8, token: *const [contact.token_length]u8) html.render.Error![]const u8 {
    assert(buffer.len >= confirm_page_size_max);
    var writer: html.Writer = .init(buffer[0..confirm_page_size_max]);
    try writer.raw(page_head);
    try writer.raw(confirm_start);
    var text = contact.encodeToken(token);
    defer std.crypto.secureZero(u8, &text);
    try writer.attribute("value", &text);
    try writer.raw(confirm_end);
    const written = writer.written();
    assert(std.mem.endsWith(u8, written, "</html>\n"));
    return written;
}

// ---- The unsubscribe page ----------------------------------------------------------------

const unsubscribe_start = html.markup(
    \\<title>Unsubscribe - Coalition Connection</title>
    \\</head>
    \\<body>
    \\<h1>Unsubscribe</h1>
    \\<p>Press the button to stop getting
);
// No action: the form posts back to the link the page was opened from, query and all.
const unsubscribe_end = html.markup(
    \\ by email. You need not be logged in.</p>
    \\<form method="post">
    \\<p><button type="submit">Unsubscribe</button></p>
    \\</form>
    \\<p>Your other email choices are on <a href="/account">your account page</a>.</p>
    \\</body>
    \\</html>
    \\
);
const topic_words_size_max: u32 = " messages from leadership".len;

pub const unsubscribe_page_size_max: u32 = page_head.trusted_bytes.len + unsubscribe_start.trusted_bytes.len +
    topic_words_size_max + unsubscribe_end.trusted_bytes.len;

/// Writes the page an unsubscribe link opens: what it turns off, and the button, which
/// posts back to the same link. Opening it changes nothing.
pub fn renderUnsubscribe(buffer: []u8, topic: unsubscribe.Topic) html.render.Error![]const u8 {
    assert(buffer.len >= unsubscribe_page_size_max);
    var writer: html.Writer = .init(buffer[0..unsubscribe_page_size_max]);
    try writer.raw(page_head);
    try writer.raw(unsubscribe_start);
    const words: []const u8 = switch (topic) {
        .leadership => " messages from leadership",
        .alerts => " alerts",
    };
    assert(words.len <= topic_words_size_max);
    try writer.text(words);
    try writer.raw(unsubscribe_end);
    const written = writer.written();
    assert(std.mem.endsWith(u8, written, "</html>\n"));
    return written;
}

// ---- How a form went ---------------------------------------------------------------------

/// What a contact form or a confirmation came to, when it isn't back to the account page.
pub const Notice = enum(u8) {
    /// The address set: the email is on its way.
    sent,
    /// Each of the set's refusals.
    confirmations,
    person_cap,
    install_cap,
    queue_full,
    /// The address is confirmed.
    confirmed,
    /// A confirmation that changed nothing: used, late, someone else's, or no such link.
    link_failed,
    /// An unsubscribe link posted: that topic is off.
    unsubscribed_leadership,
    unsubscribed_alerts,
    /// An unsubscribe link that doesn't check out, or whose key is gone: nothing changed.
    unsubscribe_failed,

    pub fn fromRefusal(refusal: contact.Refusal) Notice {
        const notice: Notice = switch (refusal) {
            .confirmations => .confirmations,
            .person_cap => .person_cap,
            .install_cap => .install_cap,
            .queue_full => .queue_full,
        };
        assert(notice != .sent and notice != .confirmed and notice != .link_failed and notice != .unsubscribe_failed);
        return notice;
    }

    pub fn text(notice: Notice) []const u8 {
        const result: []const u8 = switch (notice) {
            .sent => "We sent a confirmation link to that address. Open it while logged in here; it works for 24 hours. Until then your old address, if any, stays.",
            .confirmed => "Your contact email is confirmed.",
            .link_failed => "This link changed nothing: it was used already, it has ended, or it was sent for another pilot. Log in as the pilot who asked, or ask for a new link from your account page.",
            .unsubscribed_leadership => "You will get no more messages from leadership by email. You can change this on your account page.",
            .unsubscribed_alerts => "You will get no more alerts by email. You can change this on your account page.",
            .unsubscribe_failed => "This link no longer works. Your email choices are on your account page.",
            .confirmations => contact.Refusal.confirmations.text(),
            .person_cap => contact.Refusal.person_cap.text(),
            .install_cap => contact.Refusal.install_cap.text(),
            .queue_full => contact.Refusal.queue_full.text(),
        };
        assert(result.len > 0 and result.len <= notice_text_size_max);
        return result;
    }
};

/// Bytes of a notice's words at most.
pub const notice_text_size_max: u32 = 200;

const notice_start = html.markup(
    \\<title>Contact email - Coalition Connection</title>
    \\</head>
    \\<body>
    \\<h1>Contact email</h1>
    \\<p>
);
const notice_end = html.markup(
    \\</p>
    \\<p><a href="/account">Your account</a></p>
    \\</body>
    \\</html>
    \\
);

pub const notice_page_size_max: u32 = page_head.trusted_bytes.len + notice_start.trusted_bytes.len +
    notice_text_size_max * escape + notice_end.trusted_bytes.len;

/// Writes the page that says how a contact form or a confirmation went.
pub fn renderNotice(buffer: []u8, notice: Notice) html.render.Error![]const u8 {
    assert(buffer.len >= notice_page_size_max);
    assert(notice.text().len <= notice_text_size_max);
    var writer: html.Writer = .init(buffer[0..notice_page_size_max]);
    try writer.raw(page_head);
    try writer.raw(notice_start);
    try writer.text(notice.text());
    try writer.raw(notice_end);
    const written = writer.written();
    assert(std.mem.endsWith(u8, written, "</html>\n"));
    return written;
}

// ---- The privacy page --------------------------------------------------------------------

/// The privacy page: only what the code does today. Each claim names, in a comment in the
/// pull request that added it, the file that does it; change both together.
const privacy_page = html.markup(
    \\<!doctype html>
    \\<html lang="en">
    \\<head>
    \\<meta charset="utf-8">
    \\<meta name="viewport" content="width=device-width, initial-scale=1">
    \\
++ html.layout.style_link ++
    \\<title>Privacy - Coalition Connection</title>
    \\</head>
    \\<body>
    \\<h1>Privacy</h1>
    \\<p>What this site keeps about you, who can see it, how long it keeps it, and how to remove it.</p>
    \\<h2>What it keeps</h2>
    \\<ul>
    \\<li>For each EVE character you log in with: its character ID, its name, the owner hash EVE gives it,
    \\when you added it, and the label you give it. One of them is your main.</li>
    \\<li>For each of those characters: its corporation, alliance and faction, and when they were first known or
    \\last changed, checked about once an hour from EVE's public data (once a day for a character EVE won't answer
    \\about), for as long as the character is linked here.</li>
    \\<li>The features you tick on your characters page. Each names what it would read from EVE: My characters reads
    \\each character's skills and skill queue, where it is and what ship it flies, and its wallet balance (the scopes
    \\esi-skills.read_skills.v1, esi-skills.read_skillqueue.v1, esi-location.read_location.v1,
    \\esi-location.read_ship_type.v1 and esi-wallet.read_character_wallet.v1). A part is read only while you have
    \\the feature ticked and the character's token holds that part's scope, and no sooner than a minute (where it
    \\is, what ship) or five minutes (the rest) after it was last read. A read starts when you open My characters
    \\or one of its characters' pages and a part is due. Last time in game reads when each character was last in
    \\the game (the scope esi-location.read_online.v1), every half hour while the character is in the game and
    \\every hour while it isn't, for each character whose token holds that scope, while you have the feature
    \\ticked. Inventory reads everything each character owns and where it is,
    \\each blueprint's runs and efficiencies, and the names of the player structures its items are in (the scopes
    \\esi-assets.read_assets.v1, esi-characters.read_blueprints.v1 and esi-universe.read_structures.v1), only while
    \\you have it ticked and the character's token holds all three, and
    \\no sooner than an hour after the last read, or ten minutes after one EVE didn't answer; it starts as
    \\My characters' reads do. Planets reads each
    \\character's planet colonies: what is on them, what is stored, and when its extractors stop (the scope
    \\esi-planets.manage_planets.v1, which this site only reads with), only while you have it ticked and the
    \\character's token holds it, and no sooner than an hour after the last read; it starts as My characters' reads
    \\do, and when you open the planets page. Industry jobs reads each character's industry jobs that run or wait
    \\to be delivered (the scope esi-industry.read_character_jobs.v1), only while you have it ticked and the
    \\character's token holds it, and no sooner than five minutes after the last read; it starts as My characters'
    \\reads do. Mercenary dens reads each character's mercenary dens and the tactical operations they offer (the
    \\scopes esi-structures.read_character.v1 and esi-activities.read_character.v1), only while you have it ticked
    \\and the character's token holds both, the operations no sooner than five minutes after the last read, the
    \\list of dens hourly, and at most ten dens' details a time; it starts as My characters' reads do, and when you
    \\open the dens page.</li>
    \\<li>Fleet participation is offered to fleet commanders only, on the fleets page. Only when a commander presses
    \\Record there is the character they picked asked, once and with its own token (the scope
    \\esi-fleets.read_fleet.v1), which fleet it is in and who its boss is, and, if it is the boss, who is in the
    \\fleet. Nothing else is ever read with that scope.</li>
    \\<li>For each character read for My characters: its total and unallocated skill points; each skill with its
    \\trained and active level and skill points; its skill queue, each entry's skill, level and start and finish
    \\times; the solar system it is in, and the station or structure if it is docked; its ship's type and name; and
    \\its wallet balance. With each part: when it was last read, when EVE says it may be read again, EVE's version
    \\tag for it, and when EVE last refused it. A read trades the kept refresh token at EVE for a new one, which
    \\replaces it; the short-lived access token EVE gives with it stays in the server's memory only while the read
    \\runs, and is wiped when it ends.</li>
    \\<li>For each character read for Last time in game: one time, the moment of the read if the character was in
    \\the game then, otherwise the later of its last login and last logout as EVE gives them, or none when EVE
    \\gives neither; and with it, as above, when it was last read, when EVE says it may be read again, and when EVE
    \\last refused it (no version tag is kept for it). A read that can't start because the server is busy, or that
    \\fails, waits an hour.</li>
    \\<li>For you, from those reads across all your characters: when recording began (when you ticked Last time in
    \\game, when this site began to record it, or when you added a character again after removing them all), your current stretch in game, from its first login to the last moment a read saw, where sessions of
    \\your characters that overlap or are at most 5 minutes apart count as one, and the end of your latest stretch
    \\of an hour or more and of two hours or more. No list of sessions is kept. A stretch is a lower bound: a
    \\session that ends unseen counts up to the last read that saw it. It is time logged in, not activity: EVE
    \\doesn't tell whether you are at the keyboard. Unticking Last time in game, or removing your last character,
    \\deletes it; removing one character of several keeps it.</li>
    \\<li>For each character read for Inventory: each item it owns, with its type, quantity, location flag, where
    \\it is (a station, a solar system, a structure, or the ship or container that holds it) and whether it is a
    \\single unpacked item; each blueprint, with its type, where it is, its location flag, its runs (an original,
    \\or a copy's runs left) and its material and time efficiencies; and the names you gave its unpacked ships and
    \\containers, as EVE gives them for the character's token. With them: when the shown read was made, why the
    \\last read was given up if it was (too many pages, EVE's data changing while it was read, or a page that
    \\failed), when it was last read, when EVE says it may be read again, and when EVE last refused it. A new read replaces the shown one
    \\only once it is whole; what a read that didn't finish stored is deleted when the next one starts. Each read
    \\is also kept as the inventory page lists it: the stacks alike in item, name, place and holder summed into
    \\one row, each with the place it is finally in, and the static data's names of their types, groups and solar
    \\systems as they were at the read. These go with the read.</li>
    \\<li>For each character read for Planets: each colony, with its planet, the planet's type, its solar system,
    \\its command center level and when EVE last worked it out (when you last opened it in the game); each of its
    \\pins, with its type, and for an extractor what it takes out, its cycle, how much a cycle and when it stops,
    \\for a factory its schematic and when its last cycle started, and what each pin holds, by type and amount.
    \\Links, routes, positions and extractor heads are not kept. With them: when the shown read was made, why the
    \\last read was given up if it was (too many colonies, pins or stored kinds, or an answer that failed), when it
    \\was last read, when EVE says it may be read again, and when EVE last refused it. A new read replaces the shown
    \\one only once it is whole; what a read that didn't finish stored is deleted when the next one starts. These go
    \\with the character, its token or your tick of Planets.</li>
    \\<li>For each character read for Industry jobs: up to 64 of its jobs, each with its ID, activity, blueprint
    \\type, product type, runs, start, end and status. Where the blueprint is, the facility, who installed it, its
    \\cost and the rest of what EVE gives are not kept. With them: when they were last read, when EVE says they may
    \\be read again, EVE's version tag, and when EVE last refused them. A read replaces the jobs kept; a job EVE no
    \\longer lists goes. These go with the character, its token or your tick of Industry jobs.</li>
    \\<li>For each character read for Mercenary dens: up to 16 of its dens, each with its ID and planet, and once
    \\read, its type, state, infomorphs, anarchy and development (each an
    \\amount and a level), when a reinforcement ends, and when that was read (its skyhook is not kept); and up to 32 of the operations they
    \\offer, each with its ID and den, and once read, its dungeon, when it expires, its state and when that was
    \\read. With them: when the list was last read whole, when a read last ended whole, why and when the last one
    \\that didn't stopped (too many dens or operations, or an answer that failed), when the operations were last read,
    \\when EVE says they may be read again, and when EVE last refused them. A list read whole replaces the dens or
    \\operations kept; one EVE no longer lists goes. These go with the character, its token or your tick of
    \\Mercenary dens.</li>
    \\<li>For each fleet recorded: its name, its time, its ID in EVE, the commander who recorded it, each person who
    \\was in it once with how many of their characters were there, and how many characters the app doesn't know,
    \\whose IDs are not kept. A record made with a link counts each signed-in pilot who pressed its button, once;
    \\the link works for 20 minutes and its key is kept only as a hash. The commander who recorded a fleet, or an
    \\admin, may take a person off it or remove it, and that goes in the audit log. A commander's Record keeps
    \\the character asked, the fleet's name, when and how it ended, the fleet's ID in EVE and the record it made, for
    \\about a day; each fleet's ID and last record's
    \\time are kept for 30 minutes to an hour and a half, so one fleet isn't counted twice. Records are deleted 24 months after they
    \\were made, by a sweep each hour. The commander who recorded a fleet and the admins see it on the fleets
    \\page, and you see your own last fleet and a count for each of the last 12 months on your account page.
    \\Admins see each person's last fleet and their counts for this month and last on the list of who hasn't
    \\been seen. Who holds the fleet commander permission, and when an admin gave it, is kept until an admin takes
    \\it; giving and taking it go in the audit log.</li>
    \\<li>For each character read for Inventory, the player structures its items are in: once a read is shown, up
    \\to 20 of them are asked about, one at a time, with that character's token. EVE gives a structure's name and
    \\solar system only to a character that may dock there, and refuses the rest. For each structure asked about
    \\is kept its ID, the name and solar system or that EVE refused, and when it was asked. A name is asked again
    \\after 30 days and a refusal after 7, and none that another of your characters already has a name for. A name
    \\one of your characters was given is shown on your inventory page and My characters for any of your
    \\characters, and never to anyone else. These go with the character, its token or your tick of Inventory, as
    \\its items do.</li>
    \\<li>The Build page keeps nothing of its own. When you open it, it reads, for you alone, what the reads above
    \\keep: your characters' items (leaving out what is fitted to a ship), their blueprints, and their skills'
    \\active levels, with EVE's static data and public prices. Its address holds only what you chose (the thing, how
    \\many, an efficiency, the structure, rigs, tax, a solar system and a cargo hold), never your characters or
    \\items: someone you send it to sees their own.</li>
    \\<li>The kinds of alert you turn on on your notifications page (all are off at first), each change noted in the
    \\audit log. With Skill queues on, for each character whose token holds esi-skills.read_skillqueue.v1 while you
    \\have My characters ticked, its skill queue is also read in the background about once a day, whether or not you
    \\are on the site (more often, at most once an hour, as the queue nears its end, and every three hours while
    \\reading it fails), and kept as My characters keeps it; with it is
    \\kept what the queue was last found to be (running, ending within a day, or stopped) and when it is next looked
    \\at. Each alert keeps the character, what happened, the time it is about and when it was made, and is deleted
    \\after 30 days; the newest alert you marked as read is kept too. A character's alerts and what is kept for
    \\watching it go at once when you turn the kind off, untick My characters, or its token loses that scope or
    \\goes, and with the character. With Planet extractors on, for each character whose token holds
    \\esi-planets.manage_planets.v1 while you have Planets ticked, its colonies are also read in the background
    \\about once a day (more often, at most once an hour, as an extractor nears its end, and every three hours while
    \\reading them fails), and kept as the planets page keeps them; with them is kept what each colony was last
    \\found to be (running, an extractor stopping within 4 hours, or stopped). An alert about a colony keeps its
    \\planet's ID too. These go as the Skill queues' do, when you turn the kind off or untick Planets.
    \\With Contracts or Corporation contracts on, while you have Contracts ticked and the character's token holds
    \\esi-contracts.read_character_contracts.v1 or esi-contracts.read_corporation_contracts.v1 (which this site only
    \\reads with), the character's own contracts, or its corporation's, are read in the background about every 15
    \\minutes (a day on after EVE refuses them); a corporation's are read once with the token of one of its members
    \\who turned the kind on, and another's when that one is refused. For each contract: its ID, type, status and
    \\availability; who issued it, for which corporation, to whom it is made out and who accepted it; its title;
    \\its price, reward, collateral and volume; its days to complete; when it was issued, expires, was accepted and
    \\was completed; and when it was last seen, until 40 days after that. For each list: when it was last read
    \\whole, why the last read was given up if it was (more than 5 pages, or a page that failed), and, as above,
    \\when it was last read, when EVE says it may be read again, and when EVE last refused it. For each character
    \\watched: which contracts it was told about and which list it last looked at. The names of who issued and
    \\accepted each contract are looked up as the names below are. A character's own contracts go with the
    \\character, its token or your tick of Contracts; a corporation's go once nobody is left who may see them: a
    \\character of the corporation now, whose token holds the corporation scope, of someone with Contracts ticked.
    \\An alert about a contract keeps the contract's ID too, and goes as the others do.
    \\With Corporation projects on, while you have Corporation projects ticked and the character's token holds
    \\esi-corporations.read_projects.v1 (which this site only reads with), the projects of the character's
    \\corporation are read in the background about every 15 minutes (a day on after EVE refuses them), once for the
    \\corporation with the token of one of its members who turned the kind on, and another's when that one is
    \\refused. For each project: its ID, name, state, progress, reward and what is left of it, when it last
    \\changed, when it ends and when that was last read, when it ended, and when it was last seen: an ended one
    \\until 40 days after it ended, an active one as long as its list is kept. Who made a project, its description
    \\and who gave to it are not kept. For each corporation's
    \\list: where EVE's list was last read up to, when it was last read whole, why the last read was given up if it
    \\was (more than 10 pages, or a page that failed), and, as above, when it was last read, when EVE says it may be
    \\read again, and when EVE last refused it. For each character watched: which projects it was told about and
    \\which corporation it last looked at. A corporation's projects go once nobody is left who may see them: a
    \\character of the corporation now, whose token holds that scope, of someone with Corporation projects ticked.
    \\An alert about a project keeps this site's number for the project too, and goes as the others do.
    \\With Industry jobs on, for each character whose token holds esi-industry.read_character_jobs.v1 while you
    \\have Industry jobs ticked, its jobs are also read in the background, as the jobs above are kept, twice an
    \\hour at least and when a job is due to end (a day on after EVE refuses them). For each character watched:
    \\which jobs it was told about or found done when first watched, until EVE no longer lists them, that it was
    \\looked at once, and when it was last told. An alert about jobs
    \\keeps how many were done and the first one's product (or blueprint) type, activity and runs, and goes as the
    \\others do.
    \\With Mercenary dens on, for each character whose token holds both its scopes while you have Mercenary dens
    \\ticked, its dens and operations are also read in the background, as they are kept above, four times an hour
    \\(a day on after EVE refuses them). For each character watched: each den it knows, with its planet, the end of
    \\the last reinforcement it saw and whether the den was disabled when last looked at, until EVE no longer lists
    \\the den; which operations it was told about or found when first watched, until EVE no longer lists them; and
    \\that it was looked at once. An alert about a den keeps the den's planet and, for a reinforcement or an
    \\operation, when it ends or expires, and goes as the others do. Attacks as they happen are not read: EVE
    \\tells them only in its notifications, which this site doesn't read.</li>
    \\<li>When you last logged in here, noted at each login.</li>
    \\<li>The names EVE gives the skills, ship types, solar systems and stations those reads store, and the
    \\corporations and alliances of linked characters, looked up at EVE's public list of names with no token, and
    \\when each was looked up; each is looked up again after 30 days. They name no pilot of this site, and are kept
    \\when the characters that used them go.</li>
    \\<li>For a character you grant features to: the refresh token EVE gives at that login, encrypted with a key only
    \\the server holds, and which of the scopes above EVE says it granted. A token is kept only when it holds at
    \\least one of those scopes and every scope the character's kept token held, so a plain login, which asks EVE for
    \\no scope, keeps no token and never replaces one.</li>
    \\<li>Your account: when it was made, your timezone, when you usually play, and a leave of absence with its note,
    \\each only if you set it.</li>
    \\<li>Your groups: the ones you are in or lead, and your requests to join, with their notes.</li>
    \\<li>If this site sends email: your contact address, encrypted like the token, once you ask for it.
    \\Its emails go out through Brevo, a sending service, which receives the address and the email to send it.
    \\A message waiting to go is encrypted too and is dropped within a day.</li>
    \\<li>If this site sends email: which emails you want at your confirmed address, messages from leadership and
    \\alerts, each off until you turn it on. A message about one of them that is still waiting when you turn it off
    \\is dropped unsent. Removing your address turns both off.</li>
    \\<li>If this site sends email and you ticked messages from leadership: admins with the inactivity permission
    \\can send you a check-in when you haven't been seen here or in the game for at least 14 days. It names your
    \\main and how long since you were seen, and links to log in and to set a leave. They never see your address:
    \\the list says only whether you can be emailed. At most one every 14 days, none while a leave of yours hasn't
    \\ended, and at most 100 a day from one admin. Each one is written in the audit log with who sent it and to
    \\whom, and the time is kept as your last check-in.</li>
    \\<li>If this site sends email and you tick "also by email" for a kind of alert on your notifications page
    \\(off at first; ticking it turns the kind on too, and each change is noted in the audit log): each alert of
    \\that kind made while it is ticked is marked to be emailed, and when your next alert email may go and when
    \\the last went are kept. They go only while you have a confirmed address and the Alerts choice on your
    \\account page is on: one about five minutes after your oldest marked alert, at most one an hour, and like
    \\every email at most 10 a day. Each lists up to 20 of your alerts, oldest first, with when each was made, the
    \\character's name and what happened, in your timezone, says how many more there are, and links to your
    \\notifications page and to stop alert emails. A mark goes when its email is queued, when you untick the box
    \\or the kind, when an email can't reach you, or unsent after a day; the alert stays on your page.</li>
    \\<li>If you set a Discord webhook on your notifications page: only its number and token, encrypted, never
    \\shown again; when it was set and when a post to it last went; a count of the alerts marked for it; and how
    \\many times a failing post was tried. It is kept until you remove it or set another, or Discord says it is
    \\gone. When you last asked for a test is kept with your account, and so is when Discord last said a webhook
    \\of yours was gone, until you set or remove one. Setting and removing it are noted in the audit log, without
    \\the webhook.</li>
    \\<li>If you tick "also to Discord" for a kind of alert (off at first; ticking it turns the kind on too, and
    \\each change is noted in the audit log): each alert of that kind made while it is ticked and a webhook is set
    \\is marked to be posted, and when your next post may go is kept. One goes about five minutes after your
    \\oldest marked alert, later if Discord asks this site to wait. Each lists up to 20 of your alerts, oldest
    \\first, with when each was made, the character's name and what happened, in your timezone, which it names,
    \\says how many more there are, and links to your notifications page; nothing else about your characters. It goes to
    \\Discord, which posts it in the channel of your webhook. A test posts one line naming this site, at most one
    \\a minute. A mark goes when its post goes, when you untick the box or the kind, remove the webhook or set
    \\another, when Discord says it is gone, after
    \\a failing post was tried again 1, 5 and 30 minutes later, or unsent after a day; the alert stays on your
    \\page. If Discord's answer to a post is lost, the post is tried again, so it may show twice.</li>
    \\<li>While you are logged in: a session, holding your account's number and your main's name, which ends
    \\7 days after you log in or when you log out.</li>
    \\<li>An audit log: an entry each time an admin opens your page, the do-not-kick list, the availability
    \\overview or the list of who hasn't been seen (naming the days and the page it shows); each time you join or leave a group, a request of yours is approved or refused, or an admin adds
    \\you, removes you or changes whether you lead; each time your contact address is confirmed, changed or
    \\removed; each time an admin sends you a check-in; each time you turn one of your email choices on or off, on your account page or by its link,
    \\naming which (removing your address turns both off under its own entry); each time you tick or untick a
    \\feature, naming it; and each time a token is kept for one of your characters, naming the character and the
    \\features it covers, or you remove a character's access, naming the character and the features its token
    \\covered. Entries name no address and
    \\hold no token.</li>
    \\<li>If this site sends email: how many emails it sent you today, and how many confirmation links you asked
    \\for today, kept even after you remove your address. Daily email counts are dropped after two days.</li>
    \\<li>The web server's access log: your IP address, the time, and the page asked for, without anything after
    \\the "?". When the app fails to answer, the web server's error log keeps that request's whole line. Both are
    \\kept as long as the host keeps its logs.</li>
    \\</ul>
    \\<h2>Who can see it</h2>
    \\<ul>
    \\<li>You see your characters, your account settings, your groups and your contact address on your pages.</li>
    \\<li>Leaders of a group see the requests to join it: your main's name and your note.</li>
    \\<li>Admins, by the permissions they hold, see people's characters, groups, requests, availability and leave of
    \\absence. Opening one person's page, the do-not-kick list, the availability overview or the list of who
    \\hasn't been seen is written in the audit log; opening the list of people or a groups page is not.</li>
    \\<li>Admins with the inactivity permission see, for each person not seen, by their choice below, for at least 14
    \\days: their main, its corporation, when they last logged in here, the latest time in game of all their
    \\characters, the ends of their latest stretches in game of an hour and of two, a leave of absence that hasn't
    \\ended, and when leadership last sent them a check-in. Leadership can count someone as seen by any login, or
    \\only by a stretch in game of an hour or two: then the list holds those with no such stretch for those days,
    \\even if they logged in, and leaves out anyone who doesn't share Last time in game. The time in game and the stretches show only while you have Last
    \\time in game ticked; otherwise the list says "not shared". It is the one feature whose reads anyone but you
    \\sees. Your account page shows you the same dates about yourself.</li>
    \\<li>No page shows your contact address to anyone but you, and no page shows your Discord webhook at all.</li>
    \\<li>Anyone who can read the Discord channel your webhook posts to sees the alerts posted there, and Discord
    \\keeps them under its own rules.</li>
    \\<li>The people who run this site's server can read its database and its logs. Your tokens, your contact
    \\address and your Discord webhook are encrypted there, but the server holds the key.</li>
    \\</ul>
    \\<h2>How long, and how to remove it</h2>
    \\<ul>
    \\<li>Sessions, daily email counts and emails waiting to go end by themselves, as above. Everything else is kept
    \\until it is removed. Audit log entries are never changed or removed: the site's server may only add entries
    \\and read them, and the database refuses it any change, removal or switching off of that rule. The people who
    \\run the server could still change the log through the database's administrator account or the account that
    \\owns its tables, whose passwords the server never gets.</li>
    \\<li>On your characters page you can remove any character but your main, with its token, its corporation,
    \\alliance and faction, and clear a label.</li>
    \\<li>On your characters page you can untick a feature, which stops its reads for every character at once
    \\though a kept token still holds its scopes, and remove a character's access, which deletes its token here.
    \\Unticking a feature deletes everything read for it at once, and removing a character's access or removing the
    \\character deletes everything read for that character. Once you revoke this app at EVE, the next read finds EVE refusing the token and deletes the token
    \\and everything read for the character.
    \\To take access back at EVE too, revoke this app under third-party applications in your EVE Online account
    \\management.</li>
    \\<li>On your account page you can clear your timezone, when you play and your leave of absence, turn your email
    \\choices off, and remove your contact address.</li>
    \\<li>On your notifications page you can untick "also to Discord" and remove your Discord webhook. What was
    \\already posted stays in the channel until you delete it in Discord.</li>
    \\<li>Every email about leadership's messages or alerts ends with a link that turns that one off, without
    \\logging in. The link holds your account's number, the topic, the number of the site's key, and a code only
    \\this site can make with that key, so nothing about it is stored. Once the site retires that key, the link
    \\no longer works. Opening it changes nothing until you press its button; your mail app may press it for you.</li>
    \\<li>On your groups page you can leave a group or withdraw a request.</li>
    \\<li>To have everything else removed, ask the people who run this site.</li>
    \\</ul>
    \\<p><a href="/">Home</a></p>
    \\</body>
    \\</html>
    \\
);

pub const privacy_page_size_max: u32 = privacy_page.trusted_bytes.len;

comptime {
    // The page's numbers are the code's.
    assert(constants.session_lifetime_seconds == 7 * 24 * 60 * 60);
    assert(constants.mail_give_up_hours <= 24);
}

/// The privacy page, as it always is.
pub fn renderPrivacy() []const u8 {
    const page = privacy_page.trusted_bytes;
    assert(std.mem.endsWith(u8, page, "</html>\n"));
    assert(page.len == privacy_page_size_max);
    return page;
}

// ---- Tests -------------------------------------------------------------------------------

const testing = std.testing;

test "contact page: the set form takes one address, decoded and trimmed, by the rules" {
    try testing.expectEqualStrings("pilot+eve@example.org", (try parseSetForm("address=pilot%2Beve%40example.org")).slice());
    try testing.expectEqualStrings("a@b.co", (try parseSetForm("address=+a%40b.co+")).slice());
    try testing.expectError(error.FieldInvalid, parseSetForm(""));
    try testing.expectError(error.FieldInvalid, parseSetForm("address=a%40b.co&address=c%40d.co"));
    try testing.expectError(error.AddressInvalid, parseSetForm("address=a%40b"));
    try testing.expectError(error.AddressInvalid, parseSetForm("address=a%ZZb.co"));
    try testing.expectError(error.AddressInvalid, parseSetForm("address=a+b%40c.co"));
    try parseRemoveForm("confirm=yes");
    try testing.expectError(error.NotConfirmed, parseRemoveForm(""));
    try testing.expectError(error.NotConfirmed, parseRemoveForm("confirm=no"));
}

test "contact page: a token is read from a link or a form only in the one form it is written" {
    var token: [contact.token_length]u8 = undefined;
    for (&token, 0..) |*byte, index| byte.* = @intCast(255 - index);
    const text = contact.encodeToken(&token);
    try testing.expectEqualSlices(u8, &token, &try parseToken("t=" ++ text));
    try testing.expectError(error.TokenInvalid, parseToken(""));
    try testing.expectError(error.TokenInvalid, parseToken("t=" ++ text[0..42]));
    try testing.expectError(error.FieldInvalid, parseToken("t=" ++ text ++ "&t=" ++ text));
}

test "contact page: the email links to the site's own origin and says what the link does" {
    var token: [contact.token_length]u8 = @splat(1);
    const text = contact.encodeToken(&token);
    var out: [mail_text_size_max]u8 = undefined;
    const written = confirmationText(&out, "https://auth.example.org", &text);
    try testing.expect(std.mem.find(u8, written, "https://auth.example.org/contact?t=" ++ text ++ "\n") != null);
    try testing.expect(std.mem.find(u8, written, "for 24 hours") != null);
    const message = @import("../mail/message.zig");
    const check: message.Message = .{ .recipient = "a@b.co", .subject = subject, .text = written };
    try check.check();
}

test "contact page: the section shows only the pilot's own addresses, escaped, and its forms" {
    var buffer: [section_size_max]u8 = undefined;
    var writer: html.Writer = .init(&buffer);
    try renderSection(&writer, &.{});
    const empty = writer.written();
    try testing.expect(std.mem.find(u8, empty, "no confirmed address") != null);
    try testing.expect(std.mem.find(u8, empty, "action=\"/account/contact\"") != null);
    try testing.expect(std.mem.find(u8, empty, remove_path) == null);

    writer = .init(&buffer);
    try renderSection(&writer, &.{ .confirmed = "a&b@c.co", .pending = "n@c.co", .pending_ends = 1_766_570_400, .removable = true });
    const both = writer.written();
    try testing.expect(std.mem.find(u8, both, "<strong>a&amp;b@c.co</strong>") != null);
    try testing.expect(std.mem.find(u8, both, "<strong>n@c.co</strong>") != null);
    try testing.expect(std.mem.find(u8, both, "before Wed 2025-12-24 10:00 UTC") != null);
    try testing.expect(std.mem.find(u8, both, remove_path) != null);

    // An address stored but not shown (a link that ended) can still be removed.
    writer = .init(&buffer);
    try renderSection(&writer, &.{ .removable = true });
    try testing.expect(std.mem.find(u8, writer.written(), remove_path) != null);
    try testing.expect(std.mem.find(u8, writer.written(), "no confirmed address") != null);

    // The longest section fits its bound.
    const longest: [contact.address_size_max]u8 = @splat('&');
    writer = .init(&buffer);
    try renderSection(&writer, &.{
        .confirmed = &longest,
        .pending = &longest,
        .pending_ends = 1_766_570_400,
        .removable = true,
        .choices = .{ .leadership = true, .alerts = true },
    });
    try testing.expect(writer.written().len <= section_size_max);
    try testing.expect(writer.written().len > section_size_max - 2 * contact.address_size_max * escape);
}

test "contact page: the choices show each box as stored, only when given" {
    var buffer: [section_size_max]u8 = undefined;
    var writer: html.Writer = .init(&buffer);
    try renderSection(&writer, &.{ .confirmed = "a@b.co", .removable = true, .choices = .{ .alerts = true } });
    const page = writer.written();
    try testing.expect(std.mem.find(u8, page, "name=\"leadership\" value=\"on\"> Messages") != null);
    try testing.expect(std.mem.find(u8, page, "name=\"alerts\" value=\"on\" checked> Alerts") != null);
    // The choices come before the form for a new address.
    try testing.expect(std.mem.find(u8, page, choices_path).? < std.mem.find(u8, page, set_path ++ "\"").?);
    writer = .init(&buffer);
    try renderSection(&writer, &.{ .confirmed = "a@b.co", .removable = true });
    try testing.expect(std.mem.find(u8, writer.written(), choices_path) == null);
}

test "contact page: a choices form names each box at most once, with on" {
    try testing.expectEqual(contact.Choices{}, try parseChoicesForm(""));
    try testing.expectEqual(contact.Choices{ .leadership = true }, try parseChoicesForm("leadership=on"));
    try testing.expectEqual(contact.Choices{ .leadership = true, .alerts = true }, try parseChoicesForm("alerts=on&leadership=on"));
    try testing.expectEqual(contact.Choices{ .alerts = true }, try parseChoicesForm("other=x&alerts=on"));
    try testing.expectError(error.FieldInvalid, parseChoicesForm("alerts=yes"));
    try testing.expectError(error.FieldInvalid, parseChoicesForm("alerts=on&alerts=on"));
    try testing.expectError(error.FieldInvalid, parseChoicesForm("leadership="));
}

test "contact page: the unsubscribe page posts back to its own link and fits its bound" {
    var buffer: [unsubscribe_page_size_max]u8 = undefined;
    for ([_]unsubscribe.Topic{ .leadership, .alerts }) |topic| {
        const page = try renderUnsubscribe(&buffer, topic);
        try testing.expect(std.mem.find(u8, page, "<meta name=\"referrer\" content=\"strict-origin\">") != null);
        try testing.expect(std.mem.find(u8, page, "<form method=\"post\">") != null);
        try testing.expect(std.mem.find(u8, page, "action=") == null);
        const words = if (topic == .alerts) "stop getting alerts by email" else "stop getting messages from leadership by email";
        try testing.expect(std.mem.find(u8, page, words) != null);
    }
}

test "contact page: the confirmation page carries the token in a form and sends no referrer" {
    var token: [contact.token_length]u8 = @splat(7);
    var buffer: [confirm_page_size_max]u8 = undefined;
    const page = try renderConfirm(&buffer, &token);
    const text = contact.encodeToken(&token);
    try testing.expect(std.mem.find(u8, page, "<input type=\"hidden\" name=\"t\" value=\"" ++ text ++ "\">") != null);
    try testing.expect(std.mem.find(u8, page, "<form method=\"post\" action=\"/contact/confirm\">") != null);
    try testing.expect(std.mem.find(u8, page, "<meta name=\"referrer\" content=\"strict-origin\">") != null);
    try testing.expectEqual(confirm_page_size_max, @as(u32, @intCast(page.len)));
}

test "contact page: each notice has its own words, and a failed link one set of words" {
    var buffer: [notice_page_size_max]u8 = undefined;
    for (std.enums.values(Notice)) |notice| {
        const page = try renderNotice(&buffer, notice);
        try testing.expect(std.mem.find(u8, page, notice.text()[0..20]) != null);
        for (std.enums.values(Notice)) |other| {
            if (other != notice) try testing.expect(!std.mem.eql(u8, notice.text(), other.text()));
        }
    }
    for (std.enums.values(contact.Refusal)) |refusal| {
        try testing.expectEqualStrings(refusal.text(), Notice.fromRefusal(refusal).text());
    }
}

test "contact page: the privacy page is whole and fits a response" {
    const page = renderPrivacy();
    try testing.expect(std.mem.startsWith(u8, page, "<!doctype html>"));
    try testing.expect(std.mem.find(u8, page, "7 days") != null);
    // The affiliation sweep's rows (src/esi/affiliation.zig): kept with the character.
    try testing.expect(std.mem.find(u8, page, "corporation, alliance and faction, and when they were first known or\nlast changed, checked about once an hour") != null);
    // The character reads (src/esi/character_store.zig): what is kept, and when it goes.
    try testing.expect(std.mem.find(u8, page, "its ship's type and name") != null);
    try testing.expect(std.mem.find(u8, page, "Unticking a feature deletes everything read for it at once") != null);
    // Last time in game and the last login (src/esi/online.zig): what is kept, and who sees it.
    try testing.expect(std.mem.find(u8, page, "When you last logged in here, noted at each login.") != null);
    try testing.expect(std.mem.find(u8, page, "otherwise the list says \"not shared\"") != null);
    // Time in game (src/esi/time_in_game.zig): how often, what is kept, who sees it.
    try testing.expect(std.mem.find(u8, page, "every half hour while the character is in the game and\nevery hour while it isn't") != null);
    try testing.expect(std.mem.find(u8, page, "No list of sessions is kept.") != null);
    try testing.expect(std.mem.find(u8, page, "Your account page shows you the same dates about yourself.") != null);
    try testing.expect(std.mem.find(u8, page, "waits for the next day") == null);
    try testing.expect(std.mem.find(u8, page, "reads with a token") == null);
    // The names (src/esi/names.zig): looked up with no token, and kept.
    try testing.expect(std.mem.find(u8, page, "public list of names with no token") != null);
    try testing.expect(std.mem.find(u8, page, "No page asks for a read yet") == null);
    // Inventory (src/esi/inventory_store.zig): all three scopes, the hourly gap, and what is kept.
    try testing.expect(std.mem.find(u8, page, "esi-assets.read_assets.v1, esi-characters.read_blueprints.v1 and esi-universe.read_structures.v1") != null);
    // Structures' names (src/esi/structures_store.zig): kept per character, shown only to its person.
    try testing.expect(std.mem.find(u8, page, "up\nto 20 of them are asked about") != null);
    try testing.expect(std.mem.find(u8, page, "after 30 days and a refusal after 7") != null);
    try testing.expect(std.mem.find(u8, page, "never to anyone else") != null);
    try testing.expect(std.mem.find(u8, page, "for each container or ship that holds others") == null);
    try testing.expect(std.mem.find(u8, page, "no sooner than an hour after the last read") != null);
    try testing.expect(std.mem.find(u8, page, "A new read replaces the shown one\nonly once it is whole") != null);
    // Planets (src/esi/planets_store.zig, src/alerts/planets_watch.zig): the scope, what is kept and not.
    try testing.expect(std.mem.find(u8, page, "esi-planets.manage_planets.v1, which this site only reads with") != null);
    try testing.expect(std.mem.find(u8, page, "Links, routes, positions and extractor heads are not kept.") != null);
    try testing.expect(std.mem.find(u8, page, "With Planet extractors on") != null);
    // Contracts (src/esi/contracts_store.zig, src/alerts/contracts_watch.zig): the scopes, what is kept, how long.
    try testing.expect(std.mem.find(u8, page, "esi-contracts.read_corporation_contracts.v1 (which this site only\nreads with)") != null);
    try testing.expect(std.mem.find(u8, page, "until 40 days after that") != null);
    // Projects (src/esi/projects_store.zig, src/alerts/projects_watch.zig): the scope, what is kept, how long.
    try testing.expect(std.mem.find(u8, page, "esi-corporations.read_projects.v1 (which this site only reads with)") != null);
    try testing.expect(std.mem.find(u8, page, "an ended one\nuntil 40 days after it ended, an active one as long as its list is kept") != null);
    try testing.expect(std.mem.find(u8, page, "Who made a project, its description\nand who gave to it are not kept.") != null);
    try testing.expect(std.mem.find(u8, page, "a corporation's go once nobody is left who may see them") != null);
    // Industry jobs (src/esi/industry_jobs_store.zig, src/alerts/industry_watch.zig): the scope, what is kept, how long.
    try testing.expect(std.mem.find(u8, page, "Industry jobs reads each character's industry jobs") != null);
    try testing.expect(std.mem.find(u8, page, "up to 64 of its jobs, each with its ID, activity, blueprint\ntype, product type, runs, start, end and status") != null);
    try testing.expect(std.mem.find(u8, page, "which jobs it was told about or found done when first watched, until EVE no longer lists them, that it was\nlooked at once, and when it was last told") != null);
    // Mercenary dens (src/esi/dens_store.zig, src/alerts/dens_watch.zig): the scopes, what is kept, how long.
    try testing.expect(std.mem.find(u8, page, "Mercenary dens reads each character's mercenary dens and the tactical operations they offer") != null);
    try testing.expect(std.mem.find(u8, page, "up to 16 of its dens, each with its ID and planet") != null);
    try testing.expect(std.mem.find(u8, page, "Attacks as they happen are not read") != null);
    // Fleet participation (src/users/fats.zig, src/users/fats_sweep.zig): the scope, what is kept, how long.
    try testing.expect(std.mem.find(u8, page, "Fleet participation is offered to fleet commanders only") != null);
    try testing.expect(std.mem.find(u8, page, "whose IDs are not kept") != null);
    try testing.expect(std.mem.find(u8, page, "Records are deleted 24 months after they\nwere made, by a sweep each hour") != null);
    // Alerts (src/alerts/watch.zig): the choice, the background reads, and how long alerts stay.
    try testing.expect(std.mem.find(u8, page, "its skill queue is also read in the background about once a day") != null);
    try testing.expect(std.mem.find(u8, page, "deleted\nafter 30 days") != null);
    // Discord (src/alerts/hook.zig): the webhook, what a post holds, and who sees it.
    try testing.expect(std.mem.find(u8, page, "only its number and token, encrypted, never\nshown again") != null);
    try testing.expect(std.mem.find(u8, page, "a failing post was tried again 1, 5 and 30 minutes later") != null);
    try testing.expect(std.mem.find(u8, page, "Anyone who can read the Discord channel") != null);
    try testing.expect(privacy_page_size_max + constants.http_response_head_room <= constants.http_response_size_max);
}
