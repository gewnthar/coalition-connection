//! The query plans of the speed test. Every statement the app sends while it runs is on one
//! compile-time list, `statements`; `zig build test` checks the list against the tree, so a
//! new statement can't be left off. tools/speed_plans.sh loads the schema and
//! tools/speed_seed.sql into a real Postgres, prepares each statement with
//! plan_cache_mode set to force_generic_plan (the plan a prepared statement keeps), explains
//! it, and hands the output back to this tool, which fails on a statement that reads a
//! whole table growing with people or characters, unless the pair is listed with a reason.
//!
//! Modes, as `zig build speed-sql -- <mode>` (SQL is printed on stderr):
//!   schema           the migrations table and every migration in order, as the server applies them
//!   plans            the statements, prepared and explained, then the empty-table check
//!   check <file>     reads what psql printed for `plans`; exit 1 on any breach
//!   complete <root>  checks `statements` against every query.Statement in <root>/src

const std = @import("std");
const assert = std.debug.assert;
const Ast = std.zig.Ast;
const Allocator = std.mem.Allocator;
const app = @import("coalition_connection");
const query = app.pg.query;
const migrate = app.pg.migrate;

/// One statement: where it is declared (file, then the top-level declaration holding the
/// `query.Statement` call), the name it is prepared under, and its text and parameters.
const Entry = struct {
    site: []const u8,
    name: []const u8,
    text: []const u8,
    types: []const query.Type,
};

fn entry(comptime site: []const u8, comptime name: []const u8, comptime S: type) Entry {
    comptime assert(site.len > 0 and name.len > 0);
    comptime assert(S.text.len > 0);
    return .{ .site = site, .name = name, .text = S.text, .types = S.parameter_types };
}

