//! Login routes (roadmap core 18, part 1, and core 36, part 1): a pilot clicks, signs in
//! at EVE, comes back logged in, sees who logged in, and logs out.
//!
//! Job:
//!   Answer `/login` and EVE's callback. `/login` draws a state and a PKCE verifier, keeps
//!   the verifier in Valkey under the state (sessions/login_wait.zig) and redirects the
//!   browser to EVE, with a cookie that binds the login to it. The callback checks the state
//!   EVE sent back against that cookie, takes the verifier out of Valkey once (GET, then
//!   DEL), exchanges the code and the verifier for tokens at EVE's token endpoint over the
//!   outgoing pool, checks the access token against EVE's signing keys (sso/keys.zig),
//!   seals the reply's refresh token for that character under the token key file's current
//!   key (tokens/seal.zig), links the character to its user in Postgres and stores the
//!   sealed token for it in the same job (src/users/link.zig), starts a session
//!   in Valkey (sessions/session.zig) that names that user and their main, and redirects
//!   home with the session's cookie. When the callback's own cookie names a session, the
//!   callback reads it first: the character is added as an alt of the user it names. That
//!   session is deleted before the new one starts, so a login never leaves an older one
//!   alive beside it. A character another user holds, or one added to a user who already
//!   has as many as one user may, is refused (400), and the session that was there stays,
//!   with no token stored. The exchange's request (the code, the
//!   verifier and the client secret) and its reply (the tokens) are wiped once the reply is
//!   read, on every path, a reply that came after its wait ended included; so are the
//!   login's copies of both tokens taken from it, once the access token is checked and the
//!   refresh token sealed. Only the sealed token is kept, until the job has stored it. A reply with
//!   no refresh token, a seal that can't draw its nonce, or a store that fails answers 503:
//!   a login never ends well without its token stored, and never stores it unsealed.
//!
//!   `/` is the page (core 36, part 1). With no session cookie, or one Valkey no longer
//!   holds, it offers the login button; with a session, it names the character, escaped
//!   (html/render.zig), and offers a logout button. A session cookie that is garbled or
//!   names nothing is cleared. `/logout` takes only a POST, from that button: it is
//!   refused 403 unless its Origin header is the site's (the callback URL's scheme and
//!   host), so another site can't log a pilot out; then it deletes the session (DEL) and
//!   sends the browser home (303) with the cookie cleared. A session's value holds the
//!   user's ID and their main's name at login (sessions/session.zig), so the page needs no
//!   other lookup.
//!
//!   `/characters` lists every character the session's user has (core 36, part 2): it reads
//!   the session for its user, then runs one Postgres job (src/users/list.zig) and writes
//!   the page from its rows: the main first, then the rest by name, A to Z, or Z to A with
//!   `?sort=desc`, each name escaped, with a link that adds a character by logging in with
//!   it. With no session it sends the browser home (303), clearing a cookie that names
//!   none. The list is held from the job's submission until its page is written, even
//!   when its wait ends first. Each character but the main has a button that posts it to
//!   `/characters/main`, and one beside a required "Confirm" box that posts it to
//!   `/characters/remove`. The main has neither: it can't be removed until another
//!   character is made main. Every character, the main too, has a form that posts its
//!   label to `/characters/label`, showing the label it has. After the main, the rows come
//!   grouped by label (users/list.zig), each group under a heading with its label, and the
//!   ones with none last, under "No label" once a labelled group came before; the sort
//!   orders the names in each group.
//!
//!   `/characters/main` takes only a POST, from those buttons, with the character in its
//!   form body (`character=<id>`). Like the logout it is refused 403 unless its Origin is
//!   the site's, then 400 when the body names no character ID. It reads the session for its
//!   user, runs one Postgres job (src/users/choose.zig) that makes the character the main
//!   when it is the user's (400 when it isn't, changing nothing), then writes the new
//!   main's name into the session, keeping its expiry (SET XX KEEPTTL), so every page shows
//!   it at once, and sends the browser to the characters page (303). A session that ended
//!   meanwhile stays ended, and the browser goes home with the cookie cleared. With no
//!   session it goes home, as the characters page does. The session's name is a copy:
//!   Postgres holds the main. The user's other sessions keep the old name until they end,
//!   and so does this one when the main is made but the rename never runs (the wait
//!   abandoned or timed out, or Valkey failing it, which answers 503 so a retry renames).
//!
//!   `/characters/remove` is the same but for its job: a POST from the characters page,
//!   refused 403 unless its Origin is the site's, then 400 unless the body names a
//!   character ID and carries the confirmation (`confirm=yes`, the box the browser makes
//!   the pilot tick). After the session's lookup, the job removes the character and its
//!   stored tokens when it is the user's and not their main (400 when it is the main,
//!   isn't theirs, or the user has no main, changing nothing), and the browser goes to the characters page (303).
//!   The session's name is the main's, which a removal never changes, so nothing is
//!   renamed.
//!
//!   `/characters/label` is the same again: a POST from the characters page, refused 403
//!   unless its Origin is the site's, then 400 unless the body names a character ID and
//!   carries one `label` field that the label's rules take (users/label.zig: decoded from
//!   the form, outer spaces trimmed, at most 32 code points and 128 bytes, no control or
//!   bidirectional formatting character). After the session's lookup, the job sets the
//!   label when the character is the user's (400 when it isn't, changing nothing), and an
//!   empty one clears it; the browser goes to the characters page (303). Nothing is
//!   renamed.
//!
//!   `/account` is the pilot's timezone and availability (core 62, src/live/account_page.zig):
//!   like the characters page it reads the session for its user and goes home without
//!   one, then runs one Postgres job (src/users/account.zig) that reads the settings, and
//!   writes the page from them: what is saved, this week's windows in EVE time as of the
//!   moment the job ended, and the form. The home page links to it. A user Postgres no
//!   longer holds is refused (400). `/account/save` takes only a POST, from that form:
//!   refused 403 unless its Origin is the site's, then 400 unless the form is one the
//!   page's rules take; after the session's lookup, its job saves both settings (400 for a
//!   user Postgres doesn't hold), and the browser goes back to the account page (303).
//!   The account page also reads the pilot's leave of absence (core 63, src/users/leave.zig)
//!   in a second job and shows it with the leave form (src/live/leave_form.zig).
//!   `/account/leave` takes only a POST from that form, checked the same way: "end" clears
//!   the leave in one job; a save first reads the settings, works out the leave's instants
//!   from its days in the saved timezone (400 when its first day is past or too far ahead),
//!   then saves it. A stored leave the app refuses shows the page without it. Either way the browser goes back to the account page (303).
//!
//!   `/admin/` (GET and HEAD) is the admin space's menu (core 56, admin/root.zig). With no
//!   session it sends the browser to `/login` (303), clearing a cookie that names none.
//!   With one, it reads the user's characters from Postgres on every request (the list
//!   job), never trusting the session for it: the user holds every admin permission while
//!   any of them is a first admin the config names, and gets the menu of the pages they may
//!   open; anyone else gets 403, at once when the config names none. When the config names
//!   some, `/` reads the user's characters the same way and links `/admin/` only for a
//!   person who may open it; when that read fails, the page goes without the link.
//!
//!   `/admin/leave` (the do-not-kick list) and `/admin/availability` (the availability
//!   overview) are admin pages (core 64, admin/leave_list.zig and admin/availability.zig).
//!   Once the list job shows the user holds the page's permission, the page's audit entry
//!   is written, then the page's rows are read and written out; when the entry can't be
//!   written, the page answers 503 and nothing of it is read. The overview takes
//!   `in=local` for the viewer's own timezone, read from their settings first (EVE time
//!   when they have none), and `cell=N` for the hour whose names it lists; any other value
//!   of either is answered 400, once the session and the permission are checked.
//!
//!   `/admin/users` lists the people (core 57, admin/user_pages.zig): one page of them by
//!   their main's name, found by the start of any of their characters' names (`?name=`),
//!   with `?page=N`; `/admin/user?id=N` is one person's page, whose audit entry naming them
//!   is written before anything of theirs is read (503 when it can't be, reading nothing).
//!   A person who isn't there, or a page past the people found, is 404. Both need the users
//!   permission and only show.
//!
//!   `/groups` is the pilot's groups page (core 58, src/live/groups_page.zig): like the
//!   characters page it reads the session for its user and goes home without one, then runs
//!   one Postgres job (src/live/group_list.zig) for that user and writes the page from it:
//!   the requests waiting on groups they lead, their groups, their waiting requests and a
//!   page (`?page=N`) of the groups they may join or ask to join; a page past those groups is
//!   404. The home page links to it. `/groups/change` takes only a POST from its forms:
//!   refused 403 unless its Origin is the site's, then the session's lookup, then 400 unless
//!   the form is one the page's rules take. Its job makes the change for the session's user
//!   (src/storage/groups.zig), a decision only as a leader of the group, checked by the
//!   statement as it acts; then the browser goes back to the groups page (303), or a page
//!   says why nothing changed.
//!
//! Each waiting request is a small step machine in a fixed table: one wait per connection
//! table entry, by the entry's index, so the server never runs out of them. A step sends one
//! Valkey command, one exchange or one Postgres job and waits for its result under a tag
//! that names the wait and its turn, so a result for a wait that has since ended is told
//! apart and dropped. The command goes out from a copy the login holds until its result,
//! and an exchange and a job from buffers held the same way, so a wait may end at any time. A step that fails answers at
//! once: 400 for a callback that can't be this browser's login
//! (no or another state, a code that can't be EVE's, a login unknown, claimed or refused by
//! EVE, a character another user holds or a user at the cap), 503 for anything that may work on a retry (Valkey,
//! SSO or Postgres down or slow, the signing keys not loaded, every exchange or job in use,
//! a link that lost a race), 405 for a method the route doesn't take, and 403 for a
//! logout, a choice of main, a removal or a label from another site. A wait still running
//! `Settings.timeout_ns` after its request is answered 503; every step ends by itself well
//! before (constants.zig), so this only catches a step that never ends. Every answer says Cache-Control: no-store, and
//! every callback answer clears the login cookie but a 503 before the login was claimed,
//! which the same callback may retry.
//!
//! Postgres: the server hands over its driver and the token keys with `attachStorage`, and
//! hands back each job
//! this login submitted (`holdsJob`, `onStored`); the login takes their results on its next
//! tick. With no driver attached, or once it is stopping, a callback is answered 503 where
//! it would link: the token is sealed already, but nothing is stored.
//!
//! Generic over the I/O type (`comptime IO: type`, for the Valkey driver and random bytes)
//! and the outgoing pool (`comptime Pool: type`, see live/outgoing.zig), so the simulator
//! and the tests drive this code with scripted ones. It owns no poll: the server loop hands
//! the driver its completions, calls `tick` once a tick, and takes each answered wait from
//! `nextAnswered`, then writes its response from `response` and gives it back (`release`).
//!
//! Time: a token's expiry is checked against Unix time, which the I/O contract doesn't read.
//! The caller reads it once at startup beside a reading of the I/O type's clock
//! (`Settings.unix_start`, `Settings.clock_start_ns`), and the login adds the clock's time
//! since. The monotonic clock may drift from the wall clock by parts per million; a token's
//! lifetime is minutes.
//!
//! Stopping: once the server stops and no wait is left, `stopDriver` stops the Valkey
//! driver; a request that arrives after that is answered 503 at once when it would need
//! Valkey, and as before when it wouldn't (the page with no session, a refused callback,
//! a logout from another site or with no session cookie). `finished`
//! says when the driver is done and no exchange is still out in the pool.
//!
//! Inputs:
//!   Requests the router sends here; the driver's and the pool's results; the clock.
//! Outputs:
//!   Valkey commands; token exchanges; each wait's response, written by the server.
//!
//! Limits (src/constants.zig):
//!   sso_code_size_max, sso_client_secret_size_max, sso_exchange_request_size_max,
//!   sso_token_reply_size_max, sso_exchanges_max, login_links_max, login_lists_max,
//!   login_choices_max,
//!   login_request_timeout_ns, login_wait_size_max, login_command_size_max,
//!   login_accounts_max, sso_character_name_size_max; the pages' own bounds, `page_size_max` and
//!   `characters_page_size_max`, are checked against http_response_size_max.

const std = @import("std");
const assert = std.debug.assert;
const constants = @import("../constants.zig");
const io = @import("../io/root.zig");
const http_request = @import("http_request.zig");
const http_response = @import("http_response.zig");
const outgoing_type = @import("outgoing.zig");
const authorize = @import("../sso/authorize.zig");
const keys = @import("../sso/keys.zig");
const jwt = @import("../sso/jwt.zig");
const json = @import("../sso/json.zig");
const reply = @import("../net/reply.zig");
const tls = @import("../net/tls.zig");
const driver_type = @import("../valkey/driver.zig");
const commands = @import("../valkey/commands.zig");
const login_wait = @import("../sessions/login_wait.zig");
const session = @import("../sessions/session.zig");
const pg_driver = @import("../pg/driver.zig");
const link_type = @import("../users/link.zig");
const tokens = @import("../tokens/root.zig");
const list_type = @import("../users/list.zig");
const choose_type = @import("../users/choose.zig");
const account_type = @import("../users/account.zig");
const account_page = @import("account_page.zig");
const leave_type = @import("../users/leave.zig");
const leave_form = @import("leave_form.zig");
const contact_type = @import("../users/contact.zig");
const contact_page = @import("contact_page.zig");
const mail_message = @import("../mail/message.zig");
const group_list = @import("group_list.zig");
const groups_page = @import("groups_page.zig");
const form = @import("form.zig");
const users = @import("../users/root.zig");
const admin = @import("../admin/root.zig");
const leave_list = admin.leave_list;
const availability = admin.availability;
const group_reads = admin.group_reads;
const group_forms = admin.group_forms;
const group_pages = admin.group_pages;
const user_reads = admin.user_reads;
const user_pages = admin.user_pages;
const groups_storage = @import("../storage/groups.zig");
const audit_type = @import("../storage/audit.zig");
const tz = @import("../tz/root.zig");
const html = @import("../html/root.zig");
const StartupAllocator = @import("../startup_allocator.zig").StartupAllocator;

const Header = http_response.Header;
const Token = login_wait.Token;
const code_size_max = constants.sso_code_size_max;
const secret_size_max = constants.sso_client_secret_size_max;
const request_size = constants.sso_exchange_request_size_max;
const reply_size = constants.sso_token_reply_size_max;
pub const exchanges_max = constants.sso_exchanges_max;
pub const links_max = constants.login_links_max;
pub const lists_max = constants.login_lists_max;
pub const choices_max = constants.login_choices_max;
pub const accounts_max = constants.login_accounts_max;
pub const views_max = constants.admin_views_max;
pub const groupings_max = constants.login_groups_max;
pub const contacts_max = constants.login_contacts_max;
/// How long a link job may run on its connection: every statement it may send, each
/// within the query timeout, capped at the longest deadline the driver takes for one job.
/// Only a job of six or seven statements, each near its own timeout, can reach the cap;
/// one that slow is answered 503, and a retry finds the rows it wrote.
const link_timeout_ns = @min(
    link_type.statements_max * constants.postgres_query_timeout_ns,
    constants.postgres_migration_timeout_ns,
);

/// The page that says who is logged in.
pub const home_path = "/";
/// The route that starts a login.
pub const login_path = "/login";
/// The route the logout button posts to.
pub const logout_path = "/logout";
/// The page that lists the user's characters.
pub const characters_path = "/characters";
/// Where the characters page's buttons post the character to make the main.
pub const choose_path = "/characters/main";
/// Where the characters page's buttons post the character to remove.
pub const remove_path = "/characters/remove";
/// Where the characters page's forms post a character's label.
pub const label_path = "/characters/label";
/// The page with the user's timezone and availability.
pub const account_path = "/account";
/// Where the account page's form posts.
pub const save_account_path = account_page.save_path;
/// Where the account page's leave of absence forms post.
pub const save_leave_path = leave_form.save_path;
/// The admin space's menu (admin/root.zig).
pub const admin_path = admin.path;
/// The pilot's groups page (groups_page.zig), and where its forms post.
pub const groups_path = groups_page.path;
pub const change_groups_path = groups_page.change_path;
/// The contact email's forms (contact_page.zig), the page its link opens and where that
/// page's button posts, and the privacy page.
pub const set_contact_path = contact_page.set_path;
pub const remove_contact_path = contact_page.remove_path;
pub const confirm_page_path = contact_page.confirm_page_path;
pub const confirm_contact_path = contact_page.confirm_path;
pub const privacy_path = contact_page.privacy_path;
/// How long a list job may run on its connection: its one statement.
const list_timeout_ns = constants.postgres_query_timeout_ns;
/// Where a wait's tag keeps its turn: above the 16 bits of its index.
const index_bits = 16;
const index_mask: u64 = std.math.maxInt(u16);
const serial_max: u64 = std.math.maxInt(u48);

/// Bytes of the Basic authorization's value: "Basic " and base64 of "id:secret".
const basic_size_max = "Basic ".len +
    std.base64.standard.Encoder.calcSize(constants.sso_client_id_size_max + 1 + secret_size_max);

/// The exchange's request up to its Authorization value, and from there up to the length.
const exchange_head = "POST /v2/oauth/token HTTP/1.1\r\n" ++
    "Host: login.eveonline.com\r\n" ++
    "Authorization: ";
const exchange_fields = "\r\nContent-Type: application/x-www-form-urlencoded\r\n" ++
    "Accept: application/json\r\n" ++
    "User-Agent: coalition-connection\r\n" ++
    "Connection: close\r\n" ++
    "Content-Length: ";
const form_code = "grant_type=authorization_code&code=";
const form_verifier = "&code_verifier=";
/// The longest request: every value at its longest, and five digits of length.
const exchange_size_max = exchange_head.len + basic_size_max + exchange_fields.len + 5 + 4 +
    form_code.len + code_size_max + form_verifier.len + login_wait.token_len;

comptime {
    assert(exchange_size_max <= request_size);
    assert(@sizeOf(Wait) <= constants.login_wait_size_max);
    // A callback keeps the checked character's name in the page's field.
    assert(jwt.name_size_max <= session.name_size_max);
    assert(@sizeOf(Sent) <= constants.login_command_size_max);
    assert(constants.connection_table_size_max <= index_mask);
    assert(exchanges_max <= std.math.maxInt(u8));
    // The token reply is read into a buffer the pool fills, and its tokens into ones on the
    // stack.
    assert(reply_size > jwt.token_size_max);
    assert(constants.login_request_timeout_ns > 0);
    assert(@sizeOf(Held) <= constants.login_link_size_max);
    assert(links_max > 0 and links_max <= constants.postgres_jobs_max);
    // The cap still leaves the usual longest job, which runs `NameMain` once, its time.
    assert(link_timeout_ns >= (link_type.statements_max - 1) * constants.postgres_query_timeout_ns);
    assert(@sizeOf(Listing) <= constants.login_list_size_max);
    assert(lists_max > 0 and lists_max <= std.math.maxInt(u8));
    assert(pages_buffer_size <= constants.login_characters_page_size_max);
    // So is the admin menu.
    assert(admin.menu_size_max <= characters_page_size_max);
    assert(@sizeOf(Choice) <= constants.login_choice_size_max);
    assert(choices_max > 0 and choices_max <= std.math.maxInt(u8));
    assert(@sizeOf(AccountHeld) <= constants.login_account_size_max);
    assert(accounts_max > 0 and accounts_max <= std.math.maxInt(u8));
    // The account page is written into the characters page's buffer: one page at a time.
    assert(account_page.page_size_max <= characters_page_size_max);
    assert(std.mem.startsWith(u8, save_account_path, account_path ++ "/"));
    assert(std.mem.startsWith(u8, save_leave_path, account_path ++ "/"));
    assert(@sizeOf(ViewHeld) <= constants.admin_view_size_max);
    assert(views_max > 0 and views_max <= std.math.maxInt(u8));
    // The admin pages are written into the characters page's buffer too.
    assert(leave_list.page_size_max <= characters_page_size_max);
    assert(availability.page_size_max <= characters_page_size_max);
    assert(@sizeOf(GroupHeld) <= constants.login_group_size_max);
    assert(groupings_max > 0 and groupings_max <= std.math.maxInt(u8));
    // The groups page and its notice are written into the characters page's buffer too.
    assert(groups_page.notice_page_size_max <= characters_page_size_max);
    assert(std.mem.startsWith(u8, change_groups_path, groups_path ++ "/"));
    assert(group_pages.groups_page_size_max <= characters_page_size_max);
    assert(group_pages.group_page_size_max <= characters_page_size_max);
    assert(group_pages.requests_page_size_max <= characters_page_size_max);
    assert(group_pages.notice_page_size_max <= characters_page_size_max);
    // A person's page, every character and group at its longest, sizes the shared buffer,
    // and still fits one response.
    assert(user_pages.users_page_size_max <= characters_page_size_max);
    assert(user_pages.user_page_size_max <= constants.login_characters_page_size_max);
    assert(user_pages.user_page_size_max + constants.http_response_head_room <= constants.http_response_size_max);
    assert(@sizeOf(ContactHeld) <= constants.login_contact_size_max);
    assert(contacts_max > 0 and contacts_max <= std.math.maxInt(u8));
    // The contact email's pages are written into the characters page's buffer too; the
    // privacy page is sent as it is.
    assert(contact_page.confirm_page_size_max <= characters_page_size_max);
    assert(contact_page.notice_page_size_max <= characters_page_size_max);
    assert(contact_page.privacy_page_size_max + constants.http_response_head_room <= constants.http_response_size_max);
    assert(std.mem.startsWith(u8, set_contact_path, account_path ++ "/"));
    assert(std.mem.startsWith(u8, remove_contact_path, account_path ++ "/"));
}

