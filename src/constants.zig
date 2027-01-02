//! Every limit in Coalition Connection lives here, each with the reason for its value.
//!
//! Memory is sized once at startup from these numbers and never grows afterwards, so
//! raising a limit raises startup memory instead of risking a run-time allocation. The
//! memory table in the Memory section adds up every buffer sized from these limits, and the
//! build fails if the total exceeds `memory_budget_bytes`. Values marked "provisional" are first
//! estimates; docs/roadmap.md lists the slice that confirms each one.

const std = @import("std");
const assert = std.debug.assert;

// ---- Scale -------------------------------------------------------------------------

/// Users (people) one install serves. Reason: a large coalition is about 25,000 pilots;
/// the next power of two leaves headroom. Provisional.
pub const users_max: u32 = 32_768;

/// Characters one user may register, the main plus alts. Reason: the heaviest multi-boxers
/// run a few hundred characters across their accounts, and 256 still bounds every per-user
/// loop. Provisional.
pub const characters_per_user_max: u32 = 256;

/// Code points in a character's label, the name its user gives the EVE account it is on
/// (src/users/label.zig). Reason: a label names an account, such as "Account 3" or "Main
/// trader"; 32 fits that in any script and keeps the characters page's rows short.
pub const character_label_code_points_max: u32 = 32;

/// Bytes in a character's label, as UTF-8. Reason: 32 code points of at most four bytes
/// each.
pub const character_label_size_max: u32 = 4 * character_label_code_points_max;

/// Days one leave of absence may run, start to end (src/users/leave.zig). Reason: a year
/// covers a long deployment, a new baby or a long illness; a longer absence is a new leave
/// the pilot sets when this one ends, so leadership sees someone check in.
pub const leave_days_max: u32 = 365;

/// Bytes in a leave's note to leadership, as UTF-8. Reason: two or three sentences on why
/// and how to reach the pilot: 240 letters in English, and fewer in scripts whose letters
/// take more bytes, which say more with each. Its length fits a u8.
pub const leave_note_size_max: u32 = 240;

/// Days ahead a leave of absence may start, counted from today in the pilot's timezone
/// (src/live/leave_form.zig). Reason: a quarter covers a planned move, a deployment or a
/// birth with notice; a leave further out is set nearer the time, when its dates are surer.
pub const leave_start_days_ahead_max: u32 = 90;

/// Characters across the whole install. Reason: eight per user on average, far below the
/// per-user maximum, because most pilots register a handful. Provisional.
pub const characters_max: u32 = 262_144;

// ---- EVE SSO --------------------------------------------------------------------------

/// Longest SSO client ID the config may set. Reason: EVE's developer site issues 32-character
/// hex IDs; twice that leaves room without a long URL.
pub const sso_client_id_size_max: u32 = 64;

/// Longest SSO callback URL the config may set. Reason: an https URL on the install's own
/// host and a short path is well under 100 bytes; 512 bounds the encoded URL.
pub const sso_callback_url_size_max: u32 = 512;

/// Scopes one login may ask for. Reason: EVE SSO offers about 60 ESI scopes; 64 covers a
/// login that asks for all of them.
pub const sso_scopes_max: u32 = 64;

/// Longest single scope name. Reason: the longest ESI scope name is under 50 bytes.
pub const sso_scope_size_max: u32 = 64;

/// Bytes the caller's buffer for one authorization URL must hold. Reason: the worst case
/// with every value percent-encoded (three bytes for each input byte): 256 for the fixed
/// text (endpoint, parameter names, state and challenge), then the callback, the client ID,
/// and every scope with the encoded space between them. `sso.authorize` checks the fixed
/// text against the 256 at compile time.
pub const sso_authorize_url_size_max: u32 = 256 + 3 * sso_callback_url_size_max +
    3 * sso_client_id_size_max + sso_scopes_max * (3 * sso_scope_size_max + 3);

/// Longest EVE SSO access token (a JWT) the login checks. Reason: EVE's tokens are about
/// 1 KB, growing with the scopes asked for; 4096 bounds the one decode buffer on the stack.
pub const sso_jwt_size_max: u32 = 4096;

/// How far EVE's clock may run ahead of the server's when a token's `nbf` is checked.
/// Reason: EVE sets `nbf` to the moment it signs, so a token fresh from the exchange would
/// be refused on a server whose clock lags by a second; a minute covers ordinary drift.
pub const sso_clock_skew_seconds: u32 = 60;

/// Signing keys the token check is handed at once. Reason: EVE publishes two (one RS256,
/// one ES256); four leaves room for a key rotation.
pub const sso_jwt_keys_max: u32 = 4;

/// Longest key ID a signing key or a token header may name. Reason: EVE's are under 32
/// bytes.
pub const sso_jwt_key_id_size_max: u32 = 64;

/// Longest character name a token may carry, in bytes. Reason: EVE caps names at 37
/// characters; 64 leaves room without a buffer that matters.
pub const sso_character_name_size_max: u32 = 64;

/// Longest owner hash a token may carry. Reason: EVE's is 28 base64 characters.
pub const sso_owner_hash_size_max: u32 = 64;

/// Bytes of EVE's signing key set reply, headers and all. Reason: the set is about 1.5 KB
/// (one RSA key, one EC key) behind a few hundred bytes of headers; 16 KiB leaves room for
/// a rotation's extra keys and a proxy's longer headers, and bounds the one reply buffer.
pub const sso_keys_reply_size_max: u32 = 16 * 1024;

/// Least time between two fetches of EVE's signing keys. Reason: a token naming an unknown
/// key asks for a fetch, so anyone can ask; this caps those at two a minute, while a key
/// rotation, or a startup with SSO down, still loads keys within half a minute.
pub const sso_keys_fetch_interval_ns: u64 = 30 * std.time.ns_per_s;

/// Longest SSO client secret the login may send. Reason: EVE's developer site issues
/// 40-character secrets; 128 leaves room and bounds the Basic authorization it is sent in.
pub const sso_client_secret_size_max: u32 = 128;

/// Longest authorization code a callback may carry. Reason: EVE's codes are about 22
/// base64url characters; 256 leaves room and bounds the one buffer each waiting login
/// keeps it in until the token exchange.
pub const sso_code_size_max: u32 = 256;

/// Bytes of one token exchange's request. Reason: the fixed head and form text are under
/// 400 bytes, the Basic authorization at most 4/3 of a client ID and secret, then the code
/// and the verifier; 1 KiB holds the longest of each, checked at compile time.
pub const sso_exchange_request_size_max: u32 = 1024;

/// Bytes of one token exchange's reply, headers and all. Reason: the access token is at
/// most `sso_jwt_size_max`, beside a short refresh token and a few hundred bytes of JSON
/// and headers; 16 KiB leaves room for a proxy's longer headers.
pub const sso_token_reply_size_max: u32 = 16 * 1024;

/// Token exchanges in flight at once: one fewer than the outgoing workers, so each runs on
/// a worker at once and one is left for the signing key fetch. Reason: an exchange then
/// ends within the outgoing request timeout of its start, never queued behind another, and
/// a login holds one only while EVE answers, about a second; one past them is answered 503
/// at once.
pub const sso_exchanges_max: u32 = outgoing_workers_max - 1;

/// How long a login or callback request may wait for its steps before it is answered 503.
/// Reason: a callback waits on at most five Valkey commands, each ending by itself within
/// the wait for a connection and the command timeout (3 s); on the token exchange, which
/// ends within the outgoing request timeout (30 s); and on the link job, which ends within
/// the wait for a Postgres connection and six query timeouts (32 s). 90 s covers all of
/// them, so this only catches a step that never ends.
pub const login_request_timeout_ns: u64 = 90 * std.time.ns_per_s;

/// Link jobs the login routes hold at once (src/live/login.zig). Reason: a login holds one
/// only while Postgres runs its few statements, milliseconds; 16 is more callbacks
/// finishing in the same instant than a coalition makes, and one past them is answered
/// 503 at once.
pub const login_links_max: u32 = 16;

/// The login routes' copy of one link job: the checked character, its row, the user's
/// main's name, the sealed refresh token it stores, and the query's state. Reason: they
/// come to under 1280 bytes; src/live/login.zig checks it at compile time.
pub const login_link_size_max: u32 = 1280;

/// Character lists the login routes hold at once (src/live/login.zig): one per characters
/// page being read from Postgres or written out, and, once the config names first admins,
/// one per admin page or home page reading whose characters the viewer has. Reason: a page
/// holds one only for its one statement and the writing of its answer, milliseconds; 16,
/// like the link jobs, is more pages loading in the same instant than a coalition makes,
/// and one past them is answered 503 at once (the home page goes without its admin link).
pub const login_lists_max: u32 = 16;

/// The login routes' copy of one character list: every character one user may have, each
/// an ID, a name, a main flag, a label and its token's scopes, and the query's state.
/// Reason: 256 rows of 216 bytes and the query come to under 56 KiB; src/live/login.zig
/// checks it at compile time.
pub const login_list_size_max: u32 = 56 * 1024;

/// Main choices and removals the login routes hold at once (src/live/login.zig): one per
/// request to choose a main or remove a character, while Postgres runs its one statement.
/// Reason: like the lists, a choice takes milliseconds, 16 is more than a coalition makes
/// in the same instant, and one past them is answered 503 at once.
pub const login_choices_max: u32 = 16;

/// The login routes' copy of one main choice, removal or label: the action, the user, the
/// character, its label, its name and the query's state, and a training plan's goal with
/// the lists its statement sends. Reason: they come to under 4608 bytes;
/// src/live/login.zig checks it at compile time.
pub const login_choice_size_max: u32 = 4608;

/// Groups page jobs the login routes hold at once (src/live/login.zig): one per groups page
/// being read from Postgres or written out, or groups page form being saved. Reason: like
/// the lists, a page holds one only for its one statement and the writing of its answer,
/// milliseconds; 8 covers the pilots who open the page in the same instant, and one past
/// them is answered 503 at once.
pub const login_groups_max: u32 = 8;

/// The login routes' copy of one groups page job: the page's read, with 64 requests waiting
/// on groups the pilot leads, the pilot's 256 groups and requests, and 64 joinable groups,
/// or one change. Reason: they come to under 68 KiB; src/live/login.zig checks it at
/// compile time.
pub const login_group_size_max: u32 = 68 * 1024;

/// My characters page jobs the login routes hold at once (src/live/login.zig): one per page
/// being read from Postgres or written out. Reason: a page holds one only for its two
/// statements and the writing of its answer, milliseconds, and each is large; 4 covers the
/// pilots who open or reload the page in the same instant, and one past them is answered
/// 503 at once, which ends that page's reloading until the pilot opens it again.
pub const login_mines_max: u32 = 4;

/// The login routes' copy of one My characters page job: 256 characters with every name at
/// its longest, and one character's 1,024 skills, 256 queue entries and training plan of
/// `training_plan_levels_max` levels with two names each. Reason: they come to under
/// 896 KiB; src/live/login_my_characters.zig checks it at compile time.
pub const login_mine_size_max: u32 = 896 * 1024;

/// Inventory page jobs the login routes hold at once (src/live/login.zig): one per page
/// being read from Postgres or written out. Reason: as My characters', a page holds one only
/// for its two statements and the writing of its answer; one past them is answered 503.
pub const login_inventories_max: u32 = 4;

/// Planets page jobs the login routes hold at once (src/live/login_colonies.zig): one per
/// page being read from Postgres or written out. Reason: as Inventory's, a page holds one
/// only for its two statements and the writing of its answer; one past them is answered 503.
pub const login_colonies_max: u32 = 2;

/// The login routes' copy of one planets page job: 256 characters, and 1,000 lines with
/// every name at their longest. Reason: they come to under 352 KiB;
/// src/live/login_colonies.zig checks it at compile time.
pub const login_colonies_size_max: u32 = 352 * 1024;

/// Mercenary dens page jobs the login routes hold at once (src/live/login_dens.zig): one
/// per page being read from Postgres or written out. Reason: as the planets page's.
pub const login_dens_max: u32 = 2;

/// The login routes' copy of one mercenary dens page job: 256 characters, and 1,000 lines
/// with every name at their longest. Reason: they come to under 352 KiB;
/// src/live/login_dens.zig checks it at compile time.
pub const login_dens_size_max: u32 = 352 * 1024;

/// Fleets page jobs the login routes hold at once (src/live/login_fleets.zig): one per
/// page being read or form being run. Reason: as the planets page's; commanders are few.
pub const login_fleets_max: u32 = 2;

/// The login routes' copy of one fleets page job: 256 characters and 20 records with every
/// name at its longest. Reason: they come to under 32 KiB; src/live/login_fleets.zig
/// checks it at compile time.
pub const login_fleets_size_max: u32 = 32 * 1024;

/// Shopping lists jobs the login routes hold at once (src/live/login_shopping.zig): one
/// per page being read or form being run. Reason: a list's page or form takes one
/// statement of milliseconds; four let several pilots shop at once, and more wait a
/// moment for a 503 they retry.
pub const login_shopping_max: u32 = 4;

/// The login routes' copy of one shopping lists job: a list's 500 things with every name at
/// its longest, a paste and its decoded copy, and the 500 things a form sends from another
/// page. Reason: they come to some 203 KiB; src/live/login_shopping.zig checks it at
/// compile time.
pub const login_shopping_size_max: u32 = 208 * 1024;

/// Stockpiles jobs the login routes hold at once (src/live/login_stockpiles.zig): one per
/// page being read or form being run. Reason: as the shopping lists', a page or form takes
/// a few statements of milliseconds; four let several pilots look at once, and more wait a
/// moment for a 503 they retry.
pub const login_stockpiles_max: u32 = 4;

/// The login routes' copy of one stockpiles job: a stockpile's things and characters with
/// every name at its longest, a paste and its decoded copy, and the things a form sends
/// from another page. Reason: they come to some 195 KiB; src/live/login_stockpiles.zig
/// checks it at compile time.
pub const login_stockpiles_size_max: u32 = 200 * 1024;

/// Contracts and projects page jobs the login routes hold at once
/// (src/live/login_contracts.zig): one per page being read from Postgres or written out.
/// Reason: as the planets page's.
pub const login_contracts_max: u32 = 2;

/// The login routes' copy of one contracts or projects page job: 256 characters, two pages
/// of contracts and the projects, with every name at its longest. Reason: they come to
/// under 448 KiB; src/live/login_contracts.zig checks it at compile time.
pub const login_contracts_size_max: u32 = 448 * 1024;

/// Industry overview jobs the login routes hold at once (src/live/login_industry.zig): one
/// per page being read from Postgres or written out. Reason: as the planets page's.
pub const login_industry_max: u32 = 2;

/// The login routes' copy of one industry overview job: 256 characters, 1,000 jobs and the
/// planets page's job, with every name at its longest. Reason: they come to under 640 KiB;
/// src/live/login_industry.zig checks it at compile time.
pub const login_industry_size_max: u32 = 640 * 1024;

/// Build page jobs the login routes hold at once (src/live/login_build.zig): one per page
/// being read from Postgres or written out. Reason: as Inventory's, a page holds one only for
/// its few statements and the writing of its answer; one past them is answered 503.
pub const login_builds_max: u32 = 4;

/// The login routes' copy of one Build page job: 256 characters with their levels of up to
/// `build_skills_max` skills and the skills' names, the recipe, the blueprint's other
/// activities, the address, and the whole chain's blueprints and holdings, 512 of each.
/// Reason: they come to under 128 KiB; src/live/login_build.zig checks it at compile time.
pub const login_build_size_max: u32 = 128 * 1024;

/// The most different skills one Build page reads for each character: those of the thing's
/// recipe and its blueprint's other activities, of every recipe its chain may use, and the
/// slot skills. Reason: the real static data of December 2026 names about 110 skills in all
/// industry activities together; past this the page says which skills it couldn't check.
pub const build_skills_max: u32 = 128;

/// The most skill levels one character's training plan holds (roadmap core 88).
/// Reason: the owner's choice; a level is one row, and a plan at the limit, ordered, fits
/// one page.
pub const training_plan_levels_max: u32 = 150;

/// The most skills one goal adds to a plan before their prerequisites: a thing's
/// activity, or its whole chain. Reason: no more than a Build page reads for a character.
pub const training_goal_skills_max: u32 = build_skills_max;

/// The login routes' copy of one inventory page job: 256 characters, and 500 rows with
/// every name at its longest with what each blueprint makes, the page's question, and the
/// totals by character and place. Reason: they come to under 832 KiB;
/// src/live/login_inventory.zig checks it at compile time.
pub const login_inventory_size_max: u32 = 832 * 1024;

/// Notifications page jobs the login routes hold at once (src/live/login.zig): one per page
/// read or form saved. Reason: as the inventory page's, a page holds one only for its one
/// statement and the writing of its answer; one past them is answered 503.
pub const login_notes_max: u32 = 4;

/// The login routes' copy of one notifications page job: 200 alerts with every name and
/// planet's words at their longest. Reason: they come to under 72 KiB; src/live/login_notifications.zig checks it at
/// compile time.
pub const login_note_size_max: u32 = 72 * 1024;