/// The plain statements: one declaration each.
const plain = blk: {
    const a = app.admin;
    const e = app.esi;
    const u = app.users;
    const t = app.tokens.store;
    const m = app.mail.queue;
    break :blk [_]Entry{
        entry("src/alerts/watch.zig Claim", "alerts.watch.Claim", app.alerts.watch.Claim),
        entry("src/alerts/planets_watch.zig Claim", "alerts.planets_watch.Claim", app.alerts.planets_watch.Claim),
        entry("src/alerts/contracts_watch.zig ClaimOwn", "alerts.contracts_watch.ClaimOwn", app.alerts.contracts_watch.ClaimOwn),
        entry("src/alerts/contracts_watch.zig ClaimCorp", "alerts.contracts_watch.ClaimCorp", app.alerts.contracts_watch.ClaimCorp),
        entry("src/alerts/projects_watch.zig Claim", "alerts.projects_watch.Claim", app.alerts.projects_watch.Claim),
        entry("src/alerts/industry_watch.zig Claim", "alerts.industry_watch.Claim", app.alerts.industry_watch.Claim),
        entry("src/alerts/dens_watch.zig Claim", "alerts.dens_watch.Claim", app.alerts.dens_watch.Claim),
        entry("src/alerts/stockpiles_watch.zig Claim", "alerts.stockpiles_watch.Claim", app.alerts.stockpiles_watch.Claim),
        entry("src/alerts/watch.zig SetChoices", "alerts.watch.SetChoices", app.alerts.watch.SetChoices),
        entry("src/alerts/watch.zig MarkSeen", "alerts.watch.MarkSeen", app.alerts.watch.MarkSeen),
        entry("src/alerts/mail.zig Pick", "alerts.mail.Pick", app.alerts.mail.Pick),
        entry("src/alerts/mail.zig Queue", "alerts.mail.Queue", app.alerts.mail.Queue),
        entry("src/alerts/mail.zig Drop", "alerts.mail.Drop", app.alerts.mail.Drop),
        entry("src/alerts/mail.zig Hold", "alerts.mail.Hold", app.alerts.mail.Hold),
        entry("src/alerts/hook.zig Pick", "alerts.hook.Pick", app.alerts.hook.Pick),
        entry("src/alerts/hook.zig Posted", "alerts.hook.Posted", app.alerts.hook.Posted),
        entry("src/alerts/hook.zig Failed", "alerts.hook.Failed", app.alerts.hook.Failed),
        entry("src/alerts/hook.zig Limited", "alerts.hook.Limited", app.alerts.hook.Limited),
        entry("src/alerts/hook.zig Gone", "alerts.hook.Gone", app.alerts.hook.Gone),
        entry("src/alerts/hook.zig Drop", "alerts.hook.Drop", app.alerts.hook.Drop),
        entry("src/alerts/hook.zig Hold", "alerts.hook.Hold", app.alerts.hook.Hold),
        entry("src/alerts/hook.zig ChangeHook", "alerts.hook.ChangeHook", app.alerts.hook.ChangeHook),
        entry("src/admin/availability.zig ListAvailability", "admin.availability.ListAvailability", a.availability.ListAvailability),
        entry("src/admin/checkin.zig Candidates", "admin.checkin.Candidates", a.checkin.Candidates),
        entry("src/admin/checkin.zig Queue", "admin.checkin.Queue", a.checkin.Queue),
        entry("src/admin/group_reads.zig ListGroups", "admin.group_reads.ListGroups", a.group_reads.ListGroups),
        entry("src/admin/group_reads.zig ReadGroup", "admin.group_reads.ReadGroup", a.group_reads.ReadGroup),
        entry("src/admin/group_reads.zig ListRequests", "admin.group_reads.ListRequests", a.group_reads.ListRequests),
        entry("src/admin/group_reads.zig FindPerson", "admin.group_reads.FindPerson", a.group_reads.FindPerson),
        entry("src/admin/inactivity.zig ListInactive", "admin.inactivity.ListInactive", a.inactivity.ListInactive),
        entry("src/admin/leave_list.zig ListLeaves", "admin.leave_list.ListLeaves", a.leave_list.ListLeaves),
        entry("src/admin/user_reads.zig ListUsers", "admin.user_reads.ListUsers", a.user_reads.ListUsers),
        entry("src/admin/user_reads.zig ReadUser", "admin.user_reads.ReadUser", a.user_reads.ReadUser),
        entry("src/esi/affiliation.zig DueBatch", "esi.affiliation.DueBatch", e.affiliation.DueBatch),
        entry("src/esi/affiliation.zig Store", "esi.affiliation.Store", e.affiliation.Store),
        entry("src/esi/affiliation.zig Defer", "esi.affiliation.Defer", e.affiliation.Defer),
        entry("src/esi/character_store.zig Plan", "esi.character_store.Plan", e.character_store.Plan),
        entry("src/esi/character_store.zig StoreSkills", "esi.character_store.StoreSkills", e.character_store.StoreSkills),
        entry("src/esi/character_store.zig StoreQueue", "esi.character_store.StoreQueue", e.character_store.StoreQueue),
        entry("src/esi/character_store.zig StoreLocation", "esi.character_store.StoreLocation", e.character_store.StoreLocation),
        entry("src/esi/character_store.zig StoreShip", "esi.character_store.StoreShip", e.character_store.StoreShip),
        entry("src/esi/character_store.zig StoreWallet", "esi.character_store.StoreWallet", e.character_store.StoreWallet),
        entry("src/esi/character_store.zig Unchanged", "esi.character_store.Unchanged", e.character_store.Unchanged),
        entry("src/esi/character_store.zig StoreOnline", "esi.character_store.StoreOnline", e.character_store.StoreOnline),
        entry("src/esi/character_store.zig Refused", "esi.character_store.Refused", e.character_store.Refused),
        entry("src/esi/inventory_store.zig Begin", "esi.inventory_store.Begin", e.inventory_store.Begin),
        entry("src/esi/inventory_store.zig StoreItems", "esi.inventory_store.StoreItems", e.inventory_store.StoreItems),
        entry("src/esi/inventory_store.zig StoreBlueprints", "esi.inventory_store.StoreBlueprints", e.inventory_store.StoreBlueprints),
        entry("src/esi/inventory_store.zig NamesWanted", "esi.inventory_store.NamesWanted", e.inventory_store.NamesWanted),
        entry("src/esi/inventory_store.zig StoreNames", "esi.inventory_store.StoreNames", e.inventory_store.StoreNames),
        entry("src/esi/inventory_store.zig Switch", "esi.inventory_store.Switch", e.inventory_store.Switch),
        entry("src/esi/inventory_store.zig Stop", "esi.inventory_store.Stop", e.inventory_store.Stop),
        entry("src/esi/planets_store.zig Begin", "esi.planets_store.Begin", e.planets_store.Begin),
        entry("src/esi/planets_store.zig StoreColony", "esi.planets_store.StoreColony", e.planets_store.StoreColony),
        entry("src/esi/planets_store.zig Switch", "esi.planets_store.Switch", e.planets_store.Switch),
        entry("src/esi/planets_store.zig Stop", "esi.planets_store.Stop", e.planets_store.Stop),
        entry("src/esi/contracts_store.zig Begin", "esi.contracts_store.Begin", e.contracts_store.Begin),
        entry("src/esi/contracts_store.zig StoreBatch", "esi.contracts_store.StoreBatch", e.contracts_store.StoreBatch),
        entry("src/esi/contracts_store.zig Switch", "esi.contracts_store.Switch", e.contracts_store.Switch),
        entry("src/esi/contracts_store.zig Stop", "esi.contracts_store.Stop", e.contracts_store.Stop),
        entry("src/esi/projects_store.zig Begin", "esi.projects_store.Begin", e.projects_store.Begin),
        entry("src/esi/projects_store.zig StorePage", "esi.projects_store.StorePage", e.projects_store.StorePage),
        entry("src/esi/projects_store.zig Restart", "esi.projects_store.Restart", e.projects_store.Restart),
        entry("src/esi/projects_store.zig DueDetails", "esi.projects_store.DueDetails", e.projects_store.DueDetails),
        entry("src/esi/projects_store.zig StoreDetail", "esi.projects_store.StoreDetail", e.projects_store.StoreDetail),
        entry("src/esi/projects_store.zig Switch", "esi.projects_store.Switch", e.projects_store.Switch),
        entry("src/esi/projects_store.zig Stop", "esi.projects_store.Stop", e.projects_store.Stop),
        entry("src/esi/industry_jobs_store.zig StoreJobs", "esi.industry_jobs_store.StoreJobs", e.industry_jobs_store.StoreJobs),
        entry("src/esi/dens_store.zig Begin", "esi.dens_store.Begin", e.dens_store.Begin),
        entry("src/esi/dens_store.zig StoreList", "esi.dens_store.StoreList", e.dens_store.StoreList),
        entry("src/esi/dens_store.zig DueDens", "esi.dens_store.DueDens", e.dens_store.DueDens),
        entry("src/esi/dens_store.zig StoreDen", "esi.dens_store.StoreDen", e.dens_store.StoreDen),
        entry("src/esi/dens_store.zig StoreOperations", "esi.dens_store.StoreOperations", e.dens_store.StoreOperations),
        entry("src/esi/dens_store.zig DueOperations", "esi.dens_store.DueOperations", e.dens_store.DueOperations),
        entry("src/esi/dens_store.zig StoreOperation", "esi.dens_store.StoreOperation", e.dens_store.StoreOperation),
        entry("src/esi/dens_store.zig Switch", "esi.dens_store.Switch", e.dens_store.Switch),
        entry("src/esi/dens_store.zig Stop", "esi.dens_store.Stop", e.dens_store.Stop),
        entry("src/esi/structures_store.zig Wanted", "esi.structures_store.Wanted", e.structures_store.Wanted),
        entry("src/esi/structures_store.zig Keep", "esi.structures_store.Keep", e.structures_store.Keep),
        entry("src/esi/names.zig DueBatch", "esi.names.DueBatch", e.names.DueBatch),
        entry("src/esi/names.zig Store", "esi.names.Store", e.names.Store),
        entry("src/esi/names.zig Defer", "esi.names.Defer", e.names.Defer),
        entry("src/esi/online.zig Claim", "esi.online.Claim", e.online.Claim),
        entry("src/sde/store.zig UpsertTypes", "sde.store.UpsertTypes", app.sde.store.UpsertTypes),
        entry("src/sde/store.zig UpsertGroups", "sde.store.UpsertGroups", app.sde.store.UpsertGroups),
        entry("src/sde/store.zig UpsertCategories", "sde.store.UpsertCategories", app.sde.store.UpsertCategories),
        entry("src/sde/store.zig UpsertSchematics", "sde.store.UpsertSchematics", app.sde.store.UpsertSchematics),
        entry("src/sde/store.zig UpsertSystems", "sde.store.UpsertSystems", app.sde.store.UpsertSystems),
        entry("src/esi/industry.zig State", "esi.industry.State", app.esi.industry.State),
        entry("src/esi/industry.zig StorePrices", "esi.industry.StorePrices", app.esi.industry.StorePrices),
        entry("src/esi/industry.zig StoreSystems", "esi.industry.StoreSystems", app.esi.industry.StoreSystems),
        entry("src/sde/store.zig UpsertBlueprints", "sde.store.UpsertBlueprints", app.sde.store.UpsertBlueprints),
        entry("src/sde/store.zig UpsertSkills", "sde.store.UpsertSkills", app.sde.store.UpsertSkills),
        entry("src/esi/attributes_store.zig StoreAttributes", "esi.attributes_store.StoreAttributes", app.esi.attributes_store.StoreAttributes),
        entry("src/sde/store.zig Versions", "sde.store.Versions", app.sde.store.Versions),
        entry("src/industry/fill.zig Stamp", "industry.fill.Stamp", app.industry.fill.Stamp),
        entry("src/industry/fill.zig Recipes", "industry.fill.Recipes", app.industry.fill.Recipes),
        entry("src/industry/fill.zig Items", "industry.fill.Items", app.industry.fill.Items),
        entry("src/industry/mine.zig Who", "industry.mine.Who", app.industry.mine.Who),
        entry("src/industry/mine.zig Best", "industry.mine.Best", app.industry.mine.Best),
        entry("src/industry/mine.zig Held", "industry.mine.Held", app.industry.mine.Held),
        entry("src/industry/mine.zig Skills", "industry.mine.Skills", app.industry.mine.Skills),
        entry("src/industry/mine.zig System", "industry.mine.System", app.industry.mine.System),
        entry("src/industry/mine.zig Owned", "industry.mine.Owned", app.industry.mine.Owned),
        entry("src/industry/mine.zig Stock", "industry.mine.Stock", app.industry.mine.Stock),
        entry("src/industry/mine.zig Activities", "industry.mine.Activities", app.industry.mine.Activities),
        entry("src/industry/mine.zig Names", "industry.mine.Names", app.industry.mine.Names),
        entry("src/industry/mine.zig Slots", "industry.mine.Slots", app.industry.mine.Slots),
        entry("src/live/group_list.zig ReadPage", "live.group_list.ReadPage", app.live.group_list.ReadPage),
        entry("src/mail/queue.zig EnqueueTopic", "mail.queue.EnqueueTopic", m.EnqueueTopic),
        entry("src/mail/queue.zig Enqueue", "mail.queue.Enqueue", m.Enqueue),
        entry("src/mail/queue.zig Expire", "mail.queue.Expire", m.Expire),
        entry("src/mail/queue.zig Claim", "mail.queue.Claim", m.Claim),
        entry("src/mail/queue.zig Sent", "mail.queue.Sent", m.Sent),
        entry("src/mail/queue.zig Drop", "mail.queue.Drop", m.Drop),
        entry("src/mail/queue.zig Wait", "mail.queue.Wait", m.Wait),
        entry("src/pg/migrate.zig Migrator", "pg.migrate.Read", migrate.Migrator(&migrate.schema).Read),
        entry("src/pg/roles.zig CheckRead", "pg.roles.CheckRead", app.pg.roles.CheckRead),
        entry("src/storage/audit.zig Append", "storage.audit.Append", app.storage.audit.Append),
        entry("src/tokens/store.zig KeysInUse", "tokens.store.KeysInUse", t.KeysInUse),
        entry("src/tokens/store.zig Checks", "tokens.store.Checks", t.Checks),
        entry("src/tokens/store.zig InsertCheck", "tokens.store.InsertCheck", t.InsertCheck),
        entry("src/tokens/store.zig Store", "tokens.store.Store", t.Store),
        entry("src/tokens/store.zig SweepBatch", "tokens.store.SweepBatch", t.SweepBatch),
        entry("src/tokens/store.zig Reseal", "tokens.store.Reseal", t.Reseal),
        entry("src/tokens/store.zig ContactSweepBatch", "tokens.store.ContactSweepBatch.confirmed", t.ContactSweepBatch(.confirmed)),
        entry("src/tokens/store.zig ContactSweepBatch", "tokens.store.ContactSweepBatch.pending", t.ContactSweepBatch(.pending)),
        entry("src/tokens/store.zig ContactReseal", "tokens.store.ContactReseal.confirmed", t.ContactReseal(.confirmed)),
        entry("src/tokens/store.zig ContactReseal", "tokens.store.ContactReseal.pending", t.ContactReseal(.pending)),
        entry("src/tokens/store.zig HookSweepBatch", "tokens.store.HookSweepBatch", t.HookSweepBatch),
        entry("src/tokens/store.zig HookReseal", "tokens.store.HookReseal", t.HookReseal),
        entry("src/tokens/store.zig Read", "tokens.store.Read", t.Read),
        entry("src/tokens/store.zig Refreshed", "tokens.store.Refreshed", t.Refreshed),
        entry("src/tokens/store.zig Forget", "tokens.store.Forget", t.Forget),
        entry("src/users/account.zig ReadAccount", "users.account.ReadAccount", u.account.ReadAccount),
        entry("src/users/account.zig SaveAccount", "users.account.SaveAccount", u.account.SaveAccount),
        entry("src/users/contact.zig ReadContact", "users.contact.ReadContact", u.contact.ReadContact),
        entry("src/users/contact.zig SetPending", "users.contact.SetPending", u.contact.SetPending),
        entry("src/users/contact.zig ReadPending", "users.contact.ReadPending", u.contact.ReadPending),
        entry("src/users/contact.zig Confirm", "users.contact.Confirm", u.contact.Confirm),
        entry("src/users/contact.zig Remove", "users.contact.Remove", u.contact.Remove),
        entry("src/users/contact_choices.zig SetChoices", "users.contact_choices.SetChoices", u.contact_choices.SetChoices),
        entry("src/users/contact_choices.zig TurnOff", "users.contact_choices.TurnOff.leadership", u.contact_choices.TurnOff(.leadership)),
        entry("src/users/contact_choices.zig TurnOff", "users.contact_choices.TurnOff.alerts", u.contact_choices.TurnOff(.alerts)),
        entry("src/users/features.zig SetFeatures", "users.features.SetFeatures", u.features.SetFeatures),
        entry("src/users/features.zig RemoveAccess", "users.features.RemoveAccess", u.features.RemoveAccess),
        entry("src/users/leave.zig ReadLeave", "users.leave.ReadLeave", u.leave.ReadLeave),
        entry("src/users/leave.zig SaveLeave", "users.leave.SaveLeave", u.leave.SaveLeave),
        entry("src/users/my_characters.zig List", "users.my_characters.List", u.my_characters.List),
        entry("src/users/my_characters.zig Detail", "users.my_characters.Detail", u.my_characters.Detail),
        entry("src/users/inventory.zig WhoList", "users.inventory.WhoList", u.inventory.WhoList),
        entry("src/users/inventory.zig Rows", "users.inventory.Rows", u.inventory.Rows),
        entry("src/users/inventory_value.zig Sums", "users.inventory_value.Sums", u.inventory_value.Sums),
        entry("src/users/planets.zig WhoList", "users.planets.WhoList", u.planets.WhoList),
        entry("src/users/planets.zig Lines", "users.planets.Lines", u.planets.Lines),
        entry("src/users/industry.zig WhoList", "users.industry.WhoList", u.industry.WhoList),
        entry("src/users/industry.zig Jobs", "users.industry.Jobs", u.industry.Jobs),
        entry("src/users/today.zig Needs", "users.today.Needs", u.today.Needs),
        entry("src/users/fats.zig Ask", "users.fats.Ask", u.fats.Ask),
        entry("src/users/fats.zig Store", "users.fats.Store", u.fats.Store),
        entry("src/users/fats.zig RemovePerson", "users.fats.RemovePerson", u.fats.RemovePerson),
        entry("src/users/fats.zig RemoveRecord", "users.fats.RemoveRecord", u.fats.RemoveRecord),
        entry("src/users/fats.zig SetCommander", "users.fats.SetCommander", u.fats.SetCommander),
        entry("src/users/fats.zig MakeLink", "users.fats.MakeLink", u.fats.MakeLink),
        entry("src/users/fats.zig Join", "users.fats.Join", u.fats.Join),
        entry("src/users/fats.zig Sweep", "users.fats.Sweep", u.fats.Sweep),
        entry("src/users/fats_page.zig Page", "users.fats_page.Page", u.fats_page.Page),
        entry("src/users/shopping.zig Lists", "users.shopping.Lists", u.shopping.Lists),
        entry("src/users/shopping.zig Make", "users.shopping.Make", u.shopping.Make),
        entry("src/users/shopping.zig Copy", "users.shopping.Copy", u.shopping.Copy),
        entry("src/users/shopping.zig Rename", "users.shopping.Rename", u.shopping.Rename),
        entry("src/users/shopping.zig Delete", "users.shopping.Delete", u.shopping.Delete),
        entry("src/users/shopping.zig SetAmount", "users.shopping.SetAmount", u.shopping.SetAmount),
        entry("src/users/shopping.zig Remove", "users.shopping.Remove", u.shopping.Remove),
        entry("src/users/shopping.zig AddTypes", "users.shopping.AddTypes", u.shopping.AddTypes),
        entry("src/users/shopping.zig AddNamed", "users.shopping.AddNamed", u.shopping.AddNamed),
        entry("src/users/shopping.zig Head", "users.shopping.Head", u.shopping.Head),
        entry("src/users/shopping.zig Things", "users.shopping.Things", u.shopping.Things),
        entry("src/users/stockpiles.zig Make", "users.stockpiles.Make", u.stockpiles.Make),
        entry("src/users/stockpiles.zig Rename", "users.stockpiles.Rename", u.stockpiles.Rename),
        entry("src/users/stockpiles.zig Delete", "users.stockpiles.Delete", u.stockpiles.Delete),
        entry("src/users/stockpiles.zig SetPlace", "users.stockpiles.SetPlace", u.stockpiles.SetPlace),
        entry("src/users/stockpiles.zig SetAlerts", "users.stockpiles.SetAlerts", u.stockpiles.SetAlerts),
        entry("src/users/stockpiles.zig SetCharacters", "users.stockpiles.SetCharacters", u.stockpiles.SetCharacters),
        entry("src/users/stockpiles.zig SetThing", "users.stockpiles.SetThing", u.stockpiles.SetThing),
        entry("src/users/stockpiles.zig Remove", "users.stockpiles.Remove", u.stockpiles.Remove),
        entry("src/users/stockpiles.zig AddTypes", "users.stockpiles.AddTypes", u.stockpiles.AddTypes),
        entry("src/users/stockpiles.zig AddNamed", "users.stockpiles.AddNamed", u.stockpiles.AddNamed),
        entry("src/users/stockpiles.zig AddList", "users.stockpiles.AddList", u.stockpiles.AddList),
        entry("src/users/stockpiles.zig Stockpiles", "users.stockpiles.Stockpiles", u.stockpiles.Stockpiles),
        entry("src/users/stockpiles.zig Head", "users.stockpiles.Head", u.stockpiles.Head),
        entry("src/users/stockpiles.zig Characters", "users.stockpiles.Characters", u.stockpiles.Characters),
        entry("src/users/stockpiles.zig Things", "users.stockpiles.Things", u.stockpiles.Things),
        entry("src/users/stockpiles.zig ToList", "users.stockpiles.ToList", u.stockpiles.ToList),
        entry("src/users/stockpiles.zig Find", "users.stockpiles.Find", u.stockpiles.Find),
        entry("src/users/training.zig AddPlan", "users.training.AddPlan", u.training.AddPlan),
        entry("src/users/training.zig RemovePlan", "users.training.RemovePlan", u.training.RemovePlan),
        entry("src/users/training.zig Plan", "users.training.Plan", u.training.Plan),
        entry("src/users/dens.zig WhoList", "users.dens.WhoList", u.dens.WhoList),
        entry("src/users/dens.zig Lines", "users.dens.Lines", u.dens.Lines),
        entry("src/users/contracts.zig WhoContracts", "users.contracts.WhoContracts", u.contracts.WhoContracts),
        entry("src/users/contracts.zig WhoProjects", "users.contracts.WhoProjects", u.contracts.WhoProjects),
        entry("src/users/contracts.zig Rows", "users.contracts.Rows", u.contracts.Rows),
        entry("src/users/contracts.zig Projects", "users.contracts.Projects", u.contracts.Projects),
        entry("src/users/notifications.zig Read", "users.notifications.Read", u.notifications.Read),
        entry("src/users/root.zig Find", "users.Find", u.Find),
        entry("src/users/root.zig CreateUser", "users.CreateUser", u.CreateUser),
        entry("src/users/root.zig LinkAlt", "users.LinkAlt", u.LinkAlt),
        entry("src/users/root.zig Unlink", "users.Unlink", u.Unlink),
        entry("src/users/root.zig NameMain", "users.NameMain", u.NameMain),
        entry("src/users/root.zig ChooseMain", "users.ChooseMain", u.ChooseMain),
        entry("src/users/root.zig RemoveCharacter", "users.RemoveCharacter", u.RemoveCharacter),
        entry("src/users/root.zig SetLabel", "users.SetLabel", u.SetLabel),
        entry("src/users/root.zig ListCharacters", "users.ListCharacters", u.ListCharacters),
        entry("src/users/setup.zig ReadSetup", "users.setup.ReadSetup", u.setup.ReadSetup),
    };
};