pub const Route = enum(u8) {
    login,
    callback,
    home,
    logout,
    characters,
    choose_main,
    remove_character,
    label_character,
    account,
    save_account,
    save_leave,
    admin,
    admin_form,
    groups,
    group_change,
    set_contact,
    remove_contact,
    confirm_page,
    confirm_contact,
    privacy,
};

pub const SettingsError = authorize.SettingsError || error{
    ClientSecretEmpty,
    ClientSecretTooLong,
    /// The secret holds a character other than a letter, a digit, `-`, `.`, `_` or `~`.
    ClientSecretInvalid,
    /// The callback URL's path is "/", "/login", "/logout", "/characters", "/characters/main",
    /// "/characters/remove", "/characters/label", "/account", "/account/save", "/admin/", "/groups",
    /// "/groups/change", "/account/contact", "/account/contact/remove", "/contact",
    /// "/contact/confirm", "/privacy", or holds a character other
    /// than a letter, a digit, `/`, `-`, `.`, `_` or `~`, or a "." segment: no request
    /// could reach it.
    CallbackPathInvalid,
};

pub const Settings = struct {
    sso: authorize.Settings,
    client_secret: []const u8,
    /// The callback URL's path: where EVE sends the browser back.
    callback_path: []const u8,
    /// The callback URL's scheme and host ("https://example.org"): the Origin a logout, a
    /// choice of main or a removal must carry.
    origin: []const u8,
    /// Scopes every login asks for; none yet, as the login only names the character.
    scopes: []const []const u8 = &.{},
    /// Unix seconds when the I/O type's clock read `clock_start_ns`.
    unix_start: i64,
    clock_start_ns: u64,
    timeout_ns: u64 = constants.login_request_timeout_ns,
    /// The characters whose person holds every admin permission (admin/root.zig); none
    /// unless the config names some.
    first_admins: admin.FirstAdmins = .{},
    /// The most emails the install sends a day, which a contact email's confirmation is
    /// queued under; 0 with email off, when no page offers a contact email.
    mail_daily_max: u32 = 0,

    /// Checks every value, so a bad one stops the server before it serves a login.
    pub fn init(
        client_id: []const u8,
        client_secret: []const u8,
        callback_url: []const u8,
        unix_start: i64,
        clock_start_ns: u64,
    ) SettingsError!Settings {
        const sso = try authorize.Settings.init(client_id, callback_url);
        if (client_secret.len == 0) return error.ClientSecretEmpty;
        if (client_secret.len > secret_size_max) return error.ClientSecretTooLong;
        for (client_secret) |byte| if (!isUnreserved(byte)) return error.ClientSecretInvalid;
        const path = try callbackPath(callback_url);
        const settings: Settings = .{
            .sso = sso,
            .client_secret = client_secret,
            .callback_path = path,
            .origin = originOf(callback_url),
            .unix_start = unix_start,
            .clock_start_ns = clock_start_ns,
        };
        assert(settings.callback_path.len > 1 and settings.callback_path[0] == '/');
        assert(path.len < callback_url.len);
        assert(std.mem.startsWith(u8, callback_url, settings.origin));
        return settings;
    }
};

/// The path of a callback URL `authorize.Settings.init` took, if a request can match it.
fn callbackPath(url: []const u8) SettingsError![]const u8 {
    assert(std.mem.startsWith(u8, url, "https://"));
    assert(url.len <= constants.sso_callback_url_size_max);
    const rest = url["https://".len..];
    const start = std.mem.findScalar(u8, rest, '/') orelse return error.CallbackPathInvalid;
    const end = std.mem.findScalar(u8, rest, '?') orelse rest.len;
    if (end < start) return error.CallbackPathInvalid; // A query before any path.
    const path = rest[start..end];
    const taken = [_][]const u8{ home_path, login_path, logout_path, characters_path, choose_path, remove_path, label_path, account_path, save_account_path, save_leave_path, admin_path, groups_path, change_groups_path, set_contact_path, remove_contact_path, confirm_page_path, confirm_contact_path, privacy_path };
    for (taken) |route_path| if (std.mem.eql(u8, path, route_path)) return error.CallbackPathInvalid;
    for (path, 0..) |byte, index| {
        if (byte != '/' and !isUnreserved(byte)) return error.CallbackPathInvalid;
        // A "." segment, or "//", which nginx would rewrite before it reached us.
        if (byte == '/' and index + 1 < path.len and (path[index + 1] == '.' or path[index + 1] == '/')) {
            return error.CallbackPathInvalid;
        }
    }
    assert(path.len > 1 and path[0] == '/');
    return path;
}

/// The scheme and host of a callback URL `callbackPath` took: up to its path's '/', less
/// an explicit ":443", which a browser's Origin header leaves out.
fn originOf(url: []const u8) []const u8 {
    assert(std.mem.startsWith(u8, url, "https://"));
    // `callbackPath` found a '/' after the host, before any '?'.
    const host_end = "https://".len + std.mem.findScalar(u8, url["https://".len..], '/').?;
    const with_port = url[0..host_end];
    const origin = if (std.mem.endsWith(u8, with_port, ":443")) with_port[0 .. with_port.len - ":443".len] else with_port;
    assert(origin.len > "https://".len);
    assert(std.mem.findScalar(u8, origin["https://".len..], '?') == null);
    return origin;
}

/// RFC 3986's unreserved characters.
fn isUnreserved(byte: u8) bool {
    return std.ascii.isAlphanumeric(byte) or byte == '-' or byte == '.' or byte == '_' or byte == '~';
}

pub const Step = enum(u8) {
    free,
    /// `/login`: the verifier going into Valkey.
    storing,
    /// The callback: the verifier coming out of Valkey, then the key deleted.
    fetching,
    claiming,
    /// The callback: the token exchange in the outgoing pool.
    exchanging,
    /// The callback: the session its cookie named being read, for its user.
    reading,
    /// The callback: the character being linked to its user in Postgres.
    linking,
    /// The callback: the session its cookie named being deleted, before the new one.
    replacing,
    /// The callback: the session going into Valkey.
    creating,
    /// `/`: the session coming out of Valkey.
    looking_up,
    /// `/logout`: the session being deleted.
    ending,
    /// `/characters`: the user's characters being read from Postgres; `/admin/`, and `/`
    /// when the config names first admins: read to learn whether one of them is the user's.
    listing,
    /// `/characters/main`, `/characters/remove` or `/characters/label`: the chosen character
    /// being made the main, removed or labelled, in Postgres.
    choosing,
    /// `/characters/main`: the session taking the new main's name, keeping its expiry.
    renaming,
    /// `/account`, `/account/save` or `/account/leave`: the user's settings or leave being
    /// read or saved, in Postgres; the availability overview in the viewer's timezone: their
    /// settings being read.
    accounting,
    /// An admin page: its audit entry being written.
    auditing,
    /// An admin page: its rows being read from Postgres.
    viewing,
    /// `/groups`: its read in Postgres; `/groups/change`: its change.
    grouping,
    /// `/account`: the contact email read; `/account/contact` and its removal: the change;
    /// `/contact/confirm`: the pending token read, then the confirmation.
    contacting,
    /// The answer is set; the server writes it, then releases the wait.
    answered,
};

pub const Answer = enum(u8) {
    /// 302 to EVE's authorization URL, binding the login to the browser.
    redirect_eve,
    /// 302 home, with the session's cookie.
    redirect_home,
    /// 400: the callback can't be this browser's login, or the availability overview's
    /// query can't be read.
    refused,
    /// 405: the route takes another method.
    not_allowed,
    /// 200: the page, naming the session's character if the wait holds one.
    page,
    /// 403: a logout, a choice of main, a removal or a label whose Origin isn't the site's;
    /// or the admin space for someone who holds no admin permission.
    forbidden,
    /// 303 home, clearing the session's cookie: logged out.
    redirect_out,
    /// 200: the characters page, from the list the wait holds.
    characters_page,
    /// 303 home: no session to list characters for; the cookie goes if it named none.
    see_home,
    /// 303 to the characters page: the main is chosen, the character removed or labelled.
    see_characters,
    /// 200: the account page, from the settings the wait holds.
    account_page,
    /// 303 to the account page: the settings are saved.
    see_account,
    /// 503: something that may work on a retry failed.
    unavailable,
    /// 200: the admin menu, listing the pages the wait's permissions open, or the admin page
    /// the wait's view holds.
    admin_page,
    /// 303 to the login: no session to open the admin space with; the cookie goes if it
    /// named none.
    see_login,
    /// 303 back to the groups page a form came from: its change is made.
    see_admin,
    /// 200: the page that says why a groups form changed nothing.
    admin_notice,
    /// 404: a group's page for a group that isn't there, or past its members; a page of the
    /// groups page past its joinable groups.
    missing,
    /// 200: the groups page, from the read the wait holds.
    groups_page,
    /// 303 to the groups page: a groups page form's change is made.
    see_groups,
    /// 200: the page that says why a groups page form changed nothing.
    groups_notice,
    /// 200: the page that says how a contact email form or a confirmation went.
    contact_notice,
    /// 200: the page a confirmation link opens, with its button.
    confirm_page,
    /// 200: the privacy page.
    privacy_page,
};

const Wait = struct {
    step: Step = .free,
    answer: Answer = .unavailable,
    route: Route = .login,
    /// The exchange slot held, while exchanging.
    exchange: ?u8 = null,
    /// The callback claimed its login.
    spent: bool = false,
    /// A HEAD of the page: the answer goes without its body.
    head: bool = false,
    /// The page's answer clears the session cookie: it was garbled or names nothing.
    clear_session: bool = false,
    /// The characters page lists the rest Z to A.
    descending: bool = false,
    /// The characters page: the list slot it holds once its job ended, until released.
    listing: ?u8 = null,
    /// A choice of main, a removal or a label: the character it names. A groups form that
    /// adds a person: the user the person read found.
    chosen: u64 = 0,
    /// A label: the label it sets, checked; empty clears it.
    label: users.label.Label = .{},
    /// The account page: the settings read back; a save: the settings it saves.
    account: account_type.Settings = .{},
    /// The account page: Unix seconds when its settings were read, for this week's table.
    unix_now: i64 = 0,
    /// The account page: the leave read back, or none.
    leave: ?leave_type.Leave = null,
    /// A leave save: what its form asks for, checked against today once the timezone is read.
    leave_form: leave_form.Form = .end,
    /// `/admin/`, and `/` when the config names first admins: the admin permissions the
    /// user holds, read from Postgres on this request.
    permissions: admin.Permissions = .empty,
    /// `/admin/`: the menu or the admin page the request names.
    admin_target: admin.Target = null,
    /// An admin page: the view slot it holds once its rows are read, until released.
    view: ?u8 = null,
    /// The availability overview: in the viewer's timezone (`in=local`), and the hour whose
    /// names it lists (`cell=N`).
    local_time: bool = false,
    cell: ?u8 = null,
    /// The availability overview's or a groups page's query, or a groups form, couldn't be
    /// read: 400 once the page would open.
    query_invalid: bool = false,
    /// A groups page: the page of its list, and the group of a group's page.
    group_view: group_forms.View = .{},
    /// A groups form: what it asks for, once read.
    group_form: group_forms.Form = .{ .delete = .{ .group = 1 } },
    /// A groups form whose change changed nothing: why, and the page it links back to; or
    /// where the browser goes once it changed.
    notice: group_forms.Notice = .refused,
    location: group_forms.Location = .groups,
    /// The groups page: the page of joinable groups it shows.
    groups_view: u32 = 0,
    /// A groups page form: what it asks for, once read; and why it changed nothing.
    group_change: groups_page.Form = .{ .action = .join, .group = 1 },
    group_notice: groups_page.Notice = .group_missing,
    /// The groups page: the slot it holds once its read ended, until released.
    grouping: ?u8 = null,
    /// The account page: the contact slot it holds once its read ended, until released.
    contact_slot: ?u8 = null,
    /// A contact email form: the address it sets, once read.
    contact_address: contact_type.Address = .{},
    /// A confirmation, and the page its link opens: the token, once read.
    contact_token: [contact_type.token_length]u8 = @splat(0),
    /// What a contact email form or a confirmation came to.
    contact_notice: contact_page.Notice = .link_failed,
    /// The callback's request named a session (`old_session`) to delete before the new one.
    replaces: bool = false,
    /// The name of the session's main, for the page; 0 when there is no session. A
    /// callback keeps the user's main's name here for its new session.
    name_len: u8 = 0,
    /// The callback: the user its new session names, once linked.
    user: session.UserId = 0,
    /// The callback: the checked character, until it is linked.
    character: jwt.Character = undefined,
    /// The callback: the refresh token, sealed for `character`, until the link job takes
    /// its copy.
    sealed: tokens.Sealed = undefined,
    code_len: u16 = 0,
    /// The current step's tag; 0 when no step waits for a result.
    tag: u64 = 0,
    deadline: u64 = 0,
    state: Token = undefined,
    verifier: Token = undefined,
    /// The login's key while the callback reads and claims it, then the session's.
    key: [@max(login_wait.key_len, session.key_len)]u8 = undefined,
    session_id: session.Id = undefined,
    old_session: session.Id = undefined,
    value_text: session.ValueText = undefined,
    name: [session.name_size_max]u8 = undefined,
    code: [code_size_max]u8 = undefined,
};

/// A copy of one Valkey command's key and value, held from its submission until the
/// driver hands its result back, even when its wait has ended since.
const Sent = struct {
    tag: ?u64 = null,
    key: [@max(login_wait.key_len, session.key_len)]u8 = undefined,
    value: [@max(login_wait.token_len, session.value_size_max)]u8 = undefined,

    /// Copies `command`'s key and value, and returns the same command over the copies.
    fn hold(held: *Sent, command: commands.Command) commands.Command {
        assert(held.tag == null);
        const result: commands.Command = switch (command) {
            .set => |set| set: {
                @memcpy(held.key[0..set.key.len], set.key);
                @memcpy(held.value[0..set.value.len], set.value);
                break :set .{ .set = .{ .key = held.key[0..set.key.len], .value = held.value[0..set.value.len], .seconds = set.seconds } };
            },
            .replace => |replace| replace: {
                @memcpy(held.key[0..replace.key.len], replace.key);
                @memcpy(held.value[0..replace.value.len], replace.value);
                break :replace .{ .replace = .{ .key = held.key[0..replace.key.len], .value = held.value[0..replace.value.len] } };
            },
            .get => |key| get: {
                @memcpy(held.key[0..key.len], key);
                break :get .{ .get = held.key[0..key.len] };
            },
            .del => |key| del: {
                @memcpy(held.key[0..key.len], key);
                break :del .{ .del = held.key[0..key.len] };
            },
            .hello, .expire, .push, .pop => unreachable, // The login sends none of these.
        };
        assert(std.meta.activeTag(result) == std.meta.activeTag(command));
        return result;
    }
};

/// One token exchange's buffers, held from its submission until the pool hands its result
/// back, even when its wait has ended since.
const Exchange = struct {
    tag: ?u64 = null,
    request: [request_size]u8 = @splat(0),
    reply: [reply_size]u8 = @splat(0),
};

/// One character list, held from its job's submission until the driver hands its end back
/// and, if its wait still waits, until that wait's page is written.
const Listing = struct {
    tag: ?u64 = null,
    /// The driver's end of the job, until the next tick takes it.
    ended: ?pg_driver.JobError!void = null,
    /// A wait answered with this list's page holds it until it is released.
    owned: bool = false,
    job: list_type.List = undefined,

    pub fn free(listing: *const Listing) bool {
        assert(listing.ended == null or listing.tag != null);
        assert(!(listing.owned and listing.tag != null));
        return listing.tag == null and !listing.owned;
    }
};

/// One choice of main or removal, held from its job's submission until the driver hands its end back
/// and the login's next tick takes it, even when its wait has ended since.
const Choice = struct {
    tag: ?u64 = null,
    /// The driver's end of the job, until the next tick takes it.
    ended: ?pg_driver.JobError!void = null,
    job: choose_type.Choose = undefined,
};

/// The account page's jobs: a user's settings, or their leave of absence.
const AccountJob = union(enum) {
    settings: account_type.Job,
    leave: leave_type.Job,
};

/// One read or save of a user's settings or leave, held from its job's submission until
/// the driver hands its end back and the login's next tick takes it, even when its wait has
/// ended since. A read's wait copies what it read out, so the slot is free again at once.
const AccountHeld = struct {
    tag: ?u64 = null,
    /// The driver's end of the job, until the next tick takes it.
    ended: ?pg_driver.JobError!void = null,
    job: AccountJob = undefined,
};

/// An admin page view's jobs: its audit entry, then its rows; or a groups page's rows; or
/// a groups form's person read, then its change, which writes its own audit entry; or the
/// people list's rows; or a person's audit entry, then their page's read.
const AdminJob = union(enum) {
    audit: audit_type.Write,
    leave_list: leave_list.Job,
    availability: availability.Job,
    groups: group_reads.GroupsJob,
    group: group_reads.GroupJob,
    requests: group_reads.RequestsJob,
    person: group_reads.PersonJob,
    change: groups_storage.Job,
    users: user_reads.UsersJob,
    user: user_reads.UserJob,
};

/// What an admin page view's slot runs next.
const ViewKind = enum(u8) { audit, leave_list, availability, groups, group, requests, person, change, users, user };

/// One admin page view's job, held from its submission until the driver hands its end back
/// and, for a page's rows whose wait still waits, until that wait's page is written.
const ViewHeld = struct {
    tag: ?u64 = null,
    /// The driver's end of the job, until the next tick takes it.
    ended: ?pg_driver.JobError!void = null,
    /// A wait answered with this view's page holds it until it is released.
    owned: bool = false,
    job: AdminJob = undefined,

    pub fn free(held: *const ViewHeld) bool {
        assert(held.ended == null or held.tag != null);
        assert(!(held.owned and held.tag != null));
        return held.tag == null and !held.owned;
    }
};

/// A groups page's jobs: its read, or a form's change, which writes its own audit entry.
const GroupJob = union(enum) {
    list: group_list.Job,
    change: groups_storage.Job,
};

/// One groups page job, held from its submission until the driver hands its end back and,
/// for a read whose wait still waits, until that wait's page is written.
const GroupHeld = struct {
    tag: ?u64 = null,
    /// The driver's end of the job, until the next tick takes it.
    ended: ?pg_driver.JobError!void = null,
    /// A wait answered with this read's page holds it until it is released.
    owned: bool = false,
    job: GroupJob = undefined,

    pub fn free(held: *const GroupHeld) bool {
        assert(held.ended == null or held.tag != null);
        assert(!(held.owned and held.tag != null));
        return held.tag == null and !held.owned;
    }
};

/// One contact email job, held from its submission until the driver hands its end back
/// and, for the account page's read whose wait still waits, until that page is written.
const ContactHeld = struct {
    tag: ?u64 = null,
    /// The driver's end of the job, until the next tick takes it.
    ended: ?pg_driver.JobError!void = null,
    /// A wait answered with this read's page holds it until it is released.
    owned: bool = false,
    job: contact_type.Job = undefined,

    pub fn free(held: *const ContactHeld) bool {
        assert(held.ended == null or held.tag != null);
        assert(!(held.owned and held.tag != null));
        return held.tag == null and !held.owned;
    }
};

/// The audit actions of the admin pages' views.
const leave_list_viewed = audit_type.Action.named("admin.leave_list.viewed");
const availability_viewed = audit_type.Action.named("admin.availability.viewed");
const user_viewed = audit_type.Action.named("admin.user.viewed");

/// One link job, held from its submission until the driver hands its end back and the
/// login's next tick takes it, even when its wait has ended since.
const Held = struct {
    tag: ?u64 = null,
    /// The driver's end of the job, until the next tick takes it.
    ended: ?pg_driver.JobError!void = null,
    job: link_type.Link = undefined,
};

pub const Counts = struct {
    logins: u64 = 0,
    callbacks: u64 = 0,
    pages: u64 = 0,
    logouts: u64 = 0,
    characters: u64 = 0,
    choices: u64 = 0,
    removals: u64 = 0,
    labels: u64 = 0,
    accounts: u64 = 0,
    saves: u64 = 0,
    leaves: u64 = 0,
    admins: u64 = 0,
    groups: u64 = 0,
    group_changes: u64 = 0,
    /// Contact email forms, confirmation pages and confirmations; privacy pages.
    contacts: u64 = 0,
    privacies: u64 = 0,
    /// Home pages sent without their admin link: the user's characters couldn't be read.
    admin_links_dropped: u64 = 0,
    sessions: u64 = 0,
    refused: u64 = 0,
    unavailable: u64 = 0,
    timed_out: u64 = 0,
    /// Results whose wait had ended or moved on: dropped.
    stale: u64 = 0,
    abandoned: u64 = 0,
};