/// Account settings jobs the login routes hold at once (src/live/login.zig): one per account
/// page being read from Postgres or account form being saved. Reason: like the choices, a
/// job takes one statement, milliseconds; 16 is more than a coalition makes in the same
/// instant, and one past them is answered 503 at once.
pub const login_accounts_max: u32 = 16;

/// The login routes' copy of one account settings or leave job: the user, the timezone and
/// availability or the leave and its note, what leadership sees with 12 months of fleets,
/// their stored text and the query's state. Reason: they come to under 512 bytes;
/// src/live/login.zig checks it at compile time.
pub const login_account_size_max: u32 = 512;

/// Setup checklist reads the login routes hold at once (src/live/login.zig): one per home
/// page or account page being read from Postgres, or account page being written. Reason:
/// like the account jobs, a read takes one statement, milliseconds; every logged-in home
/// page runs one, so 16, as many as the account jobs, cover the pilots who open either page
/// in the same instant, and one past them goes without the checklist on the home page and
/// is answered 503 on the account page.
pub const login_setups_max: u32 = 16;

/// The login routes' copy of one setup checklist read: for each of the 62 features a table
/// may name, two counts and the 10 characters named at their longest (62 * 656 bytes, under
/// 40 KiB), with the query's state. Reason: they come to under 48 KiB;
/// src/live/login_setup.zig checks it at compile time for the table as it stands.
pub const login_setup_size_max: u32 = 48 * 1024;

/// Lists of what needs the pilot the login routes hold at once (src/live/login_today.zig):
/// one per signed-in home page being read from Postgres or written out. Reason: every
/// signed-in home page reads one, as it reads its setup checklist, so as many as the
/// setup reads; one past them goes without the list, and the page says so.
pub const login_today_max: u32 = login_setups_max;

/// The login routes' copy of one list's read: 256 characters' rows and the planets page's
/// job, with every name at its longest. Reason: they come to under 480 KiB;
/// src/live/login_today.zig checks it at compile time.
pub const login_today_size_max: u32 = 480 * 1024;

/// Contact email jobs the login routes hold at once (src/live/login.zig): one per account
/// page reading its contact email, contact form being saved or confirmation being checked.
/// Reason: like the account jobs, a job takes one statement, milliseconds; 8 covers the
/// pilots who do this in the same instant, and one past them is answered 503 at once.
pub const login_contacts_max: u32 = 8;

/// The login routes' copy of one contact email job: two sealed addresses, a token's hash,
/// and the sealed confirmation email of up to `mail_message_size_max`, with the query's
/// state. Reason: they come to under 10 KiB; src/live/login.zig checks it at compile time.
pub const login_contact_size_max: u32 = 10 * 1024;

/// The characters page, written once per answer into one buffer the login routes hold,
/// which the other pages share. Reason: the longest is the characters page
/// (src/live/login_characters.zig): its 64 rows, each with a form to grant every feature,
/// come to under 576 KiB; src/live/login.zig checks it at compile time.
pub const login_characters_page_size_max: u32 = 576 * 1024;

/// The login routes' state for one waiting request, one per connection table entry.
/// Reason: two tokens, a key, a code of `sso_code_size_max`, two session IDs, a session's
/// value, a main's name, the checked character, the sealed refresh token, a label, an
/// account's timezone and availability, a leave read and a leave form, each with a note, a
/// groups form with a group's name and description, a groups page form with its note, the
/// people list's search, a contact address with a one-time token, and a My characters
/// page's character and sort, the inventory page's question (its search at its longest),
/// a Discord webhook a form sets, the Build page's address with its switched parts, and a
/// training plan form's goal with its skills, come to under 6144 bytes;
/// src/live/login.zig checks it at compile time.
pub const login_wait_size_max: u32 = 6144;

/// The login routes' copy of one Valkey command, held until its result: a key and a value.
/// Reason: a session key and a session's value (an ID and a name) come to under 192 bytes;
/// src/live/login.zig checks it at compile time.
pub const login_command_size_max: u32 = 192;

// ---- Tokens at rest ------------------------------------------------------------------

/// Longest token the token module encrypts, in bytes, and the size of its fixed buffers.
/// Reason: EVE's refresh tokens are short opaque strings, well under 100 bytes; 512 leaves
/// room for a longer format without making a buffer that matters on the stack.
pub const token_size_max: u32 = 512;

/// Keys the token key file may hold. Reason: the current key and the previous one, kept
/// until the re-encrypt sweep has moved every token row off it.
pub const token_keys_max: u8 = 2;

/// Token rows the re-encrypt sweep moves to the current key in one job. Reason: each row is
/// one short UPDATE, so 32 finish in a few milliseconds and never hold a connection long
/// enough to delay a login; a batch's rows are held in fixed buffers of about 20 KiB.
pub const token_sweep_rows_max: u32 = 32;

/// Time between two of the sweep's jobs, and before it tries again after a failed one.
/// Reason: 32 rows a second moves 100,000 tokens in under an hour after a key rotation,
/// while leaving the pool free for requests; and Postgres down costs one job a second.
pub const token_sweep_interval_ns: u64 = 1 * std.time.ns_per_s;

/// Stored tokens being refreshed at EVE at once. Reason: a refresh is needed only before an
/// ESI read whose access token has run out, about every 20 minutes a character, so 4 keep
/// up with thousands of characters. Each holds one of the outgoing pool's request slots,
/// beside the token exchanges and the slot kept for the signing key fetch; like ESI reads,
/// they share its workers with the exchanges.
pub const token_refreshes_max: u32 = 4;

/// Bytes of one refresh request. Reason: about 300 bytes of request line and headers, the
/// Basic authorization (at most 4/3 of a client ID and secret) and the grant with the
/// longest token percent-encoded (3 * token_size_max); 4 KiB holds them, checked at
/// compile time.
pub const token_refresh_request_size_max: u32 = 4096;

// ---- States, groups and permissions ------------------------------------------------

/// Access states (member, blue, guest and so on). Reason: Alliance Auth installs use a
/// handful; 32 keeps state evaluation a short bounded scan.
pub const states_max: u32 = 32;

/// Groups across the install. Reason: coalitions run hundreds of interest and role
/// groups; 2,048 leaves room without unbounded tables. Provisional.
pub const groups_max: u32 = 2_048;

/// Groups one user may belong to. Reason: bounds the per-user permission scan.
pub const groups_per_user_max: u32 = 256;

/// Bytes in a group's name, as UTF-8 (src/access/groups.zig). Reason: a name is a short
/// label in a list, such as "Capital pilots"; 64 bytes is 64 letters in English and fits
/// a u8.
pub const group_name_size_max: u32 = 64;

/// Bytes in a group's description and in a request's note to its leaders, as UTF-8.
/// Reason: two or three sentences, as a leave's note; its length fits a u8.
pub const group_text_size_max: u32 = 240;

/// Distinct permissions. Reason: one per admin action and data view, with headroom.
pub const permissions_max: u32 = 512;

// ---- ESI client ----------------------------------------------------------------------

/// ESI requests in flight at once. Reason: bounds sockets and response buffers, and
/// keeps the client polite toward a shared public API.
pub const esi_requests_in_flight_max: u32 = 32;

/// Largest single ESI reply, head and body. Reason: the biggest paged routes (assets, wallet
/// journals) return up to 1,000 rows per page; 4 MiB holds one page with headroom.
pub const esi_response_size_max: u32 = 4 * 1024 * 1024;

/// Distinct ESI rate-limit groups tracked. Reason: ESI meters routes in named groups,
/// each with its own token bucket; this bounds the bucket table.
pub const esi_rate_limit_groups_max: u32 = 128;

/// Stop sending when ESI's remaining error allowance falls to this. Reason: hitting the
/// error limit blocks the whole application for the rest of the window.
pub const esi_error_limit_floor: u32 = 10;

/// Retries for one ESI request. Reason: a bounded retry loop; persistent failures go back
/// to the scheduler instead of spinning.
pub const esi_retries_max: u32 = 3;

/// Rate-limit buckets tracked, one per group and caller (a character, or the server on a
/// public route). Reason: bounds the bucket table; when it is full, the bucket used
/// longest ago with nothing out is dropped and learned again from the next answer.
pub const esi_rate_limit_buckets_max: u32 = 4_096;

/// Bytes kept per rate-limit bucket. Reason: sizes the bucket table's row in the memory
/// table; src/esi/limits.zig checks its bucket fits.
pub const esi_rate_limit_bucket_size: u32 = 64;

/// Routes waiting out an older per-character limit (a 520) at once. Reason: bounds the
/// table; when it is full, the wait that ends soonest gives way.
pub const esi_route_waits_max: u32 = 64;

/// ESI requests open at once in the queue: waiting, out, or answered and not yet taken.
/// Reason: bounds the queue's entries and their token and body copies; a full queue is an
/// answer the caller gets at once, so a burst never grows memory.
pub const esi_queue_open_max: u32 = 1_024;

/// ESI requests in the outgoing pool at once. Reason: the pool has
/// `outgoing_requests_max` slots; ESI never takes the last few, so logins, mail and the
/// signing key fetch always find one.
pub const esi_requests_out_max: u32 = 24;

/// How long a request a pilot waits on may take from being queued. Reason: past this the
/// page has given up, so the answer is no longer worth a slot.
pub const esi_live_deadline_ns: u64 = 10 * std.time.ns_per_s;

/// How long a background request may take from being queued. Reason: long enough to wait
/// behind a burst of live requests, short enough that a stuck route is noticed.
pub const esi_background_deadline_ns: u64 = 60 * std.time.ns_per_s;

/// Live requests sent in a row before a waiting background one goes. Reason: live pages
/// stay prompt while background reads still move under steady live load.
pub const esi_live_streak_max: u32 = 3;

/// Longest access token a request may carry. Reason: EVE's access tokens are signed JWTs
/// of one to two kilobytes; 4 KiB leaves room for more claims.
pub const esi_access_token_size_max: u32 = 4_096;

/// Most IDs in one POST /characters/affiliation body. Reason: ESI's own limit.
pub const esi_affiliation_ids_max: u32 = 1_000;

/// Seconds after an affiliation answer before the character is asked about again, at the
/// soonest. Reason: ESI caches the route for an hour, so asking sooner learns nothing.
pub const affiliation_due_s: u32 = 3_600;

/// Seconds a character ESI refused, or left out of an answer, waits before it is asked
/// about again. Reason: a bad ID stays bad; a day keeps it from costing a split every pass.
pub const affiliation_retry_s: u32 = 86_400;

/// Time between the affiliation sweep's reads of due characters while no batch is out.
/// Reason: a new character is checked within seconds, at one small query each pass.
pub const affiliation_sweep_interval_ns: u64 = 5 * std.time.ns_per_s;

/// Time the affiliation sweep waits after a failure. Reason: ESI or Postgres being down
/// is not fixed by asking again at once.
pub const affiliation_failure_wait_ns: u64 = 60 * std.time.ns_per_s;

/// Most ESI requests one affiliation batch makes, splitting around a refused ID.
/// Reason: one bad ID among 1,000 is found in at most 21 (one, then two per halving).
pub const affiliation_requests_max: u32 = 24;

/// Most IDs in one POST /universe/names body. Reason: ESI's own limit.
pub const names_ids_max: u32 = 1_000;

/// Seconds after a name is read before it is read again. Reason: names of skills, ships
/// and places almost never change; corporations and alliances rarely do.
pub const names_due_s: u32 = 30 * 86_400;

/// Seconds an ID ESI refused, or left out of an answer, waits before it is asked about
/// again. Reason: a bad ID stays bad; a day keeps it from costing a split every pass.
pub const names_retry_s: u32 = 86_400;

/// Time between the name sweep's reads of IDs with no name while no batch is out.
/// Reason: a page that shows a new skill or place names it within seconds.
pub const names_sweep_interval_ns: u64 = 10 * std.time.ns_per_s;

/// Time the name sweep waits after a failure. Reason: ESI or Postgres being down is not
/// fixed by asking again at once.
pub const names_failure_wait_ns: u64 = 60 * std.time.ns_per_s;

/// Most ESI requests one name batch makes, splitting around a refused ID. Reason: one bad
/// ID among 1,000 is found in at most 21 (one, then two per halving).
pub const names_requests_max: u32 = 24;

/// Longest name kept from POST /universe/names, in bytes. Reason: EVE's names of
/// characters, corporations, alliances, items and places are far shorter; a longer one is
/// left unnamed rather than cut.
pub const eve_name_size_max: u32 = 200;

/// Longest name kept from EVE's static data, in bytes. Reason: the same names ESI gives;
/// a record with a longer one is refused, so a table is never stored with a name cut.
pub const sde_name_size_max: u32 = eve_name_size_max;

/// Most types one planet schematic takes in or gives out. Reason: EVE's schematics have
/// at most three inputs and one output; twice that leaves room without a guess at waste.
pub const sde_schematic_types_max: u32 = 8;

/// Most materials, products and skills one blueprint activity names. Reason: CCP's export
/// of 2026-12-25 has at most 24 materials, 16 products and 7 skills in one; a record past
/// a bound is refused by name, so a table is never stored cut short.
pub const sde_activity_materials_max: u32 = 32;
pub const sde_activity_products_max: u32 = 32;
pub const sde_activity_skills_max: u32 = 16;

/// Things the industry book (src/industry/book.zig) holds a recipe for. Reason: CCP's
/// export of 2026-12-25 gives 4,312 made from published blueprints, formulas and planet
/// schematics; half again leaves room, and a book past it fails its fill by name.
pub const industry_recipes_max: u32 = 6_144;

/// Inputs all the book's recipes take, summed. Reason: at most 32 a recipe, some 8 on
/// average; 16 each for every recipe leaves room.
pub const industry_inputs_max: u32 = 16 * industry_recipes_max;

/// Skills all the book's recipes name, summed. Reason: at most 16 a recipe, 1 to 3 on
/// average.
pub const industry_skills_max: u32 = 4 * industry_recipes_max;

/// Items the book names (every product and input). Reason: some 6,000 in the export;
/// twice that, and each is some 260 bytes.
pub const industry_items_max: u32 = 12_288;

/// Groups those items fall in. Reason: the export has some 1,600 groups in all.
pub const industry_groups_max: u32 = 2_048;

/// Different items one chain (src/industry/planner.zig) may name, the product included.
/// Reason: the longest chains in CCP's export of 2026-12-25 name 224; a chain past it is
/// refused by name and never cut short.
pub const industry_chain_items_max: u32 = 512;

/// Steps one chain may take, from raw materials up. Reason: the longest real chains take
/// 10.
pub const industry_chain_steps_max: u8 = 16;

/// Bytes of the one planner the fill's survey and the Build page share. Reason: some 100
/// bytes a part for 512 parts, with its tables; the planner checks its own size.
pub const industry_planner_size_max: u32 = 64 * 1024;

/// Things one search on the Build page lists. Reason: more is a list nobody reads; the
/// page asks for more letters instead.
pub const industry_found_max: u32 = 50;

/// Things made on planets the planners (src/industry/planets.zig) know. Reason: CCP's
/// export of 2026-12-25 has 68 planet schematics; more is refused by name.
pub const planet_products_max: u32 = 256;

/// Tiers a thing made on planets may be. Reason: the game's go up to 4; a deeper chain,
/// or one that loops, is refused by name.
pub const planet_tiers_max: u8 = 8;

/// Time between looks at whether a table the book reads has changed. Reason: one look is
/// a read of two small tables; a release or new prices show within a minute.
pub const industry_book_look_ns: u64 = 60 * std.time.ns_per_s;

/// Time after startup before the book's first look. Reason: the server is up and its pool
/// connected by then, and a restart's pages have their book within seconds.
pub const industry_book_first_wait_ns: u64 = 15 * std.time.ns_per_s;

/// One copy of the industry book, in bytes. Reason: its arrays at their limits come to
/// some 5 MiB, most of it item names; src/industry/book.zig checks it at compile time.
pub const industry_book_size_max: u32 = 6 * 1024 * 1024;

/// Most rows kept from GET /markets/prices. Reason: ESI prices some 15,000 types; at most
/// some 100 bytes of JSON each, the bound's answer is under `esi_response_size_max`, and
/// a longer answer is refused rather than stored cut short.
pub const industry_prices_max: u32 = 40_000;

/// Most rows kept from GET /industry/systems. Reason: New Eden has some 8,500 solar
/// systems, of which some 5,400 have cost indexes, each a few hundred bytes of JSON.
pub const industry_systems_max: u32 = 12_000;

/// Rows of prices or cost indexes one statement stores. Reason: three columns of at most
/// 25 bytes a row, so a batch is some 75 KiB, inside `postgres_send_size_max`.
pub const industry_batch_rows_max: u32 = 1_000;

/// Time between reads of prices and cost indexes. Reason: ESI caches both for an hour and
/// EVE recomputes them daily; an unchanged answer costs one 304.
pub const industry_interval_ns: u64 = 6 * 60 * 60 * std.time.ns_per_s;