/// The group statements, one per action, from src/storage/groups.zig's one declaration.
const group_entries = blk: {
    const groups = app.storage.groups;
    const actions = std.enums.values(groups.Action);
    var list: [actions.len]Entry = undefined;
    for (actions, 0..) |action, index| {
        list[index] = entry("src/storage/groups.zig StatementOf", "storage.groups." ++ @tagName(action), groups.StatementOf(action));
    }
    break :blk list;
};

/// Every statement the app sends while it runs.
pub const statements: []const Entry = &(plain ++ group_entries);

/// The names sweep's query from before #204: it joined every ID the characters hold to
/// eve_names, so it read whole tables. The plan reader must catch it, or it proves nothing.
const before_204 = Entry{
    .site = "",
    .name = "before-204",
    .text = "SELECT u.id FROM (SELECT skill_id AS id FROM character_skills UNION SELECT skill_id FROM character_queue " ++
        "UNION SELECT ship_type_id FROM character_state UNION SELECT system_id FROM character_state " ++
        "UNION SELECT station_id FROM character_state UNION SELECT corporation_id FROM characters " ++
        "UNION SELECT alliance_id FROM characters) AS u LEFT JOIN eve_names AS n ON n.id = u.id " ++
        "WHERE u.id BETWEEN 1 AND 2147483647 AND (n.id IS NULL OR n.due_at <= now()) " ++
        "ORDER BY n.due_at NULLS FIRST, u.id LIMIT 1000",
    .types = &.{},
};