pub fn Login(comptime IO: type, comptime Pool: type) type {
    return struct {
        const Self = @This();
        pub const Driver = driver_type.Driver(IO);
        pub const Outgoing = outgoing_type.Outgoing(Pool);
        pub const Storage = pg_driver.Driver(IO);

        io: *IO,
        driver: *Driver,
        outgoing: *Outgoing,
        cache: *keys.Cache,
        settings: Settings,
        basic: [basic_size_max]u8,
        basic_len: u32,
        waits: []Wait,
        exchanges: []Exchange,
        links: []Held,
        lists: []Listing,
        choices: []Choice,
        accounts: []AccountHeld,
        views: []ViewHeld,
        groupings: []GroupHeld,
        contacts: []ContactHeld,
        /// The characters page, and the account page, written by `response`: valid until its next call.
        characters_buffer: []u8,
        /// The Postgres driver, once `attachStorage` ran.
        storage: ?*Storage = null,
        /// The keys a refresh token is sealed under, once `attachStorage` ran; the caller's.
        token_keys: ?*const tokens.Keys = null,
        /// One per command the driver holds at most.
        sent: []Sent,
        /// Waits answered during `tick`, by index, for the server to take.
        answered: []u16,
        answered_count: u32 = 0,
        /// Waits not free.
        active: u32 = 0,
        serial: u64 = 0,
        driver_stopped: bool = false,
        /// What `response` points its headers and body into: valid until its next call.
        url_buffer: [constants.sso_authorize_url_size_max]u8 = undefined,
        cookie_buffer: [@max(login_wait.set_cookie_len, session.set_cookie_len)]u8 = undefined,
        page_buffer: [page_size_max]u8 = undefined,
        location_buffer: [group_forms.Location.size_max]u8 = undefined,
        headers: [4]Header = undefined,
        /// Bytes at the start of the characters page's buffer that hold a contact address or
        /// a one-time token: wiped once their answer is written.
        secret_len: u32 = 0,
        counts: Counts = .{},

        /// Takes a wait for each of the table's `capacity` entries and the exchanges'
        /// buffers, during startup. The driver, the pool's side and the cache are the
        /// caller's and outlive this.
        pub fn init(
            startup: *StartupAllocator,
            io_type: *IO,
            driver: *Driver,
            outgoing: *Outgoing,
            cache: *keys.Cache,
            capacity: u32,
            settings: Settings,
        ) error{OutOfMemory}!Self {
            assert(startup.allocationAllowed());
            assert(capacity > 0 and capacity <= constants.connection_table_size_max);
            assert(settings.timeout_ns > 0 and settings.callback_path.len > 1);
            const gpa = startup.allocator();
            const waits = try gpa.alloc(Wait, capacity);
            errdefer gpa.free(waits);
            const exchanges = try gpa.alloc(Exchange, exchanges_max);
            errdefer gpa.free(exchanges);
            const links = try gpa.alloc(Held, links_max);
            errdefer gpa.free(links);
            const lists = try gpa.alloc(Listing, lists_max);
            errdefer gpa.free(lists);
            const choices = try gpa.alloc(Choice, choices_max);
            errdefer gpa.free(choices);
            const accounts = try gpa.alloc(AccountHeld, accounts_max);
            errdefer gpa.free(accounts);
            const views = try gpa.alloc(ViewHeld, views_max);
            errdefer gpa.free(views);
            const groupings = try gpa.alloc(GroupHeld, groupings_max);
            errdefer gpa.free(groupings);
            const contacts = try gpa.alloc(ContactHeld, contacts_max);
            errdefer gpa.free(contacts);
            const characters_buffer = try gpa.alloc(u8, pages_buffer_size);
            errdefer gpa.free(characters_buffer);
            const sent = try gpa.alloc(Sent, driver_type.commands_max);
            errdefer gpa.free(sent);
            const answered = try gpa.alloc(u16, capacity);
            @memset(waits, .{});
            @memset(sent, .{});
            @memset(links, .{});
            @memset(lists, .{});
            @memset(choices, .{});
            @memset(accounts, .{});
            @memset(views, .{});
            @memset(groupings, .{});
            @memset(contacts, .{});
            // Zeroed, so a buffer never used holds nothing either.
            for (exchanges) |*exchange| exchange.* = .{};
            var result: Self = .{
                .io = io_type,
                .driver = driver,
                .outgoing = outgoing,
                .cache = cache,
                .settings = settings,
                .basic = undefined,
                .basic_len = 0,
                .waits = waits,
                .exchanges = exchanges,
                .links = links,
                .lists = lists,
                .choices = choices,
                .accounts = accounts,
                .views = views,
                .groupings = groupings,
                .contacts = contacts,
                .characters_buffer = characters_buffer,
                .sent = sent,
                .answered = answered,
            };
            result.basic_len = writeBasic(&result.basic, settings.sso.client_id, settings.client_secret);
            checkRedirect(&result.settings, &result.url_buffer);
            return result;
        }

        /// Checks that a redirect to EVE can be written: the scopes are the code's own, and
        /// `response` writes every redirect with them.
        fn checkRedirect(settings: *const Settings, buffer: *[constants.sso_authorize_url_size_max]u8) void {
            assert(settings.callback_path.len > 1);
            const state: Token = @splat('A');
            const verifier: Token = @splat('B');
            const checked = authorize.urlFor(&settings.sso, settings.scopes, &state, &verifier, buffer);
            assert(if (checked) |_| true else |_| false);
        }

        /// Frees what `init` took, during shutdown, once `finished`.
        pub fn deinit(self: *Self, gpa: std.mem.Allocator) void {
            assert(self.active == 0 and self.answered_count == 0);
            for (self.exchanges) |exchange| assert(exchange.tag == null);
            for (self.sent) |held| assert(held.tag == null);
            for (self.links) |held| assert(held.tag == null);
            for (self.lists) |*listing| assert(listing.free());
            for (self.choices) |choice| assert(choice.tag == null);
            for (self.accounts) |held| assert(held.tag == null);
            for (self.views) |*held| assert(held.free());
            for (self.groupings) |*held| assert(held.free());
            for (self.contacts) |*held| assert(held.free());
            gpa.free(self.answered);
            gpa.free(self.sent);
            gpa.free(self.characters_buffer);
            gpa.free(self.contacts);
            gpa.free(self.groupings);
            gpa.free(self.views);
            gpa.free(self.accounts);
            gpa.free(self.choices);
            gpa.free(self.lists);
            gpa.free(self.links);
            gpa.free(self.exchanges);
            gpa.free(self.waits);
            self.* = undefined;
        }

        /// Hands the login the Postgres driver it links characters and stores tokens through,
        /// and the keys it seals tokens under, during startup. Both outlive the login.
        pub fn attachStorage(self: *Self, storage: *Storage, token_keys: *const tokens.Keys) void {
            assert(self.storage == null and self.active == 0);
            assert(!storage.stopping and storage.io == self.io);
            assert(token_keys.count > 0);
            self.storage = storage;
            self.token_keys = token_keys;
        }

        /// Whether the job the driver ended under `tag` is this login's.
        pub fn holdsJob(self: *const Self, tag: u64) bool {
            assert(tag != 0);
            // Every tag of the login's carries a turn above its index's 16 bits, so a job
            // tag below them (the token sweep's) is never one of these.
            if (tag >> index_bits == 0) return false;
            assert(tag >> index_bits <= self.serial);
            for (self.links) |held| {
                if (held.tag == tag) return held.ended == null;
            }
            for (self.lists) |listing| {
                if (listing.tag == tag) return listing.ended == null;
            }
            for (self.choices) |choice| {
                if (choice.tag == tag) return choice.ended == null;
            }
            for (self.accounts) |held| {
                if (held.tag == tag) return held.ended == null;
            }
            for (self.views) |held| {
                if (held.tag == tag) return held.ended == null;
            }
            for (self.groupings) |held| {
                if (held.tag == tag) return held.ended == null;
            }
            for (self.contacts) |held| {
                if (held.tag == tag) return held.ended == null;
            }
            return false;
        }

        /// Takes the end of a job `holdsJob` named; the next `tick` hands it to its wait.
        pub fn onStored(self: *Self, done: pg_driver.Done) void {
            assert(done.tag != 0);
            for (self.choices) |*choice| {
                if (choice.tag != done.tag) continue;
                assert(choice.ended == null);
                choice.ended = done.result;
                return;
            }
            for (self.lists) |*listing| {
                if (listing.tag != done.tag) continue;
                assert(listing.ended == null);
                listing.ended = done.result;
                return;
            }
            for (self.accounts) |*held| {
                if (held.tag != done.tag) continue;
                assert(held.ended == null);
                held.ended = done.result;
                return;
            }
            for (self.views) |*held| {
                if (held.tag != done.tag) continue;
                assert(held.ended == null);
                held.ended = done.result;
                return;
            }
            for (self.groupings) |*held| {
                if (held.tag != done.tag) continue;
                assert(held.ended == null);
                held.ended = done.result;
                return;
            }
            for (self.contacts) |*held| {
                if (held.tag != done.tag) continue;
                assert(held.ended == null);
                held.ended = done.result;
                return;
            }
            const held = for (self.links) |*held| {
                if (held.tag == done.tag) break held;
            } else unreachable; // `holdsJob` said so.
            assert(held.ended == null);
            held.ended = done.result;
        }

        /// The login route `target` names, if any: its path, up to a '?', matched exactly.
        pub fn match(self: *const Self, target: []const u8) ?Route {
            assert(target.len > 0);
            assert(self.settings.callback_path.len > 1);
            const end = std.mem.findScalar(u8, target, '?') orelse target.len;
            const path = target[0..end];
            if (std.mem.eql(u8, path, home_path)) return .home;
            if (std.mem.eql(u8, path, login_path)) return .login;
            if (std.mem.eql(u8, path, logout_path)) return .logout;
            if (std.mem.eql(u8, path, characters_path)) return .characters;
            if (std.mem.eql(u8, path, choose_path)) return .choose_main;
            if (std.mem.eql(u8, path, remove_path)) return .remove_character;
            if (std.mem.eql(u8, path, label_path)) return .label_character;
            if (std.mem.eql(u8, path, account_path)) return .account;
            if (std.mem.eql(u8, path, save_account_path)) return .save_account;
            if (std.mem.eql(u8, path, save_leave_path)) return .save_leave;
            if (std.mem.eql(u8, path, groups_path)) return .groups;
            if (std.mem.eql(u8, path, change_groups_path)) return .group_change;
            if (std.mem.eql(u8, path, set_contact_path)) return .set_contact;
            if (std.mem.eql(u8, path, remove_contact_path)) return .remove_contact;
            if (std.mem.eql(u8, path, confirm_page_path)) return .confirm_page;
            if (std.mem.eql(u8, path, confirm_contact_path)) return .confirm_contact;
            if (std.mem.eql(u8, path, privacy_path)) return .privacy;
            if (admin.find(admin.pages, path)) |found| {
                const at = found orelse return .admin;
                return if (admin.isForm(at)) .admin_form else .admin;
            } else |_| {}
            if (std.mem.eql(u8, path, self.settings.callback_path)) return .callback;
            return null;
        }

        /// Starts the wait for entry `index`'s request, which `match` routed, with its
        /// `body` (Content-Length bytes after the head). Returns true when it is answered at
        /// once (`response` has it); otherwise its answer comes from `nextAnswered` after a
        /// later `tick`.
        pub fn begin(self: *Self, index: u32, route: Route, request: *const http_request.Request, body: []const u8, now: u64) bool {
            assert(index < self.waits.len);
            assert(body.len == request.content_length);
            assert(self.waits[index].step == .free);
            self.waits[index] = .{ .route = route, .deadline = now + self.settings.timeout_ns };
            self.active += 1;
            const wait = &self.waits[index];
            switch (route) {
                .login => self.counts.logins += 1,
                .callback => self.counts.callbacks += 1,
                .home => self.counts.pages += 1,
                .logout => self.counts.logouts += 1,
                .characters => self.counts.characters += 1,
                .choose_main => self.counts.choices += 1,
                .remove_character => self.counts.removals += 1,
                .label_character => self.counts.labels += 1,
                .account => self.counts.accounts += 1,
                .save_account => self.counts.saves += 1,
                .save_leave => self.counts.leaves += 1,
                .admin, .admin_form => self.counts.admins += 1,
                .groups => self.counts.groups += 1,
                .group_change => self.counts.group_changes += 1,
                .set_contact, .remove_contact, .confirm_page, .confirm_contact => self.counts.contacts += 1,
                .privacy => self.counts.privacies += 1,
            }
            wait.head = request.method == .head;
            if (!methodAllowed(route, request.method)) {
                self.settle(wait, .not_allowed);
            } else switch (route) {
                .login => self.startLogin(index, now),
                .callback => self.startCallback(index, request, now),
                .home => self.startHome(index, request, now),
                .logout => self.startLogout(index, request, now),
                .characters => self.startCharacters(index, request, now),
                .choose_main, .remove_character, .label_character => self.startChoice(index, request, body, now),
                .account => self.startUserLookup(index, request, now),
                .save_account => self.startSaveAccount(index, request, body, now),
                .save_leave => self.startSaveLeave(index, request, body, now),
                .admin => self.startAdmin(index, request, now),
                .admin_form => self.startAdminForm(index, request, body, now),
                .groups => self.startGroups(index, request, now),
                .group_change => self.startGroupChange(index, request, body, now),
                .set_contact, .remove_contact, .confirm_contact => self.startContactForm(index, request, body, now),
                .confirm_page => self.startConfirmPage(index, request),
                .privacy => self.settle(wait, .privacy_page),
            }
            assert(wait.step != .free);
            return wait.step == .answered;
        }

        fn startLogin(self: *Self, index: u32, now: u64) void {
            const wait = &self.waits[index];
            assert(wait.route == .login and wait.step == .free);
            authorize.drawToken(IO, self.io, &wait.state) catch return self.settle(wait, .unavailable);
            authorize.drawToken(IO, self.io, &wait.verifier) catch return self.settle(wait, .unavailable);
            const key = login_wait.keyFor(&wait.state);
            wait.key[0..key.len].* = key;
            const command = login_wait.store(wait.key[0..login_wait.key_len], &wait.verifier);
            self.send(index, .storing, command, now);
            assert(wait.step == .storing or wait.step == .answered);
        }

        fn startCallback(self: *Self, index: u32, request: *const http_request.Request, now: u64) void {
            const wait = &self.waits[index];
            assert(wait.route == .callback and wait.step == .free);
            const end = std.mem.findScalar(u8, request.target, '?') orelse request.target.len;
            const query = request.target[@min(end + 1, request.target.len)..];
            const code = queryValue(query, "code") catch return self.settle(wait, .refused);
            const state = queryValue(query, "state") catch return self.settle(wait, .refused);
            const code_text = code orelse return self.settle(wait, .refused);
            if (code_text.len == 0 or code_text.len > code_size_max) return self.settle(wait, .refused);
            for (code_text) |byte| if (!isUnreserved(byte)) return self.settle(wait, .refused);
            const cookies = request.header("Cookie") orelse "";
            const key = login_wait.callbackKey(state orelse "", cookies) catch {
                return self.settle(wait, .refused);
            };
            // A garbled or doubled session cookie names no one session: nothing to delete.
            if (session.idFromCookies(cookies) catch null) |old| {
                wait.old_session = old;
                wait.replaces = true;
            }
            @memcpy(wait.code[0..code_text.len], code_text);
            wait.code_len = @intCast(code_text.len);
            wait.key[0..key.len].* = key;
            self.send(index, .fetching, login_wait.fetch(wait.key[0..login_wait.key_len]), now);
            assert(wait.code_len > 0 and wait.code_len <= code_size_max);
        }

        /// `/`: the page at once when no session cookie names a session to look up, or
        /// else the lookup.
        fn startHome(self: *Self, index: u32, request: *const http_request.Request, now: u64) void {
            const wait = &self.waits[index];
            assert(wait.route == .home and wait.step == .free);
            const found = session.idFromCookies(request.header("Cookie") orelse "") catch {
                // Garbled or twice: no session, and the browser drops it.
                wait.clear_session = true;
                return self.settle(wait, .page);
            };
            const id = found orelse return self.settle(wait, .page);
            const key = session.keyFor(&id);
            wait.key[0..key.len].* = key;
            self.send(index, .looking_up, session.lookup(wait.key[0..session.key_len]), now);
            assert(wait.step == .looking_up or wait.step == .answered);
        }

        /// `/characters`: home at once when no session cookie names a session, or else the
        /// session's lookup, for its user.
        fn startCharacters(self: *Self, index: u32, request: *const http_request.Request, now: u64) void {
            const wait = &self.waits[index];
            assert(wait.route == .characters and wait.step == .free);
            const end = std.mem.findScalar(u8, request.target, '?') orelse request.target.len;
            const query = request.target[@min(end + 1, request.target.len)..];
            // Any other sort, or one named twice, is the default.
            const sort = queryValue(query, "sort") catch null;
            wait.descending = if (sort) |value| std.mem.eql(u8, value, "desc") else false;
            self.startUserLookup(index, request, now);
            assert(wait.step == .looking_up or wait.step == .answered);
        }

        /// `/logout`: refused unless the Origin is the site's; home at once when no session
        /// cookie names a session, or else the session's deletion.
        fn startLogout(self: *Self, index: u32, request: *const http_request.Request, now: u64) void {
            const wait = &self.waits[index];
            assert(wait.route == .logout and wait.step == .free);
            assert(request.method == .post);
            if (!self.sameOrigin(request)) return self.settle(wait, .forbidden);
            // A garbled or doubled session cookie names no one session to delete: the
            // browser drops it, and any session it held ends at its expiry.
            const found = session.idFromCookies(request.header("Cookie") orelse "") catch null;
            const id = found orelse return self.settle(wait, .redirect_out);
            const key = session.keyFor(&id);
            wait.key[0..key.len].* = key;
            self.send(index, .ending, session.logout(wait.key[0..session.key_len]), now);
            assert(wait.step == .ending or wait.step == .answered);
        }

        /// `/admin/`: the login at once when no session cookie names a session, or else the
        /// session's lookup, for its user.
        fn startAdmin(self: *Self, index: u32, request: *const http_request.Request, now: u64) void {
            const wait = &self.waits[index];
            assert(wait.route == .admin and wait.step == .free);
            assert(request.method == .get or request.method == .head);
            const end = std.mem.findScalar(u8, request.target, '?') orelse request.target.len;
            wait.admin_target = admin.find(admin.pages, request.target[0..end]) catch unreachable; // `match` found it.
            if (wait.admin_target == admin.availability_page) {
                const query = if (end < request.target.len) request.target[end + 1 ..] else "";
                // Answered only once the session and the permission are checked.
                readOverviewQuery(wait, query) catch {
                    wait.query_invalid = true;
                };
            }
            if (wait.admin_target) |at| if (admin.pages[at].view) |kind| {
                const query = if (end < request.target.len) request.target[end + 1 ..] else "";
                // Answered only once the session and the permission are checked.
                wait.group_view = group_forms.parseView(kind, query) catch view: {
                    wait.query_invalid = true;
                    break :view .{};
                };
            };
            self.startUserLookup(index, request, now);
        }

        /// A groups form's address: refused unless the Origin is the site's, the login at
        /// once when no session cookie names a session, or else the session's lookup, for
        /// its user. Its fields are read now and judged only once the session and the
        /// permission are checked, so a form from someone who may not post it is refused
        /// for that.
        fn startAdminForm(self: *Self, index: u32, request: *const http_request.Request, body: []const u8, now: u64) void {
            const wait = &self.waits[index];
            assert(wait.route == .admin_form and wait.step == .free);
            assert(request.method == .post);
            if (!self.sameOrigin(request)) return self.settle(wait, .forbidden);
            const end = std.mem.findScalar(u8, request.target, '?') orelse request.target.len;
            const at = (admin.find(admin.pages, request.target[0..end]) catch unreachable).?; // `match` found it.
            wait.admin_target = at;
            const kind = admin.pages[at].form.?;
            wait.group_form = group_forms.parseForm(kind, body) catch form: {
                wait.query_invalid = true;
                break :form wait.group_form;
            };
            self.startUserLookup(index, request, now);
            assert(wait.step == .looking_up or wait.step == .answered);
        }

        /// `/groups`: its query is read now and judged once the session is found, then the
        /// session's lookup, for its user; home when no cookie names a session.
        fn startGroups(self: *Self, index: u32, request: *const http_request.Request, now: u64) void {
            const wait = &self.waits[index];
            assert(wait.route == .groups and wait.step == .free);
            assert(request.method == .get or request.method == .head);
            const end = std.mem.findScalar(u8, request.target, '?') orelse request.target.len;
            const query = if (end < request.target.len) request.target[end + 1 ..] else "";
            wait.groups_view = groups_page.parsePage(query) catch view: {
                wait.query_invalid = true;
                break :view 0;
            };
            self.startUserLookup(index, request, now);
            assert(wait.step == .looking_up or wait.step == .answered);
        }

        /// `/groups/change`, posted from the groups page: refused unless the Origin is the
        /// site's, home when no cookie names a session, or else the session's lookup, for
        /// its user. Its fields are read now and judged only once the session is found.
        fn startGroupChange(self: *Self, index: u32, request: *const http_request.Request, body: []const u8, now: u64) void {
            const wait = &self.waits[index];
            assert(wait.route == .group_change and wait.step == .free);
            assert(request.method == .post);
            if (!self.sameOrigin(request)) return self.settle(wait, .forbidden);
            wait.group_change = groups_page.parseForm(body) catch form: {
                wait.query_invalid = true;
                break :form wait.group_change;
            };
            self.startUserLookup(index, request, now);
            assert(wait.step == .looking_up or wait.step == .answered);
        }

        /// A contact email form or a confirmation, posted from the account page or from the
        /// page a link opens: refused unless the Origin is the site's, 404 for a set or a
        /// confirmation with email off, then the session's lookup, for its user. Its fields
        /// are read now and judged only once the session is found.
        fn startContactForm(self: *Self, index: u32, request: *const http_request.Request, body: []const u8, now: u64) void {
            const wait = &self.waits[index];
            assert(wait.route == .set_contact or wait.route == .remove_contact or wait.route == .confirm_contact);
            assert(wait.step == .free and request.method == .post);
            if (!self.sameOrigin(request)) return self.settle(wait, .forbidden);
            // A removal works with email off too, so an address kept from before can go.
            if (wait.route != .remove_contact and self.settings.mail_daily_max == 0) return self.settle(wait, .missing);
            switch (wait.route) {
                .set_contact => {
                    wait.contact_address = contact_page.parseSetForm(body) catch address: {
                        wait.query_invalid = true;
                        break :address .{};
                    };
                },
                .remove_contact => contact_page.parseRemoveForm(body) catch {
                    wait.query_invalid = true;
                },
                .confirm_contact => {
                    // A token no link carries changes nothing, in the same words as any other.
                    wait.contact_token = contact_page.parseToken(body) catch token: {
                        wait.query_invalid = true;
                        break :token @splat(0);
                    };
                },
                else => unreachable, // `begin` sends only these here.
            }
            self.startUserLookup(index, request, now);
            assert(wait.step == .looking_up or wait.step == .answered);
        }

        /// `/contact`, the page a confirmation link opens: 404 with email off, the page that
        /// says the link changed nothing for a token no link carries, or else the page with
        /// its button, which confirms nothing by itself. It needs no session to be seen.
        fn startConfirmPage(self: *Self, index: u32, request: *const http_request.Request) void {
            const wait = &self.waits[index];
            assert(wait.route == .confirm_page and wait.step == .free);
            assert(request.method == .get or request.method == .head);
            if (self.settings.mail_daily_max == 0) return self.settle(wait, .missing);
            const end = std.mem.findScalar(u8, request.target, '?') orelse request.target.len;
            const query = if (end < request.target.len) request.target[end + 1 ..] else "";
            wait.contact_token = contact_page.parseToken(query) catch {
                wait.contact_notice = .link_failed;
                return self.settle(wait, .contact_notice);
            };
            self.settle(wait, .confirm_page);
        }

        /// Whether the request's Origin header is the site's: a form posted from this site.
        fn sameOrigin(self: *const Self, request: *const http_request.Request) bool {
            assert(request.method == .post);
            assert(self.settings.origin.len > "https://".len);
            const origin = request.header("Origin") orelse return false;
            return std.ascii.eqlIgnoreCase(origin, self.settings.origin);
        }

        /// `/characters/main`, `/characters/remove` or `/characters/label`, posted with
        /// `character=<id>` from the characters page (a removal with `confirm=yes` too, a
        /// label with `label=<text>`): refused unless the Origin is the site's, 400 for a
        /// character that can't be an ID, a removal not confirmed or a label the rules
        /// refuse, home at once when no session cookie names a session, or else the
        /// session's lookup, for its user.
        fn startChoice(self: *Self, index: u32, request: *const http_request.Request, body: []const u8, now: u64) void {
            const wait = &self.waits[index];
            assert(wait.route == .choose_main or wait.route == .remove_character or wait.route == .label_character);
            assert(wait.step == .free and wait.chosen == 0 and !wait.clear_session);
            if (!self.sameOrigin(request)) return self.settle(wait, .forbidden);
            // The form's body, as a browser encodes it: "character=<digits>", and for a
            // removal "confirm=yes" from its required box.
            const text = (queryValue(body, "character") catch null) orelse return self.settle(wait, .refused);
            wait.chosen = characterOf(text) orelse return self.settle(wait, .refused);
            if (wait.route == .remove_character) {
                const confirm = (queryValue(body, "confirm") catch null) orelse return self.settle(wait, .refused);
                if (!std.mem.eql(u8, confirm, "yes")) return self.settle(wait, .refused);
            }
            if (wait.route == .label_character) {
                // The one field a pilot types: escapes allowed, decoded by the label's rules.
                const encoded = (form.value(body, "label") catch null) orelse return self.settle(wait, .refused);
                wait.label = users.label.fromForm(encoded) catch return self.settle(wait, .refused);
            }
            self.startUserLookup(index, request, now);
            assert(wait.step == .looking_up or wait.step == .answered);
        }

        /// The session lookup of a page or form that acts for the session's user: home at
        /// once when no session cookie names a session, clearing a garbled one, or else the
        /// session's lookup, for its user.
        fn startUserLookup(self: *Self, index: u32, request: *const http_request.Request, now: u64) void {
            const wait = &self.waits[index];
            assert(wait.step == .free and !wait.clear_session);
            assert(wait.route != .home and wait.route != .login and wait.route != .callback and wait.route != .logout);
            const found = session.idFromCookies(request.header("Cookie") orelse "") catch {
                wait.clear_session = true;
                return self.settle(wait, noSession(wait.route));
            };
            const id = found orelse return self.settle(wait, noSession(wait.route));
            const key = session.keyFor(&id);
            wait.key[0..key.len].* = key;
            self.send(index, .looking_up, session.lookup(wait.key[0..session.key_len]), now);
            assert(wait.step == .looking_up or wait.step == .answered);
        }

        /// `/account/save`, posted from the account page: refused unless the Origin is the
        /// site's, 400 for a form the page's rules refuse (account_page.zig), or else the
        /// session's lookup, for its user.
        fn startSaveAccount(self: *Self, index: u32, request: *const http_request.Request, body: []const u8, now: u64) void {
            const wait = &self.waits[index];
            assert(wait.route == .save_account and wait.step == .free);
            assert(request.method == .post);
            if (!self.sameOrigin(request)) return self.settle(wait, .forbidden);
            wait.account = account_page.parseForm(body) catch return self.settle(wait, .refused);
            self.startUserLookup(index, request, now);
            assert(wait.step == .looking_up or wait.step == .answered);
        }

        /// `/account/leave`, posted from the account page's leave section: refused unless the
        /// Origin is the site's, 400 for a form the section's rules refuse (leave_form.zig),
        /// or else the session's lookup, for its user.
        fn startSaveLeave(self: *Self, index: u32, request: *const http_request.Request, body: []const u8, now: u64) void {
            const wait = &self.waits[index];
            assert(wait.route == .save_leave and wait.step == .free);
            assert(request.method == .post);
            if (!self.sameOrigin(request)) return self.settle(wait, .forbidden);
            wait.leave_form = leave_form.parseForm(body) catch return self.settle(wait, .refused);
            self.startUserLookup(index, request, now);
            assert(wait.step == .looking_up or wait.step == .answered);
        }

        /// Sends `command` for the wait at `index`, which moves to `step` until its result.
        fn send(self: *Self, index: u32, step: Step, command: commands.Command, now: u64) void {
            const wait = &self.waits[index];
            assert(step != .free and step != .exchanging and step != .linking and step != .listing);
            assert(step != .choosing and step != .accounting and step != .answered and step != .grouping);
            assert(step != .contacting);
            assert(wait.step != .answered and wait.tag == 0);
            // Stopped: anything that needs Valkey is answered at once.
            if (self.driver_stopped) return self.settle(wait, .unavailable);
            // The driver encodes a command only when a connection takes it, so it goes out
            // from a copy the login holds until its result: the wait may end before that.
            const slot = for (self.sent, 0..) |held, at| {
                if (held.tag == null) break at;
            } else return self.settle(wait, .unavailable);
            const held = &self.sent[slot];
            const copy = held.hold(command);
            const tag = self.nextTag(index);
            self.driver.submit(tag, copy, now) catch |err| switch (err) {
                error.QueueFull => return self.settle(wait, .unavailable),
            };
            held.tag = tag;
            wait.step = step;
            wait.tag = tag;
        }

        /// Gives back the copy of the command whose result came under `tag`.
        fn unhold(self: *Self, tag: u64) void {
            assert(tag != 0);
            const slot = for (self.sent, 0..) |held, at| {
                if (held.tag == tag) break at;
            } else unreachable; // Every command the login sends is held until its result.
            self.sent[slot].tag = null;
            assert(self.sent[slot].tag == null);
        }

        fn nextTag(self: *Self, index: u32) u64 {
            assert(index < self.waits.len);
            assert(self.serial < serial_max); // 2^48 steps: centuries of logins.
            self.serial += 1;
            const tag = (self.serial << index_bits) | index;
            assert((tag & index_mask) == index and tag != 0);
            return tag;
        }

        /// Ends the wait's steps with `answer`, for the server to write.
        fn settle(self: *Self, wait: *Wait, answer: Answer) void {
            // Free only while `begin` starts it.
            assert(wait.step != .answered and self.active > 0);
            assert(wait.exchange == null or wait.step == .exchanging);
            // An exchange still out stays held until the pool gives it back.
            wait.exchange = null;
            wait.tag = 0;
            wait.step = .answered;
            wait.answer = answer;
            switch (answer) {
                .refused, .not_allowed, .forbidden, .missing => self.counts.refused += 1,
                .unavailable => self.counts.unavailable += 1,
                .redirect_eve, .page, .redirect_out, .characters_page, .see_home, .see_characters => {},
                .account_page, .see_account, .admin_page, .see_login, .see_admin, .admin_notice => {},
                .groups_page, .see_groups, .groups_notice => {},
                .contact_notice, .confirm_page, .privacy_page => {},
                .redirect_home => self.counts.sessions += 1,
            }
        }

        /// Settles the wait at `index` during `tick`, and queues it for the server.
        fn finish(self: *Self, index: u32, answer: Answer) void {
            assert(index < self.waits.len);
            assert(self.answered_count < self.answered.len);
            self.settle(&self.waits[index], answer);
            self.answered[self.answered_count] = @intCast(index);
            self.answered_count += 1;
        }

        /// One tick: hand each result to its wait, move the pool and the driver on, and
        /// answer every wait whose time ran out. The server then takes `nextAnswered`.
        pub fn tick(self: *Self, now: u64) void {
            assert(self.answered_count == 0); // The server took last tick's.
            assert(self.active <= self.waits.len);
            // Jobs ended since the last tick free their slots before any step takes one.
            for (self.links, 0..) |*held, slot| {
                if (held.ended != null) self.onLinked(slot, now);
            }
            for (self.lists, 0..) |*listing, slot| {
                if (listing.ended != null) self.onListed(slot, now);
            }
            for (self.choices, 0..) |*choice, slot| {
                if (choice.ended != null) self.onChosen(slot, now);
            }
            for (self.accounts, 0..) |*held, slot| {
                if (held.ended != null) self.onAccounted(slot, now);
            }
            for (self.views, 0..) |*held, slot| {
                if (held.ended != null) self.onViewed(slot, now);
            }
            for (self.groupings, 0..) |*held, slot| {
                if (held.ended != null) self.onGrouped(slot);
            }
            for (self.contacts, 0..) |*held, slot| {
                if (held.ended != null) self.onContacted(slot, now);
            }
            // Strings in the driver's results stay valid until its next tick.
            var taken: u32 = 0;
            while (self.driver.nextDone()) |done| : (taken += 1) {
                assert(taken < driver_type.commands_max);
                self.onCommand(done, now);
            }
            self.outgoing.tick(now);
            taken = 0;
            while (self.outgoing.nextDone()) |done| : (taken += 1) {
                assert(taken < outgoing_type.requests_max);
                self.onExchange(done, now);
            }
            self.expire(now);
            self.driver.tick(now);
            assert(self.answered_count <= self.active);
        }

        /// The next wait answered during the last `tick`, by index.
        pub fn nextAnswered(self: *Self) ?u32 {
            assert(self.answered_count <= self.answered.len);
            if (self.answered_count == 0) return null;
            self.answered_count -= 1;
            const index: u32 = self.answered[self.answered_count];
            assert(self.waits[index].step == .answered);
            return index;
        }

        fn expire(self: *Self, now: u64) void {
            assert(self.active <= self.waits.len);
            if (self.active == 0) return;
            for (self.waits, 0..) |*wait, index| {
                if (wait.step == .free or wait.step == .answered or now < wait.deadline) continue;
                self.counts.timed_out += 1;
                self.finish(@intCast(index), .unavailable);
            }
            assert(self.answered_count <= self.active);
        }

        /// The wait a result's tag names, if it still waits for that result.
        fn waitOf(self: *Self, tag: u64) ?u32 {
            const index: u32 = @intCast(tag & index_mask);
            assert(index < self.waits.len);
            assert(tag >> index_bits > 0 and tag >> index_bits <= self.serial);
            if (self.waits[index].tag != tag) {
                self.counts.stale += 1;
                return null;
            }
            assert(self.waits[index].step != .free and self.waits[index].step != .answered);
            return index;
        }

        fn onCommand(self: *Self, done: driver_type.Done, now: u64) void {
            self.unhold(done.tag);
            const index = self.waitOf(done.tag) orelse return;
            const wait = &self.waits[index];
            assert(wait.step != .exchanging and wait.step != .linking and wait.step != .listing);
            assert(wait.step != .choosing and wait.step != .accounting and wait.exchange == null);
            assert(wait.step != .auditing and wait.step != .viewing and wait.step != .grouping);
            assert(wait.step != .contacting);
            wait.tag = 0;
            // Valkey down, slow or refusing: any step may work on a retry.
            const result = done.result catch return self.finish(index, .unavailable);
            switch (wait.step) {
                .storing => {
                    login_wait.stored(result) catch return self.finish(index, .unavailable);
                    self.finish(index, .redirect_eve);
                },
                .fetching => {
                    wait.verifier = login_wait.verifierOf(result) catch |err| return self.finish(index, claimAnswer(err));
                    self.send(index, .claiming, login_wait.claim(wait.key[0..login_wait.key_len]), now);
                    if (wait.step == .answered) self.queue(index);
                },
                .claiming => {
                    login_wait.claimed(result) catch |err| return self.finish(index, claimAnswer(err));
                    // Claimed: the browser's login cookie names nothing any more.
                    wait.spent = true;
                    self.startExchange(index);
                },
                .reading => {
                    // A garbled value names no user: the login makes or finds its own.
                    const holder = session.holderOf(result) catch |err| switch (err) {
                        error.StoreRefused => return self.finish(index, .unavailable),
                        error.StoredValueInvalid => null,
                    };
                    self.startLink(index, if (holder) |found| found.user else null, now);
                },
                .replacing => {
                    // Whether or not the old session was still there, none is now.
                    _ = session.loggedOut(result) catch return self.finish(index, .unavailable);
                    self.createSession(index, now);
                },
                .creating => {
                    session.created(result) catch return self.finish(index, .unavailable);
                    self.finish(index, .redirect_home);
                },
                .looking_up => if (wait.route == .home) self.onLookup(index, result, now) else self.onUserLookup(index, result, now),
                .renaming => {
                    // A session that ended since the lookup stays ended: home, logged out.
                    const existed = session.renamed(result) catch return self.finish(index, .unavailable);
                    wait.clear_session = !existed;
                    self.finish(index, if (existed) .see_characters else .see_home);
                },
                .ending => {
                    // Whether or not the session was still there, none is now.
                    _ = session.loggedOut(result) catch return self.finish(index, .unavailable);
                    self.finish(index, .redirect_out);
                },
                .free, .exchanging, .linking, .listing, .choosing, .accounting, .auditing, .viewing, .grouping, .contacting, .answered => unreachable, // `waitOf` and the asserts above.
            }
        }

        /// The page for the session the lookup found; with none, or a stored value that
        /// can't be a session, the page without one, clearing the cookie. When the config
        /// names first admins, the user's characters are read first, so the page links the
        /// admin space only for a person who may open it.
        fn onLookup(self: *Self, index: u32, result: commands.Result, now: u64) void {
            const wait = &self.waits[index];
            assert(wait.step == .looking_up and wait.tag == 0);
            assert(wait.name_len == 0);
            const found = session.holderOf(result) catch |err| switch (err) {
                error.StoreRefused => return self.finish(index, .unavailable),
                error.StoredValueInvalid => null,
            };
            const holder = found orelse {
                wait.clear_session = true;
                return self.finish(index, .page);
            };
            const name = holder.nameSlice();
            @memcpy(wait.name[0..name.len], name);
            wait.name_len = holder.name_len;
            assert(!wait.clear_session and wait.name_len > 0);
            if (self.settings.first_admins.count == 0) return self.finish(index, .page);
            wait.user = holder.user;
            self.startListing(index, now);
        }

        /// The session of the characters page, a choice of main, a removal, a label, the
        /// account page or its save: its user's list, choice or settings, or home when there
        /// is none, clearing the cookie.
        fn onUserLookup(self: *Self, index: u32, result: commands.Result, now: u64) void {
            const wait = &self.waits[index];
            assert(wait.route == .characters or wait.route == .choose_main or
                wait.route == .remove_character or wait.route == .label_character or
                wait.route == .account or wait.route == .save_account or wait.route == .save_leave or
                wait.route == .admin or wait.route == .admin_form or wait.route == .groups or wait.route == .group_change or
                wait.route == .set_contact or wait.route == .remove_contact or wait.route == .confirm_contact);
            assert(wait.step == .looking_up);
            assert(wait.tag == 0 and wait.listing == null);
            const found = session.holderOf(result) catch |err| switch (err) {
                error.StoreRefused => return self.finish(index, .unavailable),
                error.StoredValueInvalid => null,
            };
            const holder = found orelse {
                wait.clear_session = true;
                return self.finish(index, noSession(wait.route));
            };
            wait.user = holder.user;
            if (wait.route == .set_contact or wait.route == .remove_contact or wait.route == .confirm_contact) {
                // The form's fields are judged only now, once the session is found.
                return self.startContactChange(index, now);
            }
            if (wait.route == .groups or wait.route == .group_change) {
                // The query or the form is judged only now, once the session is found.
                if (wait.query_invalid) return self.finish(index, .refused);
                return self.startGrouping(index, now);
            }
            // With no first admins named, nobody holds an admin permission: no job to run.
            const admin_route = wait.route == .admin or wait.route == .admin_form;
            if (admin_route and self.settings.first_admins.count == 0) return self.finish(index, .forbidden);
            if (wait.route == .account or wait.route == .save_account or wait.route == .save_leave) {
                return self.startAccounting(index, now);
            }
            if (wait.route != .characters and !admin_route) return self.startChoosing(index, now);
            self.startListing(index, now);
            assert(wait.step == .listing or wait.step == .answered);
        }

        /// Submits the job that makes the wait's character its user's main, removes it, or
        /// labels it.
        fn startChoosing(self: *Self, index: u32, now: u64) void {
            const wait = &self.waits[index];
            assert(wait.step == .looking_up and wait.tag == 0);
            assert(wait.user != 0 and wait.chosen != 0);
            const storage = self.storage orelse return self.finish(index, .unavailable);
            if (storage.stopping) return self.finish(index, .unavailable);
            const slot = for (self.choices, 0..) |choice, at| {
                if (choice.tag == null) break at;
            } else return self.finish(index, .unavailable);
            const choice = &self.choices[slot];
            choice.job = switch (wait.route) {
                .choose_main => .init(.make_main, wait.user, wait.chosen),
                .remove_character => .init(.remove, wait.user, wait.chosen),
                .label_character => .initLabel(wait.user, wait.chosen, &wait.label),
                else => unreachable, // onUserLookup starts a choice only for these.
            };
            const tag = self.nextTag(index);
            storage.submitTimed(tag, choice.job.exchange(), now, list_timeout_ns) catch |err| switch (err) {
                error.QueueFull => return self.finish(index, .unavailable),
            };
            choice.tag = tag;
            wait.step = .choosing;
            wait.tag = tag;
            assert(choice.ended == null);
        }

        /// Hands the end of the choice in `slot` to its wait, if it still waits: the session
        /// renamed for the new main, the characters page after a removal or a label, a
        /// refusal for a character the statement couldn't act on, or a retry.
        fn onChosen(self: *Self, slot: usize, now: u64) void {
            const choice = &self.choices[slot];
            const tag = choice.tag.?;
            const ended_well = if (choice.ended.?) |_| choice.job.failure == null else |_| false;
            if (choice.ended.?) |_| assert(choice.job.done or choice.job.failure != null) else |_| {}
            const job = choice.job;
            choice.* = .{};
            const index = self.waitOf(tag) orelse return;
            const wait = &self.waits[index];
            assert(wait.step == .choosing);
            assert(wait.route == .choose_main or wait.route == .remove_character or wait.route == .label_character);
            wait.tag = 0;
            // Postgres down, slow or refusing: a retry may work.
            if (!ended_well) return self.finish(index, .unavailable);
            // A character that isn't the user's, or for a removal their main: nothing changed.
            if (!job.chosen()) return self.finish(index, .refused);
            assert((job.action == .remove) == (wait.route == .remove_character));
            assert((job.action == .set_label) == (wait.route == .label_character));
            // A removal or a label leaves the main, and so the session's name, as it was.
            if (job.action != .make_main) return self.finish(index, .see_characters);
            const name = job.nameSlice();
            const command = session.rename(wait.key[0..session.key_len], wait.user, name, &wait.value_text);
            self.send(index, .renaming, command, now);
            if (wait.step == .answered) self.queue(index);
        }

        /// Submits the wait's first job: the account page reads the settings, then the leave;
        /// a settings save saves them; a leave save reads the settings for their timezone,
        /// then saves the leave; ending a leave saves none.
        fn startAccounting(self: *Self, index: u32, now: u64) void {
            const wait = &self.waits[index];
            assert(wait.step == .looking_up and wait.tag == 0);
            assert(wait.user != 0);
            const job: AccountJob = switch (wait.route) {
                .account => .{ .settings = .initRead(wait.user) },
                .save_account => .{ .settings = .initSave(wait.user, &wait.account) },
                .save_leave => switch (wait.leave_form) {
                    .end => .{ .leave = .initSave(wait.user, null) },
                    .save => .{ .settings = .initRead(wait.user) },
                },
                // `onUserLookup` starts accounting only for the three routes above.
                .login, .callback, .home, .logout, .characters, .choose_main, .remove_character, .label_character, .admin, .admin_form, .groups, .group_change => unreachable,
                .set_contact, .remove_contact, .confirm_page, .confirm_contact, .privacy => unreachable,
            };
            self.submitAccount(index, &job, now);
            assert(wait.step == .accounting or wait.step == .answered);
        }

        /// Submits `job` for the wait at `index` from a free account slot, or answers 503.
        fn submitAccount(self: *Self, index: u32, job: *const AccountJob, now: u64) void {
            const wait = &self.waits[index];
            assert(wait.tag == 0 and wait.user != 0);
            assert(wait.step == .looking_up or wait.step == .accounting or wait.step == .listing);
            const storage = self.storage orelse return self.finish(index, .unavailable);
            if (storage.stopping) return self.finish(index, .unavailable);
            const slot = for (self.accounts, 0..) |held, at| {
                if (held.tag == null) break at;
            } else return self.finish(index, .unavailable);
            const held = &self.accounts[slot];
            held.job = job.*;
            const exchange = switch (held.job) {
                inline else => |*inner| inner.exchange(),
            };
            const tag = self.nextTag(index);
            storage.submitTimed(tag, exchange, now, list_timeout_ns) catch |err| switch (err) {
                error.QueueFull => {
                    std.crypto.secureZero(u8, std.mem.asBytes(&held.job));
                    return self.finish(index, .unavailable);
                },
            };
            held.tag = tag;
            wait.step = .accounting;
            wait.tag = tag;
            assert(held.ended == null);
        }

        /// Hands the end of the job in `slot` to its wait, if it still waits. The slot is
        /// free at once: the job is copied out and the slot wiped.
        fn onAccounted(self: *Self, slot: usize, now: u64) void {
            const held = &self.accounts[slot];
            const tag = held.tag.?;
            const result = held.ended.?;
            var job = held.job;
            // The copy is wiped as the slot is, once its wait has taken what it needs.
            defer std.crypto.secureZero(u8, std.mem.asBytes(&job));
            // Wiped rather than left undefined: the next user's job starts from zeros.
            std.crypto.secureZero(u8, std.mem.asBytes(&held.job));
            held.tag = null;
            held.ended = null;
            const index = self.waitOf(tag) orelse return;
            const wait = &self.waits[index];
            assert(wait.step == .accounting);
            wait.tag = 0;
            switch (job) {
                .settings => |*settings| self.onSettings(index, settings, result, now),
                .leave => |*leave| self.onLeave(index, leave, result, now),
            }
            assert(wait.step == .accounting or wait.step == .auditing or wait.step == .contacting or wait.step == .answered);
        }

        /// A settings job's end: the account page goes on to read the leave, a settings save
        /// goes back to the page, and a leave save turns its days into the leave it saves in
        /// the timezone read (400 when the days no longer fit the rules); a refusal for a user
        /// Postgres doesn't hold, or a retry.
        fn onSettings(self: *Self, index: u32, job: *const account_type.Job, result: pg_driver.JobError!void, now: u64) void {
            const wait = &self.waits[index];
            assert(wait.step == .accounting and wait.tag == 0);
            assert((job.action == .save) == (wait.route == .save_account));
            const ended_well = if (result) |_| job.failure == null else |_| false;
            if (result) |_| assert(job.done or job.failure != null) else |_| {}
            // Postgres down, slow or refusing: a retry may work.
            if (!ended_well) return self.finish(index, .unavailable);
            // A session whose user Postgres no longer holds: nothing to show or save.
            if (!job.found()) return self.finish(index, .refused);
            if (job.action == .save) return self.finish(index, .see_account);
            wait.account = job.settings;
            if (wait.route == .account) return self.submitAccount(index, &.{ .leave = .initRead(wait.user) }, now);
            if (wait.route == .admin) return self.submitView(index, .audit, now);
            assert(wait.route == .save_leave and wait.leave_form == .save);
            const set = leave_form.leaveIn(&wait.leave_form.save, wait.account.timezone.slice(), self.unixNow(now)) catch |err| switch (err) {
                // Days the pilot's today or the storage's bounds rule out: the form's fault.
                error.StartPast, error.StartTooLate, error.LeaveTimeInvalid, error.LeaveEndsBeforeStart, error.LeaveTooLong, error.LeaveOver => return self.finish(index, .refused),
                // The saved form's note was checked when it was parsed.
                error.NoteNotUtf8, error.NoteTooLong, error.NoteCharacterRefused => unreachable,
                // A zone or a time the converter can't take: the server's fault.
                error.ZoneUnknown, error.TimeOutOfRange, error.WindowChangesTooMany => return self.finish(index, .unavailable),
                else => return self.finish(index, .unavailable),
            };
            self.submitAccount(index, &.{ .leave = .initSave(wait.user, &set) }, now);
        }

        /// A leave job's end: the account page with the settings and leave read, the page
        /// again after a save, a refusal for a user Postgres doesn't hold, or a retry.
        fn onLeave(self: *Self, index: u32, job: *const leave_type.Job, result: pg_driver.JobError!void, now: u64) void {
            const wait = &self.waits[index];
            assert(wait.step == .accounting and wait.tag == 0);
            assert((job.action == .read) == (wait.route == .account));
            const ended_well = if (result) |_| job.failure == null else |_| false;
            if (result) |_| assert(job.done or job.failure != null) else |_| {}
            // A stored leave the app refuses still shows the page, without it, so the pilot can
            // reach the form that replaces it.
            // The job names its own failure, whether or not the driver's end is an error.
            const unreadable = if (job.failure) |err| err == error.LeaveInvalid else false;
            if (!ended_well and !unreadable) return self.finish(index, .unavailable);
            if (!unreadable and !job.found()) return self.finish(index, .refused);
            if (job.action == .save) return self.finish(index, .see_account);
            wait.leave = if (unreadable) null else job.leave;
            wait.unix_now = self.unixNow(now);
            // With email on, the page shows the contact email too: one more read.
            if (self.settings.mail_daily_max > 0) return self.submitContact(index, .read, null, now);
            self.finish(index, .account_page);
        }

        /// A contact email form's or a confirmation's first job, once the session is found:
        /// 400 for a set or a removal whose fields the rules refuse, the page that says a
        /// confirmation changed nothing for a token no link carries, or else the job.
        fn startContactChange(self: *Self, index: u32, now: u64) void {
            const wait = &self.waits[index];
            assert(wait.step == .looking_up and wait.tag == 0);
            assert(wait.user != 0);
            if (wait.query_invalid) {
                if (wait.route != .confirm_contact) return self.finish(index, .refused);
                wait.contact_notice = .link_failed;
                return self.finish(index, .contact_notice);
            }
            switch (wait.route) {
                .set_contact => self.submitContact(index, .set, null, now),
                .remove_contact => self.submitContact(index, .remove, null, now),
                .confirm_contact => self.submitContact(index, .read_pending, null, now),
                else => unreachable, // `onUserLookup` starts this only for these.
            }
        }

        /// Submits a contact job for the wait at `index` from a free slot, or answers 503.
        /// A set seals the address and its email first; a confirmation names the pending
        /// address's `nonce`.
        fn submitContact(self: *Self, index: u32, action: contact_type.Action, nonce: ?*const [tokens.seal.nonce_length]u8, now: u64) void {
            const wait = &self.waits[index];
            assert(wait.tag == 0 and wait.user != 0);
            assert((action == .confirm) == (nonce != null));
            const storage = self.storage orelse return self.finish(index, .unavailable);
            if (storage.stopping) return self.finish(index, .unavailable);
            const token_keys = self.token_keys orelse return self.finish(index, .unavailable);
            const slot = for (self.contacts, 0..) |*held, at| {
                if (held.free()) break at;
            } else return self.finish(index, .unavailable);
            const held = &self.contacts[slot];
            switch (action) {
                .read, .read_pending, .remove => held.job.initIn(action, wait.user),
                .confirm => held.job.initConfirmIn(wait.user, nonce.?),
                .set => {
                    const pending = held.job.initSetInPlace(wait.user, self.settings.mail_daily_max);
                    self.sealPending(pending, wait, token_keys) catch {
                        // No nonce or token could be drawn: nothing was stored or queued.
                        self.freeContact(slot);
                        return self.finish(index, .unavailable);
                    };
                },
            }
            const tag = self.nextTag(index);
            storage.submitTimed(tag, held.job.exchange(), now, list_timeout_ns) catch |err| switch (err) {
                error.QueueFull => {
                    self.freeContact(slot);
                    return self.finish(index, .unavailable);
                },
            };
            held.tag = tag;
            wait.step = .contacting;
            wait.tag = tag;
        }

        /// Draws the one-time token and fills `pending`: the token's hash, the address sealed
        /// for the user, and the confirmation email, its link built from the site's own
        /// origin, sealed for the queue. The token and the email's text are wiped here.
        fn sealPending(self: *Self, pending: *contact_type.Pending, wait: *const Wait, token_keys: *const tokens.Keys) mail_message.SealError!void {
            assert(wait.route == .set_contact and wait.contact_address.len >= contact_type.address_size_min);
            assert(pending.day_cap >= 1);
            var token: [contact_type.token_length]u8 = undefined;
            defer std.crypto.secureZero(u8, &token);
            try self.io.randomBytes(&token);
            pending.token_hash = contact_type.hashToken(&token);
            var sealed: tokens.Sealed = undefined;
            defer std.crypto.secureZero(u8, std.mem.asBytes(&sealed));
            try tokens.seal.seal(IO, self.io, token_keys, .contact_address, wait.user, wait.contact_address.slice(), &sealed);
            pending.address = .fromSealed(&sealed);
            var link = contact_type.encodeToken(&token);
            defer std.crypto.secureZero(u8, &link);
            var text: [contact_page.mail_text_size_max]u8 = undefined;
            defer std.crypto.secureZero(u8, &text);
            const message: mail_message.Message = .{
                .recipient = wait.contact_address.slice(),
                .subject = contact_page.subject,
                .text = contact_page.confirmationText(&text, self.settings.origin, &link),
            };
            try mail_message.sealMessage(IO, self.io, token_keys, .contact_confirm, wait.user, &message, &pending.mail);
            assert(pending.mail.len > 0 and pending.address.len == wait.contact_address.len);
        }

        /// Hands the end of the contact job in `slot` to its wait, if it still waits.
        fn onContacted(self: *Self, slot: usize, now: u64) void {
            const held = &self.contacts[slot];
            const tag = held.tag.?;
            const result = held.ended.?;
            assert(!held.owned);
            held.tag = null;
            held.ended = null;
            const index = self.waitOf(tag) orelse return self.freeContact(slot);
            const wait = &self.waits[index];
            assert(wait.step == .contacting);
            wait.tag = 0;
            const job = &held.job;
            const ended_well = if (result) |_| job.done and job.failure == null else |_| false;
            switch (job.action) {
                .read => {
                    assert(wait.route == .account);
                    // A row the app refuses still shows the page, offering only its removal,
                    // as an unreadable leave does.
                    // The job names its own failure, whether or not the driver's end is an error.
                    const unreadable = unreadableRow(job.failure);
                    if (!ended_well and !unreadable) {
                        self.freeContact(slot);
                        return self.finish(index, .unavailable);
                    }
                    // The page is written from the slot: its addresses are opened only then.
                    held.owned = true;
                    wait.contact_slot = @intCast(slot);
                    self.finish(index, .account_page);
                },
                .set => self.onContactSet(index, slot, result),
                .remove => {
                    assert(wait.route == .remove_contact);
                    self.freeContact(slot);
                    self.finish(index, if (ended_well) .see_account else .unavailable);
                },
                .read_pending => self.onPendingRead(index, slot, ended_well, now),
                .confirm => {
                    assert(wait.route == .confirm_contact);
                    const confirmed = ended_well and job.found();
                    self.freeContact(slot);
                    if (!ended_well) return self.finish(index, .unavailable);
                    wait.contact_notice = if (confirmed) .confirmed else .link_failed;
                    self.finish(index, .contact_notice);
                },
            }
        }

        /// A set's end, then frees its slot: the page that says the email is on its way, the
        /// one that says which limit held it, or a retry.
        fn onContactSet(self: *Self, index: u32, slot: usize, result: pg_driver.JobError!void) void {
            const wait = &self.waits[index];
            const job = &self.contacts[slot].job;
            assert(wait.route == .set_contact and job.action == .set);
            const ended = if (result) |_| job.done else |_| false;
            const refused = ended and job.failure != null and job.failure.? == error.QueryRefused;
            const refusal = if (refused) job.refusal() else null;
            const sent = ended and job.failure == null and job.found();
            self.freeContact(slot);
            if (refusal) |reason| {
                wait.contact_notice = .fromRefusal(reason);
                return self.finish(index, .contact_notice);
            }
            // Postgres down, slow, or refusing for a reason no pilot can act on.
            if (!sent) return self.finish(index, .unavailable);
            wait.contact_notice = .sent;
            self.finish(index, .contact_notice);
        }

        /// A confirmation's pending read: the token is compared with the hash kept, in
        /// constant time, and only a match whose link still works goes on to confirm. Any
        /// other way, the page says so in the same words.
        fn onPendingRead(self: *Self, index: u32, slot: usize, ended_well: bool, now: u64) void {
            const wait = &self.waits[index];
            const job = &self.contacts[slot].job;
            assert(wait.route == .confirm_contact and job.action == .read_pending);
            const matches = ended_well and job.found() and job.live and
                contact_type.tokenMatches(&wait.contact_token, &job.kept_hash);
            // The nonce is read only from a row that came back.
            var nonce: [tokens.seal.nonce_length]u8 = @splat(0);
            if (matches) nonce = job.pending.address.nonce;
            self.freeContact(slot);
            if (!ended_well) return self.finish(index, .unavailable);
            if (!matches) {
                wait.contact_notice = .link_failed;
                return self.finish(index, .contact_notice);
            }
            assert(!std.mem.allEqual(u8, &nonce, 0));
            self.submitContact(index, .confirm, &nonce, now);
        }

        /// Whether a contact read failed on a row the app refuses, not on Postgres.
        fn unreadableRow(failure: ?contact_type.JobError) bool {
            const err = failure orelse return false;
            return switch (err) {
                error.ContactRowInvalid, error.RowInvalid, error.KeyIdInvalid, error.CharacterIdInvalid => true,
                else => false,
            };
        }

        /// Frees the contact slot `slot`, leaving nothing of its job behind.
        fn freeContact(self: *Self, slot: usize) void {
            const held = &self.contacts[slot];
            assert(held.tag == null and held.ended == null);
            std.crypto.secureZero(u8, std.mem.asBytes(&held.job));
            held.* = .{};
            assert(held.free());
        }

        /// Unix seconds at monotonic time `now`, from the clock the login started with.
        fn unixNow(self: *const Self, now: u64) i64 {
            assert(now >= self.settings.clock_start_ns);
            const seconds: i64 = @intCast((now - self.settings.clock_start_ns) / std.time.ns_per_s);
            const unix = self.settings.unix_start + seconds;
            // The clock started after 1970, so every second it gives is too.
            assert(unix > 0);
            return unix;
        }

        /// Submits the job that reads the wait's user's characters: for the characters page,
        /// the admin space, or the home page's admin link.
        fn startListing(self: *Self, index: u32, now: u64) void {
            const wait = &self.waits[index];
            assert(wait.step == .looking_up and wait.tag == 0);
            assert(wait.user != 0);
            const storage = self.storage orelse return self.failList(index);
            if (storage.stopping) return self.failList(index);
            const slot = for (self.lists, 0..) |*listing, at| {
                if (listing.free()) break at;
            } else return self.failList(index);
            const listing = &self.lists[slot];
            listing.job = .init(wait.user);
            const tag = self.nextTag(index);
            storage.submitTimed(tag, listing.job.exchange(), now, list_timeout_ns) catch |err| switch (err) {
                error.QueueFull => return self.failList(index),
            };
            listing.tag = tag;
            wait.step = .listing;
            wait.tag = tag;
            assert((tag & index_mask) == index);
        }

        /// Hands the list in `slot` to its wait, if it still waits: the page, or a retry.
        /// The slot is free again at once unless a wait now holds it for its page.
        fn onListed(self: *Self, slot: usize, now: u64) void {
            const listing = &self.lists[slot];
            const tag = listing.tag.?;
            assert(!listing.owned);
            const ended_well = if (listing.ended.?) |_| listing.job.failure == null else |_| false;
            if (listing.ended.?) |_| assert(listing.job.done or listing.job.failure != null) else |_| {}
            listing.tag = null;
            listing.ended = null;
            const index = self.waitOf(tag) orelse return self.freeList(slot);
            const wait = &self.waits[index];
            assert(wait.step == .listing and wait.listing == null);
            wait.tag = 0;
            // Postgres down, slow or refusing: a retry may work.
            if (!ended_well) {
                self.freeList(slot);
                return self.failList(index);
            }
            if (wait.route != .characters) return self.onAdminListed(index, slot, now);
            listing.job.order(if (wait.descending) .name_descending else .name_ascending);
            listing.owned = true;
            wait.listing = @intCast(slot);
            self.finish(index, .characters_page);
        }

        /// Answers a wait whose characters couldn't be read: a retry for the characters page
        /// and the admin space, the home page without its admin link.
        fn failList(self: *Self, index: u32) void {
            const wait = &self.waits[index];
            assert(wait.step != .answered and wait.tag == 0);
            if (wait.route == .home) self.counts.admin_links_dropped += 1;
            self.finish(index, listFailure(wait.route, wait.user));
        }

        /// Takes the admin permissions of the wait's user from the characters the list in
        /// `slot` read, then frees it: the admin menu or a refusal, or the home page.
        fn onAdminListed(self: *Self, index: u32, slot: usize, now: u64) void {
            const wait = &self.waits[index];
            assert(wait.route == .admin or wait.route == .admin_form or wait.route == .home);
            assert(wait.step == .listing and wait.tag == 0);
            const rows = self.lists[slot].job.listed();
            wait.permissions = admin.permissionsOf(&self.settings.first_admins, users.Listed, rows);
            self.freeList(slot);
            if (wait.route == .home) return self.finish(index, .page);
            // The check the router runs before any admin page: deny by default.
            const open = admin.opens(admin.pages, wait.admin_target, wait.permissions);
            if (!open) return self.finish(index, .forbidden);
            if (wait.admin_target == null) return self.finish(index, .admin_page);
            if (wait.query_invalid) return self.finish(index, .refused);
            if (wait.route == .admin_form) return self.startGroupForm(index, now);
            if (admin.pages[wait.admin_target.?].view) |kind| return self.submitView(index, switch (kind) {
                .groups => .groups,
                .group => .group,
                .requests => .requests,
                .users => .users,
                // The entry naming the person is written before anything of theirs is read.
                .user => .audit,
            }, now);
            // The overview in the viewer's timezone reads it first; then the audit entry,
            // before anything of the page is read.
            if (wait.local_time) return self.submitAccount(index, &.{ .settings = .initRead(wait.user) }, now);
            self.submitView(index, .audit, now);
        }

        /// Submits the admin page view's next job from a free view slot, or answers 503:
        /// the audit entry, or the page's rows once the entry is written.
        fn submitView(self: *Self, index: u32, kind: ViewKind, now: u64) void {
            const wait = &self.waits[index];
            assert(wait.tag == 0 and wait.user != 0);
            assert(wait.route == .admin or wait.route == .admin_form);
            assert(wait.admin_target != null);
            const storage = self.storage orelse return self.finish(index, .unavailable);
            if (storage.stopping) return self.finish(index, .unavailable);
            const slot = for (self.views, 0..) |*held, at| {
                if (held.free()) break at;
            } else return self.finish(index, .unavailable);
            const held = &self.views[slot];
            const unix = self.unixNow(now);
            switch (kind) {
                .audit => held.job = .{ .audit = .init(.{ .actor = wait.user, .action = actionOf(wait.admin_target.?), .subject = subjectOf(wait), .detail = "" }) },
                .leave_list => held.job = .{ .leave_list = .init(unix) },
                .availability => {
                    const week = weekFor(wait, unix) catch return self.finish(index, .unavailable);
                    held.job = .{ .availability = .init(&week, wait.cell) };
                },
                .groups => held.job = .{ .groups = .init(.{ .page = wait.group_view.page }) },
                .group => held.job = .{ .group = .init(.{ .group = wait.group_view.group, .page = wait.group_view.page }) },
                .requests => held.job = .{ .requests = .init(.{ .page = wait.group_view.page }) },
                .users => held.job = .{ .users = .init(.{ .search = wait.group_view.search, .page = wait.group_view.page }) },
                .user => held.job = .{ .user = .init(wait.group_view.user) },
                .person => held.job = .{ .person = .init(wait.group_form.add.name) },
                .change => {
                    const subject = if (wait.group_form == .add) wait.chosen else 0;
                    // The permission was read from Postgres on this request (`onAdminListed`).
                    const change = group_forms.changeOf(&wait.group_form, wait.user, wait.permissions.contains(.groups), subject);
                    held.job = .{ .change = .init(&change) };
                },
            }
            const exchange = switch (held.job) {
                inline else => |*inner| inner.exchange(),
            };
            const tag = self.nextTag(index);
            storage.submitTimed(tag, exchange, now, list_timeout_ns) catch |err| switch (err) {
                error.QueueFull => {
                    self.freeView(slot);
                    return self.finish(index, .unavailable);
                },
            };
            held.tag = tag;
            wait.step = if (kind == .audit) .auditing else .viewing;
            wait.tag = tag;
            assert(held.ended == null and !held.owned);
        }

        /// Hands the end of the view job in `slot` to its wait, if it still waits: a written
        /// audit entry goes on to the page's rows, read rows to the page, and a failure of
        /// either to a retry. The slot is free again at once unless a wait now holds it for
        /// its page.
        fn onViewed(self: *Self, slot: usize, now: u64) void {
            const held = &self.views[slot];
            const tag = held.tag.?;
            const result = held.ended.?;
            assert(!held.owned);
            const ended_well = if (result) |_| switch (held.job) {
                inline else => |*job| job.failure == null and job.done,
            } else |_| false;
            held.tag = null;
            held.ended = null;
            const index = self.waitOf(tag) orelse return self.freeView(slot);
            const wait = &self.waits[index];
            assert(wait.step == .auditing or wait.step == .viewing);
            assert((wait.step == .auditing) == (held.job == .audit));
            wait.tag = 0;
            switch (held.job) {
                .person => return self.onPerson(index, slot, ended_well, now),
                .change => return self.onChanged(index, slot, result),
                .audit, .leave_list, .availability, .groups, .group, .requests, .users, .user => {},
            }
            if (!ended_well) {
                self.freeView(slot);
                return self.finish(index, .unavailable);
            }
            if (wait.step == .auditing) {
                self.freeView(slot);
                return self.submitView(index, auditedView(wait.admin_target.?), now);
            }
            // A group's page whose group isn't there, a person's page for no one, or a page
            // past the rows of any list: not found, since no row came back to say how many
            // there are.
            const answered: ?u32 = switch (held.job) {
                .groups => |*job| job.answered,
                .group => |*job| job.answered,
                .requests => |*job| job.answered,
                .users => |*job| job.answered,
                .user => |*job| @intFromBool(job.found),
                .audit, .leave_list, .availability, .person, .change => null,
            };
            const whole = held.job == .group or held.job == .user;
            const past = if (answered) |rows| rows == 0 and (whole or wait.group_view.page > 0) else false;
            if (past) {
                self.freeView(slot);
                return self.finish(index, .missing);
            }
            held.owned = true;
            wait.view = @intCast(slot);
            self.finish(index, .admin_page);
        }

        /// A groups form, once its permission and fields are checked: an add first reads
        /// whose character has the name it gives; every other form goes to its change.
        fn startGroupForm(self: *Self, index: u32, now: u64) void {
            const wait = &self.waits[index];
            assert(wait.route == .admin_form and !wait.query_invalid);
            assert(admin.opens(admin.pages, wait.admin_target, wait.permissions));
            if (wait.group_form == .add) return self.submitView(index, .person, now);
            self.submitView(index, .change, now);
        }

        /// The person read's end: the change for the one person found, a notice for nobody
        /// or several, or a retry.
        fn onPerson(self: *Self, index: u32, slot: usize, ended_well: bool, now: u64) void {
            const wait = &self.waits[index];
            assert(wait.route == .admin_form and wait.group_form == .add);
            assert(self.views[slot].job == .person);
            const found: group_reads.Found = if (ended_well) group_reads.found(&self.views[slot].job.person) else .nobody;
            self.freeView(slot);
            if (!ended_well) return self.finish(index, .unavailable);
            wait.location = group_forms.backTo(&wait.group_form);
            switch (found) {
                .nobody => return self.notify(index, .nobody_named),
                .several => return self.notify(index, .several_named),
                .one => |user| wait.chosen = user,
            }
            self.submitView(index, .change, now);
        }

        /// A change's end: back to its page when it changed what it was asked to, a notice
        /// when it changed nothing or Postgres refused it for a reason the form can name,
        /// or a retry.
        fn onChanged(self: *Self, index: u32, slot: usize, result: pg_driver.JobError!void) void {
            const wait = &self.waits[index];
            assert(wait.route == .admin_form);
            const job = &self.views[slot].job.change;
            assert(job.change.actor == wait.user);
            const ended = if (result) |_| job.done else |_| false;
            if (!ended) {
                self.freeView(slot);
                return self.finish(index, .unavailable);
            }
            if (job.failure) |err| {
                const notice = if (err == error.QueryRefused) group_forms.noticeOfRefusal(job.refusal()) else null;
                self.freeView(slot);
                const known = notice orelse return self.finish(index, .unavailable);
                wait.location = group_forms.backTo(&wait.group_form);
                return self.notify(index, known);
            }
            const outcome = job.outcome();
            const created: u64 = if (wait.group_form == .create and outcome == .done) job.created() else 0;
            self.freeView(slot);
            if (group_forms.noticeOf(&wait.group_form, outcome)) |notice| {
                wait.location = group_forms.backTo(&wait.group_form);
                return self.notify(index, notice);
            }
            wait.location = group_forms.locationAfter(&wait.group_form, created);
            self.finish(index, .see_admin);
        }

        /// Answers a groups form with the page that says why it changed nothing.
        fn notify(self: *Self, index: u32, notice: group_forms.Notice) void {
            const wait = &self.waits[index];
            assert(wait.route == .admin_form);
            assert(wait.view == null);
            wait.notice = notice;
            self.finish(index, .admin_notice);
        }

        /// Frees the view in `slot`, leaving none of its rows behind for the next viewer.
        fn freeView(self: *Self, slot: usize) void {
            const held = &self.views[slot];
            assert(held.tag == null and held.ended == null);
            std.crypto.secureZero(u8, std.mem.asBytes(&held.job));
            held.* = .{};
            assert(held.free());
        }

        /// Submits the groups page's read for the session's user, or a form's change, which
        /// the user makes on their own behalf or as a leader of its group.
        fn startGrouping(self: *Self, index: u32, now: u64) void {
            const wait = &self.waits[index];
            assert(wait.step == .looking_up and wait.tag == 0);
            assert(wait.user != 0 and !wait.query_invalid);
            const storage = self.storage orelse return self.finish(index, .unavailable);
            if (storage.stopping) return self.finish(index, .unavailable);
            const slot = for (self.groupings, 0..) |*held, at| {
                if (held.free()) break at;
            } else return self.finish(index, .unavailable);
            const held = &self.groupings[slot];
            // The pilot is the session's user, never a field of the request.
            held.job = switch (wait.route) {
                .groups => .{ .list = .init(wait.user, wait.groups_view) },
                .group_change => .{ .change = .init(&groups_page.changeOf(&wait.group_change, wait.user)) },
                else => unreachable, // onUserLookup starts grouping only for these.
            };
            const exchange = switch (held.job) {
                inline else => |*job| job.exchange(),
            };
            const tag = self.nextTag(index);
            storage.submitTimed(tag, exchange, now, list_timeout_ns) catch |err| switch (err) {
                error.QueueFull => {
                    self.freeGrouping(slot);
                    return self.finish(index, .unavailable);
                },
            };
            held.tag = tag;
            wait.step = .grouping;
            wait.tag = tag;
            assert((tag & index_mask) == index);
        }

        /// Hands the job in `slot` to its wait, if it still waits: the page, a page past the
        /// joinable groups, back to the page once a change is made, a notice when it changed
        /// nothing, or a retry. The slot is free again at once unless a page now holds it.
        fn onGrouped(self: *Self, slot: usize) void {
            const held = &self.groupings[slot];
            const tag = held.tag.?;
            const result = held.ended.?;
            assert(!held.owned);
            const ended_well = if (result) |_| switch (held.job) {
                inline else => |*job| job.done and job.failure == null,
            } else |_| false;
            held.tag = null;
            held.ended = null;
            const index = self.waitOf(tag) orelse return self.freeGrouping(slot);
            const wait = &self.waits[index];
            assert(wait.step == .grouping);
            assert((wait.route == .groups) == (held.job == .list));
            wait.tag = 0;
            if (held.job == .change) return self.onGroupChanged(index, slot, result);
            // Postgres down, slow or refusing: a retry may work.
            if (!ended_well) {
                self.freeGrouping(slot);
                return self.finish(index, .unavailable);
            }
            // A page past the joinable groups: none came back to say how many there are.
            if (wait.groups_view > 0 and held.job.list.joinable().len == 0) {
                self.freeGrouping(slot);
                return self.finish(index, .missing);
            }
            held.owned = true;
            wait.grouping = @intCast(slot);
            self.finish(index, .groups_page);
        }

        /// A groups page change's end, then frees its slot: back to the page when it changed
        /// what it asked, a notice when it changed nothing or Postgres refused it for a
        /// reason the form can name, or a retry.
        fn onGroupChanged(self: *Self, index: u32, slot: usize, result: pg_driver.JobError!void) void {
            const wait = &self.waits[index];
            assert(wait.route == .group_change and wait.step == .grouping);
            const job = &self.groupings[slot].job.change;
            assert(job.change.actor == wait.user and !job.change.admin);
            const ended = if (result) |_| job.done else |_| false;
            const notice: ?groups_page.Notice = notice: {
                if (!ended) break :notice null;
                if (job.failure) |err| {
                    break :notice if (err == error.QueryRefused) groups_page.noticeOfRefusal(&wait.group_change, job.refusal()) else null;
                }
                const outcome = job.outcome();
                if (outcome == .done) {
                    self.freeGrouping(slot);
                    return self.finish(index, .see_groups);
                }
                break :notice groups_page.noticeOf(&wait.group_change, outcome);
            };
            self.freeGrouping(slot);
            wait.group_notice = notice orelse return self.finish(index, .unavailable);
            self.finish(index, .groups_notice);
        }

        /// Frees the groups page job in `slot`, leaving none of its rows behind.
        fn freeGrouping(self: *Self, slot: usize) void {
            const held = &self.groupings[slot];
            assert(held.tag == null and held.ended == null);
            std.crypto.secureZero(u8, std.mem.asBytes(&held.job));
            held.* = .{};
            assert(held.free());
        }

        /// Frees the list in `slot`, leaving none of its rows behind for the next user.
        fn freeList(self: *Self, slot: usize) void {
            const listing = &self.lists[slot];
            assert(listing.tag == null and listing.ended == null);
            std.crypto.secureZero(u8, std.mem.asBytes(&listing.job));
            listing.* = .{};
            assert(listing.free());
        }

        /// Queues a wait a step settled at once, during `tick`.
        fn queue(self: *Self, index: u32) void {
            assert(self.waits[index].step == .answered);
            assert(self.answered_count < self.answered.len);
            self.answered[self.answered_count] = @intCast(index);
            self.answered_count += 1;
        }

        fn claimAnswer(err: login_wait.ClaimError) Answer {
            const answer: Answer = switch (err) {
                error.StoreRefused => .unavailable,
                // Expired, claimed by another callback, or never ours.
                error.LoginUnknown, error.LoginClaimed, error.StoredValueInvalid => .refused,
            };
            assert(answer == .unavailable or answer == .refused);
            assert((answer == .unavailable) == (err == error.StoreRefused));
            return answer;
        }

        fn startExchange(self: *Self, index: u32) void {
            const wait = &self.waits[index];
            assert(wait.step == .claiming and wait.tag == 0);
            const slot = for (self.exchanges, 0..) |exchange, at| {
                if (exchange.tag == null) break at;
            } else return self.finish(index, .unavailable);
            const exchange = &self.exchanges[slot];
            const len = self.writeExchange(wait, &exchange.request);
            const tag = self.nextTag(index);
            const request: tls.Request = .{ .host = .login, .bytes = exchange.request[0..len], .response = &exchange.reply };
            self.outgoing.submit(tag, request) catch |err| switch (err) {
                error.PoolFull => {
                    self.wipeExchange(slot);
                    return self.finish(index, .unavailable);
                },
            };
            exchange.tag = tag;
            wait.exchange = @intCast(slot);
            wait.step = .exchanging;
            wait.tag = tag;
            // The verifier and the code went out in the request: neither is needed again.
            std.crypto.secureZero(u8, &wait.verifier);
            std.crypto.secureZero(u8, &wait.code);
            assert(exchange.tag == wait.tag);
        }

        /// Writes the exchange's request; returns its length.
        fn writeExchange(self: *const Self, wait: *const Wait, buffer: *[request_size]u8) u32 {
            assert(wait.code_len > 0 and wait.code_len <= code_size_max);
            assert(self.basic_len > "Basic ".len);
            const body_len = form_code.len + wait.code_len + form_verifier.len + login_wait.token_len;
            var stream: std.Io.Writer = .fixed(buffer);
            // Every part is bounded, and their sum fits (`exchange_size_max`).
            stream.print("{s}{s}{s}{d}\r\n\r\n{s}{s}{s}{s}", .{
                exchange_head, self.basic[0..self.basic_len], exchange_fields,
                body_len,      form_code,                     wait.code[0..wait.code_len],
                form_verifier, &wait.verifier,
            }) catch unreachable;
            const len: u32 = @intCast(stream.end);
            assert(len <= exchange_size_max);
            return len;
        }

        fn onExchange(self: *Self, done: outgoing_type.Done, now: u64) void {
            const slot = for (self.exchanges, 0..) |exchange, at| {
                if (exchange.tag == done.tag) break at;
            } else unreachable; // Only exchanges go to the pool with a tag.
            assert(slot < self.exchanges.len);
            self.exchanges[slot].tag = null;
            const exchange = &self.exchanges[slot];
            // The request held the code, the verifier and the client secret, and the reply
            // holds the tokens: none is needed past this call, whatever happens to the wait.
            defer self.wipeExchange(slot);
            const index = self.waitOf(done.tag) orelse return;
            const wait = &self.waits[index];
            assert(wait.step == .exchanging and wait.exchange.? == slot);
            wait.exchange = null;
            wait.tag = 0;
            // SSO down, slow or with a bad certificate: a retry may work.
            const len = done.result catch return self.finish(index, .unavailable);
            const outcome = self.checkTokens(exchange.reply[0..len], now, &wait.sealed);
            // EVE refused the code: this login is over. Anything else may work on a retry.
            const character = outcome catch |err| {
                return self.finish(index, if (err == error.CodeRefused) .refused else .unavailable);
            };
            self.startSession(index, &character, now);
        }

        const ExchangeError = reply.Error || keys.VerifyError || tokens.seal.SealError || error{
            /// EVE refused the code: expired, used, or not this application's.
            CodeRefused,
            /// No token keys yet: `attachStorage` hasn't run.
            KeysMissing,
            StatusUnexpected,
            TokenReplyInvalid,
        };

        /// Overwrites an exchange's request and reply once the pool is done with them, so
        /// the secrets they carried can't outlive their use.
        fn wipeExchange(self: *Self, slot: usize) void {
            const exchange = &self.exchanges[slot];
            assert(exchange.tag == null); // The pool no longer holds either buffer.
            // No wait still names the slot, so nothing reads the buffers again.
            for (self.waits) |wait| assert(wait.exchange == null or wait.exchange.? != slot);
            std.crypto.secureZero(u8, &exchange.request);
            std.crypto.secureZero(u8, &exchange.reply);
        }

        /// Reads the exchange's reply and checks its access token: the character it names.
        /// Then seals the refresh token for that character into `sealed`. Both tokens' copies
        /// are wiped before this returns, on every path.
        fn checkTokens(self: *Self, bytes: []u8, now: u64, sealed: *tokens.Sealed) ExchangeError!jwt.Character {
            assert(bytes.len <= reply_size);
            assert(now >= self.settings.clock_start_ns);
            const token_keys = self.token_keys orelse return error.KeysMissing;
            const parsed = try reply.parse(bytes);
            // 400 is EVE's invalid_grant: the code is spent or not ours. A 401 is a client
            // secret EVE refuses, the install's fault, not the pilot's.
            if (parsed.status == 400) return error.CodeRefused;
            if (parsed.status != 200) return error.StatusUnexpected;
            var token: [jwt.token_size_max]u8 = undefined;
            defer std.crypto.secureZero(u8, &token);
            var refresh: tokens.Plain = .{};
            defer refresh.wipe();
            const len = try tokenFields(parsed.body, &token, &refresh);
            const seconds: i64 = @intCast((now - self.settings.clock_start_ns) / std.time.ns_per_s);
            var character: jwt.Character = undefined;
            try self.cache.verify(token[0..len], self.settings.sso.client_id, self.settings.unix_start + seconds, &character);
            try tokens.seal.seal(IO, self.io, token_keys, .esi_refresh, character.id, refresh.slice(), sealed);
            assert(character.id != 0 and character.name_len > 0);
            // `tokenFields` found both tokens, each non-empty.
            assert(len > 0 and refresh.len > 0);
            return character;
        }

        /// Keeps the checked character, then reads the session the request named, if any,
        /// for the user it names, before linking.
        fn startSession(self: *Self, index: u32, character: *const jwt.Character, now: u64) void {
            const wait = &self.waits[index];
            assert(wait.step == .exchanging and wait.tag == 0);
            assert(character.id != 0);
            wait.character = character.*;
            if (!wait.replaces) return self.startLink(index, null, now);
            const key = session.keyFor(&wait.old_session);
            wait.key[0..key.len].* = key;
            self.send(index, .reading, session.lookup(wait.key[0..session.key_len]), now);
            if (wait.step == .answered) self.queue(index);
        }

        /// Submits the job that links the wait's character to `session_user`'s user, or to
        /// one of its own.
        fn startLink(self: *Self, index: u32, session_user: ?session.UserId, now: u64) void {
            const wait = &self.waits[index];
            assert(wait.step == .exchanging or wait.step == .reading);
            assert(wait.tag == 0 and wait.character.id != 0);
            const storage = self.storage orelse return self.finish(index, .unavailable);
            if (storage.stopping) return self.finish(index, .unavailable);
            const slot = for (self.links, 0..) |held, at| {
                if (held.tag == null) break at;
            } else return self.finish(index, .unavailable);
            const held = &self.links[slot];
            held.job = .init(&wait.character, session_user, &wait.sealed);
            const tag = self.nextTag(index);
            storage.submitTimed(tag, held.job.exchange(), now, link_timeout_ns) catch |err| switch (err) {
                error.QueueFull => return self.finish(index, .unavailable),
            };
            held.tag = tag;
            wait.step = .linking;
            wait.tag = tag;
            assert(held.ended == null);
        }

        /// Hands the end of the link job in `slot` to its wait, if it still waits: the
        /// user and their main for the new session, a refusal, or a retry.
        fn onLinked(self: *Self, slot: usize, now: u64) void {
            const held = &self.links[slot];
            const tag = held.tag.?;
            // A job that ended well holds its result; one that didn't, why not.
            // A job that ended at a refusal or a lost race holds its failure, not a result.
            const result: ?link_type.Result = if (held.ended.?) |_| held.job.result else |_| null;
            if (held.ended.?) |_| assert((result == null) == (held.job.failure != null)) else |_| {}
            // The job's copy of the sealed token is stored or given up: nothing reads it again.
            std.crypto.secureZero(u8, std.mem.asBytes(&held.job.sealed));
            held.* = .{};
            const index = self.waitOf(tag) orelse return;
            const wait = &self.waits[index];
            assert(wait.step == .linking and wait.exchange == null);
            wait.tag = 0;
            // Postgres down, slow or refusing, or a race lost: a retry may work.
            const linked = switch (result orelse return self.finish(index, .unavailable)) {
                // Another user holds the character, or the session's user is full.
                .elsewhere, .full => return self.finish(index, .refused),
                .linked => |linked| linked,
            };
            const name = linked.nameSlice();
            @memcpy(wait.name[0..name.len], name);
            wait.name_len = linked.name_len;
            wait.user = linked.user;
            if (!wait.replaces) return self.createSession(index, now);
            const key = session.keyFor(&wait.old_session);
            wait.key[0..key.len].* = key;
            self.send(index, .replacing, session.logout(wait.key[0..session.key_len]), now);
            if (wait.step == .answered) self.queue(index);
        }

        fn createSession(self: *Self, index: u32, now: u64) void {
            const wait = &self.waits[index];
            assert(wait.step == .linking or wait.step == .replacing);
            assert(wait.tag == 0);
            assert(wait.user != 0 and wait.name_len > 0);
            wait.session_id = session.newId(IO, self.io) catch return self.finish(index, .unavailable);
            const key = session.keyFor(&wait.session_id);
            wait.key[0..key.len].* = key;
            // The user and their main's name: the page reads both back from the session.
            const command = session.create(wait.key[0..session.key_len], wait.user, wait.name[0..wait.name_len], &wait.value_text);
            self.send(index, .creating, command, now);
            if (wait.step == .answered) self.queue(index);
        }

        /// The answer the wait at `index` settled on, with its headers in this login's
        /// buffers, valid until the next call. The server writes it, then calls `release`.
        pub fn response(self: *Self, index: u32) http_response.Response {
            assert(index < self.waits.len);
            const wait = &self.waits[index];
            assert(wait.step == .answered);
            var count: u32 = 0;
            self.headers[count] = .{ .name = "Cache-Control", .value = "no-store" };
            count += 1;
            // A callback ends its login, so its cookie goes, unless it failed before the
            // login was claimed: then the same callback may work on a retry.
            if (wait.route == .callback and (wait.answer != .unavailable or wait.spent)) {
                self.headers[count] = .{ .name = "Set-Cookie", .value = login_wait.clear_cookie };
                count += 1;
            }
            var body: []const u8 = "";
            const status: http_response.Status = switch (wait.answer) {
                .redirect_eve => self.redirectEve(wait, &count),
                .redirect_home => self.redirectHome(wait, &count),
                .refused => .bad_request,
                .not_allowed => allowed: {
                    self.headers[count] = .{ .name = "Allow", .value = allowedMethods(wait.route) };
                    count += 1;
                    break :allowed .method_not_allowed;
                },
                .unavailable => .service_unavailable,
                .forbidden => .forbidden,
                .missing => .not_found,
                .page, .characters_page, .account_page, .admin_page, .admin_notice, .groups_page, .groups_notice, .contact_notice, .confirm_page, .privacy_page => page: {
                    body = self.pageBody(wait, &count);
                    break :page .ok;
                },
                .redirect_out => out: {
                    self.headers[count] = .{ .name = "Location", .value = home_path };
                    self.headers[count + 1] = .{ .name = "Set-Cookie", .value = session.clear_cookie };
                    count += 2;
                    break :out .see_other;
                },
                .see_account => account: {
                    self.headers[count] = .{ .name = "Location", .value = account_path };
                    count += 1;
                    break :account .see_other;
                },
                .see_login => self.seeOther(wait, &count, login_path),
                .see_admin => admin_back: {
                    self.headers[count] = .{ .name = "Location", .value = wait.location.write(&self.location_buffer) };
                    count += 1;
                    break :admin_back .see_other;
                },
                .see_groups => groups: {
                    self.headers[count] = .{ .name = "Location", .value = groups_path };
                    count += 1;
                    break :groups .see_other;
                },
                .see_characters => characters: {
                    self.headers[count] = .{ .name = "Location", .value = characters_path };
                    count += 1;
                    break :characters .see_other;
                },
                .see_home => self.seeOther(wait, &count, home_path),
            };
            assert(count <= self.headers.len);
            assert((status == .ok) == (body.len > 0));
            return .{ .status = status, .headers = self.headers[0..count], .body = body, .omit_body = wait.head };
        }

        /// The body of a 200 answer: the page the wait's answer names, with its headers.
        fn pageBody(self: *Self, wait: *const Wait, count: *u32) []const u8 {
            assert(count.* == 1);
            const written = switch (wait.answer) {
                .page => self.page(wait, count),
                .characters_page => self.charactersPage(wait, count),
                .account_page => self.accountPage(wait, count),
                .admin_page => self.adminPage(wait, count),
                .admin_notice => self.noticePage(wait, count),
                .groups_page => self.groupsPage(wait, count),
                .groups_notice => self.groupsNoticePage(wait, count),
                .contact_notice, .confirm_page, .privacy_page => self.contactPage(wait, count),
                else => unreachable, // `response` asks only for these.
            };
            assert(written.len > 0 and count.* >= 2);
            return written;
        }

        /// A 303 to `location`, clearing the session's cookie when the wait found it named
        /// no session.
        fn seeOther(self: *Self, wait: *const Wait, count: *u32, location: []const u8) http_response.Status {
            assert(wait.answer == .see_home or wait.answer == .see_login);
            assert(count.* + 2 <= self.headers.len and location[0] == '/');
            self.headers[count.*] = .{ .name = "Location", .value = location };
            count.* += 1;
            if (wait.clear_session) {
                self.headers[count.*] = .{ .name = "Set-Cookie", .value = session.clear_cookie };
                count.* += 1;
            }
            return .see_other;
        }

        /// Renders the page for the wait into this login's buffer, with its headers.
        fn page(self: *Self, wait: *const Wait, count: *u32) []const u8 {
            assert(wait.route == .home and count.* == 1);
            assert(wait.name_len <= session.name_size_max);
            self.headers[1] = .{ .name = "Content-Type", .value = "text/html; charset=utf-8" };
            count.* = 2;
            if (wait.clear_session) {
                self.headers[2] = .{ .name = "Set-Cookie", .value = session.clear_cookie };
                count.* = 3;
            }
            const name: ?[]const u8 = if (wait.name_len > 0) wait.name[0..wait.name_len] else null;
            const admin_link = name != null and admin.mayEnter(wait.permissions);
            // The page's fixed parts and the longest name, escaped, fit (`page_size_max`).
            const written = renderPage(&self.page_buffer, name, admin_link) catch unreachable;
            assert(written.len > 0 and written.ptr == &self.page_buffer);
            return written;
        }

        /// Renders the characters page for the wait from the list it holds, with its headers.
        fn charactersPage(self: *Self, wait: *const Wait, count: *u32) []const u8 {
            assert(wait.route == .characters and count.* == 1);
            const listing = &self.lists[wait.listing.?];
            assert(listing.owned and listing.tag == null);
            self.headers[1] = .{ .name = "Content-Type", .value = "text/html; charset=utf-8" };
            count.* = 2;
            const buffer = self.characters_buffer[0..characters_page_size_max];
            // The page's fixed parts and every row at its longest fit (`characters_page_size_max`).
            const written = renderCharacters(buffer, listing.job.listed(), wait.descending) catch unreachable;
            assert(written.len > 0 and written.ptr == self.characters_buffer.ptr);
            return written;
        }

        /// Renders the account page for the wait from the settings it holds, with its headers,
        /// into the characters page's buffer.
        fn accountPage(self: *Self, wait: *const Wait, count: *u32) []const u8 {
            assert(wait.route == .account and count.* == 1);
            assert(wait.unix_now != 0);
            self.headers[1] = .{ .name = "Content-Type", .value = "text/html; charset=utf-8" };
            count.* = 2;
            // The page's fixed parts and every value at its longest fit (`page_size_max`).
            const set: ?*const leave_type.Leave = if (wait.leave) |*current| current else null;
            var confirmed: contact_type.Address = .{};
            var pending: contact_type.Address = .{};
            defer confirmed.wipe();
            defer pending.wipe();
            var view: contact_page.View = .{};
            const shown: ?*const contact_page.View = if (wait.contact_slot) |slot| shown: {
                self.contactView(&self.contacts[slot].job, wait.user, &confirmed, &pending, &view);
                break :shown &view;
            } else null;
            const written = account_page.render(self.characters_buffer, &wait.account, set, shown, wait.unix_now) catch unreachable;
            assert(written.len > 0 and written.ptr == self.characters_buffer.ptr);
            if (shown != null) self.secret_len = @intCast(written.len);
            return written;
        }

        /// The account page's contact section from the read in `job`: each address opened
        /// for `user` into its buffer. One that won't open shows as none, so the pilot can
        /// set another.
        fn contactView(
            self: *const Self,
            job: *const contact_type.Job,
            user: session.UserId,
            confirmed: *contact_type.Address,
            pending: *contact_type.Address,
            view: *contact_page.View,
        ) void {
            assert(job.action == .read and (job.done or job.failure != null));
            assert(user == job.user);
            if (job.failure != null) {
                // An unreadable row: nothing to show, but it can be removed.
                view.removable = true;
                return;
            }
            view.removable = job.holds_any;
            const token_keys = self.token_keys.?; // The read ran, so storage was attached.
            if (job.confirmed) |*held| {
                if (contact_type.openAddress(token_keys, held, user, confirmed)) |_| view.confirmed = confirmed.slice() else |_| {}
            }
            if (job.waiting) |*held| {
                if (contact_type.openAddress(token_keys, held, user, pending)) |_| {
                    view.pending = pending.slice();
                    view.pending_ends = job.waiting_ends;
                } else |_| {}
            }
            assert(view.pending == null or view.pending_ends > 0);
        }

        /// Writes a contact email page for the wait, with its headers, into the characters
        /// page's buffer; the privacy page is sent as it is. The pages a confirmation link
        /// leads to send no Referer, so the token never leaves in one.
        fn contactPage(self: *Self, wait: *const Wait, count: *u32) []const u8 {
            assert(count.* == 1);
            assert(wait.answer == .contact_notice or wait.answer == .confirm_page or wait.answer == .privacy_page);
            self.headers[1] = .{ .name = "Content-Type", .value = "text/html; charset=utf-8" };
            // strict-origin, not no-referrer: a Referer then carries the origin alone, never
            // the path or the token, while the button's POST keeps its Origin header, which
            // no-referrer would send as "null" and the Origin check refuse.
            self.headers[2] = .{ .name = "Referrer-Policy", .value = "strict-origin" };
            count.* = 3;
            const buffer = self.characters_buffer;
            const written = switch (wait.answer) {
                .privacy_page => contact_page.renderPrivacy(),
                .confirm_page => confirm: {
                    const confirm_page = contact_page.renderConfirm(buffer, &wait.contact_token) catch unreachable;
                    self.secret_len = @intCast(confirm_page.len);
                    break :confirm confirm_page;
                },
                .contact_notice => contact_page.renderNotice(buffer, wait.contact_notice) catch unreachable,
                else => unreachable,
            };
            assert(written.len > 0);
            return written;
        }

        /// Renders the admin menu for the wait's permissions, or the admin page its view
        /// holds, with its headers, into the characters page's buffer: only one page is
        /// written at a time.
        fn adminPage(self: *Self, wait: *const Wait, count: *u32) []const u8 {
            assert(wait.route == .admin and count.* == 1);
            assert(admin.opens(admin.pages, wait.admin_target, wait.permissions));
            assert((wait.admin_target == null) == (wait.view == null));
            self.headers[1] = .{ .name = "Content-Type", .value = "text/html; charset=utf-8" };
            count.* = 2;
            const buffer = self.characters_buffer;
            // Each page's fixed parts and every value at its longest fit its `page_size_max`.
            const slot = wait.view orelse return admin.renderMenu(buffer, admin.pages, wait.permissions) catch unreachable;
            const written = switch (self.views[slot].job) {
                .leave_list => |*job| leave_list.render(buffer, job),
                .availability => |*job| availability.render(buffer, job, .{
                    .zone_name = if (wait.local_time and wait.account.timezone.len > 0) wait.account.timezone.slice() else null,
                    .zone_missing = wait.local_time and wait.account.timezone.len == 0,
                }),
                .groups => |*job| group_pages.renderGroups(buffer, job, wait.group_view.page),
                .group => |*job| group_pages.renderGroup(buffer, job, wait.group_view),
                .requests => |*job| group_pages.renderRequests(buffer, job, wait.group_view.page),
                .users => |*job| user_pages.renderUsers(buffer, job, &job.input),
                .user => |*job| user_pages.renderUser(buffer, job, wait.permissions.contains(.groups)),
                // A view holds its page's rows once its entry is written; a form's jobs hold none.
                .audit, .person, .change => unreachable,
            } catch unreachable;
            assert(written.len > 0 and written.ptr == buffer.ptr);
            return written;
        }

        /// Renders the page that says why a groups form changed nothing, with its headers,
        /// into the characters page's buffer.
        fn noticePage(self: *Self, wait: *const Wait, count: *u32) []const u8 {
            assert(wait.route == .admin_form and count.* == 1);
            assert(wait.view == null);
            self.headers[1] = .{ .name = "Content-Type", .value = "text/html; charset=utf-8" };
            count.* = 2;
            // The page's fixed parts, the longest notice and the longest link fit its bound.
            const written = group_pages.renderNotice(self.characters_buffer, wait.notice, wait.location) catch unreachable;
            assert(written.len > 0 and written.ptr == self.characters_buffer.ptr);
            return written;
        }

        /// Renders the groups page for the wait from the read it holds, with its headers, into
        /// the characters page's buffer.
        fn groupsPage(self: *Self, wait: *const Wait, count: *u32) []const u8 {
            assert(wait.route == .groups and count.* == 1);
            const held = &self.groupings[wait.grouping.?];
            assert(held.owned and held.tag == null);
            self.headers[1] = .{ .name = "Content-Type", .value = "text/html; charset=utf-8" };
            count.* = 2;
            // The page's fixed parts and every part at its most rows fit (`page_size_max`).
            const written = groups_page.render(self.characters_buffer, &held.job.list, wait.groups_view) catch unreachable;
            assert(written.len > 0 and written.ptr == self.characters_buffer.ptr);
            return written;
        }

        /// Renders the page that says why a groups page form changed nothing, with its
        /// headers, into the characters page's buffer.
        fn groupsNoticePage(self: *Self, wait: *const Wait, count: *u32) []const u8 {
            assert(wait.route == .group_change and count.* == 1);
            assert(wait.grouping == null);
            self.headers[1] = .{ .name = "Content-Type", .value = "text/html; charset=utf-8" };
            count.* = 2;
            const written = groups_page.renderNotice(self.characters_buffer, wait.group_notice) catch unreachable;
            assert(written.len > 0 and written.ptr == self.characters_buffer.ptr);
            return written;
        }

        fn redirectEve(self: *Self, wait: *const Wait, count: *u32) http_response.Status {
            assert(wait.route == .login and count.* == 1);
            const settings = &self.settings;
            // The scopes were checked when the server started (`checkScopes` in tests).
            const url = authorize.urlFor(&settings.sso, settings.scopes, &wait.state, &wait.verifier, &self.url_buffer) catch unreachable;
            const cookie = login_wait.setCookie(&wait.state, self.cookie_buffer[0..login_wait.set_cookie_len]);
            self.headers[1] = .{ .name = "Location", .value = url };
            self.headers[2] = .{ .name = "Set-Cookie", .value = cookie };
            count.* = 3;
            assert(std.mem.startsWith(u8, url, authorize.endpoint));
            return .found;
        }

        fn redirectHome(self: *Self, wait: *const Wait, count: *u32) http_response.Status {
            assert(wait.route == .callback and count.* == 2);
            const cookie = session.setCookie(&wait.session_id, self.cookie_buffer[0..session.set_cookie_len]);
            self.headers[2] = .{ .name = "Location", .value = "/" };
            self.headers[3] = .{ .name = "Set-Cookie", .value = cookie };
            count.* = 4;
            assert(std.mem.startsWith(u8, cookie, session.cookie_name ++ "="));
            return .found;
        }

        /// Frees the wait at `index` once its response is written.
        pub fn release(self: *Self, index: u32) void {
            assert(index < self.waits.len);
            assert(self.waits[index].step == .answered and self.active > 0);
            self.wipe(index);
        }

        /// Frees the wait at `index` whatever its step: its connection closed. A result
        /// still due for it is dropped when it comes; an exchange stays held until then.
        pub fn abandon(self: *Self, index: u32) void {
            assert(index < self.waits.len);
            assert(self.waits[index].step != .free and self.active > 0);
            self.counts.abandoned += 1;
            self.wipe(index);
        }

        fn wipe(self: *Self, index: u32) void {
            const wait = &self.waits[index];
            assert(wait.step != .free);
            assert(wait.listing == null or wait.answer == .characters_page);
            assert(wait.view == null or wait.answer == .admin_page);
            assert(wait.grouping == null or wait.answer == .groups_page);
            assert(wait.contact_slot == null or wait.answer == .account_page);
            // The page just written held an address or a token: it goes with its wait.
            if (self.secret_len > 0) {
                std.crypto.secureZero(u8, self.characters_buffer[0..self.secret_len]);
                self.secret_len = 0;
            }
            if (wait.contact_slot) |slot| {
                assert(self.contacts[slot].owned);
                self.contacts[slot].owned = false;
                self.freeContact(slot);
            }
            if (wait.listing) |slot| {
                assert(self.lists[slot].owned);
                self.lists[slot].owned = false;
                self.freeList(slot);
            }
            if (wait.view) |slot| {
                assert(self.views[slot].owned);
                self.views[slot].owned = false;
                self.freeView(slot);
            }
            if (wait.grouping) |slot| {
                assert(self.groupings[slot].owned);
                self.groupings[slot].owned = false;
                self.freeGrouping(slot);
            }
            std.crypto.secureZero(u8, std.mem.asBytes(wait));
            wait.* = .{};
            assert(self.active > 0);
            self.active -= 1;
        }

        /// Waits not yet released.
        pub fn activeCount(self: *const Self) u32 {
            assert(self.active <= self.waits.len);
            assert(self.answered_count <= self.active);
            return self.active;
        }

        /// Stops the Valkey driver and the signing key fetches once the server stops and no
        /// wait is left: a login after this is answered 503 at once.
        pub fn stopDriver(self: *Self, now: u64) void {
            assert(!self.driver_stopped);
            assert(self.active == 0);
            self.driver_stopped = true;
            self.outgoing.stopKeys();
            self.driver.stop(now);
        }

        /// Whether the driver has stopped and finished, and no exchange is still out.
        pub fn finished(self: *const Self) bool {
            assert(self.active <= self.waits.len);
            assert(self.answered_count <= self.active);
            if (!self.driver_stopped or self.active > 0) return false;
            for (self.exchanges) |exchange| if (exchange.tag != null) return false;
            for (self.links) |held| if (held.tag != null) return false;
            for (self.lists) |listing| if (listing.tag != null) return false;
            for (self.choices) |choice| if (choice.tag != null) return false;
            for (self.accounts) |held| if (held.tag != null) return false;
            for (self.views) |held| if (held.tag != null) return false;
            for (self.groupings) |held| if (held.tag != null) return false;
            for (self.contacts) |held| if (held.tag != null) return false;
            // A signing key fetch still out writes into the cache's buffer.
            if (self.cache.fetching) return false;
            return self.driver.finished();
        }
    };
}