/// Time the price read waits after a failure. Reason: ESI being down is not fixed by
/// asking again at once.
pub const industry_failure_wait_ns: u64 = 60 * 60 * std.time.ns_per_s;

/// Time after startup before the first read of prices. Reason: two minutes, after the
/// static data's first look, so startup itself isn't slowed.
pub const industry_first_wait_ns: u64 = 2 * 60 * std.time.ns_per_s;

/// Rows a batch of blueprints holds. Reason: a blueprint with every activity at every
/// bound is some 30 KiB of JSON, and a batch is one statement of at most
/// `postgres_send_size_max`; src/sde/store.zig checks it.
pub const sde_blueprint_batch_rows_max: u32 = 4;

/// Longest line of a static data table, in bytes. Reason: one record a line, and the
/// longest records (types with every language's description) are some tens of KiB.
pub const sde_line_size_max: u32 = 256 * 1024;

/// Rows a batch of static data holds when the loop stores it. Reason: a batch is one
/// statement, which must fit `postgres_send_size_max` with every row at its longest (a
/// schematic with all its types, some 700 bytes); src/sde/store.zig checks it.
pub const sde_batch_rows_max: u32 = 160;

/// Longest release name, table version or ETag kept from the static data's index, in
/// bytes. Reason: CCP's are a number or a short hash; a longer one is refused.
pub const sde_token_size_max: u32 = 64;

/// Longest path of a static data file, in bytes. Reason: /tranquility/<release>/<table>
/// with its extension is under 100.
pub const sde_path_size_max: u32 = 256;

/// Largest static data index, in bytes, after inflating. Reason: a few dozen tables with
/// a handful of links each is some tens of KiB.
pub const sde_index_size_max: u32 = 1024 * 1024;

/// Most header bytes a static data reply may send. Reason: CDN replies send under 2 KiB.
pub const sde_header_size_max: u32 = 16 * 1024;

/// Deadline for one static data stream, in milliseconds. Reason: the largest table, about
/// 150 MiB inflated, arrives in seconds, but its 340-odd batches are stored one
/// statement at a time beside every other job; two hours leaves a slow database room. Each
/// read on the socket also has its own step timeout.
pub const sde_stream_timeout_ms: u32 = 2 * 60 * 60 * 1000;

/// Time after startup before the first look at the static data. Reason: a minute, so
/// startup itself isn't slowed.
pub const sde_first_wait_ns: u64 = 60 * std.time.ns_per_s;

/// Time between looks at the static data. Reason: CCP releases it with the game's patches,
/// at most a few times a month.
pub const sde_interval_ns: u64 = 24 * 60 * 60 * std.time.ns_per_s;

/// Time the static data loader waits after a failure. Reason: a host or database being
/// down is not fixed by asking again soon.
pub const sde_failure_wait_ns: u64 = 60 * 60 * std.time.ns_per_s;

/// Read jobs for pilots' own characters running at once. Reason: each holds one refresh and
/// at most one ESI request, well inside `esi_requests_out_max`.
pub const character_reads_running_max: u32 = 16;

/// Read jobs waiting for a running slot, at most one per character. Reason: a pilot with a
/// full account waiting behind a few others; a full queue answers at once.
pub const character_reads_waiting_max: u32 = 256;

/// Most skills one character's skills answer may hold. Reason: EVE has about 500 skills;
/// twice that leaves room for new ones.
pub const character_skills_max: u32 = 1_024;

/// Most entries one character's skill queue may hold. Reason: EVE's queue holds 150.
pub const character_queue_max: u32 = 256;

/// Longest ship name stored, in bytes. Reason: EVE caps names well below it.
pub const character_ship_name_size_max: u32 = 256;

/// Seconds between reads of a character's location or ship, at the soonest. Reason: both
/// change often, and ESI caches them for a few seconds only.
pub const character_read_fast_gap_s: u32 = 60;

/// Seconds between reads of a character's skills, skill queue or wallet, at the soonest.
/// Reason: they change slowly, and ESI caches them for minutes.
pub const character_read_slow_gap_s: u32 = 300;

/// Seconds between two reads of a character's last time in game, at the soonest. Reason:
/// the sweep reads it every half hour while online and every hour while offline
/// (src/esi/time_in_game.zig); 25 minutes lets a read come a little early.
pub const character_online_gap_s: u32 = 25 * 60;

/// Read jobs the sweep of last times in game may run at once (src/esi/online_sweep.zig).
/// Reason: at most 4 of the 16, so a pilot's own page always finds room.
pub const online_sweep_jobs_max: u8 = 4;

/// Seconds between the sweep's looks for characters whose last time in game is due.
/// Reason: one indexed claim a minute is light and keeps a day's reads spread out.
pub const online_sweep_interval_s: u32 = 60;

/// Watched characters whose stored skill queue one alerts sweep statement judges at most
/// (src/alerts/watch.zig). Reason: each is a few indexed lookups, and a full batch makes
/// the next statement go at once, so this bounds one statement, not the day's work.
pub const alerts_judge_max: u8 = 32;

/// Seconds between a watched character's read and its judgment. Reason: a background read
/// waits behind pilots' own and ESI's limits; ten minutes is ample, and a read that is
/// later still is judged as missing.
pub const alerts_judge_wait_s: u32 = 600;

/// Days an alert is kept. Reason: the page shows the newest 200, and a month is more than
/// any skill queue alert is worth.
pub const alerts_kept_days: u32 = 30;

/// Old alerts one judging statement deletes at most, oldest first. Reason: bounds the
/// statement; at one a minute it outpaces any rate alerts can be made at.
pub const alerts_expire_max: u32 = 1000;

/// Alerts the notifications page shows, newest first.
pub const alerts_shown_max: u32 = 200;

/// Seconds between looks of the alert email sweep (src/alerts/mail_sweep.zig). Reason:
/// a person's turn is minutes away at the soonest, so a minute late is within the wait.
pub const alert_mail_interval_ns: u64 = 60 * std.time.ns_per_s;

/// Seconds after a person's oldest alert marked for email before their email goes.
/// Reason: one check's alerts, made within a few minutes, then go together.
pub const alert_mail_gather_s: u32 = 300;

/// Seconds after a person's last alert email, or a refused one, before the next.
/// Reason: at most one an hour keeps the per-person daily cap for other emails.
pub const alert_mail_gap_s: u32 = 3_600;

/// Alerts one email lists at most, oldest first; it says how many more there are.
pub const alert_mail_listed_max: u32 = 20;

/// Seconds an alert stays marked for email. Reason: one held back longer by the caps is
/// old news; it is still on the page.
pub const alert_mail_stale_s: u32 = 86_400;

/// Stale marks one sweep job clears at most, oldest first. Reason: bounds the statement;
/// at one a minute it outpaces any rate alerts can be made at.
pub const alert_mail_unmark_max: u32 = 1000;

/// People one sweep job emails at most. Reason: each is three statements and a seal, so
/// one job stays short; at one job a minute it is more than the site's daily cap.
pub const alert_mail_people_max: u8 = 8;

/// Nanoseconds between looks of the Discord alert sweep (src/alerts/hook_sweep.zig).
/// Reason: Discord may ask for a wait of one second; one indexed read every ten seconds
/// costs Postgres nothing, and a wait is never cut short.
pub const alert_hook_interval_ns: u64 = 10 * std.time.ns_per_s;

/// Seconds after a person's oldest alert marked for Discord before their post goes.
/// Reason: one check's alerts, made within a few minutes, then go together, as by email.
pub const alert_hook_gather_s: u32 = 300;

/// Alerts one Discord post lists at most, oldest first, within `alert_hook_content_max`.
pub const alert_hook_listed_max: u32 = 20;

/// Bytes a Discord post's content holds at most. Reason: Discord takes 2,000 characters,
/// and a character is at least one byte.
pub const alert_hook_content_max: u32 = 2_000;

/// Seconds a person picked for a post is held before another look may pick them again.
/// Reason: well past the outgoing request's timeout, so a post in flight is never doubled
/// by the sweep itself; only a restart mid-post can send one twice.
pub const alert_hook_lease_s: u32 = 300;

/// Seconds a failed post waits before each of its retries: a server error or a lost
/// connection is tried again after 1, 5 and 30 minutes, then its alerts are left unsent.
pub const alert_hook_retry_s = [_]u32{ 60, 300, 1_800 };

/// The shortest and longest wait Discord's rate limit may set, in seconds.
pub const alert_hook_wait_min_s: u32 = 1;
pub const alert_hook_wait_max_s: u32 = 3_600;

/// Seconds between two test posts of one person. Reason: the button is a check, not a
/// way to post often.
pub const alert_hook_test_gap_s: u32 = 60;

/// Seconds a person whose rows don't decode waits before the next look. Reason: such a
/// row is a bug, so a warning an hour is enough.
pub const alert_hook_hold_s: u32 = 3_600;

/// People one Discord sweep job looks at most. Reason: posts go two at a time, so a job
/// reads only as many people as there are free posts, and writes back as many answers.
pub const alert_hook_people_max: u8 = 2;

/// Discord posts in the outgoing pool at once, and one a person. Reason: a slow Discord
/// may hold at most two of the pool's workers.
pub const alert_hook_requests_max: u32 = 2;

/// Mail and Discord requests in the outgoing pool at once, together. Reason: one worker
/// is always left for logins, however slow both services are.
pub const outgoing_side_requests_max: u32 = outgoing_workers_max - 1;

/// Bytes of a webhook address the form takes, and of one stored ("id/token").
pub const alert_hook_url_size_max: u32 = 256;
pub const alert_hook_stored_size_max: u32 = 128;

/// Bytes of one Discord request (its head, path, and the JSON content escaped at most two
/// bytes to one) and of its reply (Discord's headers and a short JSON error).
pub const alert_hook_request_size_max: u32 = 5 * 1024;
pub const alert_hook_reply_size_max: u32 = 8 * 1024;

/// Pages one inventory read may take, of a character's assets and of its blueprints each.
/// Reason: ESI pages 1,000 rows, so 100,000 items a character; a bigger hoard is a named
/// error the inventory page tells.
pub const inventory_pages_max: u16 = 100;

/// Rows one page of assets or blueprints may hold. Reason: ESI pages 1,000 rows.
pub const inventory_page_rows_max: u32 = 1_000;

/// Items one names request asks about. Reason: ESI takes 1,000, but 1,000 item IDs of
/// 19 digits wouldn't fit `esi_request_size_max` beside the token; 500 do.
pub const inventory_names_ids_max: u32 = 500;

/// Longest location flag kept, in bytes. Reason: ESI's longest, such as
/// SpecializedIndustrialShipHold, are under 32; a page of items at their longest must fit
/// `postgres_send_size_max`.
pub const inventory_flag_size_max: u32 = 40;

/// Longest name a pilot gave a ship or container that is kept, in bytes. Reason: EVE caps
/// names at some tens of characters; a longer one is left out, and a batch of names at
/// their longest must fit `postgres_send_size_max`.
pub const inventory_name_size_max: u32 = 192;

/// Player structures whose names one inventory read asks for at most, one at a time.
/// Reason: each is a request in the background lane, and a 403 costs the error limit; the
/// rest wait for the next read.
pub const structure_names_per_read_max: u8 = 20;

/// Seconds a structure's name is kept before a read asks for it again. Reason: owners
/// rename them seldom.
pub const structure_name_kept_s: u32 = 30 * 86_400;

/// Seconds a refused structure is kept before a read asks for it again. Reason: docking
/// access changes now and then, and each 403 costs the error limit.
pub const structure_refusal_kept_s: u32 = 7 * 86_400;

/// Seconds between two inventory reads of a character, at the soonest. Reason: ESI caches
/// assets and blueprints for an hour.
pub const inventory_read_gap_s: u32 = 3_600;

/// Seconds before an inventory read that EVE didn't answer is tried again, when the pilot
/// opens a page that wants it. Reason: outages pass in minutes, and a pilot whose first
/// read failed would otherwise see nothing for an hour.
pub const inventory_retry_s: u32 = 600;

/// Colonies one planets read keeps for a character. Reason: EVE allows six; room for a
/// change, and more is a named error the planets page tells.
pub const planets_colonies_max: u8 = 8;

/// Pins one colony may hold. Reason: a command center's grid holds well under a hundred.
pub const planets_pins_max: u32 = 128;

/// Kinds of contents one pin may hold. Reason: a storage facility holding every planetary
/// material there is holds under a hundred; 64 kinds is far past what one is used for.
pub const planets_contents_max: u32 = 64;

/// Kinds of contents one colony may hold, over all its pins. Reason: a colony's storage
/// and launchpads hold a few dozen kinds; at most this many, a colony's lists fit one
/// Postgres send (src/esi/planets_store.zig checks it).
pub const planets_layout_contents_max: u32 = 1_024;

/// Lines one planets page shows (src/live/colonies_page.zig): a colony's own, and one for
/// each extractor, storage, kind held and schematic. Reason: some 20 a colony, so 50
/// characters' worth; past it the page says some were left out.
pub const planets_lines_max: u32 = 1_000;

/// Seconds between two planets reads of a character, at the soonest. Reason: ESI caches
/// colonies for ten minutes, and EVE works one out again only when its pilot opens it.
pub const planets_read_gap_s: u32 = 3_600;

/// Contracts one page of ESI's contracts holds. Reason: ESI gives up to a thousand a page.
pub const contracts_page_rows_max: u32 = 1_000;

/// Pages one read of a contracts list may take. Reason: a list holds only the last 30 days
/// and what is still in progress; five thousand contracts is far past a busy buyback
/// corporation's, and more is a named error the notifications page tells.
pub const contracts_pages_max: u16 = 5;

/// Bytes of a contract's title kept. Reason: EVE's titles are short; this is room for
/// one written in four-byte characters, and a longer one is cut at a character's edge.
pub const contracts_title_size_max: u32 = 200;

/// The largest ISK amount a contract may name, in whole ISK. Reason: past every wallet in
/// EVE, and its cents still fit an int8.
pub const contracts_isk_max: u64 = 1_000_000_000_000_000;

/// Contracts stored in one statement. Reason: a contract's lists take some 300 bytes at
/// their longest, so a hundred fit one Postgres send with room to spare.
pub const contracts_batch_rows_max: u32 = 100;

/// Seconds between two reads of a contracts list, at the soonest. Reason: ESI caches
/// contracts for five minutes, and a 15-minute sweep keeps well inside its 600 requests
/// in 15 minutes for each token.
pub const contracts_read_gap_s: u32 = 900;

/// Days a contract is kept after it was last seen in a list. Reason: ESI lists a contract
/// for 30 days; ten more cover a list that couldn't be read for a while.
pub const contracts_kept_days: u32 = 40;

/// Projects one page of ESI's corporation projects holds, and the limit the app asks for.
/// Reason: ESI gives 10 to 100 a page.
pub const projects_page_rows_max: u32 = 100;

/// Pages one read of a corporation's projects may take. Reason: a first read walks every
/// project the corporation ever kept, a thousand is far past a busy one's, and more is a
/// named error the notifications page tells; a later read usually takes one empty page.
pub const projects_pages_max: u16 = 10;

/// Bytes of a project's name kept. Reason: as a contract's title, someone else's short
/// text, cut at a character's edge.
pub const projects_name_size_max: u32 = contracts_title_size_max;

/// Bytes of an ESI cursor kept. Reason: ESI's cursors are short opaque strings; this is
/// room for one many times their size, and a longer one is refused by name.
pub const projects_cursor_size_max: u32 = 128;

/// The largest progress a project may name. Reason: past any project EVE allows, and it
/// still fits an int8 with room for the sums the alerts make.
pub const projects_progress_max: u64 = 1_000_000_000_000_000;

/// Project details read in one round of a corporation's read, at most. Reason: the detail
/// is the only place a project's end shows; twenty keep a read within the two routes'
/// 600 requests in 15 minutes, and the rest wait for the next rounds.
pub const projects_details_max: u32 = 20;

/// Days a project is kept after it ended; an active one stays while its list does, as ESI
/// lists it again only when it changes. Reason: as contracts.
pub const projects_kept_days: u32 = 40;

/// Industry jobs kept for one character, stored whole in one statement. Reason: EVE lets a
/// character run at most 11 jobs of each of its three kinds (manufacturing, science and
/// reactions) at once, 33 in all; 64 leave room for finished ones that wait to be
/// delivered, and more is refused by name.
pub const industry_jobs_max: u32 = 64;

/// Jobs the industry overview lists (src/live/industry_page.zig), the soonest end first.
/// Reason: a pilot's slots count every job whatever this says; listed, 1,000 jobs of some
/// 200 bytes of page each come to 200 KiB, which leaves room in the page's 576 KiB for 256
/// characters' rows and 1,000 colony lines.
pub const industry_overview_jobs_max: u32 = 1_000;

/// Seconds between two industry job alerts for one character, at the least. Reason: a row
/// of short jobs ending one after another sends one alert, not one each.
pub const industry_alert_gap_s: u32 = 1_800;

/// Seconds between two of the sweep's reads of a watched character's jobs, at most.
/// Reason: twice an hour finds new jobs, and the reads stay far inside ESI's 600 requests
/// in 15 minutes.
pub const industry_read_gap_max_s: u32 = 1_800;