/// A table, or a statement and a table, and why reading all of it is fine.
pub const Listed = struct { name: []const u8, table: []const u8, reason: []const u8 };

pub const Lists = struct {
    /// Tables that don't grow with people or characters: any statement may read them whole.
    fixed: []const Listed,
    /// Statements that may read a growing table whole.
    scans: []const Listed,
    /// Tables the seed leaves without rows.
    empty: []const Listed,
};

const everyone = "a leadership page that lists everyone, a page at a time, in an order no one index holds";
const unseen = "unseen counts from the later of two times, or from a stretch in game, across several tables, so no one index orders the people by it";
const availability = "the availability page shows every person's hours and main at once, to leadership only";
const key_check = "runs once at start, to check that every key a stored row is sealed under is configured";

pub const lists = Lists{
    .fixed = &.{
        .{ .name = "", .table = "groups", .reason = "at most constants.groups_max (2,048) rows, capped by a trigger" },
        .{ .name = "", .table = "token_key_checks", .reason = "one row a token key, at most 256" },
        .{ .name = "", .table = "schema_migrations", .reason = "one row a migration" },
        .{ .name = "", .table = "sde_tables", .reason = "one row a static data table, seven" },
        .{ .name = "", .table = "sde_types", .reason = "EVE's types: some 50,000, whatever the number of people" },
        .{ .name = "", .table = "sde_groups", .reason = "EVE's groups: some 1,500" },
        .{ .name = "", .table = "sde_categories", .reason = "EVE's categories: some 50" },
        .{ .name = "", .table = "sde_schematics", .reason = "EVE's planet schematics: some 70" },
        .{ .name = "", .table = "sde_systems", .reason = "EVE's solar systems: some 8,500" },
        .{ .name = "", .table = "industry_reads", .reason = "one row a kind of public industry data, two" },
        .{ .name = "", .table = "eve_prices", .reason = "EVE's public prices: some 15,000, whatever the number of people" },
        .{ .name = "", .table = "eve_cost_indexes", .reason = "EVE's cost indexes: some 5,400 solar systems" },
        .{ .name = "", .table = "sde_blueprints", .reason = "EVE's blueprints and reaction formulas: some 5,200" },
        .{ .name = "", .table = "fleet_commanders", .reason = "given by hand on the admin pages: a few dozen fleet commanders, whatever the number of people" },
        .{ .name = "", .table = "fleet_asks", .reason = "commanders' asks of the last day only, one a character of theirs, swept: it doesn't grow with people" },
        .{ .name = "", .table = "fleet_claims", .reason = "the fleets recorded in the last 30 minutes only, swept" },
        .{ .name = "", .table = "fleet_links", .reason = "the join links of the last 20 minutes only, swept" },
        .{ .name = "", .table = "sde_skills", .reason = "EVE's skills: some 500, whatever the number of people" },
    },
    .scans = &.{
        .{ .name = "admin.availability.ListAvailability", .table = "users", .reason = availability },
        .{ .name = "admin.availability.ListAvailability", .table = "characters", .reason = availability },
        .{ .name = "admin.checkin.Candidates", .table = "users", .reason = unseen },
        .{ .name = "admin.checkin.Candidates", .table = "user_features", .reason = unseen },
        .{ .name = "admin.inactivity.ListInactive", .table = "users", .reason = unseen },
        .{ .name = "admin.inactivity.ListInactive", .table = "user_features", .reason = unseen },
        .{ .name = "admin.inactivity.ListInactive", .table = "contact_addresses", .reason = unseen },
        .{ .name = "admin.group_reads.ReadGroup", .table = "users", .reason = "a group can hold most people: hashing them once beats a lookup a member" },
        .{ .name = "admin.group_reads.ListRequests", .table = "group_requests", .reason = everyone },
        .{ .name = "admin.group_reads.ListRequests", .table = "users", .reason = everyone },
        .{ .name = "admin.group_reads.ListRequests", .table = "characters", .reason = everyone },
        .{ .name = "users.fats.Sweep", .table = "fleet_records", .reason = "fleets grow with time, not people, and the sweep keeps two years: some 1,500 to 5,000 rows" },
        .{ .name = "mail.queue.Expire", .table = "mail_queue", .reason = "holds only mail not yet sent, given up after a fixed number of hours, so it doesn't grow with people" },
        .{ .name = "tokens.store.KeysInUse", .table = "esi_tokens", .reason = key_check },
        .{ .name = "tokens.store.KeysInUse", .table = "mail_queue", .reason = key_check },
        .{ .name = "tokens.store.KeysInUse", .table = "contact_addresses", .reason = key_check },
        .{ .name = "tokens.store.KeysInUse", .table = "alert_hooks", .reason = key_check },
    },
    .empty = &.{
        .{ .name = "", .table = "token_key_checks", .reason = "the server writes it at its first start, sealed with its own keys" },
        .{ .name = "", .table = "schema_migrations", .reason = "this load runs the migrations as plain SQL; the server records each as it applies it" },
    },
};