/// Reads the availability overview's query into the wait: `in=local` and `cell=N`, each
/// at most once; anything else is the request's fault.
fn readOverviewQuery(wait: *Wait, query: []const u8) error{QueryInvalid}!void {
    assert(wait.admin_target == admin.availability_page);
    assert(!wait.local_time and wait.cell == null and !wait.query_invalid);
    if (try queryValue(query, "in")) |value| {
        if (!std.mem.eql(u8, value, "local")) return error.QueryInvalid;
        wait.local_time = true;
    }
    if (try queryValue(query, "cell")) |value| {
        wait.cell = availability.parseCell(value) catch return error.QueryInvalid;
    }
    assert(wait.cell == null or wait.cell.? < availability.cells);
}

/// The audit action of a view of admin page `target`.
fn actionOf(target: u8) audit_type.Action {
    assert(target < admin.pages.len);
    const action = if (target == admin.leave_list_page)
        leave_list_viewed
    else if (target == admin.availability_page)
        availability_viewed
    else
        user_viewed;
    assert(audit_type.actionValid(action.code));
    assert(target == admin.leave_list_page or target == admin.availability_page or admin.pages[target].view == .user);
    return action;
}

/// The person a view's audit entry names: the one whose page it is, or none.
fn subjectOf(wait: *const Wait) ?u64 {
    const at = wait.admin_target.?;
    assert(at < admin.pages.len);
    if (admin.pages[at].view != .user) return null;
    assert(wait.group_view.user > 0);
    return wait.group_view.user;
}