/// Members one fleet read keeps (src/esi/fleet.zig). Reason: EVE caps a fleet at 256
/// members; 1,024 leave room should that cap rise, and more is refused by name. Each
/// member's entry is some 300 bytes of JSON, so the longest answer is some 300 KiB, far
/// under `esi_response_size_max`.
pub const fleet_members_max: u32 = 1_024;

/// Length of a fleet record's name, in bytes. Reason: a line such as "Sunday home defense,
/// Stain" fits, with room.
pub const fleet_name_size_max: u32 = 64;

/// Seconds within which a second record of the same fleet asks to be confirmed. Reason: the
/// board's 30 minutes, so a fleet recorded twice by two commanders isn't counted twice.
pub const fleet_repeat_s: u32 = 30 * 60;

/// Seconds a fleet record's join link works. Reason: the board's 20 minutes, long enough
/// for a fleet to open it, short enough that it isn't passed around later.
pub const fleet_link_s: u32 = 20 * 60;

/// Seconds a commander's Record waits for ESI before the page says EVE didn't answer.
/// Reason: a read is two ESI requests and a token refresh, each some seconds at worst.
pub const fleet_ask_wait_s: u32 = 120;

/// Months a fleet record is kept before the sweep deletes it. Reason: the board's 24
/// months, said on the privacy page.
pub const fleet_kept_months: u32 = 24;

/// Nanoseconds between two runs of the fleet records' sweep (src/users/fats_sweep.zig).
/// Reason: records are kept for months; an hour keeps the privacy page's words true to
/// the hour, and a run is one statement through the records' time index.
pub const fleet_sweep_gap_ns: u64 = 3600 * std.time.ns_per_s;

/// Nanoseconds after the start before the fleet records' sweep first runs. Reason: after
/// the migrations and the first page loads, as the book's first fill waits.
pub const fleet_sweep_first_wait_ns: u64 = 90 * std.time.ns_per_s;

/// Fleet records the fleets page lists, the newest first. Reason: a commander looks back
/// at the week's fleets to take someone off or remove one; twenty cover several a day.
pub const fleet_records_shown_max: u32 = 20;

/// Bytes of the first admins' character IDs joined by commas, as the fleet statements
/// take them. Reason: `admin_first_admins_max` IDs of at most 19 digits and a comma each.
pub const fleet_admins_size_max: u32 = admin_first_admins_max * 20;

/// Shopping lists one person keeps (src/users/shopping.zig). Reason: the board's 50, a
/// list for each build in hand with room to spare.
pub const shopping_lists_max: u32 = 50;

/// Things one shopping list holds. Reason: the board's 500; the longest chain's shopping
/// list names some 150 things.
pub const shopping_things_max: u32 = 500;

/// Length of a shopping list's name, in bytes. Reason: as a fleet record's, "Rorqual for
/// the home system, second hull" fits with room.
pub const shopping_name_size_max: u32 = 64;

/// How many of one thing a list may want. Reason: a trillion is past any real build (a
/// titan's chain wants some 4 billion Tritanium), and its worth at the highest price
/// still fits an int8 of cents many times over in a numeric.
pub const shopping_quantity_max: u64 = 1_000_000_000_000;

/// Bytes of a pasted list. Reason: it comes in one form, inside `http_request_size_max`
/// with the form's encoding. A copied line (a name, a tab, an amount) of some 25 bytes is
/// sent as about 34, the tab as %09 and the line's end as %0D%0A, so 8 KiB of such lines,
/// some 330, fit beside a browser's headers. A longer list, or one whose names take
/// several bytes a letter, is pasted in parts.
pub const shopping_paste_size_max: u32 = 8 * 1024;

comptime {
    // Sent at four thirds of its size, with 4 KiB for the head and the form's other fields.
    assert(shopping_paste_size_max / 3 * 4 + 4 * 1024 <= http_request_size_max);
}

/// Lines of a pasted list. Reason: the same thing twice adds up, so a paste may name each
/// of `shopping_things_max` things once; more is refused by name.
pub const shopping_paste_lines_max: u32 = 500;

/// Stockpiles one person keeps (src/users/stockpiles.zig). Reason: the board's 30, a
/// stockpile for each doctrine, staging system and build in hand.
pub const stockpiles_max: u32 = 30;

/// Things one stockpile wants. Reason: the board's 200; a doctrine's hulls, modules,
/// charges and the fuel to move them come to some 80.
pub const stockpile_things_max: u32 = 200;

/// How often a stockpile alert's watch looks whether every character its stockpiles count
/// has a whole read newer than their last judgment (src/alerts/stockpiles_watch.zig).
/// Reason: inventories are read every hour, so a shortage is told at most 10 minutes
/// after the read that shows it, at six short statements an hour a watched character.
pub const stockpile_judge_gap_s: u32 = 600;

/// Mercenary dens kept for one character. Reason: EVE lets a character run a handful of
/// dens, as many as its skills allow; sixteen leave room, and more is refused by name.
pub const dens_max: u8 = 16;

/// Mercenary tactical operations kept for one character. Reason: a den offers a few at a
/// time; 32 leave room for several dens' worth, and more is refused by name.
pub const den_operations_max: u8 = 32;

/// Den details read in one round of a character's read, at most. Reason: the dens' list
/// and each den's detail share 30 requests in 15 minutes; a round takes the list and ten
/// details, so even a pilot's page and the sweep in one window stay inside, and the rest
/// wait for the next round.
pub const dens_details_max: u8 = 10;

/// Seconds between two reads of a character's dens' list, and of one den's detail. Reason:
/// ESI keeps both for an hour.
pub const dens_list_gap_s: u32 = 3_600;

/// Seconds between two reads of a character's operations, which is the dens' read's gap.
/// Reason: four times an hour, inside ESI's 150 requests in 15 minutes for a round of the
/// list and every operation's detail.
pub const dens_read_gap_s: u32 = 900;

/// Lines one mercenary dens page shows (src/live/dens_page.zig): a den's own, and one for
/// each operation not yet ended. Reason: as the planets page's, far past what a pilot's
/// characters run; more is cut with a note.
pub const dens_lines_max: u32 = 1_000;

/// Rows one inventory page shows (src/live/inventory_page.zig). Reason: 500 rows of names
/// at their longest fit the page's buffer and the job's copy; the page links to the next.
pub const inventory_list_rows_max: u32 = 500;

/// The highest unit price the inventory's values count, in whole ISK; past it a price
/// reads as missing. Reason: past anything sold in EVE (a titan's blueprint is some 10^11),
/// and its cents times the most a person can hold, summed, still fit an i128.
pub const inventory_price_isk_max: u64 = 10_000_000_000_000;

/// Places the inventory's totals name, those worth the most. Reason: a short table a
/// pilot reads at a glance; the search narrows it to any other place.
pub const inventory_places_shown_max: u32 = 10;

/// Contracts one page of /contracts shows in each of its parts, the pilot's own and their
/// corporations'. Reason: a page a browser shows at once; the rest is a page further on.
pub const contracts_list_rows_max: u32 = 100;

/// Corporation projects /projects shows. Reason: a corporation keeps a few dozen at once,
/// and ended ones go after `projects_kept_days`; past it the page says some were left out.
pub const projects_list_rows_max: u32 = 200;

/// Bytes of UTF-8 one inventory search may hold. Reason: a few item names' worth; a longer
/// one is refused with a note, never cut.
pub const inventory_search_size_max: u32 = 100;

/// Words one inventory search may hold, each a parameter of the statement. Reason: five
/// narrow any list; more is refused with a note.
pub const inventory_search_words_max: u32 = 5;

/// Highest page number a paged ESI request may name. Reason: bounds the query string;
/// the reads that page stay well below it.
pub const esi_pages_max: u16 = 512;

/// Longest ETag a stored read may send back as If-None-Match. Reason: ESI's ETags are a
/// quoted hash of under 70 bytes; esi_reads' etag column has the same bound.
pub const esi_etag_size_max: u32 = 128;

/// Furthest ahead an answer's Expires is believed, in seconds. Reason: a clock or header
/// error must not stop a read for longer than a day.
pub const esi_expires_ahead_max_s: u32 = 86_400;

/// How long an answer without a readable Expires is kept, in seconds. Reason: ESI caches
/// most routes for at least a minute.
pub const esi_expires_default_s: u32 = 60;

/// Most pages of one paged read out at once. Reason: a large read must not fill the
/// queue's background lane by itself.
pub const esi_page_reads_out_max: u16 = 4;

/// Times a paged read starts over when its pages' Last-Modified differ, before it ends
/// with an error. Reason: data that keeps changing mid-read is tried again later.
pub const esi_page_restarts_max: u8 = 2;

/// Largest ESI request, headers and body. Reason: an affiliation body of
/// `esi_affiliation_ids_max` IDs of up to ten digits, and an access token in its header;
/// src/esi/route.zig checks the worst case at compile time.
pub const esi_request_size_max: u32 = 16 * 1024;

/// The X-Compatibility-Date every ESI request sends. Reason: one date for the whole app,
/// so ESI's answers keep the shape the parsers expect until it is moved on purpose.
pub const esi_compatibility_date = "2026-11-19";

/// The User-Agent every ESI request sends: the app's name, version and repository, as
/// CCP asks. Reason: lets CCP reach the developer instead of blocking the app.
pub const esi_user_agent = "coalition-connection/0.2.0-dev (+https://github.com/gewnthar/coalition-connection)";

// ---- Outgoing HTTPS ------------------------------------------------------------------

/// Worker threads that run outgoing HTTPS. Reason: std's TLS client blocks, so each
/// exchange in progress holds a thread; logins need one or two calls each and ESI is
/// rate-limited per route, so four keep logins prompt while ESI work queues behind them,
/// and each thread costs a stack and four TLS buffers.
pub const outgoing_workers_max: u32 = 4;

/// Outgoing requests accepted at once, running or waiting for a worker. Reason: matches
/// `esi_requests_in_flight_max`, whose response buffers the replies land in.
pub const outgoing_requests_max: u32 = esi_requests_in_flight_max;

/// Time allowed for a TCP connect to one address. Reason: EVE's hosts answer within a
/// second; a dead address must not hold a worker for the kernel's two minutes.
pub const outgoing_connect_timeout_ms: u32 = 5_000;

/// Time allowed for each read or write once connected. Reason: a stalled server must not
/// hold a worker; ten seconds covers a slow ESI page between packets.
pub const outgoing_step_timeout_ms: u32 = 10_000;

/// Time allowed for a whole exchange; no read or write starts after it. Reason: stops a
/// server that trickles bytes inside the step timeout. DNS lookups follow resolv.conf's
/// own timeout, which std caps at 60 seconds.
pub const outgoing_request_timeout_ms: u32 = 30_000;

/// Room for one DNS lookup's results. Reason: std's lookup puts every address before the
/// caller takes any, and blocks for ever when the queue is full. Its DNS path reads one
/// 512-byte reply per query (A and AAAA); after the 12-byte header and the question, an
/// A record takes at least 16 bytes, so two replies hold under 64 addresses, plus the
/// canonical name. /etc/hosts is the host's own file and lists EVE's names at most once.
pub const outgoing_dns_results_max: u32 = 64;

/// Each of a worker's four TLS buffers (socket in and out, TLS in and out), at most.
/// Reason: std's TLS client needs room for one whole record, 16 KiB of plaintext plus its
/// overhead. The TLS write buffer is 16 KiB exactly, one record's plaintext, since std
/// encrypts a flush into a single record.
pub const outgoing_tls_buffer_size: u32 = std.crypto.tls.max_ciphertext_record_len;

// ---- Email ---------------------------------------------------------------------------

/// The longest recipient address. Reason: an address in a mail path is at most 254 bytes
/// (RFC 5321, 4.5.3.1.3, less the angle brackets).
pub const mail_recipient_size_max: u32 = 254;

/// The longest subject. Reason: decided with the queue; a subject longer than a mail app
/// shows in one line is cut off there anyway.
pub const mail_subject_size_max: u32 = 120;

/// The longest text. Reason: decided with the queue; a confirmation, a notice or an
/// alert is a few hundred bytes, and 8 KiB leaves room for a leader's message.
pub const mail_text_size_max: u32 = 8 * 1024;

/// One message as it is sealed: the recipient's length byte and bytes, the subject's
/// length byte and bytes, the text's two length bytes and bytes (src/mail/message.zig).
pub const mail_message_size_max: u32 = 1 + mail_recipient_size_max + 1 + mail_subject_size_max + 2 + mail_text_size_max;

/// Rows the queue holds at once. Reason: decided with the queue; at the most a day's cap
/// many times over, so a full queue means the service has been down for days.
pub const mail_queue_rows_max: u32 = 4096;

/// Emails one person may be sent a day (UTC). Reason: decided with the queue; a
/// confirmation, a few notices and alerts, and no way to flood one inbox.
pub const mail_per_user_daily_max: u32 = 10;

/// The install's daily cap when the config names none. Reason: Brevo's free plan sends
/// 300 emails a day.
pub const mail_daily_default: u32 = 300;

/// The largest daily cap the config may set. Reason: far above any coalition's need, and
/// small enough that counts stay well inside an int4.
pub const mail_daily_limit: u32 = 100_000;

/// Mail requests in the outgoing pool at once. Reason: the pool is shared with logins,
/// so a slow mail service may hold at most two of its four workers.
pub const mail_requests_max: u32 = 2;

/// How often the mail sweep looks for due rows when it has nothing to write back.
/// Reason: a confirmation should arrive within seconds; one indexed query every five
/// seconds costs Postgres nothing.
pub const mail_sweep_interval_ns: u64 = 5 * std.time.ns_per_s;

/// Tries a message gets: the first, then one after each of `mail_retry_minutes`.
pub const mail_tries_max: u8 = 5;

/// Minutes from each try to the next when the service doesn't answer, answers 429 or
/// answers 5xx. Reason: decided with the queue; spreads four retries over about 2.6 hours.
pub const mail_retry_minutes = [mail_tries_max - 1]u32{ 1, 5, 30, 120 };

/// Hours from queueing to giving up. Reason: every retry fits well inside it, with an
/// hour's wait for credits or a refused key on top; a message a day late is no use, and
/// no queued row outlives a key rotation by more than this (docs/architecture.md, "Email").
pub const mail_give_up_hours: u32 = 24;

/// Seconds an idempotency key is used for. Reason: Brevo remembers a key for 15 minutes,
/// so a try later than that gets a new key.
pub const mail_idempotency_seconds: u32 = 15 * 60;

/// Seconds a message waits when Brevo answers not_enough_credits, and sending pauses
/// when it refuses the key (401 or 403). Reason: decided with the queue.
pub const mail_wait_seconds: u32 = 60 * 60;

/// The longest sender name. Reason: a display name longer than this is cut off in every
/// mail app.
pub const mail_sender_name_size_max: u32 = 64;

/// The longest API key. Reason: a Brevo key is under 100 characters.
pub const mail_api_key_size_max: u32 = 128;

/// One mail request, headers and JSON body. Reason: the body holds the text twice, once
/// as JSON (each byte at most two) and once as escaped HTML (each byte at most six), with
/// the subject, the addresses and the sender's name escaped at most six to a byte, and a
/// message with a topic's unsubscribe link in its text and its headers; 76 KiB covers
/// that, checked at compile time in src/mail/brevo.zig.
pub const mail_request_size_max: u32 = 76 * 1024;

/// One reply from the mail service. Reason: its answers are a few hundred bytes of JSON
/// and headers; a longer one is refused as too large and tried again.
pub const mail_reply_size_max: u32 = 4 * 1024;

// ---- HTTP and live updates -----------------------------------------------------------

/// Client connections (pages and websockets). Reason: nginx sits in front; this bounds
/// the connection table sized at startup. Provisional.
pub const http_connections_max: u32 = 4_096;

/// Bytes of connection-table state per connection: its entry (socket, state, generation,
/// request head scan and count of sends in flight) plus its slot on the free-index stack.
/// Reason: the table is sized once at startup and counted in the memory table;
/// `src/live/connections.zig` checks at compile time that its entry fits. The entry and its
/// slot take at most all 26 bytes: 18 bytes of fields (20 as stored, since the 48-bit
/// generation takes 8), padded to 24 by that generation's 8-byte alignment (to 20 where it aligns to 4, as on 32-bit x86), plus a
/// 2-byte slot. Four more bytes of fields still fit in the padding; anything past that
/// means raising this number in review.
pub const http_connection_entry_size_max: u32 = 26;

/// Requests one connection serves before the server closes it after the response.
/// Reason: nginx's default upstream keepalive_requests is 1,000, and a limit bounds every
/// connection's life, so no kept-alive connection holds its entry for ever.
pub const http_requests_per_connection_max: u32 = 1_000;

/// Largest HTTP request head plus body. Reason: forms are small; anything larger is
/// rejected before parsing.
pub const http_request_size_max: u32 = 16 * 1024;