/// Lines of psql output the reader takes, and the longest line.
const lines_max: u32 = 1 << 20;
const line_size_max: u32 = 64 * 1024;
const marker = "@@ ";
const empty_section = "empty";
const end_section = "end";

/// Prints that a statement's `table` has no rows: one table name a line, in name order.
const empty_query = "SELECT c.relname FROM pg_class c JOIN pg_namespace n ON n.oid = c.relnamespace " ++
    "WHERE n.nspname = 'public' AND c.relkind IN ('r', 'p') AND NOT (xpath('/row/e/text()', " ++
    "query_to_xml(format('SELECT EXISTS (SELECT 1 FROM %I) AS e', c.relname), false, true, '')))[1]::text::boolean " ++
    "ORDER BY 1;";

fn printSchema(writer: *std.Io.Writer) !void {
    comptime assert(migrate.schema.len > 0);
    const before = writer.end;
    // The table that records them, which the server creates first.
    try writer.print("{s}\n;\n", .{migrate.Migrator(&migrate.schema).create_query});
    inline for (migrate.schema, 0..) |migration, index| {
        comptime assert(migration.version == index + 1);
        try writer.print("{s}\n;\n", .{migration.sql});
    }
    assert(writer.end > before);
}

fn printPlans(writer: *std.Io.Writer) !void {
    comptime assert(statements.len > 0 and statements.len <= statements_max);
    const before = writer.end;
    try writer.writeAll("\\set ON_ERROR_STOP 1\nSET plan_cache_mode = force_generic_plan;\n");
    for (statements) |statement| try printOne(writer, statement);
    try printOne(writer, before_204);
    try writer.print("\\echo {s}{s}\n{s}\n\\echo {s}{s}\n", .{ marker, empty_section, empty_query, marker, end_section });
    assert(writer.end > before);
}

