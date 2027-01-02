//! Login routes (roadmap core 18, part 1, and core 36, part 1): a pilot clicks, signs in
//! at EVE, comes back logged in, sees who logged in, and logs out.
//!
//! Job:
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
const esi_queue = @import("../esi/queue.zig");
const character_reads = @import("../esi/character_reads.zig");
const token_refresh = @import("../tokens/refresh.zig");
const authorize = @import("../sso/authorize.zig");
const scopes = @import("../sso/scopes.zig");
const keys = @import("../sso/keys.zig");
const jwt = @import("../sso/jwt.zig");
const token_endpoint = @import("../sso/token_endpoint.zig");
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
const unsubscribe = @import("../mail/unsubscribe.zig");
const mail_message = @import("../mail/message.zig");
const group_list = @import("group_list.zig");
const groups_page = @import("groups_page.zig");
const my_characters_page = @import("my_characters_page.zig");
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
const login_callback = @import("login_callback.zig");
const login_characters = @import("login_characters.zig");
const login_account = @import("login_account.zig");
const login_contact = @import("login_contact.zig");
const login_groups = @import("login_groups.zig");
const login_my_characters = @import("login_my_characters.zig");
const login_inventory = @import("login_inventory.zig");
const login_colonies = @import("login_colonies.zig");
const login_dens = @import("login_dens.zig");
const login_fleets = @import("login_fleets.zig");
const fleets_page = @import("fleets_page.zig");
const login_shopping = @import("login_shopping.zig");
const lists_page = @import("lists_page.zig");
const login_stockpiles = @import("login_stockpiles.zig");
const stockpiles_page = @import("stockpiles_page.zig");
const login_contracts = @import("login_contracts.zig");
const contracts_type = @import("../users/contracts.zig");
const login_industry = @import("login_industry.zig");
const login_today = @import("login_today.zig");
const login_build = @import("login_build.zig");
const build_address = @import("build_address.zig");
const planets_address = @import("planets_address.zig");
const planets_page = @import("planets_page.zig");
const inventory_type = @import("../users/inventory.zig");
const login_notifications = @import("login_notifications.zig");
const alert_kinds = @import("../alerts/kinds.zig");
const alert_hook = @import("../alerts/hook.zig");
const login_admin = @import("login_admin.zig");
const AccountHeld = login_account.AccountHeld;
const ViewHeld = login_admin.ViewHeld;
const Exchange = login_callback.Exchange;
const Held = login_callback.Held;
pub const Settings = login_callback.Settings;
pub const SettingsError = login_callback.SettingsError;
const page_size_max = login_callback.page_size_max;
const Choice = login_characters.Choice;
const characters_page_size_max = login_characters.characters_page_size_max;
const ContactHeld = login_contact.ContactHeld;
const login_setup = @import("login_setup.zig");
const SetupHeld = login_setup.SetupHeld;
const GroupHeld = login_groups.GroupHeld;
const MineHeld = login_my_characters.MineHeld;
const InventoryHeld = login_inventory.InventoryHeld;
const ColoniesHeld = login_colonies.ColoniesHeld;
const DensHeld = login_dens.DensHeld;
const FleetsHeld = login_fleets.FleetsHeld;
const ShoppingHeld = login_shopping.ShoppingHeld;
const StockpilesHeld = login_stockpiles.StockpilesHeld;
const ContractsHeld = login_contracts.ContractsHeld;
const IndustryHeld = login_industry.IndustryHeld;
const TodayHeld = login_today.TodayHeld;
const BuildHeld = login_build.BuildHeld;
pub const BookHook = login_build.BookHook;
const NoteHeld = login_notifications.NoteHeld;
pub const ReadsHook = login_my_characters.ReadsHook;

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
pub const mines_max = constants.login_mines_max;
pub const inventories_max = constants.login_inventories_max;
pub const colonies_max = constants.login_colonies_max;
pub const dens_max = constants.login_dens_max;
pub const fleets_max = constants.login_fleets_max;
pub const shopping_max = constants.login_shopping_max;
pub const stockpiles_max = constants.login_stockpiles_max;
pub const contracts_max = constants.login_contracts_max;
pub const industry_max = constants.login_industry_max;
pub const today_max = constants.login_today_max;
pub const builds_max = constants.login_builds_max;
pub const notes_max = constants.login_notes_max;
pub const contacts_max = constants.login_contacts_max;
pub const setups_max = constants.login_setups_max;
/// How long a link job may run on its connection: every statement it may send, each
/// within the query timeout, capped at the longest deadline the driver takes for one job.
/// Only a job of six or seven statements, each near its own timeout, can reach the cap;
/// one that slow is answered 503, and a retry finds the rows it wrote.
pub const link_timeout_ns = @min(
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
pub const features_path = "/characters/features";
pub const access_path = "/characters/access";
/// Where a thing's page and the industry overview post a goal to add to a training plan,
/// and the plan's buttons a level to take out of it.
pub const plan_add_path = "/training/add";
pub const plan_remove_path = "/training/remove";
/// "/my-characters/" and a character's ID at its longest.
const plan_location_size_max: u32 = "/my-characters/".len + 10;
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
/// The pilot's own characters as their read jobs stored them, and one of them
/// (my_characters_page.zig).
pub const my_characters_path = login_my_characters.path;
/// The contact email's forms (contact_page.zig), the page its link opens and where that
/// page's button posts, and the privacy page.
pub const set_contact_path = contact_page.set_path;
pub const remove_contact_path = contact_page.remove_path;
pub const confirm_page_path = contact_page.confirm_page_path;
pub const confirm_contact_path = contact_page.confirm_path;
pub const privacy_path = contact_page.privacy_path;
/// The email choices' form, and the link that turns a topic off (src/mail/unsubscribe.zig).
pub const choices_path = contact_page.choices_path;
pub const unsubscribe_path = unsubscribe.path;
/// How long a list job may run on its connection: its one statement.
const list_timeout_ns = constants.postgres_query_timeout_ns;
/// Where a wait's tag keeps its turn: above the 16 bits of its index.
const index_bits = 16;
pub const index_mask: u64 = std.math.maxInt(u16);
/// A tag never sets bit 63, which marks the ESI queue's pool tags (`esi_queue.tag_marker`).
const serial_max: u64 = std.math.maxInt(u47);

comptime {
    assert(((serial_max << index_bits) | index_mask) < esi_queue.tag_marker);
}

const basic_size_max = token_endpoint.basic_size_max;
const exchange_head = token_endpoint.head;
const exchange_fields = token_endpoint.fields;
pub const form_code = "grant_type=authorization_code&code=";
pub const form_verifier = "&code_verifier=";
/// The longest request: every value at its longest, and five digits of length.
pub const exchange_size_max = exchange_head.len + basic_size_max + exchange_fields.len + 5 + 4 +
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
    assert(@sizeOf(Listing) <= constants.login_list_size_max);
    assert(lists_max > 0 and lists_max <= std.math.maxInt(u8));
    assert(pages_buffer_size <= constants.login_characters_page_size_max);
    // So is the admin menu.
    assert(admin.menu_size_max <= characters_page_size_max);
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
    choose_features,
    remove_access,
    /// POST: a goal's skills go into a character's training plan.
    plan_add,
    /// POST: a level, and what needs it, leaves a character's training plan.
    plan_remove,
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
    set_choices,
    /// GET or HEAD opens the page; POST turns the topic off, with no login.
    unsubscribe,
    /// `/my-characters` and `/my-characters/<id>`.
    my_characters,
    /// `/inventory`.
    inventory,
    /// `/planets`: the colonies.
    colonies,
    /// `/dens`: the mercenary dens.
    dens,
    /// `/fleets`: a commander's fleet records.
    fleets,
    /// POST: one of the fleets page's forms.
    fleet_do,
    /// `/fleets/join?key=<hex>`: the button that counts a pilot in a fleet.
    fleet_join,
    /// `/lists`: a pilot's shopping lists.
    shopping_lists,
    /// `/lists/<id>`: one shopping list.
    shopping_list,
    /// POST: one of the lists pages' forms.
    shopping_do,
    /// `/stockpiles`: a pilot's stockpiles.
    stockpiles,
    /// `/stockpiles/<id>`: one stockpile.
    stockpile,
    /// POST: one of the stockpiles pages' forms.
    stockpile_do,
    /// `/contracts` and `/projects`.
    contracts,
    /// `/industry`: the industry overview.
    industry,
    /// `/build` and `/build/<type>`.
    build,
    /// `/planets/plan`.
    planets,
    /// `/notifications`, and its forms `/notifications/seen` and `/notifications/kinds`.
    notifications,
    notifications_seen,
    notifications_kinds,
    /// A form about the person's Discord webhook: set, test or remove.
    notifications_hook,
};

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
    /// `/my-characters`: its read in Postgres.
    mining,
    /// `/inventory`: its read in Postgres.
    reading_inventory,
    /// `/planets`: its read in Postgres.
    reading_colonies,
    reading_dens,
    reading_fleets,
    reading_shopping,
    reading_stockpiles,
    reading_contracts,
    reading_industry,
    /// `/`: the list of what needs the pilot, in Postgres.
    reading_today,
    /// `/build/<type>`: its read in Postgres.
    reading_build,
    /// `/notifications` or one of its forms: its statement in Postgres.
    noting,
    /// `/` and `/account`: the setup checklist's read in Postgres.
    checking,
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
    /// 303 to the character's My characters page: its training plan changed.
    see_plan,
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
    /// 200: the page an unsubscribe link opens, with its button.
    unsubscribe_page,
    /// 200: a My characters page, from the read the wait holds.
    mine_page,
    /// 200: the inventory page, from the read the wait holds.
    inventory_page,
    /// 200: the planets page, from the read the wait holds.
    colonies_page,
    dens_page,
    fleets_page,
    fleets_notice,
    fleet_join_page,
    shopping_page,
    shopping_notice,
    stockpiles_page,
    stockpiles_notice,
    contracts_page,
    industry_page,
    /// 200: the Build page, from the slot the wait holds.
    build_page,
    /// 200: the planet planners, from the book and the address alone.
    planets_page,
    /// 200: the notifications page, from the read the wait holds.
    notes_page,
    /// 303 to the notifications page, after one of its forms.
    see_notifications,
    /// 303 to the notifications page, saying the webhook pasted was refused.
    see_notifications_refused,
};