/// Header fields in one HTTP request. Reason: browsers send about 10 to 20 and Cloudflare
/// adds a handful; 64 leaves headroom while bounding the header table and every lookup.
pub const http_headers_max: u32 = 64;

/// Largest rendered HTTP response. Reason: the biggest planned page (a full audit view)
/// fits; bigger views paginate.
pub const http_response_size_max: u32 = 1024 * 1024;

/// Header fields a handler adds to one HTTP response, besides the Content-Length and
/// Connection fields the response writer adds itself. Reason: a page sets a few (type,
/// caching, cookies, security headers); 32 bounds the writer's loop with room to spare.
pub const http_response_headers_max: u32 = 32;

/// Bytes kept at the front of a response buffer for the head of a page rendered in place:
/// the page's body starts this far in, and the response writer writes the head so that it
/// ends where the body starts, with no copy of the body. Reason: the status line and the
/// writer's own fields take at most 113 bytes, and a page's fields (type, caching, a
/// cookie and security headers such as a Content-Security-Policy) run to about 1 KiB, so
/// 4 KiB leaves headroom at 0.4% of a buffer. A head longer than this is refused with a
/// named error, never truncated.
pub const http_response_head_room: u32 = 4 * 1024;

/// Response buffers, each `http_response_size_max` bytes, shared by all connections.
/// Reason: a connection holds one only while it renders a page and writes it to nginx on
/// the local socket, and nginx buffers responses for slow clients, so a buffer is back in
/// the pool within milliseconds. That holds only while nginx's proxy buffering stays on
/// with room for a full response (roadmap core 48). A connection that finds the pool empty
/// waits for a buffer. One buffer per connection would take 4 GiB. Provisional.
pub const http_response_buffers_max: u32 = 64;

/// How long a kept-alive connection may wait for its next request's first byte. Reason:
/// nginx closes an idle upstream connection after its keepalive_timeout, 60 seconds by
/// default (roadmap core 48); waiting longer lets nginx close first, so it never sends a
/// request on a connection the server is closing at that moment. Provisional.
pub const http_idle_timeout_ns: u64 = 75 * std.time.ns_per_s;

/// How long a request may take to arrive once its first byte has: head and body together.
/// Reason: nginx buffers a request's body before it passes the request on
/// (proxy_request_buffering on), so a whole request crosses the local socket in
/// milliseconds; 10 seconds only bounds a peer that stalls mid-request. Provisional.
pub const http_read_timeout_ns: u64 = 10 * std.time.ns_per_s;

/// How long a response may take to go out, and the pace of drop retries while a
/// connection closes. Reason: nginx reads a response into its proxy buffers as fast as the
/// local socket carries it (proxy_buffering on), so even a full 1 MiB response leaves in
/// milliseconds; a send still pending after 30 seconds is stuck, and the connection is
/// dropped so it gives back its response buffer. A drop that fails is tried again one
/// write timeout later, so a connection whose drops all fail holds its entry, and any
/// buffer its stuck send reads, for up to `io_drop_attempts_max` timeouts (2 minutes)
/// before it is cancelled. Provisional.
pub const http_write_timeout_ns: u64 = 30 * std.time.ns_per_s;

/// Bytes of the server loop's own state for one connection: what it keeps beside the
/// connection table's entry (the operation in flight, the deadline, the response going
/// out, whether it waits for a login route's answer). Reason: the loop sizes it once at
/// startup and counts it in the memory table; `src/live/server.zig` checks at compile time
/// that its state fits, 136 bytes since the login's flag. Raising it means raising this
/// number in review.
pub const server_connection_state_size_max: u32 = 136;

/// Completions the server loop takes from the I/O type in one poll. Reason: large enough
/// that a busy tick takes most of what is ready in a few polls, small enough for the
/// loop's stack; a tick polls until fewer than this come back.
pub const server_completions_batch: u32 = 256;

/// Open websockets. Reason: one per watching page; never more than the connections.
pub const websocket_connections_max: u32 = http_connections_max;

/// Largest websocket message. Reason: a live update carries one changed page fragment.
pub const websocket_message_size_max: u32 = 64 * 1024;

/// Live events kept for catch-up. Reason: a reconnecting page replays from the last event
/// it saw; a page further behind than this, or than `live_events_backlog_bytes_max`, reloads
/// instead.
pub const live_events_backlog_max: u32 = 65_536;

/// Bytes of event fragments kept for catch-up, across the whole backlog. Reason: a live
/// update is usually a few KiB, far below `websocket_message_size_max`, so this still holds
/// thousands of events. The oldest event is dropped when either this or
/// `live_events_backlog_max` is reached. A backlog of full-size events would take 4 GiB.
/// Provisional.
pub const live_events_backlog_bytes_max: u32 = 64 * 1024 * 1024;

// ---- Storage -------------------------------------------------------------------------

/// Postgres connections. Reason: the database gives out before the app; a small pool
/// keeps load predictable.
pub const postgres_connections_max: u32 = 16;

/// Largest Postgres protocol message. Reason: bounds the receive buffer per connection.
pub const postgres_message_size_max: u32 = 1024 * 1024;

/// Largest Postgres startup message, its length word included. Reason: the server refuses
/// a longer one (10000 bytes), and ours carries a user, a database and a few settings.
pub const postgres_startup_size_max: u32 = 10_000;

/// Longest Postgres user name, database name or password the app logs in with. Reason:
/// Postgres truncates names at 63 bytes, and a generated password fits easily; bounds the
/// startup state and the SCRAM messages built from them.
pub const postgres_credential_size_max: u32 = 256;

/// Most PBKDF2 iterations a server's SCRAM-SHA-256 challenge may ask for. Reason: the
/// derivation runs on the event loop and stalls it for its whole run (a few milliseconds
/// per 4096 iterations), once per Postgres login; Postgres asks for 4096 by default, and
/// RFC 7677 asks for at least that, so four times the default leaves room to raise it.
pub const postgres_scram_iterations_max: u32 = 16_384;

/// Largest salt, decoded, a SCRAM-SHA-256 challenge may carry. Reason: Postgres sends
/// 16 bytes; anything far larger is a broken or hostile server.
pub const postgres_scram_salt_size_max: u32 = 64;

/// Largest SCRAM message either side sends during authentication. Reason: the messages
/// hold two nonces, a salt and a proof, well under this; bounds the copies kept for the
/// signature.
pub const postgres_scram_message_size_max: u32 = 512;

/// Most parameters one statement binds. Reason: the app's statements bind a handful of
/// values each; bounds the Bind message and the placeholder check done at compile time.
pub const postgres_parameters_max: u16 = 32;

/// Most columns one result row may carry. Reason: the widest is a character read's plan
/// (src/esi/character_store.zig), eight columns and four for each of its 15 parts, 68; 72
/// leaves room for one more part. A row description wider than this is refused before a
/// row is read.
pub const postgres_columns_max: u16 = 72;

/// How long a query may wait for its ReadyForQuery before its connection is closed.
/// Reason: the app's queries are short lookups and writes that finish in milliseconds, so
/// a query still running after this is stuck (a lock wait, a dead server); closing the
/// connection frees its slot and Postgres rolls back what the query had done.
pub const postgres_query_timeout_ns: u64 = 5 * std.time.ns_per_s;

/// How long a new connection may take to log in before it is closed. Reason: a login is
/// a few round trips plus one SCRAM key derivation, far under this on a local network.
pub const postgres_login_timeout_ns: u64 = 10 * std.time.ns_per_s;

/// Where the app reaches Postgres. Reason: Postgres shares the app's pod and listens only
/// on the pod's loopback (deploy/postgres.container); the port is the config's
/// `postgres_port`, 5432 in the example config.
pub const postgres_address_ipv4 = [4]u8{ 127, 0, 0, 1 };

/// The Postgres role and database the app signs in to. Reason: deploy/postgres/app-role.sh
/// makes this role, with the app's own password secret; it owns nothing and may create
/// nothing, and `coalition-connection migrate` grants it what it uses of the database the
/// image makes (POSTGRES_DB in deploy/postgres.container).
pub const postgres_username = "coalition_app";
pub const postgres_database = "coalition";

/// The Postgres role `coalition-connection migrate` signs in as. Reason:
/// deploy/postgres/app-role.sh makes it, with its own password secret, and gives it the
/// database, so it owns every table the migrations make; the app's container never gets
/// its password, so the app can't switch off the triggers that keep the audit log
/// append-only.
pub const postgres_owner_username = "coalition_owner";

/// Largest batch of frontend messages one connection sends at once. Reason: the longest is
/// a migration step, at most `migrate.migration_size_max` (64 KiB) with its INSERT; queries
/// bind a few small values.
pub const postgres_send_size_max: u32 = 128 * 1024;

/// Shortest Postgres password the app accepts; the longest is
/// `postgres_credential_size_max`. Reason: deploy/postgres/app-role.sh refuses a password
/// shorter than 32 characters when it makes the role.
pub const postgres_password_size_min: u32 = 32;

/// How long a closed Postgres connection waits before it connects again. Reason: a
/// restarting Postgres takes seconds to take connections; one try a second per slot finds
/// it soon after, without a connect per tick while it is down.
pub const postgres_retry_wait_ns: u64 = 1 * std.time.ns_per_s;

/// How long a Postgres job may wait for a logged-in connection to come free before it ends
/// with `error.ConnectionUnavailable`. Reason: a query holds a connection for milliseconds,
/// so one that finds none free for two seconds finds Postgres down or restarting.
pub const postgres_connection_wait_ns: u64 = 2 * std.time.ns_per_s;

/// Postgres jobs the loop holds at once: waiting for a connection, on one, or ended and not
/// yet taken. Reason: requests run a query or two each, far under this at the load one
/// coalition brings; one past it is refused at once with `error.QueueFull`.
pub const postgres_jobs_max: u32 = 256;

/// How long `coalition-connection migrate` waits for the schema to reach the binary's
/// version, and the server for the schema to be exactly its own, before either gives up
/// and exits. Reason: both units start after Postgres reports healthy, and the server's
/// after the migrate unit's, so a migration starts at once and runs in well under a
/// second; a minute covers a slow first start and a Postgres restarting under it, and a
/// database still unreachable after it needs an admin, not a longer wait.
pub const postgres_migration_wait_ns: u64 = 60 * std.time.ns_per_s;

/// How long one migration attempt may run on its connection, from its first statement to
/// its last ReadyForQuery. Reason: a first start creates every table at once, which can
/// take far longer than an ordinary query's deadline; an attempt cut off is tried again
/// within `postgres_migration_wait_ns`, and reads the schema's version afresh.
pub const postgres_migration_timeout_ns: u64 = 30 * std.time.ns_per_s;

/// How long the server waits after its schema check finds an older schema, or none, before
/// it checks again. Reason: the migrate unit runs before the server's, so the wait is rare
/// and short; one check a second finds the new version soon after it commits, without a
/// query per tick for up to `postgres_migration_wait_ns`.
pub const postgres_schema_retry_ns: u64 = 1 * std.time.ns_per_s;

/// Valkey connections, including one for pub/sub. Reason: Valkey is single-threaded, so
/// more connections add no throughput.
pub const valkey_connections_max: u32 = 8;

/// Where the app reaches Valkey. Reason: Valkey shares the app's pod and listens only on
/// the pod's loopback, port 6379 (deploy/valkey/valkey.conf).
pub const valkey_address_ipv4 = [4]u8{ 127, 0, 0, 1 };
pub const valkey_port: u16 = 6379;

/// The Valkey user the app logs in as. Reason: deploy/valkey/start.sh makes this user, with
/// the password secret, and switches the default user off.
pub const valkey_username = "coalition";

/// Shortest and longest Valkey password the app accepts. Reason: deploy/valkey/start.sh
/// refuses a password shorter than 32 characters, and 128 letters and digits are far more
/// than any generator writes; the HELLO command carrying it stays small.
pub const valkey_password_size_min: u32 = 32;
pub const valkey_password_size_max: u32 = 128;

/// Largest secret file the app reads at startup, before a trailing newline is dropped.
/// Reason: the longest secret it reads, the EVE client secret or the Valkey password, is
/// 128 bytes; a larger file is not one of them.
pub const secret_file_size_max: u32 = 256;

/// Most memory the system CA bundle may take once read: its certificates and their index.
/// Reason: RHEL's bundle holds about 150 certificates, some 200 KiB of DER; 4 MiB leaves
/// room for a site's own additions while bounding a file that isn't a bundle at all.
pub const outgoing_ca_bundle_bytes_max: u32 = 4 * 1024 * 1024;

/// Largest Valkey message, a command sent or a reply read. Reason: sessions and live
/// events are small.
pub const valkey_message_size_max: u32 = 512 * 1024;

/// Arguments in one Valkey command, the command's name included. Reason: the widest
/// command sessions and queues send is SET key value EX seconds (five), or a list push of a
/// few entries; anything wider is a caller's bug.
pub const valkey_command_arguments_max: u32 = 16;

/// Values in one decoded Valkey reply, counting every array, map, key and element.
/// Reason: replies to the commands we send are a few values; a queue read is bounded by
/// the count the caller asks for. Each value costs 24 bytes in the caller's table.
pub const valkey_reply_values_max: u32 = 1024;

/// Nesting of arrays and maps in one Valkey reply. Reason: HELLO's reply, the deepest we
/// read, is a map holding an array of maps (three levels).
pub const valkey_reply_depth_max: u32 = 4;

/// Longest line in a Valkey reply: a simple string, a simple error or a type's header.
/// Reason: status replies and error messages are short; a longer line is refused without
/// waiting for the rest of it.
pub const valkey_line_size_max: u32 = 4 * 1024;

/// How long a Valkey command may wait for its reply before its connection is closed.
/// Reason: Valkey answers the commands sessions and queues send in well under a
/// millisecond on the same host, so one still unanswered after this is stuck (a dead
/// server, a full network buffer); closing the connection frees its slot.
pub const valkey_command_timeout_ns: u64 = 2 * std.time.ns_per_s;

/// How long a new Valkey connection may take to log in (HELLO with AUTH) before it is
/// closed. Reason: a login is one round trip on the same host, far under this.
pub const valkey_login_timeout_ns: u64 = 5 * std.time.ns_per_s;

/// How long a Valkey command may wait for a logged-in connection to come free before it
/// ends with `error.ConnectionUnavailable`. Reason: a command holds a connection for well
/// under a millisecond, so one that finds none free for a second finds Valkey down or
/// restarting; the page waiting on it answers with an error instead of hanging.
pub const valkey_connection_wait_ns: u64 = 1 * std.time.ns_per_s;

/// Valkey commands the loop holds at once: waiting for a connection, on one, or answered
/// and not yet taken. Reason: each login or session lookup sends one command at a time, and
/// a command takes well under a millisecond, so 256 covers bursts of hundreds of requests a
/// second; one past it is refused at once with `error.QueueFull`, never queued unbounded.
pub const valkey_commands_max: u32 = 256;

/// Largest expiry, in seconds, a Valkey key may be given. Reason: the longest-lived keys
/// are sessions, and no session outlives 30 days; a longer expiry is a caller's bug.
pub const valkey_expiry_seconds_max: u32 = 30 * 24 * 60 * 60;

/// How long a session lasts from its login, in seconds. Reason: a week keeps a pilot
/// logged in across a normal play schedule, while a stolen cookie stops working within
/// days; logging out ends a session sooner.
pub const session_lifetime_seconds: u32 = 7 * 24 * 60 * 60;

/// How long a login's state and PKCE verifier wait in Valkey for EVE's callback, in
/// seconds. Reason: a pilot gets through EVE's login page in a minute or two; ten minutes
/// covers a slow one, and an abandoned login's verifier is gone soon after.
pub const login_wait_seconds: u32 = 10 * 60;

/// Largest audit-log entry. Reason: an entry records who, what, when and a short reason.
pub const audit_entry_size_max: u32 = 4 * 1024;

/// Longest audit-log action code, such as "admin.group.member_removed". Reason: a code
/// names a component, a thing and a verb; 48 bytes fits three plain words each.
pub const audit_action_size_max: u32 = 48;

/// Longest audit-log detail, the entry's short reason or the field changed. Reason: a
/// sentence or two; 1 KiB leaves the whole entry well inside `audit_entry_size_max`.
pub const audit_detail_size_max: u32 = 1024;

comptime {
    // Who, on whom and the entry's ID (three int8s), its time, the action and the detail.
    assert(4 * 8 + audit_action_size_max + audit_detail_size_max <= audit_entry_size_max);
}

// ---- Config file ---------------------------------------------------------------------

/// Largest config file. Reason: the file holds a handful of settings, so 4 KiB is far more
/// than a real one needs and bounds the read buffer.
pub const config_file_size_max: u32 = 4 * 1024;

/// Working memory for parsing the config file, one fixed region used once at startup and
/// freed before the server runs. Reason: the heaviest file src/config.zig's prescan lets
/// through (the most fields with the longest names) needs under 20 KiB, measured on 0.17.1;
/// 64 KiB leaves three times that, and a test parses each heavy shape against it.
pub const config_parse_scratch_size_max: u32 = 64 * 1024;