/// PREPARE, a marker, and EXPLAIN EXECUTE with a NULL for every parameter: under
/// force_generic_plan the plan is the one kept for any values.
fn printOne(writer: *std.Io.Writer, statement: Entry) !void {
    assert(statement.name.len > 0 and statement.text.len > 0);
    assert(std.mem.findScalar(u8, statement.name, '"') == null);
    try writer.print("PREPARE \"{s}\"", .{statement.name});
    for (statement.types, 0..) |kind, index| {
        try writer.print("{s}{t}", .{ if (index == 0) " (" else ", ", kind });
    }
    if (statement.types.len > 0) try writer.writeAll(")");
    try writer.print(" AS {s};\n\\echo {s}{s}\nEXPLAIN EXECUTE \"{s}\"", .{ statement.text, marker, statement.name, statement.name });
    for (statement.types, 0..) |_, index| try writer.writeAll(if (index == 0) "(NULL" else ", NULL");
    try writer.writeAll(if (statement.types.len > 0) ");\n" else ";\n");
}

const statements_max: u32 = 256;
const listed_max: u32 = 64;
const reported_max: u32 = 64;

pub const Result = struct { breaches: u32, sections: u32 };

const Section = union(enum) { none, statement: u32, before, empty, end };

/// What the reader has seen so far.
const Reading = struct {
    names: []const []const u8,
    lists: Lists,
    out: *std.Io.Writer,
    section: Section = .none,
    seen: [statements_max]bool = @splat(false),
    scans_used: [listed_max]bool = @splat(false),
    empty_used: [listed_max]bool = @splat(false),
    before_caught: bool = false,
    /// The tables already reported in this section, so a table read twice shows once.
    reported: [reported_max][]const u8 = undefined,
    reported_count: u32 = 0,
    breaches: u32 = 0,
    sections: u32 = 0,

    fn breach(reading: *Reading, comptime format: []const u8, arguments: anytype) !void {
        const before = reading.breaches;
        try reading.out.print(format ++ "\n", arguments);
        reading.breaches += 1;
        assert(reading.breaches == before + 1);
    }

    fn startSection(reading: *Reading, name: []const u8) !void {
        assert(name.len > 0);
        const before = reading.sections;
        reading.sections += 1;
        reading.reported_count = 0;
        if (std.mem.eql(u8, name, before_204.name)) {
            reading.section = .before;
        } else if (std.mem.eql(u8, name, empty_section)) {
            reading.section = .empty;
        } else if (std.mem.eql(u8, name, end_section)) {
            reading.section = .end;
        } else if (indexOf(reading.names, name)) |index| {
            reading.section = .{ .statement = index };
            reading.seen[index] = true;
        } else {
            reading.section = .none;
            try reading.breach("{s}: not a statement on the list", .{name});
        }
        assert(reading.sections == before + 1);
    }

    fn line(reading: *Reading, text: []const u8) !void {
        assert(text.len <= line_size_max);
        switch (reading.section) {
            .none, .end => {},
            .empty => if (text.len > 0) {
                const index = listedIndex(reading.lists.empty, "", text) orelse
                    return reading.breach("{s}: no rows after the seed, and not listed", .{text});
                reading.empty_used[index] = true;
            },
            .before, .statement => {
                const table = scannedTable(text) orelse return;
                if (listedIndex(reading.lists.fixed, "", table) != null) return;
                if (reading.section == .before) {
                    reading.before_caught = true;
                    return;
                }
                const name = reading.names[reading.section.statement];
                if (listedIndex(reading.lists.scans, name, table)) |index| {
                    reading.scans_used[index] = true;
                    return;
                }
                for (reading.reported[0..reading.reported_count]) |seen| {
                    if (std.mem.eql(u8, seen, table)) return;
                }
                if (reading.reported_count == reported_max) return error.TooManyTables;
                reading.reported[reading.reported_count] = table;
                reading.reported_count += 1;
                try reading.breach("{s}: reads all of {s}", .{ name, table });
            },
        }
    }

    fn finish(reading: *Reading) !void {
        assert(reading.names.len <= statements_max);
        assert(reading.lists.scans.len <= listed_max and reading.lists.empty.len <= listed_max);
        for (reading.names, 0..) |name, index| {
            if (!reading.seen[index]) try reading.breach("{s}: no plan in the output", .{name});
        }
        if (reading.section != .end) try reading.breach("the output ends before the end marker", .{});
        if (!reading.before_caught) try reading.breach("{s}: the reader missed its whole-table reads", .{before_204.name});
        // Plans move with the statistics ANALYZE samples, so an entry not needed this time is
        // a note, not a breach.
        for (reading.lists.scans, 0..) |listed, index| {
            if (!reading.scans_used[index]) try reading.out.print("note: {s} didn't read all of {s} this time\n", .{ listed.name, listed.table });
        }
        for (reading.lists.empty, 0..) |listed, index| {
            if (!reading.empty_used[index]) try reading.breach("{s}: listed as empty, but has rows", .{listed.table});
        }
    }
};

fn indexOf(names: []const []const u8, name: []const u8) ?u32 {
    assert(name.len > 0);
    assert(names.len <= statements_max);
    for (names, 0..) |candidate, index| {
        if (std.mem.eql(u8, candidate, name)) return @intCast(index);
    }
    return null;
}

fn listedIndex(listed: []const Listed, name: []const u8, table: []const u8) ?u32 {
    assert(table.len > 0);
    assert(listed.len <= listed_max);
    for (listed, 0..) |item, index| {
        if (std.mem.eql(u8, item.name, name) and std.mem.eql(u8, item.table, table)) return @intCast(index);
    }
    return null;
}

/// The table a plan line reads whole ("Seq Scan on users u", "Parallel Seq Scan on ..."),
/// or null.
fn scannedTable(text: []const u8) ?[]const u8 {
    const needle = "Seq Scan on ";
    assert(text.len <= line_size_max);
    const at = std.mem.find(u8, text, needle) orelse return null;
    const start = at + needle.len;
    var end = start;
    while (end < text.len) : (end += 1) {
        const c = text[end];
        if (!(std.ascii.isAlphanumeric(c) or c == '_')) break;
    }
    assert(end <= text.len);
    return if (end > start) text[start..end] else null;
}