/// The read that follows a view's written audit entry on admin page `target`.
fn auditedView(target: u8) ViewKind {
    assert(target < admin.pages.len);
    if (target == admin.leave_list_page) return .leave_list;
    if (target == admin.availability_page) return .availability;
    assert(admin.pages[target].view == .user);
    return .user;
}

/// The availability overview's week from UTC second `unix`: in the viewer's timezone when
/// they asked for it and have one, in EVE time otherwise.
fn weekFor(wait: *const Wait, unix: i64) (tz.LoadError || tz.convert.Error)!availability.Week {
    assert(wait.admin_target == admin.availability_page);
    assert(unix > 0);
    const name = if (wait.local_time and wait.account.timezone.len > 0) wait.account.timezone.slice() else "UTC";
    var zone: tz.Zone = undefined;
    try tz.load(name, &zone);
    return availability.weekFrom(&zone, unix);
}

/// The answer for a request with no session behind it: the admin space sends the browser
/// to log in, the other pages home.
fn noSession(route: Route) Answer {
    assert(route != .login and route != .callback and route != .logout);
    // The home page shows itself without a session; it never asks.
    assert(route != .home);
    return if (route == .admin or route == .admin_form) .see_login else .see_home;
}

/// The answer when the user's characters can't be read: the home page goes without its
/// admin link; the characters page and the admin space may work on a retry.
fn listFailure(route: Route, user: session.UserId) Answer {
    assert(route == .home or route == .characters or route == .admin or route == .admin_form);
    // Only a session's user has characters to read.
    assert(user != 0);
    return if (route == .home) .page else .unavailable;
}