/// Bytes the config loader holds while it runs: the file buffer (the largest file, one
/// byte more so an oversized file is seen, and the parser's sentinel) and the parse
/// scratch. Reason: counted in the memory table; src/config.zig checks it matches.
pub const config_load_bytes_max: u64 = config_file_size_max + 2 + config_parse_scratch_size_max;

/// Longest local socket path, in bytes. Reason: Linux's `sun_path` holds 108 bytes,
/// including the NUL that ends the path.
pub const config_socket_path_max: u32 = 107;

/// Longest path of the config file itself, in bytes, as the server's one command-line
/// argument. Reason: Linux's `PATH_MAX` is 4096 bytes including the NUL that ends a path, so
/// no longer path can be opened, and the bound caps the scan for the argument's end.
pub const config_file_path_max: u32 = 4095;

/// Characters the config may name as the first admins (src/admin/root.zig). Reason: an
/// install starts with a handful of leaders; 16 covers every director of a coalition's
/// founding corporations and bounds the check run on each admin request.
pub const admin_first_admins_max: u32 = 16;

/// Pages the admin menu may list (src/admin/root.zig). Reason: the admin space's roadmap
/// names about a dozen pages; 32 leaves room and bounds the menu's buffer.
pub const admin_pages_max: u32 = 32;

/// Days ahead the do-not-kick list looks for a leave starting (src/admin/leave_list.zig).
/// Reason: leadership's decision of 2026-12-22, two weeks: enough to plan a kick round
/// around people about to go.
pub const admin_leave_days_ahead: u32 = 14;

/// Rows the do-not-kick list shows at most (src/admin/leave_list.zig); past them the page
/// says how many more there are. Reason: each row is a name and a note escaped at their
/// longest, about 1.8 KiB, so 128 rows fit the characters page's buffer with room; a
/// coalition rarely has more members leaving in the same fortnight.
pub const admin_leave_rows_max: u32 = 128;

/// Rows one page of the inactivity list shows (src/admin/inactivity.zig); later pages
/// reach the rest. Reason: leadership's decision of 2026-12-24; 100 rows with a name and a
/// corporation escaped at their longest come to under 180 KiB, inside the characters
/// page's buffer.
pub const admin_inactive_rows_max: u32 = 100;

/// Days after a check-in email before the same person can be sent another
/// (src/admin/checkin.zig). Reason: leadership's decision of 2026-12-24, two weeks.
pub const admin_checkin_days: u32 = 14;

/// Check-in emails one leader may send in a UTC day (src/admin/checkin.zig). Reason:
/// leadership's decision of 2026-12-24; a page of the inactivity list is 100 people.
pub const admin_checkins_daily_max: u32 = 100;

/// Names the availability overview lists for one hour at most (src/admin/availability.zig);
/// past them the page says how many more play then. Reason: 256 names escaped at their
/// longest come to under 100 KiB, and a longer list is no help to someone reading it.
pub const admin_availability_names_max: u32 = 256;

/// Rows the pilot's groups page lists (src/live/group_list.zig): joinable groups a page, and
/// the oldest requests waiting on groups the pilot leads. Reason: leadership's decision of
/// 2026-12-22 for the joinable groups; the requests take the same, as the admin pages do.
pub const groups_page_rows_max: u32 = 64;

/// Rows one page of the groups admin pages lists (src/admin/group_reads.zig): groups,
/// one group's members, or waiting requests; older and newer links reach the rest.
/// Reason: leadership's decision of 2026-12-22; 64 requests at their longest come to
/// under 24 KiB, inside one admin view's copy.
pub const admin_group_rows_max: u32 = 64;

/// Admin page views the login routes hold at once (src/live/login.zig): one per audit entry
/// being written or admin page being read from Postgres or written out. Reason: only
/// leadership opens these pages, a handful at a time; 4 covers them, and one past them is
/// answered 503 at once.
pub const admin_views_max: u32 = 4;

/// The login routes' copy of one admin page view: an audit entry's write, the do-not-kick
/// list's rows, the availability overview's counts, names and one time zone, or one
/// person's page. Reason: a person's page holds every character (256 of under 210 bytes,
/// with their labels) and every group (256 of under 80 bytes), under 76 KiB;
/// src/live/login.zig checks it at compile time.
pub const admin_view_size_max: u32 = 80 * 1024;

/// Fields in the config file. Reason: the file holds seventeen with email set up; 24
/// leaves room for later settings and bounds what the ZON parser is given.
pub const config_fields_max: u32 = 24;

/// Longest path of a file the config names (a secret, the CA bundle). Reason: the paths
/// the units mount are under 64 bytes; 255 leaves room and keeps each copy in the config
/// small.
pub const config_file_field_path_max: u32 = 255;

/// read calls for the config file. Reason: a regular file of at most
/// `config_file_size_max` bytes reads whole in one or two calls; the bound leaves room for
/// signals and stops a file that keeps growing.
pub const config_read_attempts_max: u32 = 8;

/// Longest contents of /proc/sys/kernel/overflowuid that startup accepts, in bytes. Reason:
/// the file holds one user ID in decimal and a newline: 10 digits, the width of a 32-bit ID
/// (the largest accepted is 4294967294; 4294967295 means no user), plus the newline. The
/// kernel itself keeps the value at most 65535.
pub const overflow_uid_file_size_max: u32 = 11;

/// read calls for /proc/sys/kernel/overflowuid. Reason: the kernel hands over the whole
/// value in one call; the bound leaves room for a few signals, each costing a call, and
/// stops a source that never ends. Running out refuses the start.
pub const overflow_uid_read_attempts_max: u32 = 4;

// ---- Importer and services -----------------------------------------------------------

/// Largest single record in an Alliance Auth export. Reason: the importer streams the
/// export one record at a time through a fixed buffer.
pub const import_record_size_max: u32 = 1024 * 1024;

/// Changes sent to Mumble or XMPP in one batch. Reason: batching over per-item work, with
/// a bound on each batch.
pub const service_sync_batch_max: u32 = 256;

// ---- Taxes, audits and SRP -----------------------------------------------------------

/// Ore types with their own tax rate. Reason: EVE has a few hundred ore and moon ore
/// variants. Provisional.
pub const ore_types_max: u32 = 512;

/// SRP programs (alliance and corporation). Reason: one per alliance and corporation
/// that runs SRP, with headroom.
pub const srp_programs_max: u32 = 64;

/// Doctrines. Reason: coalitions keep tens of active doctrines.
pub const doctrines_max: u32 = 256;

/// Skill requirements in one doctrine skill set. Reason: a fit needs at most a few
/// hundred skills.
pub const doctrine_skills_max: u32 = 512;

// ---- I/O boundary --------------------------------------------------------------------

/// Operations submitted to the I/O boundary and not yet completed. Reason: bounds the
/// in-flight table, as an io_uring queue depth does, so a submission past it fails with
/// `error.QueueFull` instead of growing anything. It is also the real ring's submission
/// queue depth, so it must be a power of two of at most 32,768. Sized against the connection
/// table: a client connection is half-duplex, with one receive or one send in flight at a
/// time, and a pool connection keeps a receive armed beside its send, so
/// `connection_table_size_max` operations plus one more per reserved entry cover every
/// entry, and the cancels (`io_cancels_in_flight_max`) and accepts (`accepts_in_flight_max`)
/// kept in flight come on top, checked at compile time (`ringCovers`). 4,096 + 2 × 24 + 64 +
/// 1 needs the next power of two, 8,192; the rest is room for statements.
pub const io_operations_in_flight_max: u32 = 8192;

/// Bytes the real I/O type's io_uring ring and in-flight table may take: the ring mapping
/// (header, completion entries, submission index) and the submission entries, each in whole
/// pages, plus the type itself with its slots. Reason: about 1.0 MiB at 8,192 operations,
/// whether pages are 4 KiB or 64 KiB, so 1.5 MiB holds the worst case with room to spare.
/// `io.real` checks its worst-case estimate against this at compile time, and the kernel's
/// mapping at startup. Kernels before 5.12 count the ring against the locked-memory limit
/// (RLIMIT_MEMLOCK, often 64 KiB by default there), so on those the limit must be raised
/// or the ring's setup fails with `error.RingResources`.
pub const io_ring_size_max: u64 = 1536 * 1024;

/// Random bytes one call to the I/O boundary may draw. Reason: the largest draw is a 32-byte
/// key; token nonces are 24 bytes.
pub const io_random_bytes_max: u32 = 64;

/// getrandom calls one draw of random bytes may make. Reason: a draw of at most
/// `io_random_bytes_max` bytes is normally whole in one call; a signal or a short read costs
/// a retry, and the bound stops a signal storm from spinning the event loop.
pub const io_random_attempts_max: u32 = 8;

/// How long the server waits, after an accept completes with `error.Backpressure`, before it
/// submits the next accept. Reason: Backpressure mostly means the system is short of
/// descriptors or memory, which come back only as other connections close or requests
/// finish, so an accept submitted again at once fails the same way and spins the event
/// loop. 100 ms caps the retries at ten a second. A client queued on the listener has
/// already connected, so it waits on nginx's proxy read timeout (60 s by default), far
/// longer. An interrupted accept, a would-block and an errno accept(2) doesn't document are
/// Backpressure too and wait as well: io_uring rarely returns the first two, and the third
/// is counted as a missing case. Each Backpressure starts the wait again. The real I/O type
/// and the simulator refuse an accept submitted sooner with `error.AcceptTooSoon`.
/// Provisional: the server loop (roadmap core 3) confirms it.
pub const io_accept_backpressure_wait_ns: u64 = 100 * 1_000_000;

/// The least time between two log lines about connections refused because someone other
/// than the proxy's user made them. Reason: each refusal is cheap for whoever connects, so
/// a line per refusal would let any local process that may reach the socket flood the log;
/// the first refusal is logged at once and later ones are summed into one line at most
/// every 10 s, which names the count and the latest stranger. A line also comes at the
/// first refusal after a quiet interval, so a single stranger is never hidden.
pub const io_peer_refusal_log_interval_ns: u64 = 10 * 1_000_000_000;

/// The least time between two log lines about requests whose X-Real-IP named no single
/// address, so the server answered them as the proxy's own (src/live/client_ip.zig).
/// Reason: nginx always sets the field to one address, so a fallback means a
/// misconfigured proxy, and one per request would flood the log; the first is logged at
/// once and later ones are summed into one line at most every 10 s, as for refused peers.
pub const client_ip_fallback_log_interval_ns: u64 = 10 * 1_000_000_000;

/// Failed drops one connection may have over its life, counted on its entry, before the I/O
/// type stops trying and refuses every further drop of it with `error.DropsExhausted`. A
/// drop fails only on an errno shutdown(2) doesn't document, a fact about the kernel this
/// code didn't know, and the sends stuck on that connection stay pending. Reason: the server
/// loop drops a stuck connection again at each of its write deadlines, so four attempts ride
/// out a failure that clears within a few deadlines, while a socket that keeps failing costs
/// at most four system calls, not one per deadline for as long as it stays open. Past the
/// bound the caller cancels the connection's operations instead (a cancel in the I/O
/// contract), which frees their slots. Provisional: the server loop confirms it.
pub const io_drop_attempts_max: u32 = 4;

/// Cancels the server keeps in flight at once (roadmap core 3b). Reason: a cancel frees
/// only a connection whose drops ran out (`io_drop_attempts_max`), which takes an errno
/// shutdown(2) doesn't document, so cancels are rare; a share of 64 costs 64 slots rather
/// than one per connection, and a burst of such connections still clears in a few ticks.
/// A cancel past it is refused with `error.CancelsFull` and goes again on the next tick,
/// which loses nothing: the connection's stuck operations keep their slots until the cancel
/// goes in. The ring is sized to hold this many beside a receive or a send for every
/// connection (`ringCovers`), and these slots are held back from every other kind
/// (`io_shared_in_flight_max`), so stuck sends and receives can't keep a cancel out.
/// Provisional: the server loop confirms it.
pub const io_cancels_in_flight_max: u32 = 64;

/// Connections the kernel queues on the local listener before the server accepts them.
/// Reason: nginx is the only client and opens a few connections per worker, so a queue of
/// 512 rides out a burst between two accepts; Linux caps it at `net.core.somaxconn`
/// (4,096 by default), so asking for more than that buys nothing. Provisional: the server
/// loop (roadmap core 3) confirms it under load.
pub const listener_backlog: u32 = 512;

/// bind calls opening the local listener may take. Reason: the first bind finds the path
/// free, or finds a socket a server that stopped left behind; the second runs after that
/// stale socket is removed. A path still taken after that is a process binding it without
/// the path's lock, and startup refuses rather than retrying.
pub const listener_bind_attempts_max: u32 = 2;

/// Permission bits of the local listener's socket file. Reason: connecting to a Unix socket
/// needs write permission on the file, so the server's user and its group may connect and
/// nobody else; nginx connects through the group the pod's units give it. The socket file
/// is created with exactly these bits, whatever the process umask, and refused if it ends
/// up with any other. Provisional: the nginx unit (roadmap core 48) confirms it.
pub const listener_socket_mode: u32 = 0o660;

// ---- Open files ----------------------------------------------------------------------

/// Accepts the server keeps in flight at once. Reason: each accept's completion already
/// holds a new socket the kernel opened, before the table is asked for an entry, so every
/// accept in flight needs a descriptor of its own; one at a time is enough for nginx, the
/// only client. The real I/O type and the simulator stop the process on an accept submitted
/// past it, so a loop that keeps more fails in simulation first. Provisional: the server
/// loop confirms it under load.
pub const accepts_in_flight_max: u32 = 1;

/// Outgoing TCP connects the I/O types keep in flight at once. Reason: only the Valkey and
/// Postgres pools connect, each at most once per slot at a time, so their two sizes cover
/// every connect. Each connect holds a socket of its own from submit until it completes,
/// counted in `descriptors_besides_connections`; once connected, the socket takes an entry
/// in the connection table like an accepted one. The real I/O types and the simulator stop
/// the process on a connect submitted past it, as for accepts.
pub const io_connects_in_flight_max: u32 = valkey_connections_max + postgres_connections_max;

/// Connection table entries kept for the Valkey and Postgres pools' connections: an accept
/// is refused with `error.TableFull` once only these are free, while a connect may take any
/// free entry. Reason: client load can then never lock the pools out of the table, and
/// clients keep their whole `connections_max`. One per pool connection, so every pool
/// connection always finds an entry.
pub const connection_table_reserved: u32 = io_connects_in_flight_max;

/// The largest connection table: the most client connections plus the entries kept for the
/// pools. Every table-sized buffer (the entries, the server loop's state and request
/// buffers) is sized from this.
pub const connection_table_size_max: u32 = http_connections_max + connection_table_reserved;

/// Longest deadline a connect may carry, in nanoseconds. Reason: Valkey and Postgres sit in
/// the same pod, where a connect answers in well under a millisecond; ten seconds covers a
/// host under load, and a dead address costs at most this, not the kernel's two minutes of
/// SYN retries.
pub const io_connect_timeout_max_ns: u64 = 10 * std.time.ns_per_s;

/// Operations in flight that may be anything but accepts and cancels (sends, receives and
/// statements): the I/O operations less the slots kept for accepts and for cancels.
/// Reason: a client that stops reading leaves its send pending until the connection is
/// dropped, and enough such clients, or receives and statements piling up, could
/// otherwise hold every slot, so that no accept could be submitted for anyone, and no
/// cancel could free a connection whose drops ran out. With `accepts_in_flight_max` slots
/// kept back for accepts and `io_cancels_in_flight_max` for cancels, the server still
/// accepts and cancels while all of them are stuck. The real I/O type refuses any
/// operation of these kinds past this with `error.SlotsKeptForAccepts`, and so does the
/// simulator.
pub const io_shared_in_flight_max: u32 = io_operations_in_flight_max - accepts_in_flight_max -
    io_cancels_in_flight_max;

/// File descriptors the server holds open besides its connections' sockets, at most, at
/// any one moment:
///   3  standard input, output and error (startup closes every other inherited one);
///   1  the config file, open only while it is read;
///   1  the io_uring ring;
///   1  the local listener's socket;
///   1  the listener's lock file, held until the listener closes;
///   1  the signalfd the stop signals are read from (src/main.zig);
///   1  the connection a stop makes to its own listener to end the accept in flight, open
///      only for that one connect;
///   `accepts_in_flight_max`  the new socket each accept in flight completes with, which a
///      full connection table closes at once.
///   `io_connects_in_flight_max`  the socket each outgoing connect in flight holds until it
///      completes; a connected one then takes a table entry, and a failed one is closed.
///   4  the outgoing pool's two pipes, both ends of each (src/net/pool.zig);
///   2 * `outgoing_workers_max`  each worker's TLS socket and, while it looks up a host,
///      the DNS socket or resolver file std's lookup opens beside it.
/// A released connection's socket is closed before the next accept is submitted, so it
/// needs no line of its own. Reason: the server refuses to start unless the open-file
/// limit covers every connection the config allows plus these, so an accept never fails
/// for want of a descriptor while the table has room. A component that holds descriptors
/// of its own (Postgres, Valkey, ESI) adds its line here in the change that opens them.
pub const descriptors_besides_connections: u32 = 3 + 1 + 1 + 1 + 1 + 1 + 1 + accepts_in_flight_max +
    io_connects_in_flight_max + 4 + 2 * outgoing_workers_max;