/// Reads what psql printed for `plans`, writing a line on `out` for each breach.
pub fn check(text: []const u8, names: []const []const u8, checked: Lists, out: *std.Io.Writer) !Result {
    assert(names.len > 0 and names.len <= statements_max);
    var reading: Reading = .{ .names = names, .lists = checked, .out = out };
    var lines = std.mem.splitScalar(u8, text, '\n');
    for (0..lines_max) |_| {
        const raw = lines.next() orelse break;
        const trimmed = std.mem.trim(u8, raw, " \r");
        if (trimmed.len > line_size_max) return error.LineTooLong;
        if (std.mem.startsWith(u8, trimmed, marker)) {
            try reading.startSection(trimmed[marker.len..]);
        } else {
            try reading.line(trimmed);
        }
    } else return error.TooManyLines;
    try reading.finish();
    assert(reading.sections <= lines_max);
    return .{ .breaches = reading.breaches, .sections = reading.sections };
}

/// Adds "path name" to `sites` for each top-level declaration of `source` outside tests
/// that calls query.Statement.
fn sitesOf(arena: Allocator, path: []const u8, source: [:0]const u8, sites: *std.ArrayList([]const u8)) !void {
    assert(path.len > 0);
    const before = sites.items.len;
    var tree = try Ast.parse(arena, source, .{});
    if (tree.errors.len > 0) return error.ParseFailed;
    for (tree.rootDecls()) |node| {
        const name_token = nameOf(&tree, node) orelse continue;
        const first = tree.firstToken(node);
        const last = tree.lastToken(node);
        var token = first;
        while (token + 3 <= last) : (token += 1) {
            if (!std.mem.eql(u8, tree.tokenSlice(token), "query")) continue;
            if (!std.mem.eql(u8, tree.tokenSlice(token + 1), ".")) continue;
            if (!std.mem.eql(u8, tree.tokenSlice(token + 2), "Statement")) continue;
            if (!std.mem.eql(u8, tree.tokenSlice(token + 3), "(")) continue;
            try sites.append(arena, try std.fmt.allocPrint(arena, "{s} {s}", .{ path, tree.tokenSlice(name_token) }));
            break;
        }
    }
    assert(sites.items.len >= before);
}

/// The name token of a top-level constant or function; null for tests and the rest.
fn nameOf(tree: *const Ast, node: Ast.Node.Index) ?Ast.TokenIndex {
    assert(tree.nodes.len > 0);
    if (tree.fullVarDecl(node)) |decl| return decl.ast.mut_token + 1;
    if (tree.nodeTag(node) != .fn_decl) return null;
    const proto_node, _ = tree.nodeData(node).node_and_node;
    var buffer: [1]Ast.Node.Index = undefined;
    const proto = tree.fullFnProto(&buffer, proto_node) orelse return null;
    assert(proto.name_token != null);
    return proto.name_token;
}

/// Compares the sites found with the sites `listed` names, a line on `out` for each one
/// only one side has. Returns how many.
fn compareSites(found: []const []const u8, listed: []const Entry, out: *std.Io.Writer) !u32 {
    assert(listed.len > 0);
    var breaches: u32 = 0;
    for (found) |site| {
        for (listed) |item| {
            if (std.mem.eql(u8, item.site, site)) break;
        } else {
            try out.print("{s}: a statement not on the list in tools/speed_plans.zig\n", .{site});
            breaches += 1;
        }
    }
    for (listed) |item| {
        for (found) |site| {
            if (std.mem.eql(u8, item.site, site)) break;
        } else {
            try out.print("{s}: on the list, but no query.Statement there\n", .{item.site});
            breaches += 1;
        }
    }
    assert(breaches <= found.len + listed.len);
    return breaches;
}

const files_max: u32 = 2048;
const file_bytes_max: u32 = 8 << 20;

fn complete(arena: Allocator, io: std.Io, root: []const u8, out: *std.Io.Writer) !u32 {
    assert(root.len > 0);
    var sites: std.ArrayList([]const u8) = .empty;
    var root_dir = try std.Io.Dir.cwd().openDir(io, root, .{});
    defer root_dir.close(io);
    var dir = try root_dir.openDir(io, "src", .{ .iterate = true });
    defer dir.close(io);
    var walker = try dir.walk(arena);
    defer walker.deinit();
    var files: u32 = 0;
    for (0..files_max * 4) |_| {
        const found = try walker.next(io) orelse break;
        if (found.kind != .file or !std.mem.endsWith(u8, found.path, ".zig")) continue;
        files += 1;
        if (files > files_max) return error.TooManyFiles;
        const path = try std.fs.path.join(arena, &.{ "src", found.path });
        const source = try root_dir.readFileAllocOptions(io, path, arena, .limited(file_bytes_max), .of(u8), 0);
        try sitesOf(arena, path, source, &sites);
    } else return error.TooManyFiles;
    assert(files > 0);
    return compareSites(sites.items, statements, out);
}

fn namesOf(comptime list: []const Entry) [list.len][]const u8 {
    comptime assert(list.len > 0);
    var names: [list.len][]const u8 = undefined;
    for (list, 0..) |item, index| names[index] = item.name;
    comptime assert(names.len == list.len);
    return names;
}

const usage = "usage: speed_plans schema | plans | check <psql output> | complete <repository root>\n";

pub fn main(init: std.process.Init) u8 {
    const vector = init.minimal.args.vector;
    const arena = init.arena.allocator();
    assert(vector.len >= 1);
    if (vector.len > 3) {
        std.debug.print(usage, .{});
        return 2;
    }
    var output: std.Io.Writer.Allocating = .init(arena);
    const mode = if (vector.len >= 2) std.mem.span(vector[1]) else "plans";
    const breaches = run(arena, init.io, mode, if (vector.len == 3) std.mem.span(vector[2]) else null, &output.writer) catch |err| {
        std.debug.print("speed_plans: {t}\n", .{err});
        return 1;
    };
    std.debug.print("{s}", .{output.written()});
    assert(breaches == 0 or output.written().len > 0);
    return if (breaches == 0) 0 else 1;
}

fn run(arena: Allocator, io: std.Io, mode: []const u8, argument: ?[]const u8, out: *std.Io.Writer) !u32 {
    assert(mode.len > 0);
    const names = comptime namesOf(statements);
    if (std.mem.eql(u8, mode, "schema") and argument == null) {
        try printSchema(out);
        return 0;
    }
    if (std.mem.eql(u8, mode, "plans") and argument == null) {
        try printPlans(out);
        return 0;
    }
    if (std.mem.eql(u8, mode, "check")) {
        const path = argument orelse return error.Usage;
        const text = try std.Io.Dir.cwd().readFileAlloc(io, path, arena, .limited(lines_max * 128));
        const result = try check(text, &names, lists, out);
        assert(result.sections >= result.breaches or result.breaches > 0);
        return result.breaches;
    }
    if (std.mem.eql(u8, mode, "complete")) return complete(arena, io, argument orelse return error.Usage, out);
    std.debug.print(usage, .{});
    return error.Usage;
}