/// Whether `route` takes `method`: the login and the callback GET, the pages GET and HEAD,
/// and the logout, the choice of main, the removal, the label and the account's save POST,
/// from their forms.
fn methodAllowed(route: Route, method: http_request.Method) bool {
    const allowed = switch (route) {
        .login, .callback => method == .get,
        .home, .characters, .account, .admin, .groups, .confirm_page, .privacy => method == .get or method == .head,
        .logout, .choose_main, .remove_character, .label_character, .save_account, .save_leave, .admin_form, .group_change => method == .post,
        .set_contact, .remove_contact, .confirm_contact => method == .post,
    };
    // A 405 names exactly the methods the route takes.
    assert(allowed == listsMethod(allowedMethods(route), method));
    // Only the pages answer a HEAD: the others' answers have no body to leave out.
    assert(!allowed or method != .head or route == .home or route == .characters or
        route == .account or route == .admin or route == .groups or route == .confirm_page or route == .privacy);
    return allowed;
}

/// Whether an Allow field's value ("GET, HEAD") names `method`.
fn listsMethod(list: []const u8, method: http_request.Method) bool {
    assert(list.len > 0 and list.len <= "GET, HEAD".len);
    const tag = @tagName(method);
    var name: ["options".len]u8 = undefined;
    assert(tag.len <= name.len);
    const upper = std.ascii.upperString(name[0..tag.len], tag);
    var parts = std.mem.splitSequence(u8, list, ", ");
    var count: u32 = 0;
    while (parts.next()) |part| : (count += 1) {
        assert(count < list.len);
        if (std.mem.eql(u8, part, upper)) return true;
    }
    return false;
}