pub const Wait = struct {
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
    /// A login: the features whose scopes it asks EVE for (users/features.zig).
    features: u64 = 0,
    /// A login: every scope it asks EVE for, the features' and those a Grant keeps.
    asked: u64 = 0,
    /// The characters page: the list slot it holds once its job ended, until released.
    listing: ?u8 = null,
    /// A choice of main, a removal or a label: the character it names. A groups form that
    /// adds a person: the user the person read found.
    chosen: u64 = 0,
    /// A label: the label it sets, checked; empty clears it.
    label: users.label.Label = .{},
    /// A training plan's add: the goal it adds, checked. Its remove: the level it takes out.
    plan_ask: users.training.Ask = .{},
    plan_seed: users.training.Seed = .{ .skill = 0, .level = 0 },
    /// A training plan's form: where it goes next, "/my-characters/<id>".
    plan_location: [plan_location_size_max]u8 = undefined,
    plan_location_len: u8 = 0,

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
    /// Who hasn't been seen: the filter and page asked for.
    inactive_view: admin.inactivity.View = .{},
    /// A check-in form: the page of who hasn't been seen it was sent from, and whom.
    checkin_form: admin.checkin.Form = .{ .view = .{} },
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
    /// A My characters page: the slot it holds once its read ended, until released; the
    /// character a detail page names (0 for the list); the list's sort.
    mine: ?u8 = null,
    mine_character: u32 = 0,
    mine_sort: my_characters_page.Sort = .name,
    mine_descending: bool = false,
    /// The inventory page: the slot it holds once its read ended, until released; its
    /// question, and whether its search was refused.
    inventory: ?u8 = null,
    inventory_ask: inventory_type.Ask = .{},
    inventory_refused: bool = false,
    /// The planets page: the slot it holds once its read ended, until released.
    colonies: ?u8 = null,
    dens: ?u8 = null,
    /// The fleets page: the slot it holds once its read ended, until released.
    fleets: ?u8 = null,
    /// A fleets form, or a join link's key; what a form did, and a join's fleet name.
    fleet_form: fleets_page.Form = .{ .do = .remove_record },
    fleet_notice: fleets_page.Notice = .asked,
    fleet_name_len: u8 = 0,
    fleet_name: [fleets_page.name_size_max]u8 = undefined,
    /// A lists page or form: the slot it holds from a POST's start, or once its read
    /// ended, until released; and a list page's address.
    shopping: ?u8 = null,
    shopping_view: lists_page.View = .{ .list = 0, .hide_held = false },
    /// A stockpiles page or form: as `shopping`, and a stockpile page's address.
    stockpiles: ?u8 = null,
    stockpile_view: stockpiles_page.View = .{},
    /// The contracts or projects page: the slot it holds once its read ended, until
    /// released, and its question.
    contracts: ?u8 = null,
    contracts_ask: contracts_type.Ask = .{},
    industry: ?u8 = null,
    /// The home page: the list of what needs the pilot, once read, until released.
    today: ?u8 = null,
    /// The Build page: the slot it holds once it can be written, until released; its
    /// address.
    build: ?u8 = null,
    build_ask: build_address.Ask = .{},
    /// The planet planners' address.
    planets_ask: planets_address.Ask = .{},
    /// The notifications page: the slot it holds once its read ended, until released; a
    /// form's kinds chosen, or the newest alert to mark as read.
    note: ?u8 = null,
    alert_kinds: alert_kinds.Set = 0,
    /// The kinds chosen also by email, within `alert_kinds`.
    alert_emails: alert_kinds.Set = 0,
    /// The kinds chosen also to Discord, within `alert_kinds`.
    alert_discord: alert_kinds.Set = 0,
    /// A webhook form: what it does, and the webhook it sets, once read; and whether the
    /// page was opened after a refused one.
    alert_hook_change: alert_hook.Change = .test_post,
    alert_hook: alert_hook.Webhook = .{},
    alert_hook_refused: bool = false,
    alerts_up_to: i64 = 0,
    /// The groups page: the slot it holds once its read ended, until released.
    grouping: ?u8 = null,
    /// The account page: the contact slot it holds once its read ended, until released.
    contact_slot: ?u8 = null,
    /// The account page: the setup checklist's slot it holds once its read ended, until
    /// released.
    setup_slot: ?u8 = null,
    /// The home page: the setup checklist's items done and in all; 0 in all when it
    /// couldn't be read.
    setup_done: u8 = 0,
    setup_total: u8 = 0,
    /// The home page: alerts newer than the person's read mark, as the checklist read them.
    alerts_new: u8 = 0,
    /// A contact email form: the address it sets, once read.
    contact_address: contact_type.Address = .{},
    /// A confirmation, and the page its link opens: the token, once read.
    contact_token: [contact_type.token_length]u8 = @splat(0),
    /// What a contact email form or a confirmation came to.
    contact_notice: contact_page.Notice = .link_failed,
    /// The email choices a choices form saves, once read.
    contact_choices: contact_type.Choices = .{},
    /// The topic an unsubscribe link turns off, once checked.
    unsubscribe_topic: unsubscribe.Topic = .leadership,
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

pub const Counts = struct {
    logins: u64 = 0,
    callbacks: u64 = 0,
    pages: u64 = 0,
    logouts: u64 = 0,
    characters: u64 = 0,
    choices: u64 = 0,
    removals: u64 = 0,
    labels: u64 = 0,
    /// Posts of the features form and of Remove access.
    features: u64 = 0,
    /// Posts to a training plan: adds and removes.
    plans: u64 = 0,
    accounts: u64 = 0,
    saves: u64 = 0,
    leaves: u64 = 0,
    admins: u64 = 0,
    groups: u64 = 0,
    group_changes: u64 = 0,
    mines: u64 = 0,
    inventories: u64 = 0,
    colonies: u64 = 0,
    dens: u64 = 0,
    fleets: u64 = 0,
    shopping: u64 = 0,
    stockpiles: u64 = 0,
    contracts: u64 = 0,
    industry: u64 = 0,
    builds: u64 = 0,
    planets: u64 = 0,
    notes: u64 = 0,
    /// Contact email forms, confirmation pages and confirmations; privacy pages.
    contacts: u64 = 0,
    privacies: u64 = 0,
    /// Home pages sent without their admin link: the user's characters couldn't be read.
    admin_links_dropped: u64 = 0,
    /// Home pages sent without their setup line: the checklist couldn't be read.
    setups_dropped: u64 = 0,
    /// Home pages sent without their list of what needs the pilot: it couldn't be read.
    today_dropped: u64 = 0,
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
        pub const Io = IO;
        pub const Driver = driver_type.Driver(IO);
        pub const Outgoing = outgoing_type.Outgoing(Pool);
        pub const Storage = pg_driver.Driver(IO);
        /// The server's one ESI queue, over the same outgoing pool.
        pub const Esi = esi_queue.Queue(Outgoing);

        io: *IO,
        driver: *Driver,
        outgoing: *Outgoing,
        cache: *keys.Cache,
        settings: Settings,
        basic: [basic_size_max]u8 = undefined,
        basic_len: u32 = 0,
        waits: []Wait,
        exchanges: []Exchange,
        links: []Held,
        lists: []Listing,
        choices: []Choice,
        accounts: []AccountHeld,
        views: []ViewHeld,
        groupings: []GroupHeld,
        mines: []MineHeld,
        inventories: []InventoryHeld,
        colonies: []ColoniesHeld,
        dens: []DensHeld,
        fleets: []FleetsHeld,
        shopping: []ShoppingHeld,
        stockpiles: []StockpilesHeld,
        contracts: []ContractsHeld,
        industry: []IndustryHeld,
        today: []TodayHeld,
        builds: []BuildHeld,
        notes: []NoteHeld,
        contacts: []ContactHeld,
        setups: []SetupHeld,
        /// The characters page, and the account page, written by `response`: valid until its next call.
        characters_buffer: []u8,
        /// The Postgres driver, once `attachStorage` ran.
        storage: ?*Storage = null,
        /// The read jobs, once `attachReads` ran.
        reads: ?ReadsHook = null,
        /// The industry book, once `attachBooks` ran.
        books: ?BookHook = null,
        /// The ESI queue, once `attachEsi` ran: its pool results come back through the
        /// login's drain of the outgoing side, and it is ticked on every pass.
        esi: ?*Esi = null,
        /// Results of the character reads' token refreshes, which share the pool, waiting
        /// for the loop's jobs to take them with `nextRefreshDone`. At most one per
        /// refresher slot is ever out.
        refreshes_done: [token_refresh.refreshes_max]outgoing_type.Done = undefined,
        refreshes_done_count: u32 = 0,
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
        pub fn init(startup: *StartupAllocator, io_type: *IO, driver: *Driver, outgoing: *Outgoing, cache: *keys.Cache, capacity: u32, settings: Settings) error{OutOfMemory}!Self {
            assert(startup.allocationAllowed());
            assert(capacity > 0 and capacity <= constants.connection_table_size_max and settings.timeout_ns > 0 and settings.callback_path.len > 1);
            const gpa = startup.allocator();
            const waits = try allocDefault(gpa, Wait, capacity);
            errdefer gpa.free(waits);
            const exchanges = try allocDefault(gpa, Exchange, exchanges_max); // Zeroed: a buffer never used holds nothing.
            errdefer gpa.free(exchanges);
            const links = try allocDefault(gpa, Held, links_max);
            errdefer gpa.free(links);
            const lists = try allocDefault(gpa, Listing, lists_max);
            errdefer gpa.free(lists);
            const choices = try allocDefault(gpa, Choice, choices_max);
            errdefer gpa.free(choices);
            const accounts = try allocDefault(gpa, AccountHeld, accounts_max);
            errdefer gpa.free(accounts);
            const views = try allocDefault(gpa, ViewHeld, views_max);
            errdefer gpa.free(views);
            const groupings = try allocDefault(gpa, GroupHeld, groupings_max);
            errdefer gpa.free(groupings);
            const mines = try allocDefault(gpa, MineHeld, mines_max);
            errdefer gpa.free(mines);
            const page_jobs = try PageJobs.alloc(gpa);
            errdefer page_jobs.free(gpa);
            const notes = try allocDefault(gpa, NoteHeld, notes_max);
            errdefer gpa.free(notes);
            const contacts = try allocDefault(gpa, ContactHeld, contacts_max);
            errdefer gpa.free(contacts);
            const setups = try allocDefault(gpa, SetupHeld, setups_max);
            errdefer gpa.free(setups);
            const characters_buffer = try gpa.alloc(u8, pages_buffer_size);
            errdefer gpa.free(characters_buffer);
            const sent = try allocDefault(gpa, Sent, driver_type.commands_max);
            errdefer gpa.free(sent);
            var result: Self = .{
                .io = io_type,
                .driver = driver,
                .outgoing = outgoing,
                .cache = cache,
                .settings = settings,
                .waits = waits,
                .exchanges = exchanges,
                .links = links,
                .lists = lists,
                .choices = choices,
                .accounts = accounts,
                .views = views,
                .groupings = groupings,
                .mines = mines,
                .inventories = page_jobs.inventories,
                .colonies = page_jobs.colonies,
                .dens = page_jobs.dens,
                .fleets = page_jobs.fleets,
                .shopping = page_jobs.shopping,
                .stockpiles = page_jobs.stockpiles,
                .contracts = page_jobs.contracts,
                .industry = page_jobs.industry,
                .today = page_jobs.today,
                .builds = page_jobs.builds,
                .notes = notes,
                .contacts = contacts,
                .setups = setups,
                .characters_buffer = characters_buffer,
                .sent = sent,
                .answered = try gpa.alloc(u16, capacity),
            };
            result.basic_len = token_endpoint.writeBasic(&result.basic, settings.sso.client_id, settings.client_secret);
            checkRedirect(&result.settings, &result.url_buffer);
            return result;
        }

        /// The pages' jobs (planets, dens, fleets, shopping lists, contracts, industry, home
        /// and build), taken together at startup.
        const PageJobs = struct {
            inventories: []InventoryHeld,
            colonies: []ColoniesHeld,
            dens: []DensHeld,
            fleets: []FleetsHeld,
            shopping: []ShoppingHeld,
            stockpiles: []StockpilesHeld,
            contracts: []ContractsHeld,
            industry: []IndustryHeld,
            today: []TodayHeld,
            builds: []BuildHeld,

            fn alloc(gpa: std.mem.Allocator) error{OutOfMemory}!PageJobs {
                const inventories = try allocDefault(gpa, InventoryHeld, inventories_max);
                errdefer gpa.free(inventories);
                const colonies = try allocDefault(gpa, ColoniesHeld, colonies_max);
                errdefer gpa.free(colonies);
                const den_jobs = try allocDefault(gpa, DensHeld, dens_max);
                errdefer gpa.free(den_jobs);
                const fleet_jobs = try allocDefault(gpa, FleetsHeld, fleets_max);
                errdefer gpa.free(fleet_jobs);
                const shopping_jobs = try allocDefault(gpa, ShoppingHeld, shopping_max);
                errdefer gpa.free(shopping_jobs);
                const stockpile_jobs = try allocDefault(gpa, StockpilesHeld, stockpiles_max);
                errdefer gpa.free(stockpile_jobs);
                const contract_jobs = try allocDefault(gpa, ContractsHeld, contracts_max);
                errdefer gpa.free(contract_jobs);
                const industry_jobs = try allocDefault(gpa, IndustryHeld, industry_max);
                errdefer gpa.free(industry_jobs);
                const today_jobs = try allocDefault(gpa, TodayHeld, today_max);
                errdefer gpa.free(today_jobs);
                const result: PageJobs = .{
                    .inventories = inventories,
                    .colonies = colonies,
                    .dens = den_jobs,
                    .fleets = fleet_jobs,
                    .shopping = shopping_jobs,
                    .stockpiles = stockpile_jobs,
                    .contracts = contract_jobs,
                    .industry = industry_jobs,
                    .today = today_jobs,
                    .builds = try allocDefault(gpa, BuildHeld, builds_max),
                };
                assert(result.colonies.len == colonies_max and result.dens.len == dens_max);
                assert(result.contracts.len == contracts_max);
                assert(result.industry.len == industry_max and result.today.len == today_max);
                return result;
            }

            fn free(jobs: *const PageJobs, gpa: std.mem.Allocator) void {
                assert(jobs.colonies.len == colonies_max and jobs.dens.len == dens_max);
                assert(jobs.industry.len == industry_max);
                gpa.free(jobs.inventories);
                gpa.free(jobs.colonies);
                gpa.free(jobs.dens);
                gpa.free(jobs.fleets);
                gpa.free(jobs.shopping);
                gpa.free(jobs.stockpiles);
                gpa.free(jobs.contracts);
                gpa.free(jobs.industry);
                gpa.free(jobs.today);
                gpa.free(jobs.builds);
            }
        };

        /// `count` entries of `T`, each set to its defaults in place, taken during startup.
        fn allocDefault(gpa: std.mem.Allocator, comptime T: type, count: u32) error{OutOfMemory}![]T {
            assert(count > 0);
            const items = try gpa.alloc(T, count);
            for (items) |*item| item.* = .{};
            return items;
        }

        /// Checks that a redirect to EVE can be written with every scope the code knows:
        /// `response` writes every redirect with some of them.
        fn checkRedirect(settings: *const Settings, buffer: *[constants.sso_authorize_url_size_max]u8) void {
            assert(settings.callback_path.len > 1);
            const state: Token = @splat('A');
            const verifier: Token = @splat('B');
            var names: [scopes.all.len][]const u8 = undefined;
            const all = scopes.names(scopes.known, &names);
            const checked = authorize.urlFor(&settings.sso, all, &state, &verifier, buffer);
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
            for (self.mines) |*held| assert(held.free());
            for (self.inventories) |*held| assert(held.free());
            for (self.colonies) |*held| assert(held.free());
            for (self.dens) |*held| assert(held.free());
            for (self.fleets) |*held| assert(held.free());
            for (self.shopping) |*held| assert(held.free());
            for (self.stockpiles) |*held| assert(held.free());
            for (self.contracts) |*held| assert(held.free());
            for (self.industry) |*held| assert(held.free());
            for (self.today) |*held| assert(held.free());
            for (self.builds) |*held| assert(held.free());
            for (self.notes) |*held| assert(held.free());
            for (self.contacts) |*held| assert(held.free());
            for (self.setups) |*held| assert(held.free());
            gpa.free(self.answered);
            gpa.free(self.sent);
            gpa.free(self.characters_buffer);
            gpa.free(self.contacts);
            gpa.free(self.setups);
            gpa.free(self.groupings);
            gpa.free(self.mines);
            gpa.free(self.inventories);
            gpa.free(self.colonies);
            gpa.free(self.dens);
            gpa.free(self.fleets);
            gpa.free(self.shopping);
            gpa.free(self.stockpiles);
            gpa.free(self.contracts);
            gpa.free(self.industry);
            gpa.free(self.today);
            gpa.free(self.builds);
            gpa.free(self.notes);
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

        /// Hands the login the server's ESI queue, during startup: a pool result under a tag
        /// with `esi_queue.tag_marker` set goes to it, and it is ticked after the drain.
        pub fn attachEsi(self: *Self, esi: *Esi) void {
            assert(self.esi == null and self.active == 0);
            assert(esi.outgoing == self.outgoing);
            self.esi = esi;
        }

        /// Hands the login the read jobs the My characters pages ask for, which live
        /// beside it. Without them the pages show what is stored and ask for nothing.
        pub fn attachReads(self: *Self, hook: ReadsHook) void {
            assert(self.reads == null and self.active == 0);
            assert(@intFromPtr(hook.request) != 0);
            self.reads = hook;
        }

        /// Hands the login the industry book the Build page reads. Without it the page
        /// says the game's data isn't loaded.
        pub fn attachBooks(self: *Self, hook: BookHook) void {
            assert(self.books == null and self.active == 0);
            assert(@intFromPtr(hook.book) != 0);
            self.books = hook;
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
            for (self.mines) |*held| {
                if (held.tag == tag) return held.ended == null;
            }
            for (self.inventories) |*held| {
                if (held.tag == tag) return held.ended == null;
            }
            for (self.colonies) |*held| {
                if (held.tag == tag) return held.ended == null;
            }
            for (self.dens) |*held| {
                if (held.tag == tag) return held.ended == null;
            }
            for (self.fleets) |*held| {
                if (held.tag == tag) return held.ended == null;
            }
            for (self.shopping) |*held| {
                if (held.tag == tag) return held.ended == null;
            }
            for (self.stockpiles) |*held| {
                if (held.tag == tag) return held.ended == null;
            }
            for (self.contracts) |*held| {
                if (held.tag == tag) return held.ended == null;
            }
            for (self.industry) |*held| {
                if (held.tag == tag) return held.ended == null;
            }
            for (self.today) |*held| {
                if (held.tag == tag) return held.ended == null;
            }
            for (self.builds) |*held| {
                if (held.tag == tag) return held.ended == null;
            }
            for (self.notes) |*held| {
                if (held.tag == tag) return held.ended == null;
            }
            for (self.contacts) |held| {
                if (held.tag == tag) return held.ended == null;
            }
            for (self.setups) |held| {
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
            inline for (.{ self.mines, self.inventories, self.colonies, self.dens, self.fleets, self.shopping, self.stockpiles, self.contracts, self.industry, self.today }) |list| {
                for (list) |*held| {
                    if (held.tag != done.tag) continue;
                    assert(held.ended == null);
                    held.ended = done.result;
                    return;
                }
            }
            if (login_build.takeEnd(self, done)) return;
            for (self.notes) |*held| {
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
            for (self.setups) |*held| {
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
            if (std.mem.eql(u8, path, features_path)) return .choose_features;
            if (std.mem.eql(u8, path, access_path)) return .remove_access;
            if (std.mem.eql(u8, path, plan_add_path)) return .plan_add;
            if (std.mem.eql(u8, path, plan_remove_path)) return .plan_remove;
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
            if (std.mem.eql(u8, path, choices_path)) return .set_choices;
            if (std.mem.eql(u8, path, unsubscribe_path)) return .unsubscribe;
            if (login_my_characters.matches(path)) return .my_characters;
            if (login_inventory.matches(path)) return .inventory;
            if (login_colonies.matches(path)) return .colonies;
            if (login_dens.matches(path)) return .dens;
            if (login_fleets.routeOf(path)) |route| return route;
            if (login_shopping.routeOf(path)) |route| return route;
            if (login_stockpiles.routeOf(path)) |route| return route;
            if (login_contracts.matches(path)) return .contracts;
            if (login_industry.matches(path)) return .industry;
            if (login_build.matches(path)) return .build;
            if (planets_address.matches(path)) return .planets;
            if (login_notifications.matches(path)) return .notifications;
            if (std.mem.eql(u8, path, login_notifications.seen_path)) return .notifications_seen;
            if (std.mem.eql(u8, path, login_notifications.kinds_path)) return .notifications_kinds;
            if (std.mem.eql(u8, path, login_notifications.hook_path)) return .notifications_hook;
            if (admin.find(admin.pages, path)) |found| {
                const at = found orelse return .admin;
                return if (admin.isForm(at)) .admin_form else .admin;
            } else |_| {}
            if (std.mem.eql(u8, path, self.settings.callback_path)) return .callback;
            return null;
        }

        /// Counts a request by its route, for the counts the status page shows.
        fn countRoute(self: *Self, route: Route) void {
            assert(self.active > 0 and self.active <= self.waits.len);
            assert(self.answered_count <= self.active);
            switch (route) {
                .login => self.counts.logins += 1,
                .callback => self.counts.callbacks += 1,
                .home => self.counts.pages += 1,
                .logout => self.counts.logouts += 1,
                .characters => self.counts.characters += 1,
                .choose_main => self.counts.choices += 1,
                .remove_character => self.counts.removals += 1,
                .label_character => self.counts.labels += 1,
                .choose_features, .remove_access => self.counts.features += 1,
                .plan_add, .plan_remove => self.counts.plans += 1,
                .account => self.counts.accounts += 1,
                .save_account => self.counts.saves += 1,
                .save_leave => self.counts.leaves += 1,
                .admin, .admin_form => self.counts.admins += 1,
                .groups => self.counts.groups += 1,
                .group_change => self.counts.group_changes += 1,
                .set_contact, .remove_contact, .confirm_page, .confirm_contact, .set_choices, .unsubscribe => self.counts.contacts += 1,
                .privacy => self.counts.privacies += 1,
                .my_characters => self.counts.mines += 1,
                .inventory => self.counts.inventories += 1,
                .colonies => self.counts.colonies += 1,
                .dens => self.counts.dens += 1,
                .fleets, .fleet_do, .fleet_join => self.counts.fleets += 1,
                .shopping_lists, .shopping_list, .shopping_do => self.counts.shopping += 1,
                .stockpiles, .stockpile, .stockpile_do => self.counts.stockpiles += 1,
                .contracts => self.counts.contracts += 1,
                .industry => self.counts.industry += 1,
                .build => self.counts.builds += 1,
                .planets => self.counts.planets += 1,
                .notifications, .notifications_seen, .notifications_kinds, .notifications_hook => self.counts.notes += 1,
            }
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
            self.countRoute(route);
            wait.head = request.method == .head;
            if (!methodAllowed(route, request.method)) {
                self.settle(wait, .not_allowed);
            } else switch (route) {
                .login => login_callback.startLogin(self, index, request, now),
                .callback => login_callback.startCallback(self, index, request, now),
                .home => login_callback.startHome(self, index, request, now),
                .logout => login_callback.startLogout(self, index, request, now),
                .characters => login_characters.startCharacters(self, index, request, now),
                .choose_main, .remove_character, .label_character, .choose_features, .remove_access, .plan_add, .plan_remove => login_characters.startChoice(self, index, request, body, now),
                .account => self.startUserLookup(index, request, now),
                .save_account => login_account.startSaveAccount(self, index, request, body, now),
                .save_leave => login_account.startSaveLeave(self, index, request, body, now),
                .admin => login_admin.startAdmin(self, index, request, now),
                .admin_form => login_admin.startAdminForm(self, index, request, body, now),
                .groups => login_groups.startGroups(self, index, request, now),
                .group_change => login_groups.startGroupChange(self, index, request, body, now),
                .set_contact, .remove_contact, .confirm_contact, .set_choices => login_contact.startContactForm(self, index, request, body, now),
                .confirm_page => login_contact.startConfirmPage(self, index, request),
                .unsubscribe => login_contact.startUnsubscribe(self, index, request, now),
                .privacy => self.settle(wait, .privacy_page),
                .my_characters => login_my_characters.startMine(self, index, request, now),
                .inventory => login_inventory.startInventory(self, index, request, now),
                .colonies => login_colonies.startColonies(self, index, request, now),
                .dens => login_dens.startDens(self, index, request, now),
                .fleets, .fleet_join => login_fleets.startFleets(self, index, request, now),
                .fleet_do => login_fleets.startFleetDo(self, index, request, body, now),
                .shopping_lists, .shopping_list => login_shopping.startShopping(self, index, request, now),
                .shopping_do => login_shopping.startShoppingDo(self, index, request, body, now),
                .stockpiles, .stockpile => login_stockpiles.startStockpiles(self, index, request, now),
                .stockpile_do => login_stockpiles.startStockpileDo(self, index, request, body, now),
                .contracts => login_contracts.startContracts(self, index, request, now),
                .industry => login_industry.startIndustry(self, index, request, now),
                .build => login_build.startBuild(self, index, request, now),
                .planets => {
                    // The address is parsed now into the wait; then the session's lookup.
                    planets_address.parse(request.target, &wait.planets_ask);
                    self.startUserLookup(index, request, now);
                },
                .notifications, .notifications_seen, .notifications_kinds, .notifications_hook => login_notifications.startNotes(self, index, request, body, now),
            }
            assert(wait.step != .free);
            return wait.step == .answered;
        }

        /// Whether the request's Origin header is the site's: a form posted from this site.
        pub fn sameOrigin(self: *const Self, request: *const http_request.Request) bool {
            assert(request.method == .post);
            assert(self.settings.origin.len > "https://".len);
            const origin = request.header("Origin") orelse return false;
            return std.ascii.eqlIgnoreCase(origin, self.settings.origin);
        }

        /// The session lookup of a page or form that acts for the session's user: home at
        /// once when no session cookie names a session, clearing a garbled one, or else the
        /// session's lookup, for its user.
        pub fn startUserLookup(self: *Self, index: u32, request: *const http_request.Request, now: u64) void {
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

        /// Sends `command` for the wait at `index`, which moves to `step` until its result.
        pub fn send(self: *Self, index: u32, step: Step, command: commands.Command, now: u64) void {
            const wait = &self.waits[index];
            assert(step != .free and step != .exchanging and step != .linking and step != .listing);
            assert(step != .choosing and step != .accounting and step != .answered and step != .grouping);
            assert(step != .contacting and step != .mining and step != .checking and step != .reading_inventory and step != .noting);
            assert(step != .reading_build and step != .reading_colonies and step != .reading_dens and step != .reading_fleets and step != .reading_shopping and step != .reading_stockpiles and step != .reading_contracts and step != .reading_industry and step != .reading_today);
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

        pub fn nextTag(self: *Self, index: u32) u64 {
            assert(index < self.waits.len);
            assert(self.serial < serial_max); // 2^47 steps: centuries of logins.
            self.serial += 1;
            const tag = (self.serial << index_bits) | index;
            assert((tag & index_mask) == index and tag != 0);
            return tag;
        }

        /// Ends the wait's steps with `answer`, for the server to write.
        pub fn settle(self: *Self, wait: *Wait, answer: Answer) void {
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
                .redirect_eve, .page, .redirect_out, .characters_page, .see_home, .see_characters, .see_plan => {},
                .account_page, .see_account, .admin_page, .see_login, .see_admin, .admin_notice => {},
                .groups_page, .see_groups, .groups_notice => {},
                .contact_notice, .confirm_page, .privacy_page, .unsubscribe_page, .mine_page, .inventory_page, .colonies_page, .dens_page, .fleets_page, .fleets_notice, .fleet_join_page, .shopping_page, .shopping_notice, .stockpiles_page, .stockpiles_notice, .contracts_page, .industry_page, .build_page, .planets_page => {},
                .notes_page, .see_notifications, .see_notifications_refused => {},
                .redirect_home => self.counts.sessions += 1,
            }
        }

        /// Settles the wait at `index` during `tick`, and queues it for the server.
        pub fn finish(self: *Self, index: u32, answer: Answer) void {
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
            self.takeEnded(now);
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
                if (character_reads.isRefreshTag(done.tag)) {
                    assert(self.refreshes_done_count < self.refreshes_done.len);
                    self.refreshes_done[self.refreshes_done_count] = done;
                    self.refreshes_done_count += 1;
                } else if ((done.tag & esi_queue.tag_marker) == 0) {
                    login_callback.onExchange(self, done, now);
                } else {
                    // Only the ESI queue submits under a marked tag.
                    self.esi.?.onDone(done.tag, done.result, now);
                }
            }
            if (self.esi) |esi| esi.tick(now);
            self.expire(now);
            self.driver.tick(now);
            assert(self.answered_count <= self.active);
        }

        /// Hands each job that ended since the last tick to its wait, freeing its slot.
        fn takeEnded(self: *Self, now: u64) void {
            assert(self.answered_count == 0);
            assert(self.active <= self.waits.len);
            for (self.links, 0..) |*held, slot| {
                if (held.ended != null) login_callback.onLinked(self, slot, now);
            }
            for (self.lists, 0..) |*listing, slot| {
                if (listing.ended != null) self.onListed(slot, now);
            }
            for (self.choices, 0..) |*choice, slot| {
                if (choice.ended != null) login_characters.onChosen(self, slot, now);
            }
            for (self.accounts, 0..) |*held, slot| {
                if (held.ended != null) login_account.onAccounted(self, slot, now);
            }
            for (self.views, 0..) |*held, slot| {
                if (held.ended != null) login_admin.onViewed(self, slot, now);
            }
            for (self.groupings, 0..) |*held, slot| {
                if (held.ended != null) login_groups.onGrouped(self, slot);
            }
            for (self.mines, 0..) |*held, slot| {
                if (held.ended != null) login_my_characters.onMined(self, slot, now);
            }
            for (self.colonies, 0..) |*held, slot| {
                if (held.ended != null) login_colonies.onRead(self, slot, now);
            }
            for (self.dens, 0..) |*held, slot| {
                if (held.ended != null) login_dens.onRead(self, slot, now);
            }
            for (self.fleets, 0..) |*held, slot| {
                if (held.ended != null) login_fleets.onRead(self, slot);
            }
            for (self.shopping, 0..) |*held, slot| {
                if (held.ended != null) login_shopping.onRead(self, slot);
            }
            for (self.stockpiles, 0..) |*held, slot| {
                if (held.ended != null) login_stockpiles.onRead(self, slot);
            }
            for (self.contracts, 0..) |*held, slot| {
                if (held.ended != null) login_contracts.onRead(self, slot, now);
            }
            for (self.industry, 0..) |*held, slot| {
                if (held.ended != null) login_industry.onRead(self, slot, now);
            }
            for (self.today, 0..) |*held, slot| {
                if (held.ended != null) login_today.onToday(self, slot, now);
            }
            for (self.inventories, 0..) |*held, slot| {
                if (held.ended != null) login_inventory.onRead(self, slot, now);
            }
            for (self.builds, 0..) |*held, slot| {
                if (held.ended != null) login_build.onRead(self, slot, now);
            }
            for (self.notes, 0..) |*held, slot| {
                if (held.ended != null) login_notifications.onNoted(self, slot, now);
            }
            for (self.contacts, 0..) |*held, slot| {
                if (held.ended != null) login_contact.onContacted(self, slot, now);
            }
            for (self.setups, 0..) |*held, slot| {
                if (held.ended != null) login_setup.onSetup(self, slot, now);
            }
        }

        /// Takes a character read's refresh result, oldest first, or null when none waits.
        pub fn nextRefreshDone(self: *Self) ?outgoing_type.Done {
            assert(self.refreshes_done_count <= self.refreshes_done.len);
            if (self.refreshes_done_count == 0) return null;
            const done = self.refreshes_done[0];
            self.refreshes_done_count -= 1;
            @memmove(self.refreshes_done[0..self.refreshes_done_count], self.refreshes_done[1 .. self.refreshes_done_count + 1]);
            assert(character_reads.isRefreshTag(done.tag));
            return done;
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
        pub fn waitOf(self: *Self, tag: u64) ?u32 {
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
            assert(wait.step != .contacting and wait.step != .mining and wait.step != .checking);
            assert(wait.step != .reading_inventory and wait.step != .noting and wait.step != .reading_build and wait.step != .reading_colonies and wait.step != .reading_dens and wait.step != .reading_fleets and wait.step != .reading_shopping and wait.step != .reading_stockpiles and wait.step != .reading_contracts and wait.step != .reading_industry and wait.step != .reading_today);
            wait.tag = 0;
            // Valkey down, slow or refusing: any step may work on a retry.
            const result = done.result catch return self.finish(index, .unavailable);
            switch (wait.step) {
                .storing => {
                    login_wait.stored(result) catch return self.finish(index, .unavailable);
                    self.finish(index, .redirect_eve);
                },
                .fetching => {
                    wait.verifier = login_wait.verifierOf(result) catch |err| return self.finish(index, login_callback.claimAnswer(err));
                    self.send(index, .claiming, login_wait.claim(wait.key[0..login_wait.key_len]), now);
                    if (wait.step == .answered) self.queue(index);
                },
                .claiming => {
                    login_wait.claimed(result) catch |err| return self.finish(index, login_callback.claimAnswer(err));
                    // Claimed: the browser's login cookie names nothing any more.
                    wait.spent = true;
                    login_callback.startExchange(self, index);
                },
                .reading => {
                    // A garbled value names no user: the login makes or finds its own.
                    const holder = session.holderOf(result) catch |err| switch (err) {
                        error.StoreRefused => return self.finish(index, .unavailable),
                        error.StoredValueInvalid => null,
                    };
                    login_callback.startLink(self, index, if (holder) |found| found.user else null, now);
                },
                .replacing => {
                    // Whether or not the old session was still there, none is now.
                    _ = session.loggedOut(result) catch return self.finish(index, .unavailable);
                    login_callback.createSession(self, index, now);
                },
                .creating => {
                    session.created(result) catch return self.finish(index, .unavailable);
                    self.finish(index, .redirect_home);
                },
                .looking_up => if (wait.route == .home) login_callback.onLookup(self, index, result, now) else self.onUserLookup(index, result, now),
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
                .free, .exchanging, .linking, .listing, .choosing, .accounting, .auditing, .viewing, .grouping, .contacting, .mining, .reading_inventory, .reading_colonies, .reading_dens, .reading_fleets, .reading_shopping, .reading_stockpiles, .reading_contracts, .reading_industry, .reading_today, .reading_build, .noting, .checking, .answered => unreachable, // `waitOf` and the asserts above.
            }
        }

        /// The session of the characters page, a choice of main, a removal, a label, the
        /// account page or its save: its user's list, choice or settings, or home when there
        /// is none, clearing the cookie.
        fn onUserLookup(self: *Self, index: u32, result: commands.Result, now: u64) void {
            const wait = &self.waits[index];
            assert(wait.route == .characters or wait.route == .choose_main or
                wait.route == .remove_character or wait.route == .label_character or
                wait.route == .choose_features or wait.route == .remove_access or
                wait.route == .plan_add or wait.route == .plan_remove or
                wait.route == .account or wait.route == .save_account or wait.route == .save_leave or
                wait.route == .admin or wait.route == .admin_form or wait.route == .groups or wait.route == .group_change or
                wait.route == .set_contact or wait.route == .remove_contact or wait.route == .confirm_contact or
                wait.route == .set_choices or wait.route == .my_characters or wait.route == .inventory or wait.route == .colonies or wait.route == .dens or
                wait.route == .fleets or wait.route == .fleet_do or wait.route == .fleet_join or wait.route == .shopping_lists or wait.route == .shopping_list or wait.route == .shopping_do or
                wait.route == .stockpiles or wait.route == .stockpile or wait.route == .stockpile_do or wait.route == .contracts or wait.route == .industry or wait.route == .build or
                wait.route == .planets or wait.route == .notifications or wait.route == .notifications_seen or wait.route == .notifications_kinds or
                wait.route == .notifications_hook);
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
            if (wait.route == .set_contact or wait.route == .remove_contact or wait.route == .confirm_contact or
                wait.route == .set_choices)
            {
                // The form's fields are judged only now, once the session is found.
                return login_contact.startContactChange(self, index, now);
            }
            if (wait.route == .my_characters) return login_my_characters.startMining(self, index, now);
            if (wait.route == .inventory) return login_inventory.startReading(self, index, now);
            if (wait.route == .colonies) return login_colonies.startReading(self, index, now);
            if (wait.route == .dens) return login_dens.startReading(self, index, now);
            if (wait.route == .fleets or wait.route == .fleet_do or wait.route == .fleet_join) return login_fleets.onFound(self, index, now);
            if (wait.route == .shopping_lists or wait.route == .shopping_list or wait.route == .shopping_do) return login_shopping.onFound(self, index, now);
            if (wait.route == .stockpiles or wait.route == .stockpile or wait.route == .stockpile_do) return login_stockpiles.onFound(self, index, now);
            if (wait.route == .contracts) return login_contracts.startReading(self, index, now);
            if (wait.route == .industry) return login_industry.startReading(self, index, now);
            if (wait.route == .build) return login_build.startReading(self, index, now);
            // The page is worked out from the book and the address alone: no Postgres.
            if (wait.route == .planets) return self.finish(index, .planets_page);
            if (wait.route == .notifications or wait.route == .notifications_seen or wait.route == .notifications_kinds or
                wait.route == .notifications_hook)
            {
                return login_notifications.startJob(self, index, now);
            }
            if (wait.route == .groups or wait.route == .group_change) {
                // The query or the form is judged only now, once the session is found.
                if (wait.query_invalid) return self.finish(index, .refused);
                return login_groups.startGrouping(self, index, now);
            }
            // With no first admins named, nobody holds an admin permission: no job to run.
            const admin_route = wait.route == .admin or wait.route == .admin_form;
            if (admin_route and self.settings.first_admins.count == 0) return self.finish(index, .forbidden);
            if (wait.route == .account or wait.route == .save_account or wait.route == .save_leave) {
                return login_account.startAccounting(self, index, now);
            }
            if (wait.route != .characters and !admin_route) return login_characters.startChoosing(self, index, now);
            self.startListing(index, now);
            assert(wait.step == .listing or wait.step == .answered);
        }

        /// Unix seconds at monotonic time `now`, from the clock the login started with.
        pub fn unixNow(self: *const Self, now: u64) i64 {
            assert(now >= self.settings.clock_start_ns);
            const seconds: i64 = @intCast((now - self.settings.clock_start_ns) / std.time.ns_per_s);
            const unix = self.settings.unix_start + seconds;
            // The clock started after 1970, so every second it gives is too.
            assert(unix > 0);
            return unix;
        }

        /// Submits the job that reads the wait's user's characters: for the characters page,
        /// the admin space, or the home page's admin link.
        pub fn startListing(self: *Self, index: u32, now: u64) void {
            const wait = &self.waits[index];
            // The home page reads its setup checklist and its list first.
            assert(wait.step == .looking_up or ((wait.step == .checking or wait.step == .reading_today) and wait.route == .home));
            assert(wait.tag == 0);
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
            if (wait.route != .characters) return login_admin.onAdminListed(self, index, slot, now);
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

        /// Frees the list in `slot`, leaving none of its rows behind for the next user.
        pub fn freeList(self: *Self, slot: usize) void {
            const listing = &self.lists[slot];
            assert(listing.tag == null and listing.ended == null);
            std.crypto.secureZero(u8, std.mem.asBytes(&listing.job));
            listing.* = .{};
            assert(listing.free());
        }

        /// Queues a wait a step settled at once, during `tick`.
        pub fn queue(self: *Self, index: u32) void {
            assert(self.waits[index].step == .answered);
            assert(self.answered_count < self.answered.len);
            self.answered[self.answered_count] = @intCast(index);
            self.answered_count += 1;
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
                .redirect_eve => login_callback.redirectEve(self, wait, &count),
                .redirect_home => login_callback.redirectHome(self, wait, &count),
                .refused => .bad_request,
                .not_allowed => allowed: {
                    self.headers[count] = .{ .name = "Allow", .value = allowedMethods(wait.route) };
                    count += 1;
                    break :allowed .method_not_allowed;
                },
                .unavailable => .service_unavailable,
                .forbidden => .forbidden,
                .missing => .not_found,
                .page, .characters_page, .account_page, .admin_page, .admin_notice, .groups_page, .groups_notice, .contact_notice, .confirm_page, .privacy_page, .unsubscribe_page, .mine_page, .inventory_page, .colonies_page, .dens_page, .fleets_page, .fleets_notice, .fleet_join_page, .shopping_page, .shopping_notice, .stockpiles_page, .stockpiles_notice, .contracts_page, .industry_page, .build_page, .planets_page, .notes_page => page: {
                    body = self.pageBody(wait, &count);
                    break :page .ok;
                },
                .redirect_out => out: {
                    self.headers[count] = .{ .name = "Location", .value = home_path };
                    self.headers[count + 1] = .{ .name = "Set-Cookie", .value = session.clear_cookie };
                    count += 2;
                    break :out .see_other;
                },
                .see_account => self.seePath(&count, account_path),
                .see_login => self.seeOther(wait, &count, login_path),
                .see_admin => admin_back: {
                    self.headers[count] = .{ .name = "Location", .value = wait.location.write(&self.location_buffer) };
                    count += 1;
                    break :admin_back .see_other;
                },
                .see_groups => self.seePath(&count, groups_path),
                .see_characters => self.seePath(&count, characters_path),
                .see_plan => self.seePath(&count, planLocation(wait)),
                .see_home => self.seeOther(wait, &count, home_path),
                .see_notifications => self.seePath(&count, login_notifications.path),
                .see_notifications_refused => self.seeOther(wait, &count, login_notifications.refused_path),
            };
            assert(count <= self.headers.len);
            if (@backingInt(status) >= 400) {
                body = errorBody(status);
                self.headers[count] = .{ .name = "Content-Type", .value = "text/html; charset=utf-8" };
                count += 1;
            }
            assert(count <= self.headers.len);
            assert((status == .ok or @backingInt(status) >= 400) == (body.len > 0));
            return .{ .status = status, .headers = self.headers[0..count], .body = body, .omit_body = wait.head };
        }

        /// A 303 to `location`, one of the site's own paths.
        fn seePath(self: *Self, count: *u32, location: []const u8) http_response.Status {
            assert(location.len > 1 and location[0] == '/');
            assert(count.* < self.headers.len);
            self.headers[count.*] = .{ .name = "Location", .value = location };
            count.* += 1;
            return .see_other;
        }

        /// The page an error is answered with (src/html/layout.zig).
        fn errorBody(status: http_response.Status) []const u8 {
            const body = switch (status) {
                .bad_request => html.layout.bad_request,
                .forbidden => html.layout.forbidden,
                .not_found => html.layout.not_found,
                .method_not_allowed => html.layout.not_allowed,
                .service_unavailable => html.layout.unavailable,
                else => unreachable, // No wait is answered with another error.
            };
            assert(@backingInt(status) >= 400);
            assert(body.len > 0);
            return body;
        }

        /// The body of a 200 answer: the page the wait's answer names, with its headers.
        fn pageBody(self: *Self, wait: *const Wait, count: *u32) []const u8 {
            assert(count.* == 1);
            const written = switch (wait.answer) {
                .page => login_callback.page(self, wait, count),
                .characters_page => login_characters.charactersPage(self, wait, count),
                .account_page => login_account.accountPage(self, wait, count),
                .admin_page => login_admin.adminPage(self, wait, count),
                .admin_notice => login_admin.noticePage(self, wait, count),
                .groups_page => login_groups.groupsPage(self, wait, count),
                .groups_notice => login_groups.groupsNoticePage(self, wait, count),
                .mine_page => login_my_characters.minePage(self, wait, count),
                .inventory_page => login_inventory.inventoryPage(self, wait, count),
                .colonies_page => login_colonies.coloniesPage(self, wait, count),
                .dens_page => login_dens.densPage(self, wait, count),
                .fleets_page, .fleets_notice, .fleet_join_page => login_fleets.fleetsPage(self, wait, count),
                .shopping_page, .shopping_notice => login_shopping.shoppingPage(self, wait, count),
                .stockpiles_page, .stockpiles_notice => login_stockpiles.stockpilesPage(self, wait, count),
                .contracts_page => login_contracts.contractsPage(self, wait, count),
                .industry_page => login_industry.industryPage(self, wait, count),
                .build_page => login_build.buildPage(self, wait, count),
                .planets_page => self.planetsPage(wait, count),
                .notes_page => login_notifications.notesPage(self, wait, count),
                .contact_notice, .confirm_page, .privacy_page, .unsubscribe_page => login_contact.contactPage(self, wait, count),
                else => unreachable, // `response` asks only for these.
            };
            assert(written.len > 0 and count.* >= 2);
            return written;
        }

        /// A 303 to `location`, clearing the session's cookie when the wait found it named
        /// no session.
        fn seeOther(self: *Self, wait: *const Wait, count: *u32, location: []const u8) http_response.Status {
            assert(wait.answer == .see_home or wait.answer == .see_login or wait.answer == .see_notifications_refused);
            assert(count.* + 2 <= self.headers.len and location[0] == '/');
            self.headers[count.*] = .{ .name = "Location", .value = location };
            count.* += 1;
            if (wait.clear_session) {
                self.headers[count.*] = .{ .name = "Set-Cookie", .value = session.clear_cookie };
                count.* += 1;
            }
            return .see_other;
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

        /// Renders the planet planners, with their headers, into the characters page's buffer.
        fn planetsPage(self: *Self, wait: *const Wait, count: *u32) []const u8 {
            assert(wait.route == .planets and count.* == 1);
            assert(wait.user != 0);
            self.headers[1] = .{ .name = "Content-Type", .value = "text/html; charset=utf-8" };
            count.* = 2;
            const hook = self.books orelse {
                const alone: planets_page.View = .{ .book = null, .planner = null };
                return planets_page.render(self.characters_buffer, &wait.planets_ask, &alone);
            };
            const view: planets_page.View = .{ .book = hook.book(hook.context), .planner = hook.planner };
            return planets_page.render(self.characters_buffer, &wait.planets_ask, &view);
        }

        /// Lets go of the page jobs a written page held: the planets, dens, contracts and
        /// industry pages' and the home page's list.
        fn releasePageJobs(self: *Self, wait: *const Wait) void {
            assert(wait.step != .free);
            assert(wait.today == null or wait.route == .home);
            if (wait.colonies) |slot| login_colonies.release(self, slot);
            if (wait.dens) |slot| login_dens.release(self, slot);
            if (wait.fleets) |slot| login_fleets.release(self, slot);
            if (wait.shopping) |slot| login_shopping.release(self, slot);
            if (wait.stockpiles) |slot| login_stockpiles.release(self, slot);
            if (wait.contracts) |slot| login_contracts.release(self, slot);
            if (wait.industry) |slot| login_industry.release(self, slot);
            if (wait.today) |slot| login_today.release(self, slot);
        }

        fn wipe(self: *Self, index: u32) void {
            const wait = &self.waits[index];
            assert(wait.step != .free);
            assert(wait.listing == null or wait.answer == .characters_page);
            assert((wait.view == null or wait.answer == .admin_page) and (wait.grouping == null or wait.answer == .groups_page));
            assert((wait.mine == null or wait.answer == .mine_page) and (wait.inventory == null or wait.answer == .inventory_page));
            assert((wait.colonies == null or wait.answer == .colonies_page) and (wait.dens == null or wait.answer == .dens_page) and
                (wait.fleets == null or wait.answer == .fleets_page) and
                (wait.shopping == null or wait.route == .shopping_lists or wait.route == .shopping_list or wait.route == .shopping_do) and
                (wait.stockpiles == null or wait.route == .stockpiles or wait.route == .stockpile or wait.route == .stockpile_do) and
                (wait.contracts == null or wait.answer == .contracts_page));
            assert((wait.industry == null or wait.answer == .industry_page) and (wait.build == null or wait.answer == .build_page));
            assert((wait.note == null or wait.answer == .notes_page) and (wait.contact_slot == null or wait.answer == .account_page));
            // A failed contact read still frees its slot.
            assert((wait.setup_slot == null or wait.route == .account) and (wait.today == null or wait.route == .home));
            // The page just written held an address or a token: it goes with its wait.
            if (self.secret_len > 0) {
                std.crypto.secureZero(u8, self.characters_buffer[0..self.secret_len]);
                self.secret_len = 0;
            }
            if (wait.contact_slot) |slot| {
                assert(self.contacts[slot].owned);
                self.contacts[slot].owned = false;
                login_contact.freeContact(self, slot);
            }
            if (wait.listing) |slot| {
                assert(self.lists[slot].owned);
                self.lists[slot].owned = false;
                self.freeList(slot);
            }
            if (wait.view) |slot| {
                assert(self.views[slot].owned);
                self.views[slot].owned = false;
                login_admin.freeView(self, slot);
            }
            if (wait.grouping) |slot| {
                assert(self.groupings[slot].owned);
                self.groupings[slot].owned = false;
                login_groups.freeGrouping(self, slot);
            }
            if (wait.mine) |slot| {
                assert(self.mines[slot].owned);
                self.mines[slot].owned = false;
                login_my_characters.freeMine(self, slot);
            }
            if (wait.inventory) |slot| {
                assert(self.inventories[slot].owned);
                self.inventories[slot].owned = false;
                login_inventory.freeInventory(self, slot);
            }
            self.releasePageJobs(wait);
            if (wait.build) |slot| {
                assert(self.builds[slot].owned);
                self.builds[slot].owned = false;
                login_build.freeBuild(self, slot);
            }
            if (wait.note) |slot| {
                assert(self.notes[slot].owned);
                self.notes[slot].owned = false;
                login_notifications.freeNote(self, slot);
            }
            if (wait.setup_slot) |slot| {
                assert(self.setups[slot].owned);
                self.setups[slot].owned = false;
                login_setup.freeSetup(self, slot);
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
            for (self.mines) |*held| if (held.tag != null) return false;
            for (self.inventories) |*held| if (held.tag != null) return false;
            for (self.colonies) |*held| if (held.tag != null) return false;
            for (self.dens) |*held| if (held.tag != null) return false;
            for (self.fleets) |*held| if (held.tag != null) return false;
            for (self.shopping) |*held| if (held.tag != null) return false;
            for (self.stockpiles) |*held| if (held.tag != null) return false;
            for (self.contracts) |*held| if (held.tag != null) return false;
            for (self.industry) |*held| if (held.tag != null) return false;
            for (self.today) |*held| if (held.tag != null) return false;
            for (self.builds) |*held| if (held.tag != null) return false;
            for (self.notes) |*held| if (held.tag != null) return false;
            for (self.contacts) |held| if (held.tag != null) return false;
            for (self.setups) |held| if (held.tag != null) return false;
            // A signing key fetch still out writes into the cache's buffer.
            if (self.cache.fetching) return false;
            return self.driver.finished();
        }
    };
}

/// The answer for a request with no session behind it: the admin space sends the browser
/// to log in, the other pages home.
/// Where a training plan's form sends the browser: its character's page.
fn planLocation(wait: *const Wait) []const u8 {
    assert(wait.plan_location_len > 0 and wait.plan_location_len <= plan_location_size_max);
    assert(wait.route == .plan_add or wait.route == .plan_remove);
    return wait.plan_location[0..wait.plan_location_len];
}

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
        .home, .characters, .account, .admin, .groups, .confirm_page, .privacy, .my_characters, .inventory, .colonies, .dens, .fleets, .fleet_join, .shopping_lists, .shopping_list, .stockpiles, .stockpile, .contracts, .industry, .build, .planets, .notifications => method == .get or method == .head,
        .logout, .choose_main, .remove_character, .label_character, .save_account, .save_leave, .admin_form, .group_change => method == .post,
        .choose_features, .remove_access, .plan_add, .plan_remove, .fleet_do, .shopping_do, .stockpile_do => method == .post,
        .set_contact, .remove_contact, .confirm_contact, .set_choices, .notifications_seen, .notifications_kinds, .notifications_hook => method == .post,
        .unsubscribe => method == .get or method == .head or method == .post,
    };
    // A 405 names exactly the methods the route takes.
    assert(allowed == listsMethod(allowedMethods(route), method));
    // Only the pages answer a HEAD: the others' answers have no body to leave out.
    assert(!allowed or method != .head or route == .home or route == .characters or
        route == .account or route == .admin or route == .groups or route == .confirm_page or route == .privacy or
        route == .unsubscribe or route == .my_characters or route == .inventory or route == .colonies or route == .dens or route == .fleets or route == .fleet_join or route == .contracts or route == .industry or route == .build or route == .planets or route == .notifications);
    return allowed;
}

/// Whether an Allow field's value ("GET, HEAD") names `method`.
fn listsMethod(list: []const u8, method: http_request.Method) bool {
    assert(list.len > 0 and list.len <= "GET, HEAD, POST".len);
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
        .home, .characters, .account, .admin, .groups, .confirm_page, .privacy, .my_characters, .inventory, .colonies, .dens, .fleets, .fleet_join, .shopping_lists, .shopping_list, .stockpiles, .stockpile, .contracts, .industry, .build, .planets, .notifications => "GET, HEAD",
        .logout, .choose_main, .remove_character, .label_character, .save_account, .save_leave, .admin_form, .group_change => "POST",
        .choose_features, .remove_access, .plan_add, .plan_remove, .fleet_do, .shopping_do, .stockpile_do => "POST",
        .set_contact, .remove_contact, .confirm_contact, .set_choices, .notifications_seen, .notifications_kinds, .notifications_hook => "POST",
        // The page opens on GET; mail apps post to the same link (RFC 8058).
        .unsubscribe => "GET, HEAD, POST",
    };
    // The form routes take only POST; every other route takes GET and never POST.
    const posted = route == .logout or route == .choose_main or route == .remove_character or
        route == .label_character or route == .save_account or route == .save_leave or route == .admin_form or
        route == .choose_features or route == .remove_access or route == .plan_add or route == .plan_remove or
        route == .fleet_do or route == .shopping_do or route == .stockpile_do or route == .group_change or route == .set_contact or route == .remove_contact or route == .confirm_contact or
        route == .set_choices or route == .notifications_seen or route == .notifications_kinds or route == .notifications_hook;
    assert(route == .unsubscribe or listsMethod(methods, .get) != posted);
    assert(listsMethod(methods, .post) == (posted or route == .unsubscribe));
    return methods;
}

/// The longest characters page: its fixed parts, the longer sort link, and every row at
/// its longest.
/// The buffer the characters page and the other pages but home share: the longest of them.
pub const pages_buffer_size: u32 = @max(characters_page_size_max, groups_page.page_size_max, lists_page.page_size_max, user_pages.user_page_size_max, @import("notifications_page.zig").page_size_max);

/// The value of `name` in a query ("a=1&b=2"), or null when it isn't there. A value named
/// twice, or one with an escape, is an error: the callback takes no such query.
pub fn queryValue(query: []const u8, comptime name: []const u8) error{QueryInvalid}!?[]const u8 {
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

test {
    _ = @import("login_test.zig");
    _ = @import("server_login_test.zig");
}