// ---- Tests -------------------------------------------------------------------------------

const testing = std.testing;

const test_lists = Lists{
    .fixed = &.{.{ .name = "", .table = "groups", .reason = "small" }},
    .scans = &.{.{ .name = "b", .table = "users", .reason = "lists everyone" }},
    .empty = &.{.{ .name = "", .table = "token_key_checks", .reason = "written at start" }},
};

const test_names = [_][]const u8{ "a", "b" };

const plan_before = "@@ before-204\n  ->  Seq Scan on character_skills  (cost=0.00..1.00 rows=1 width=8)\n";
const plan_tail = "@@ empty\ntoken_key_checks\n@@ end\n";

fn expectCheck(text: []const u8, breaches: u32, output: []const u8) !void {
    var buffer: [4096]u8 = undefined;
    var writer: std.Io.Writer = .fixed(&buffer);
    const result = try check(text, &test_names, test_lists, &writer);
    try testing.expectEqualStrings(output, writer.buffered());
    try testing.expectEqual(breaches, result.breaches);
}

test "check: index scans and a small table's scan pass" {
    try expectCheck("@@ a\nIndex Scan using users_pkey on users u\n  Index Cond: (id = $1)\n" ++
        "@@ b\nSeq Scan on groups g\nSeq Scan on users\n" ++ plan_before ++ plan_tail, 0, "");
}

test "check: a whole growing table fails once a statement, unless listed for it" {
    try expectCheck("@@ a\n  ->  Parallel Seq Scan on users u  (cost=1)\n  ->  Seq Scan on users\n" ++
        "  ->  Seq Scan on characters c\n@@ b\nSeq Scan on users\n" ++ plan_before ++ plan_tail, 2, "a: reads all of users\na: reads all of characters\n");
}

test "check: a listed scan not needed is a note, not a breach" {
    try expectCheck("@@ a\n@@ b\n" ++ plan_before ++ plan_tail, 0, "note: b didn't read all of users this time\n");
}

test "check: a missing plan, an unknown name and a cut-off output fail" {
    try expectCheck("@@ a\n@@ zz\nSeq Scan on users\n" ++ plan_before ++ "@@ empty\ntoken_key_checks\n", 3, "zz: not a statement on the list\nb: no plan in the output\nthe output ends before the end marker\n" ++
        "note: b didn't read all of users this time\n");
}

test "check: the old names query must be caught" {
    try expectCheck("@@ a\n@@ b\nSeq Scan on users\n@@ before-204\nIndex Scan using eve_names_pkey on eve_names\n" ++ plan_tail, 1, "before-204: the reader missed its whole-table reads\n");
}

test "check: an empty table fails unless listed, and a listed one with rows fails" {
    try expectCheck("@@ a\n@@ b\nSeq Scan on users\n" ++ plan_before ++ "@@ empty\nusers\n@@ end\n", 2, "users: no rows after the seed, and not listed\ntoken_key_checks: listed as empty, but has rows\n");
}

test "scannedTable: the table after Seq Scan on, and nothing else" {
    try testing.expectEqualStrings("character_online", scannedTable("  ->  Seq Scan on character_online o  (cost=0.00..1011.48)").?);
    try testing.expectEqualStrings("users", scannedTable("Parallel Seq Scan on users").?);
    try testing.expect(scannedTable("Index Scan using users_pkey on users u") == null);
    try testing.expect(scannedTable("Seq Scan on ") == null);
}

test "sitesOf: a constant and a function count, a test and a plain call don't" {
    var arena_state = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    var sites: std.ArrayList([]const u8) = .empty;
    try sitesOf(arena, "src/x.zig",
        \\pub const Read = query.Statement("SELECT 1", &.{}, &.{.int4});
        \\pub fn Of(comptime t: u8) type { _ = t; return query.Statement("SELECT 2", &.{}, &.{.int4}); }
        \\const other = Statement("SELECT 3", &.{}, &.{});
        \\test "t" { _ = query.Statement("SELECT 4", &.{}, &.{}); }
    , &sites);
    try testing.expectEqual(@as(usize, 2), sites.items.len);
    try testing.expectEqualStrings("src/x.zig Read", sites.items[0]);
    try testing.expectEqualStrings("src/x.zig Of", sites.items[1]);
}

test "compareSites: a site off the list and an entry with no site both fail" {
    var buffer: [512]u8 = undefined;
    var writer: std.Io.Writer = .fixed(&buffer);
    const listed = [_]Entry{
        .{ .site = "src/x.zig A", .name = "x.A", .text = "SELECT 1", .types = &.{} },
        .{ .site = "src/x.zig Gone", .name = "x.Gone", .text = "SELECT 1", .types = &.{} },
    };
    const found = [_][]const u8{ "src/x.zig A", "src/x.zig New" };
    try testing.expectEqual(@as(u32, 2), try compareSites(&found, &listed, &writer));
    try testing.expectEqualStrings("src/x.zig New: a statement not on the list in tools/speed_plans.zig\n" ++
        "src/x.zig Gone: on the list, but no query.Statement there\n", writer.buffered());
    try testing.expectEqual(@as(u32, 0), try compareSites(found[0..1], listed[0..1], &writer));
}

test "printPlans: each statement prepared and explained once, a NULL a parameter" {
    var output: std.Io.Writer.Allocating = .init(testing.allocator);
    defer output.deinit();
    try printPlans(&output.writer);
    const text = output.written();
    try testing.expectEqual(statements.len + 1, std.mem.count(u8, text, "\nEXPLAIN EXECUTE \""));
    try testing.expectEqual(statements.len + 1, std.mem.count(u8, text, "\nPREPARE \""));
    var parameters: usize = 0;
    for (statements) |statement| parameters += statement.types.len;
    var nulls: usize = 0;
    var lines = std.mem.splitScalar(u8, text, '\n');
    while (lines.next()) |line| {
        if (std.mem.startsWith(u8, line, "EXPLAIN EXECUTE ")) nulls += std.mem.count(u8, line, "NULL");
    }
    try testing.expectEqual(parameters, nulls);
    try testing.expect(std.mem.find(u8, text, "PREPARE \"users.account.ReadAccount\" (int8) AS ") != null);
    try testing.expect(std.mem.endsWith(u8, text, "\\echo @@ end\n"));
}

test "statements: names are unique, and every group action is there" {
    for (statements, 0..) |a, index| {
        for (statements[index + 1 ..]) |b| try testing.expect(!std.mem.eql(u8, a.name, b.name));
    }
    try testing.expectEqual(std.enums.values(app.storage.groups.Action).len, group_entries.len);
}