/// The Allow field of a 405 for `route`.
fn allowedMethods(route: Route) []const u8 {
    const methods: []const u8 = switch (route) {
        .login, .callback => "GET",
        .home, .characters, .account, .admin, .groups, .confirm_page, .privacy => "GET, HEAD",
        .logout, .choose_main, .remove_character, .label_character, .save_account, .save_leave, .admin_form, .group_change => "POST",
        .set_contact, .remove_contact, .confirm_contact => "POST",
    };
    // The form routes take only POST; every other route takes GET and never POST.
    const posted = route == .logout or route == .choose_main or route == .remove_character or
        route == .label_character or route == .save_account or route == .save_leave or route == .admin_form or
        route == .group_change or route == .set_contact or route == .remove_contact or route == .confirm_contact;
    assert(listsMethod(methods, .get) != posted);
    assert(listsMethod(methods, .post) == posted);
    return methods;
}

const page_start = html.markup(
    \\<!doctype html>
    \\<html lang="en">
    \\<head>
    \\<meta charset="utf-8">
    \\<meta name="viewport" content="width=device-width, initial-scale=1">
    \\<title>Coalition Connection</title>
    \\</head>
    \\<body>
    \\<h1>Coalition Connection</h1>
    \\
);
const page_logged_out = html.markup(
    \\<p><a href="/login">Log in with EVE Online</a></p>
    \\<p><a href="/privacy">Privacy: what this site keeps about you</a></p>
    \\
);
const page_name_start = html.markup("<p>Logged in as <strong>");
const page_name_end = html.markup(
    \\</strong>.</p>
    \\<form method="post" action="/logout"><button type="submit">Log out</button></form>
    \\<p><a href="/characters">Your characters</a></p>
    \\<p><a href="/account">Your account: timezone and when you play</a></p>
    \\<p><a href="/groups">Your groups</a></p>
    \\
);
const page_admin_link = html.markup(
    \\<p><a href="/admin/">Admin</a></p>
    \\
);
const page_end = html.markup(
    \\</body>
    \\</html>
    \\
);
/// The longest page: its fixed parts with the logged-in lines, and the longest name with
/// every byte escaped at its longest.
const page_size_max: u32 = page_start.trusted_bytes.len + page_name_start.trusted_bytes.len +
    session.name_size_max * html.render.escape_expansion_max + page_name_end.trusted_bytes.len +
    page_admin_link.trusted_bytes.len + page_end.trusted_bytes.len;