/// The open-file limit the largest config needs: one descriptor for each of
/// `http_connections_max` connections and the `connection_table_reserved` entries kept for
/// the pools, plus `descriptors_besides_connections`. Startup works out the need from the
/// config's own connection limit, which is at most this.
pub const descriptors_needed_max: u64 = @as(u64, connection_table_size_max) + descriptors_besides_connections;

// ---- Memory --------------------------------------------------------------------------

/// Total memory the process may take at startup. Reason: fits a small virtual server
/// with room for Postgres and Valkey beside it. Provisional.
pub const memory_budget_bytes: u64 = 1024 * 1024 * 1024;

/// One kind of buffer allocated at startup: `count` buffers of `size` bytes each.
pub const MemoryRow = struct {
    name: []const u8,
    count: u64,
    size: u64,
};

/// Rows the memory table may hold. Reason: bounds the loop that adds it up; one row per
/// kind of startup buffer leaves plenty of room.
pub const memory_table_rows_max: u32 = 64;

/// Every buffer sized from the limits above. The comptime block after the limits adds it up
/// and fails the build when the total exceeds `memory_budget_bytes`. Startup buffers not yet
/// built are not rows yet: the slice that adds one (lookup tables in roadmap core 33 and
/// core 38) adds its row here in the same change. The
/// table counts memory sized at startup (heap buffers, and the io_uring ring the kernel maps
/// for the real I/O type, with its in-flight slots), not stacks or the program itself.
pub const memory_table = [_]MemoryRow{
    .{
        .name = "Connection table entry and free-index slot, one per entry",
        .count = connection_table_size_max,
        .size = http_connection_entry_size_max,
    },
    .{
        .name = "HTTP request buffer, one per table entry",
        .count = connection_table_size_max,
        .size = http_request_size_max,
    },
    .{
        .name = "HTTP response buffer pool",
        .count = http_response_buffers_max,
        .size = http_response_size_max,
    },
    .{
        .name = "Server loop state, one per table entry",
        .count = connection_table_size_max,
        .size = server_connection_state_size_max,
    },
    .{
        .name = "Server loop free-buffer stack, one slot per response buffer",
        .count = http_response_buffers_max,
        .size = @sizeOf(u16),
    },
    .{
        .name = "Server loop queue of connections waiting for a response buffer, one slot per table entry",
        .count = connection_table_size_max,
        .size = @sizeOf(u16),
    },
    .{
        .name = "Websocket send buffer, one per websocket",
        .count = websocket_connections_max,
        .size = websocket_message_size_max,
    },
    .{
        .name = "Live event backlog",
        .count = 1,
        .size = live_events_backlog_bytes_max,
    },
    .{
        .name = "ESI response buffer, one per request out",
        .count = esi_requests_out_max,
        .size = esi_response_size_max,
    },
    .{
        .name = "ESI request buffer, one per request out",
        .count = esi_requests_out_max,
        .size = esi_request_size_max,
    },
    .{
        .name = "ESI queue entry's token, ETag and affiliation copies",
        .count = esi_queue_open_max + esi_requests_out_max,
        .size = esi_access_token_size_max + esi_etag_size_max + esi_affiliation_ids_max * @sizeOf(u32),
    },
    .{
        .name = "ESI rate-limit buckets",
        .count = esi_rate_limit_buckets_max,
        .size = esi_rate_limit_bucket_size,
    },
    .{
        .name = "Outgoing TLS buffers, four per worker",
        .count = outgoing_workers_max * 4,
        .size = outgoing_tls_buffer_size,
    },
    .{
        .name = "Mail request and reply, one each per mail request in flight",
        .count = mail_requests_max,
        .size = mail_request_size_max + mail_reply_size_max,
    },
    .{
        .name = "System CA bundle, read once for the outgoing workers",
        .count = 1,
        .size = outgoing_ca_bundle_bytes_max,
    },
    .{
        .name = "Login routes' waiting request, one per table entry",
        .count = connection_table_size_max,
        .size = login_wait_size_max,
    },
    .{
        .name = "Login routes' copy of a Valkey command, one per command the driver holds",
        .count = valkey_commands_max,
        .size = login_command_size_max,
    },
    .{
        .name = "Login routes' copy of a link job, one per job held",
        .count = login_links_max,
        .size = login_link_size_max,
    },
    .{
        .name = "Login routes' copy of a character list, one per list held",
        .count = login_lists_max,
        .size = login_list_size_max,
    },
    .{
        .name = "Login routes' copy of a main choice or removal, one per choice held",
        .count = login_choices_max,
        .size = login_choice_size_max,
    },
    .{
        .name = "Login routes' copy of an account settings job, one per job held",
        .count = login_accounts_max,
        .size = login_account_size_max,
    },
    .{
        .name = "Login routes' copy of a groups page job, one per job held",
        .count = login_groups_max,
        .size = login_group_size_max,
    },
    .{
        .name = "Login routes' copy of a My characters page job, one per job held",
        .count = login_mines_max,
        .size = login_mine_size_max,
    },
    .{
        .name = "Login routes' copy of an inventory page job, one per job held",
        .count = login_inventories_max,
        .size = login_inventory_size_max,
    },
    .{
        .name = "Login routes' copy of a planets page job, one per job held",
        .count = login_colonies_max,
        .size = login_colonies_size_max,
    },
    .{
        .name = "Login routes' copy of a mercenary dens page job, one per job held",
        .count = login_dens_max,
        .size = login_dens_size_max,
    },
    .{
        .name = "Login routes' copy of a fleets page job, one per job held",
        .count = login_fleets_max,
        .size = login_fleets_size_max,
    },
    .{
        .name = "Login routes' copy of a shopping lists job, one per job held",
        .count = login_shopping_max,
        .size = login_shopping_size_max,
    },
    .{
        .name = "Login routes' copy of a stockpiles job, one per job held",
        .count = login_stockpiles_max,
        .size = login_stockpiles_size_max,
    },
    .{
        .name = "Login routes' copy of a contracts or projects page job, one per job held",
        .count = login_contracts_max,
        .size = login_contracts_size_max,
    },
    .{
        .name = "Login routes' copy of an industry overview job, one per job held",
        .count = login_industry_max,
        .size = login_industry_size_max,
    },
    .{
        .name = "Login routes' copy of a Build page job, one per job held",
        .count = login_builds_max,
        .size = login_build_size_max,
    },
    .{
        .name = "The industry chain planner",
        .count = 1,
        .size = industry_planner_size_max,
    },
    .{
        .name = "The industry book's two copies",
        .count = 2,
        .size = industry_book_size_max,
    },
    .{
        .name = "Login routes' copy of a notifications page job, one per job held",
        .count = login_notes_max,
        .size = login_note_size_max,
    },
    .{
        .name = "Login routes' copy of a setup checklist read, one per read held",
        .count = login_setups_max,
        .size = login_setup_size_max,
    },
    .{
        .name = "Login routes' copy of a list of what needs the pilot, one per read held",
        .count = login_today_max,
        .size = login_today_size_max,
    },
    .{
        .name = "Login routes' copy of a contact email job, one per job held",
        .count = login_contacts_max,
        .size = login_contact_size_max,
    },
    .{
        .name = "Login routes' copy of an admin page view, one per view held",
        .count = admin_views_max,
        .size = admin_view_size_max,
    },
    .{
        .name = "Login routes' characters page buffer, which the account page shares",
        .count = 1,
        .size = login_characters_page_size_max,
    },
    .{
        .name = "Token exchange request and reply, one per exchange in flight",
        .count = sso_exchanges_max,
        .size = sso_exchange_request_size_max + sso_token_reply_size_max,
    },
    .{
        .name = "EVE signing key set reply buffer",
        .count = 1,
        .size = sso_keys_reply_size_max,
    },
    .{
        .name = "Postgres receive buffer, one per connection",
        .count = postgres_connections_max,
        .size = postgres_message_size_max,
    },
    .{
        .name = "Postgres send buffer, one per connection",
        .count = postgres_connections_max,
        .size = postgres_send_size_max,
    },
    .{
        .name = "Valkey reply buffer, one per connection",
        .count = valkey_connections_max,
        .size = valkey_message_size_max,
    },
    .{
        .name = "Valkey command buffer, one per connection",
        .count = valkey_connections_max,
        .size = valkey_message_size_max,
    },
    .{
        .name = "io_uring ring and in-flight table of the real I/O type",
        .count = 1,
        .size = io_ring_size_max,
    },
    .{
        .name = "Config file buffer and parse scratch, freed before the server runs",
        .count = 1,
        .size = config_load_bytes_max,
    },
    .{
        .name = "Importer record buffer",
        .count = 1,
        .size = import_record_size_max,
    },
};

/// Adds up count times size over `table`. Returns `error.Overflow` instead of wrapping, so a
/// table too large to add up fails the build instead of passing it.
pub fn memoryTableBytes(table: []const MemoryRow) error{Overflow}!u64 {
    assert(table.len > 0);
    assert(table.len <= memory_table_rows_max);
    var total: u64 = 0;
    for (table) |row| {
        assert(row.count > 0);
        assert(row.size > 0);
        const row_bytes = @mulWithOverflow(row.count, row.size);
        if (row_bytes[1] != 0) return error.Overflow;
        const sum = @addWithOverflow(total, row_bytes[0]);
        if (sum[1] != 0) return error.Overflow;
        total = sum[0];
        assert(total >= row_bytes[0]);
    }
    // Every row adds at least one byte.
    assert(total >= table.len);
    return total;
}

/// Whether the buffers in `table` fit in `budget` bytes. A table too large to add up does
/// not fit.
pub fn memoryTableFits(table: []const MemoryRow, budget: u64) bool {
    assert(table.len > 0);
    assert(budget > 0);
    const total = memoryTableBytes(table) catch |err| switch (err) {
        error.Overflow => return false,
    };
    assert(total > 0);
    return total <= budget;
}

/// Whether a ring of `operations` slots holds a receive or a send for each of `connections`
/// connections (each is half-duplex, so one at a time), plus `cancels` cancels and
/// `accepts` accepts in flight. Counts in u64, so no sum of u32 limits can wrap.
pub fn ringCovers(operations: u32, connections: u32, cancels: u32, accepts: u32) bool {
    assert(operations > 0);
    assert(connections > 0);
    const needed: u64 = @as(u64, connections) + cancels + accepts;
    return operations >= needed;
}

// ---- Simulation and fuzzing ----------------------------------------------------------

/// Simulated time per tick, in nanoseconds. Reason: 10 ms is finer than any timeout.
pub const tick_ns: u64 = 10 * 1_000_000;

/// Ticks in one simulation run. Reason: about 16 simulated minutes per seed keeps a CI
/// run short; longer soaks run many seeds.
pub const sim_ticks_max: u32 = 100_000;

/// Highest fault rate the simulator injects, in percent. Reason: above this, runs test
/// only the failure path.
pub const sim_fault_percent_max: u8 = 50;

/// Longest delay, in ticks, before the simulator completes an operation. Reason: 16 ticks is
/// 160 ms, a slow peer or a slow query; delays drawn up to this reorder completions, and
/// longer stalls are modeled as faults.
pub const sim_completion_delay_ticks_max: u32 = 16;

/// Iterations in one fuzz run. Reason: bounded so a CI run finishes in seconds.
pub const fuzz_iterations_max: u32 = 100_000;

comptime {
    assert(mail_requests_max >= 1 and mail_requests_max < outgoing_workers_max);
    // ESI leaves a pool slot for the key fetch, mail and logins.
    assert(esi_requests_out_max + mail_requests_max + 1 < outgoing_requests_max);
    assert(alert_hook_requests_max >= 1 and alert_hook_requests_max <= outgoing_side_requests_max);
    assert(mail_requests_max <= outgoing_side_requests_max and outgoing_side_requests_max < outgoing_workers_max);
    assert(esi_requests_out_max + mail_requests_max + alert_hook_requests_max + 1 < outgoing_requests_max);
    assert(alert_hook_lease_s * 1000 > 2 * outgoing_request_timeout_ms);
    assert(alert_hook_people_max == alert_hook_requests_max);
    assert(esi_requests_out_max <= esi_queue_open_max);
    assert(esi_page_reads_out_max >= 1 and esi_page_reads_out_max <= esi_requests_out_max);
    assert(esi_expires_default_s <= esi_expires_ahead_max_s);
    assert(esi_live_deadline_ns < esi_background_deadline_ns);
    assert(esi_live_streak_max >= 1);
    assert(affiliation_due_s < affiliation_retry_s);
    assert(character_reads_running_max < esi_requests_out_max);
    assert(character_reads_waiting_max >= character_reads_running_max);
    assert(character_read_fast_gap_s < character_read_slow_gap_s);
    assert(affiliation_sweep_interval_ns < affiliation_failure_wait_ns);
    assert(names_ids_max <= esi_affiliation_ids_max);
    assert(inventory_names_ids_max <= esi_affiliation_ids_max and inventory_names_ids_max * 2 <= esi_affiliation_ids_max);
    assert(inventory_pages_max <= esi_pages_max and inventory_read_gap_s > character_read_slow_gap_s);
    assert(names_retry_s < names_due_s);
    assert(names_sweep_interval_ns < names_failure_wait_ns);
    assert(names_requests_max >= 1 + 2 * std.math.log2_int_ceil(u32, names_ids_max));
    assert(eve_name_size_max <= std.math.maxInt(u8));
    // A batch must be able to split down to one ID: 1 + 2 * ceil(log2(ids_max)).
    assert(affiliation_requests_max >= 1 + 2 * std.math.log2_int_ceil(u32, esi_affiliation_ids_max));
    assert(esi_queue_open_max + esi_requests_out_max <= std.math.maxInt(u16));
    assert(mail_daily_default >= 1 and mail_daily_default <= mail_daily_limit);
    assert(mail_message_size_max <= std.math.maxInt(u16));
    assert(mail_text_size_max <= std.math.maxInt(u16));
    assert(characters_max >= users_max);
    assert(characters_per_user_max <= characters_max);
    assert(groups_per_user_max <= groups_max);
    assert(websocket_connections_max <= http_connections_max);
    // The smallest header line is "a:" plus CRLF, 4 bytes, so a full header table must fit.
    assert(http_headers_max * 4 < http_request_size_max);
    assert(websocket_message_size_max <= http_response_size_max);
    assert(http_response_headers_max > 0);
    // The head room is a small part of a buffer, so a page keeps nearly all of it.
    assert(http_response_head_room > 0);
    assert(http_response_head_room <= http_response_size_max / 64);
    assert(esi_error_limit_floor > 0);
    assert(esi_retries_max > 0);
    assert(esi_rate_limit_groups_max < esi_rate_limit_buckets_max);
    assert(esi_rate_limit_buckets_max <= std.math.maxInt(u16) / 2);
    assert(sim_fault_percent_max < 100);
    assert(tick_ns > 0);
    assert(http_response_buffers_max > 0);
    assert(http_response_buffers_max <= http_connections_max);
    assert(http_connection_entry_size_max > 0);
    assert(http_requests_per_connection_max > 0);
    // A connection's deadlines run in order of length: a request in flight gets less time
    // than a connection waiting for its next one.
    assert(http_read_timeout_ns > 0 and http_read_timeout_ns <= http_write_timeout_ns);
    assert(http_write_timeout_ns <= http_idle_timeout_ns);
    // A Postgres deadline is a whole number of simulated ticks, and a query gets less time
    // than a login.
    assert(postgres_query_timeout_ns % tick_ns == 0 and postgres_login_timeout_ns % tick_ns == 0);
    assert(postgres_query_timeout_ns > 0 and postgres_query_timeout_ns <= postgres_login_timeout_ns);
    // The waits are whole ticks too, a login fits a connect's longest deadline, and startup
    // waits for its migration through several logins and waits.
    assert(postgres_retry_wait_ns % tick_ns == 0 and postgres_connection_wait_ns % tick_ns == 0);
    assert(postgres_login_timeout_ns <= io_connect_timeout_max_ns);
    assert(postgres_migration_wait_ns > 2 * (postgres_login_timeout_ns + postgres_connection_wait_ns));
    assert(postgres_migration_timeout_ns % tick_ns == 0 and postgres_migration_timeout_ns >= postgres_query_timeout_ns);
    assert(postgres_migration_timeout_ns < postgres_migration_wait_ns);
    assert(postgres_schema_retry_ns % tick_ns == 0 and postgres_schema_retry_ns < postgres_migration_wait_ns);
    assert(postgres_jobs_max > 0 and postgres_send_size_max <= http_response_size_max);
    // A Valkey deadline is a whole number of simulated ticks, and a command gets less time
    // than a login.
    assert(valkey_command_timeout_ns % tick_ns == 0 and valkey_login_timeout_ns % tick_ns == 0);
    assert(valkey_command_timeout_ns > 0 and valkey_command_timeout_ns <= valkey_login_timeout_ns);
    // A wait for a connection is whole ticks too, and a login gets at most a connect's
    // longest deadline, so the connect under it never outlives the login.
    assert(valkey_connection_wait_ns > 0 and valkey_connection_wait_ns % tick_ns == 0);
    assert(valkey_login_timeout_ns <= io_connect_timeout_max_ns);
    assert(valkey_commands_max > 0);
    // One connection stays for pub/sub, so commands get at least one of their own.
    assert(valkey_connections_max >= 2);
    assert(valkey_expiry_seconds_max > 0);
    // Sessions and waiting logins are Valkey keys, so their expiries are valid ones, and a
    // login waits far less time than the session it starts lasts.
    assert(session_lifetime_seconds > 0 and session_lifetime_seconds <= valkey_expiry_seconds_max);
    assert(login_wait_seconds > 0 and login_wait_seconds < session_lifetime_seconds);
    // A login request outlasts each of its steps, which end by themselves: five Valkey
    // commands, the token exchange and the link job's seven statements.
    assert(login_request_timeout_ns % tick_ns == 0);
    assert(login_request_timeout_ns > 5 * (valkey_connection_wait_ns + valkey_command_timeout_ns) +
        @as(u64, outgoing_request_timeout_ms) * std.time.ns_per_ms +
        postgres_connection_wait_ns + 7 * postgres_query_timeout_ns);
    assert(login_links_max > 0 and login_links_max <= postgres_jobs_max);
    assert(login_lists_max > 0 and login_choices_max > 0 and login_accounts_max > 0 and login_groups_max > 0);
    assert(login_links_max + login_lists_max + login_choices_max + login_accounts_max + admin_views_max + login_groups_max +
        login_contacts_max + login_mines_max + login_inventories_max + login_colonies_max + login_dens_max + login_fleets_max + login_shopping_max + login_stockpiles_max + login_contracts_max + login_industry_max + login_builds_max + login_notes_max + login_setups_max + login_today_max + 1 <= postgres_jobs_max);
    assert(login_characters_page_size_max + http_response_head_room <= http_response_size_max);
    assert(sso_exchanges_max > 0 and sso_exchanges_max < outgoing_workers_max);
    assert(outgoing_workers_max <= outgoing_requests_max);
    assert(sso_token_reply_size_max > sso_jwt_size_max);
    // Every exchange and every refresh can hold a request slot at once, beside the slot
    // kept for the signing key fetch.
    assert(token_refreshes_max > 0);
    assert(sso_exchanges_max + token_refreshes_max + 1 <= outgoing_requests_max);
    // The placeholder check keeps one bit per parameter in a u64, and shifts 1 by the count.
    assert(postgres_parameters_max > 0 and postgres_parameters_max < 64);
    assert(postgres_columns_max > 0);
    assert(server_completions_batch > 0 and server_completions_batch <= io_operations_in_flight_max);
    assert(http_response_buffers_max <= std.math.maxInt(u16));
    // The backlog holds at least one event of the largest size.
    assert(live_events_backlog_bytes_max >= websocket_message_size_max);
    assert(memory_table.len <= memory_table_rows_max);
    assert(io_operations_in_flight_max > 0);
    assert(std.math.isPowerOfTwo(io_operations_in_flight_max));
    assert(io_operations_in_flight_max <= 32_768);
    assert(io_random_bytes_max >= 32);
    // A token's length is kept in a u16, and the key file holds the current key and at
    // most one previous one.
    assert(token_size_max > 0 and token_size_max <= std.math.maxInt(u16));
    assert(token_keys_max >= 1 and token_keys_max <= 2);
    assert(io_random_attempts_max >= 2);
    assert(accepts_in_flight_max > 0 and accepts_in_flight_max <= io_operations_in_flight_max);
    // Keeping slots for accepts and cancels leaves at least one for every other operation.
    assert(io_shared_in_flight_max > 0);
    assert(io_cancels_in_flight_max > 0);
    // The share still holds a receive or a send for every entry of the largest table, and
    // a second operation for each pool connection.
    assert(io_shared_in_flight_max >= connection_table_size_max + connection_table_reserved);
    // fs.nr_open defaults to 1,048,576, and no hard open-file limit can pass it unless an
    // administrator raises that sysctl, so the largest config must fit below it.
    assert(descriptors_needed_max <= 1024 * 1024);
    // The simulator moves in whole ticks, so the wait after Backpressure must be whole
    // ticks, at least one. The accept workload sizes its phases from the wait (sim/).
    assert(io_accept_backpressure_wait_ns % tick_ns == 0);
    assert(io_accept_backpressure_wait_ns >= tick_ns);
    // A connection is tried at least twice before its drops are given up.
    assert(io_drop_attempts_max >= 2);
    // A simulated run must leave room to drain every delayed completion.
    assert(sim_completion_delay_ticks_max < sim_ticks_max);
}