comptime {
    assert(page_logged_out.trusted_bytes.len <= page_name_start.trusted_bytes.len + page_name_end.trusted_bytes.len);
    // The page and its head fit one response buffer.
    assert(page_size_max + constants.http_response_head_room <= constants.http_response_size_max);
}

/// Writes the page into `buffer`: who `name` is, escaped, with the logout button and, when
/// `admin_link`, a link to the admin space; or with no name the login button.
fn renderPage(buffer: *[page_size_max]u8, name: ?[]const u8, admin_link: bool) html.render.Error![]const u8 {
    assert(name == null or (name.?.len > 0 and name.?.len <= session.name_size_max));
    assert(!admin_link or name != null);
    var writer: html.Writer = .init(buffer);
    try writer.raw(page_start);
    if (name) |text| {
        try writer.raw(page_name_start);
        try writer.text(text);
        try writer.raw(page_name_end);
        if (admin_link) try writer.raw(page_admin_link);
    } else {
        try writer.raw(page_logged_out);
    }
    try writer.raw(page_end);
    const written = writer.written();
    assert(std.mem.endsWith(u8, written, "</html>\n"));
    return written;
}

const characters_start = html.markup(
    \\<!doctype html>
    \\<html lang="en">
    \\<head>
    \\<meta charset="utf-8">
    \\<meta name="viewport" content="width=device-width, initial-scale=1">
    \\<title>Your characters - Coalition Connection</title>
    \\</head>
    \\<body>
    \\<h1>Your characters</h1>
    \\
);
const characters_sort_descending = html.markup(
    \\<p><a href="/characters?sort=desc">Sort Z to A</a></p>
    \\
);
const characters_sort_ascending = html.markup(
    \\<p><a href="/characters">Sort A to Z</a></p>
    \\
);
const characters_none = html.markup(
    \\<p>No characters yet.</p>
    \\
);
const characters_list_start = html.markup("<ul>\n");
const characters_main_start = html.markup("<li><strong>");
const characters_main_end = html.markup("</strong> (main)");
const characters_alt_start = html.markup("<li>");
const characters_choose_start = html.markup(" <form method=\"post\" action=\"/characters/main\"><button type=\"submit\" name=\"character\"");
const characters_choose_end = html.markup(">Make main</button></form>");
const characters_remove_start = html.markup(" <form method=\"post\" action=\"/characters/remove\">" ++
    "<label><input type=\"checkbox\" name=\"confirm\" value=\"yes\" required> Confirm</label> " ++
    "<button type=\"submit\" name=\"character\"");
const characters_remove_end = html.markup(">Remove</button></form>");
const characters_label_start = html.markup(" <form method=\"post\" action=\"/characters/label\">" ++
    "<input type=\"hidden\" name=\"character\"");
// No maxlength: a browser counts it in UTF-16 units, not the code points the rules count.
const characters_label_middle = html.markup("><input name=\"label\" aria-label=\"Account label\"");
const characters_label_end = html.markup("> <button type=\"submit\">Set label</button></form>");
const characters_row_end = html.markup("</li>\n");
/// A label group's heading, written before its first row after the main.
const characters_group_start = html.markup("<li><h2>");
const characters_group_end = html.markup("</h2></li>\n");
/// The heading of the group with no label, once a labelled group came before it.
const characters_group_none = html.markup("<li><h2>No label</h2></li>\n");
/// Digits in the largest character ID, an int8 above zero.
const character_digits_max: u32 = 19;
const characters_list_end = html.markup("</ul>\n");
const characters_end = html.markup(
    \\<p><a href="/login">Add a character</a>: log in with it while logged in here.</p>
    \\<p><a href="/">Home</a></p>
    \\</body>
    \\</html>
    \\
);
/// A label written into a page at its longest. Only ASCII bytes are escaped, each to at
/// most `escape_expansion_max` bytes, and every other code point takes 2 to 4 bytes, left
/// as they are. With `a` ASCII code points of at most `code_points_max`, the rest come to
/// at most 4 * (code_points_max - a) bytes, so the label writes at most
/// 6a + 4 * (code_points_max - a) bytes: at most `code_points_max` escaped at the longest,
/// which also covers `size_max` unescaped.
const label_escaped_max: u32 = users.label.code_points_max * html.render.escape_expansion_max;

comptime {
    // The bound above: no byte past ASCII is escaped, and a label's bytes fit it unescaped.
    for (0x80..0x100) |byte| assert(html.render.escapedLength(&.{@as(u8, @intCast(byte))}) == 1);
    assert(html.render.escape_expansion_max >= 4);
    assert(users.label.size_max <= label_escaped_max);
}
/// The label form at its longest: the longest ID and the longest label.
const characters_label_size_max: u32 = characters_label_start.trusted_bytes.len +
    characters_label_middle.trusted_bytes.len + characters_label_end.trusted_bytes.len +
    2 * " value=\"\"".len + character_digits_max + label_escaped_max;
/// The longest group heading: the longest label, escaped.
const characters_group_size_max: u32 = @max(
    characters_group_start.trusted_bytes.len + label_escaped_max + characters_group_end.trusted_bytes.len,
    characters_group_none.trusted_bytes.len,
);
/// The longest row: a heading of its own group, then an alt's markup with its three forms,
/// each with the longest ID, the longest label, and the longest name with every byte
/// escaped at its longest.
const characters_row_size_max: u32 = characters_group_size_max + characters_alt_start.trusted_bytes.len +
    users.name_size_max * html.render.escape_expansion_max +
    characters_choose_start.trusted_bytes.len + characters_choose_end.trusted_bytes.len +
    characters_remove_start.trusted_bytes.len + characters_remove_end.trusted_bytes.len +
    2 * (" value=\"\"".len + character_digits_max) + characters_label_size_max +
    characters_row_end.trusted_bytes.len;
/// The longest characters page: its fixed parts, the longer sort link, and every row at
/// its longest.
/// The buffer the characters page and the other pages but home share: the longest of them.
const pages_buffer_size: u32 = @max(characters_page_size_max, groups_page.page_size_max, user_pages.user_page_size_max);

const characters_page_size_max: u32 = characters_start.trusted_bytes.len +
    @max(characters_sort_descending.trusted_bytes.len, characters_sort_ascending.trusted_bytes.len) +
    characters_list_start.trusted_bytes.len + users.characters_per_user_max * characters_row_size_max +
    characters_list_end.trusted_bytes.len + characters_end.trusted_bytes.len;

comptime {
    // The main's row, which has no heading of its own, is never longer than an alt's.
    assert(characters_main_start.trusted_bytes.len + characters_main_end.trusted_bytes.len <=
        characters_alt_start.trusted_bytes.len + characters_choose_start.trusted_bytes.len + characters_choose_end.trusted_bytes.len +
            characters_remove_start.trusted_bytes.len + characters_remove_end.trusted_bytes.len);
    assert(std.math.maxInt(i64) < std.math.pow(u64, 10, character_digits_max));
    assert(characters_none.trusted_bytes.len <=
        characters_list_start.trusted_bytes.len + characters_list_end.trusted_bytes.len + characters_row_size_max);
    assert(characters_page_size_max + constants.http_response_head_room <= constants.http_response_size_max);
}

/// Writes the characters page into `buffer`: each of `rows` in order, the main marked and
/// every other with buttons that make it the main or remove it, each with a form that sets
/// its label, the rows after the main under a heading per label group, every name and
/// label escaped, with a link that sorts the other way.
fn renderCharacters(buffer: []u8, rows: []const users.Listed, descending: bool) html.render.Error![]const u8 {
    assert(buffer.len == characters_page_size_max);
    assert(rows.len <= users.characters_per_user_max);
    var writer: html.Writer = .init(buffer);
    try writer.raw(characters_start);
    if (descending) try writer.raw(characters_sort_ascending) else try writer.raw(characters_sort_descending);
    if (rows.len == 0) {
        try writer.raw(characters_none);
    } else {
        try writer.raw(characters_list_start);
        for (rows, 0..) |*row, at| {
            const previous: ?*const users.Listed = if (at == 0 or rows[at - 1].main) null else &rows[at - 1];
            if (!row.main) try renderGroup(&writer, row, previous);
            try renderRow(&writer, row);
        }
        try writer.raw(characters_list_end);
    }
    try writer.raw(characters_end);
    const written = writer.written();
    assert(std.mem.endsWith(u8, written, "</html>\n"));
    return written;
}

/// Writes the heading of `row`'s label group when it starts one: its label, or "No label"
/// when a labelled group came before. `previous` is the row before it, unless that was the
/// main or there was none. Rows come grouped (users/list.zig), those with no label last.
fn renderGroup(writer: *html.Writer, row: *const users.Listed, previous: ?*const users.Listed) html.render.Error!void {
    assert(!row.main);
    assert(previous == null or !previous.?.main);
    if (previous) |before| {
        if (before.label.eql(&row.label)) return;
    } else if (row.label.len == 0) return; // Every row after the main has no label.
    if (row.label.len == 0) return writer.raw(characters_group_none);
    try writer.raw(characters_group_start);
    try writer.text(row.label.slice());
    try writer.raw(characters_group_end);
}

/// Writes one row of the characters page: the main marked, or an alt with its buttons;
/// either with its label's form.
fn renderRow(writer: *html.Writer, row: *const users.Listed) html.render.Error!void {
    assert(row.id > 0 and row.id <= std.math.maxInt(i64));
    assert(row.name_len > 0);
    var digits: [character_digits_max]u8 = undefined;
    // Digits only: nothing in them for the writer to escape.
    const id = std.fmt.bufPrint(&digits, "{d}", .{row.id}) catch unreachable;
    if (row.main) {
        try writer.raw(characters_main_start);
        try writer.text(row.nameSlice());
        try writer.raw(characters_main_end);
    } else {
        try writer.raw(characters_alt_start);
        try writer.text(row.nameSlice());
        try writer.raw(characters_choose_start);
        try writer.attribute("value", id);
        try writer.raw(characters_choose_end);
        try writer.raw(characters_remove_start);
        try writer.attribute("value", id);
        try writer.raw(characters_remove_end);
    }
    try writer.raw(characters_label_start);
    try writer.attribute("value", id);
    try writer.raw(characters_label_middle);
    try writer.attribute("value", row.label.slice());
    try writer.raw(characters_label_end);
    try writer.raw(characters_row_end);
}

test "login: the longest labels write within the page's bound for one" {
    const longest = comptime [_][]const u8{
        repeatText("\"", 32),       repeatText("&", 32),                                 repeatText("\u{1F680}", 32),
        repeatText("\u{00E9}", 32), repeatText("\"", 16) ++ repeatText("\u{1F680}", 16),
    };
    for (longest) |text| {
        const label = try users.label.parse(text);
        try std.testing.expect(html.render.escapedLength(label.slice()) <= label_escaped_max);
    }
    try std.testing.expectEqual(@as(u64, label_escaped_max), html.render.escapedLength(comptime repeatText("\"", 32)));
}

/// `count` copies of `unit`, for tests.
fn repeatText(comptime unit: []const u8, comptime count: u32) []const u8 {
    comptime assert(count > 0);
    comptime assert(unit.len > 0);
    const result = comptime filled: {
        var bytes: [unit.len * count]u8 = undefined;
        for (0..count) |index| @memcpy(bytes[index * unit.len ..][0..unit.len], unit);
        break :filled bytes;
    };
    return &result;
}

/// The character a choice of main names: an int8 above zero in plain decimal, with no sign
/// or leading zero; null for anything else. The query is the browser's: every check returns
/// null, never asserts.
fn characterOf(text: []const u8) ?u64 {
    assert(text.len <= constants.http_request_size_max);
    if (text.len == 0 or text.len > character_digits_max or text[0] == '0') return null;
    for (text) |byte| if (!std.ascii.isDigit(byte)) return null;
    const value = std.fmt.parseInt(u64, text, 10) catch return null;
    if (value > std.math.maxInt(i64)) return null;
    assert(value > 0);
    return value;
}

test "login: a choice of main names a character as plain decimal, an int8 above zero" {
    try std.testing.expectEqual(@as(?u64, 90000001), characterOf("90000001"));
    try std.testing.expectEqual(@as(?u64, 1), characterOf("1"));
    try std.testing.expectEqual(@as(?u64, std.math.maxInt(i64)), characterOf("9223372036854775807"));
    const refused = [_][]const u8{ "", "0", "01", "-1", "+1", "1a", " 1", "9223372036854775808", "99999999999999999999", "1.0" };
    for (refused) |text| try std.testing.expectEqual(@as(?u64, null), characterOf(text));
}

/// Writes "Basic " and base64 of "id:secret" (RFC 6749, section 2.3.1: both are unreserved
/// characters only, so form-encoding leaves them as they are); returns the length.
fn writeBasic(buffer: *[basic_size_max]u8, client_id: []const u8, secret: []const u8) u32 {
    assert(client_id.len > 0 and client_id.len <= constants.sso_client_id_size_max);
    assert(secret.len > 0 and secret.len <= secret_size_max);
    var plain: [constants.sso_client_id_size_max + 1 + secret_size_max]u8 = undefined;
    defer std.crypto.secureZero(u8, &plain);
    @memcpy(plain[0..client_id.len], client_id);
    plain[client_id.len] = ':';
    @memcpy(plain[client_id.len + 1 ..][0..secret.len], secret);
    const plain_len = client_id.len + 1 + secret.len;
    buffer[0.."Basic ".len].* = "Basic ".*;
    const encoded = std.base64.standard.Encoder.encode(buffer["Basic ".len..], plain[0..plain_len]);
    const len: u32 = @intCast("Basic ".len + encoded.len);
    assert(len <= basic_size_max);
    return len;
}

/// The value of `name` in a query ("a=1&b=2"), or null when it isn't there. A value named
/// twice, or one with an escape, is an error: the callback takes no such query.
fn queryValue(query: []const u8, comptime name: []const u8) error{QueryInvalid}!?[]const u8 {
    assert(query.len <= constants.http_request_size_max);
    assert(name.len > 0);
    var found: ?[]const u8 = null;
    var pairs = std.mem.splitScalar(u8, query, '&');
    var count: u32 = 0;
    while (pairs.next()) |pair| : (count += 1) {
        assert(count <= query.len);
        if (!std.mem.startsWith(u8, pair, name ++ "=")) continue;
        if (found != null) return error.QueryInvalid;
        const value = pair[name.len + 1 ..];
        if (std.mem.findScalar(u8, value, '%') != null) return error.QueryInvalid;
        found = value;
    }
    return found;
}

/// The token reply's `access_token`, copied into `access`, and its `refresh_token`, into
/// `refresh`; returns the access token's length. Each must be there once, a non-empty
/// string that fits. The body is EVE's, read from the network: every check is an error,
/// never an assertion. On an error either copy may hold part of a token: the caller wipes
/// both.
fn tokenFields(body: []const u8, access: *[jwt.token_size_max]u8, refresh: *tokens.Plain) error{TokenReplyInvalid}!u32 {
    assert(body.len <= reply_size);
    assert(refresh.len == 0);
    if (!std.unicode.utf8ValidateSlice(body)) return error.TokenReplyInvalid;
    var reader: json.Reader = .init(body);
    reader.objectBegin() catch return error.TokenReplyInvalid;
    var found: ?u32 = null;
    var first = true;
    var members: u32 = 0;
    var name: ["refresh_token".len + 1]u8 = undefined;
    while (reader.member(first, &name) catch return error.TokenReplyInvalid) |name_len| : (members += 1) {
        assert(members <= body.len);
        first = false;
        const named = if (name_len <= name.len) name[0..name_len] else "";
        const is_access = std.mem.eql(u8, named, "access_token");
        if (!is_access and !std.mem.eql(u8, named, "refresh_token")) {
            reader.skip() catch return error.TokenReplyInvalid;
            continue;
        }
        const out: []u8 = if (is_access) access else &refresh.bytes;
        const seen = if (is_access) found != null else refresh.len != 0;
        if (seen or !reader.atString()) return error.TokenReplyInvalid;
        const len = reader.string(out) catch return error.TokenReplyInvalid;
        if (len == 0 or len > out.len) return error.TokenReplyInvalid;
        if (is_access) found = len else refresh.len = @intCast(len);
    }
    reader.end() catch return error.TokenReplyInvalid;
    if (refresh.len == 0) return error.TokenReplyInvalid;
    return found orelse error.TokenReplyInvalid;
}

test "login: the token reply must hold one non-empty access token and one refresh token" {
    var access: [jwt.token_size_max]u8 = undefined;
    var refresh: tokens.Plain = .{};
    const len = try tokenFields("{\"refresh_token\":\"r1\",\"x\":[1],\"access_token\":\"a.b.c\"}", &access, &refresh);
    try std.testing.expectEqualStrings("a.b.c", access[0..len]);
    try std.testing.expectEqualStrings("r1", refresh.slice());
    const refused = [_][]const u8{
        "{\"access_token\":\"a\"}",
        "{\"refresh_token\":\"r\"}",
        "{\"access_token\":\"a\",\"refresh_token\":\"\"}",
        "{\"access_token\":\"\",\"refresh_token\":\"r\"}",
        "{\"access_token\":\"a\",\"refresh_token\":\"r\",\"refresh_token\":\"s\"}",
        "{\"access_token\":\"a\",\"access_token\":\"b\",\"refresh_token\":\"r\"}",
        "{\"access_token\":\"a\",\"refresh_token\":7}",
        // Names at and past the name buffer's length are other members, skipped.
        "{\"access_token\":\"a\",\"refresh_tokenX\":\"r\"}",
        "{\"access_token\":\"a\",\"refresh_tokens_and_more\":\"r\"}",
        "{\"access_token\":\"a\",\"refresh_token\":\"" ++ &@as([tokens.seal.token_size_max + 1]u8, @splat('r')) ++ "\"}",
    };
    for (refused) |body| {
        refresh.wipe();
        try std.testing.expectError(error.TokenReplyInvalid, tokenFields(body, &access, &refresh));
    }
}

test {
    _ = @import("login_test.zig");
    _ = @import("server_login_test.zig");
}