// The ring holds an operation for every connection, the cancels and the accepts at once,
// so no connection waits for a slot another kind of work holds.
comptime {
    if (!ringCovers(io_operations_in_flight_max, connection_table_size_max + connection_table_reserved, io_cancels_in_flight_max, accepts_in_flight_max)) {
        @compileError("io_operations_in_flight_max: the ring can't hold an operation per connection plus the cancels and accepts");
    }
}

// The memory budget: the buffers in the memory table, added up, must fit.
comptime {
    if (!memoryTableFits(&memory_table, memory_budget_bytes)) {
        @compileError("memory_table: startup buffers exceed memory_budget_bytes");
    }
}

test "constants: limits are positive and consistent" {
    try std.testing.expect(users_max > 0);
    try std.testing.expect(characters_max >= users_max);
    try std.testing.expect(states_max > 0);
    try std.testing.expect(esi_requests_in_flight_max <= http_connections_max);
    try std.testing.expect(memory_budget_bytes >= esi_response_size_max);
    try std.testing.expect(outgoing_connect_timeout_ms < outgoing_request_timeout_ms);
    try std.testing.expect(outgoing_step_timeout_ms < outgoing_request_timeout_ms);
    try std.testing.expect(postgres_scram_iterations_max >= 4096);
    // A SASL message plus its type byte, length word and mechanism name fits one message.
    try std.testing.expect(postgres_scram_message_size_max + 64 < postgres_message_size_max);
}

test "constants: the memory table fits the budget" {
    const total = try memoryTableBytes(&memory_table);
    try std.testing.expect(total > 0);
    try std.testing.expect(total <= memory_budget_bytes);
    try std.testing.expect(memoryTableFits(&memory_table, memory_budget_bytes));
}

test "constants: memoryTableBytes adds count times size" {
    const table = [_]MemoryRow{
        .{ .name = "three of five", .count = 3, .size = 5 },
        .{ .name = "one of seven", .count = 1, .size = 7 },
    };
    try std.testing.expectEqual(@as(u64, 22), try memoryTableBytes(&table));
    try std.testing.expectEqual(@as(u64, 15), try memoryTableBytes(table[0..1]));
    const largest = [_]MemoryRow{
        .{ .name = "exactly the largest u64", .count = 1, .size = std.math.maxInt(u64) },
    };
    try std.testing.expectEqual(@as(u64, std.math.maxInt(u64)), try memoryTableBytes(&largest));
}

test "constants: memoryTableBytes reports overflow instead of wrapping" {
    const product = [_]MemoryRow{
        .{ .name = "count times size overflows", .count = std.math.maxInt(u64), .size = 2 },
    };
    try std.testing.expectError(error.Overflow, memoryTableBytes(&product));
    const sum = [_]MemoryRow{
        .{ .name = "largest row", .count = 1, .size = std.math.maxInt(u64) },
        .{ .name = "one more byte", .count = 1, .size = 1 },
    };
    try std.testing.expectError(error.Overflow, memoryTableBytes(&sum));
}

test "constants: ringCovers takes exactly enough slots and refuses one short" {
    const connections: u32 = connection_table_size_max;
    const cancels: u32 = io_cancels_in_flight_max;
    const accepts: u32 = accepts_in_flight_max;
    const needed: u32 = connections + cancels + accepts;
    try std.testing.expect(ringCovers(io_operations_in_flight_max, connections, cancels, accepts));
    // Exactly enough fits; one slot short fails, whichever of the three it is taken from.
    try std.testing.expect(ringCovers(needed, connections, cancels, accepts));
    try std.testing.expect(!ringCovers(needed - 1, connections, cancels, accepts));
    try std.testing.expect(!ringCovers(needed, connections + 1, cancels, accepts));
    try std.testing.expect(!ringCovers(needed, connections, cancels + 1, accepts));
    try std.testing.expect(!ringCovers(needed, connections, cancels, accepts + 1));
    // Half today's ring, the next power of two down, is too small for today's table.
    try std.testing.expect(!ringCovers(io_operations_in_flight_max / 2, connections, cancels, accepts));
    // The largest limits add up without wrapping.
    const top = std.math.maxInt(u32);
    try std.testing.expect(!ringCovers(top, top, 1, 0));
    try std.testing.expect(ringCovers(top, top - 2, 1, 1));
}

test "constants: memoryTableFits refuses one byte over the budget" {
    const table = [_]MemoryRow{
        .{ .name = "four of eight", .count = 4, .size = 8 },
        .{ .name = "one of three", .count = 1, .size = 3 },
    };
    try std.testing.expect(memoryTableFits(&table, 35));
    try std.testing.expect(memoryTableFits(&table, 37));
    try std.testing.expect(!memoryTableFits(&table, 34));
    const overflow = [_]MemoryRow{
        .{ .name = "count times size overflows", .count = std.math.maxInt(u64), .size = 2 },
    };
    try std.testing.expect(!memoryTableFits(&overflow, std.math.maxInt(u64)));
}

/// Test helper: the real memory table with `extra` appended, the shape a slice that adds a
/// startup buffer gives it.
fn memoryTableWith(
    comptime extra_len: u32,
    extra: [extra_len]MemoryRow,
) [memory_table.len + extra_len]MemoryRow {
    if (memory_table.len + extra_len > memory_table_rows_max) {
        @compileError("memoryTableWith: the table plus the extra rows exceeds memory_table_rows_max");
    }
    comptime assert(extra_len > 0);
    for (extra) |row| {
        assert(row.count > 0);
        assert(row.size > 0);
    }
    var table: [memory_table.len + extra_len]MemoryRow = undefined;
    @memcpy(table[0..memory_table.len], &memory_table);
    @memcpy(table[memory_table.len..], &extra);
    return table;
}

/// Test helper: the bytes left in `memory_budget_bytes` after the real memory table.
fn memoryTableRoomLeft() error{Overflow}!u64 {
    // The margin tests add up to a few KiB past the budget; this keeps those sums far from
    // the top of u64.
    comptime assert(memory_budget_bytes < std.math.maxInt(u64) / 2);
    const total = try memoryTableBytes(&memory_table);
    // Every row takes at least a byte, and the build refuses a table over the budget, so the
    // subtraction can't underflow and the room is below the whole budget.
    assert(total >= memory_table.len);
    assert(total <= memory_budget_bytes);
    const room = memory_budget_bytes - total;
    assert(room < memory_budget_bytes);
    return room;
}

test "constants: the real memory table plus a row of exactly the room left fits" {
    const room = try memoryTableRoomLeft();
    if (room == 0) {
        // No row fits when the table already fills the budget; the bare table is the margin.
        try std.testing.expect(memoryTableFits(&memory_table, memory_budget_bytes));
        return;
    }
    const table = memoryTableWith(1, .{
        .{ .name = "exactly the room left", .count = 1, .size = room },
    });
    try std.testing.expectEqual(memory_budget_bytes, try memoryTableBytes(&table));
    try std.testing.expect(memoryTableFits(&table, memory_budget_bytes));
}

test "constants: the real memory table plus a row one byte over the room left does not fit" {
    const room = try memoryTableRoomLeft();
    const table = memoryTableWith(1, .{
        .{ .name = "one byte more than the room left", .count = 1, .size = room + 1 },
    });
    try std.testing.expectEqual(memory_budget_bytes + 1, try memoryTableBytes(&table));
    try std.testing.expect(!memoryTableFits(&table, memory_budget_bytes));
}

test "constants: the real memory table at its margin with a row of one buffer per connection" {
    // A new row is usually count times size, so the margin is also checked through the
    // multiply, with a per-connection row: the largest buffers that fit, then one byte more in
    // each. The room left is 0.4 GiB today; the count drops to the room only when the room is
    // smaller than one byte per connection.
    const room = try memoryTableRoomLeft();
    if (room == 0) return;
    const count: u64 = @min(@as(u64, http_connections_max), room);
    const size = room / count;
    const remainder = room - count * size;
    try std.testing.expect(remainder < count);
    const largest = memoryTableWith(1, .{
        .{ .name = "the largest buffer per connection that fits", .count = count, .size = size },
    });
    try std.testing.expectEqual(memory_budget_bytes - remainder, try memoryTableBytes(&largest));
    try std.testing.expect(memoryTableFits(&largest, memory_budget_bytes));
    // One byte more in each buffer adds `count` bytes, more than the remainder, so it is over.
    const over = memoryTableWith(1, .{
        .{ .name = "one byte more per connection", .count = count, .size = size + 1 },
    });
    try std.testing.expectEqual(
        memory_budget_bytes - remainder + count,
        try memoryTableBytes(&over),
    );
    try std.testing.expect(!memoryTableFits(&over, memory_budget_bytes));
}

test "constants: the real memory table counts every planned buffer" {
    // Written out by hand from the limits, so a dropped or added row, or a row whose count or
    // size names a limit of a different value, fails here. Limits that share a value (several
    // are 1 MiB) can't be told apart by the total. A slice that adds a startup buffer adds its
    // row to the table and its term to this sum in the same change.
    const connections: u64 = connection_table_size_max;
    const expected: u64 = connections * http_connection_entry_size_max +
        connections * http_request_size_max +
        @as(u64, http_response_buffers_max) * http_response_size_max +
        connections * server_connection_state_size_max +
        @as(u64, http_response_buffers_max) * @sizeOf(u16) +
        connections * @sizeOf(u16) +
        @as(u64, websocket_connections_max) * websocket_message_size_max +
        live_events_backlog_bytes_max +
        @as(u64, esi_requests_out_max) * esi_response_size_max +
        @as(u64, esi_requests_out_max) * esi_request_size_max +
        @as(u64, esi_queue_open_max + esi_requests_out_max) * (esi_access_token_size_max + esi_etag_size_max + esi_affiliation_ids_max * @sizeOf(u32)) +
        @as(u64, esi_rate_limit_buckets_max) * esi_rate_limit_bucket_size +
        @as(u64, outgoing_workers_max) * 4 * outgoing_tls_buffer_size +
        @as(u64, mail_requests_max) * (mail_request_size_max + mail_reply_size_max) +
        outgoing_ca_bundle_bytes_max +
        connections * login_wait_size_max +
        @as(u64, valkey_commands_max) * login_command_size_max +
        @as(u64, login_links_max) * login_link_size_max +
        @as(u64, login_lists_max) * login_list_size_max +
        @as(u64, login_choices_max) * login_choice_size_max +
        @as(u64, login_accounts_max) * login_account_size_max +
        @as(u64, admin_views_max) * admin_view_size_max +
        @as(u64, login_groups_max) * login_group_size_max +
        @as(u64, login_mines_max) * login_mine_size_max +
        @as(u64, login_inventories_max) * login_inventory_size_max +
        @as(u64, login_colonies_max) * login_colonies_size_max +
        @as(u64, login_dens_max) * login_dens_size_max +
        @as(u64, login_fleets_max) * login_fleets_size_max +
        @as(u64, login_shopping_max) * login_shopping_size_max +
        @as(u64, login_stockpiles_max) * login_stockpiles_size_max +
        @as(u64, login_contracts_max) * login_contracts_size_max +
        @as(u64, login_industry_max) * login_industry_size_max +
        @as(u64, login_builds_max) * login_build_size_max +
        2 * @as(u64, industry_book_size_max) +
        industry_planner_size_max +
        @as(u64, login_notes_max) * login_note_size_max +
        @as(u64, login_contacts_max) * login_contact_size_max +
        @as(u64, login_setups_max) * login_setup_size_max +
        @as(u64, login_today_max) * login_today_size_max +
        login_characters_page_size_max +
        @as(u64, sso_exchanges_max) * (sso_exchange_request_size_max + sso_token_reply_size_max) +
        sso_keys_reply_size_max +
        @as(u64, postgres_connections_max) * postgres_message_size_max +
        @as(u64, postgres_connections_max) * postgres_send_size_max +
        @as(u64, valkey_connections_max) * valkey_message_size_max +
        @as(u64, valkey_connections_max) * valkey_message_size_max +
        io_ring_size_max +
        config_load_bytes_max +
        import_record_size_max;
    const rows: u32 = memory_table.len;
    try std.testing.expectEqual(@as(u32, 49), rows);
    try std.testing.expectEqual(expected, try memoryTableBytes(&memory_table));
}
