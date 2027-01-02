//! Prints, on stderr, the SQL that tools/groups_race.sh, tools/inventory_check.sh,
//! tools/alerts_check.sh, tools/hooks_check.sh, tools/industry_check.sh, tools/people_check.sh and the others run
//! against a real Postgres: every migration in order, as the server applies them, then the
//! group statements an ask races (ask, join, add, approve), each as a prepared statement
//! named after its action, and the inventory and alerts statements the checks run.
//! Built and run by `zig build groups-sql`; never installed.

const std = @import("std");
const assert = std.debug.assert;
const app = @import("coalition_connection");
const migrate = app.pg.migrate;
const groups = app.storage.groups;
const query = app.pg.query;
const inventory_store = app.esi.inventory_store;
const inventory = app.users.inventory;
const watch = app.alerts.watch;
const alert_mail = app.alerts.mail;

/// The actions an ask can race, and the ask itself.
const raced = [_]groups.Action{ .ask, .join, .add, .approve };

/// The statements prepared on a real Postgres to check them, by name.
const checked = .{
    .{ "inventory_begin", inventory_store.Begin },
    .{ "inventory_items", inventory_store.StoreItems },
    .{ "inventory_blueprints", inventory_store.StoreBlueprints },
    .{ "inventory_names", inventory_store.StoreNames },
    .{ "inventory_switch", inventory_store.Switch },
    .{ "structures_wanted", app.esi.structures_store.Wanted },
    .{ "structures_keep", app.esi.structures_store.Keep },
    .{ "inventory_who", inventory.WhoList },
    .{ "inventory_rows", inventory.Rows },
    .{ "inventory_sums", app.users.inventory_value.Sums },
    .{ "time_store_online", app.esi.character_store.StoreOnline },
    .{ "character_plan", app.esi.character_store.Plan },
    .{ "time_online_claim", app.esi.online.Claim },
    .{ "time_inactive", app.admin.inactivity.ListInactive },
    .{ "time_checkin_candidates", app.admin.checkin.Candidates },
    .{ "time_read_account", app.users.account.ReadAccount },
    .{ "fat_ask", app.users.fats.Ask },
    .{ "fat_store", app.users.fats.Store },
    .{ "fat_remove_person", app.users.fats.RemovePerson },
    .{ "fat_remove_record", app.users.fats.RemoveRecord },
    .{ "fat_set_commander", app.users.fats.SetCommander },
    .{ "fat_make_link", app.users.fats.MakeLink },
    .{ "fat_join", app.users.fats.Join },
    .{ "fat_sweep", app.users.fats.Sweep },
    .{ "fat_page", app.users.fats_page.Page },
    .{ "shop_lists", app.users.shopping.Lists },
    .{ "shop_make", app.users.shopping.Make },
    .{ "shop_copy", app.users.shopping.Copy },
    .{ "shop_rename", app.users.shopping.Rename },
    .{ "shop_delete", app.users.shopping.Delete },
    .{ "shop_set", app.users.shopping.SetAmount },
    .{ "shop_remove", app.users.shopping.Remove },
    .{ "shop_add_types", app.users.shopping.AddTypes },
    .{ "shop_add_named", app.users.shopping.AddNamed },
    .{ "shop_head", app.users.shopping.Head },
    .{ "shop_things", app.users.shopping.Things },
    .{ "pile_make", app.users.stockpiles.Make },
    .{ "pile_rename", app.users.stockpiles.Rename },
    .{ "pile_delete", app.users.stockpiles.Delete },
    .{ "pile_place", app.users.stockpiles.SetPlace },
    .{ "pile_alerts", app.users.stockpiles.SetAlerts },
    .{ "pile_chars", app.users.stockpiles.SetCharacters },
    .{ "pile_set", app.users.stockpiles.SetThing },
    .{ "pile_remove", app.users.stockpiles.Remove },
    .{ "pile_add_types", app.users.stockpiles.AddTypes },
    .{ "pile_add_named", app.users.stockpiles.AddNamed },
    .{ "pile_add_list", app.users.stockpiles.AddList },
    .{ "pile_list", app.users.stockpiles.Stockpiles },
    .{ "pile_head", app.users.stockpiles.Head },
    .{ "pile_characters", app.users.stockpiles.Characters },
    .{ "pile_things", app.users.stockpiles.Things },
    .{ "pile_to_list", app.users.stockpiles.ToList },
    .{ "pile_find", app.users.stockpiles.Find },
    .{ "alerts_claim", watch.Claim },
    .{ "planet_alerts_claim", app.alerts.planets_watch.Claim },
    .{ "contract_alerts_claim", app.alerts.contracts_watch.ClaimOwn },
    .{ "corp_contract_alerts_claim", app.alerts.contracts_watch.ClaimCorp },
    .{ "planets_begin", app.esi.planets_store.Begin },
    .{ "planets_colony", app.esi.planets_store.StoreColony },
    .{ "planets_switch", app.esi.planets_store.Switch },
    .{ "planets_stop", app.esi.planets_store.Stop },
    .{ "contracts_begin", app.esi.contracts_store.Begin },
    .{ "contracts_batch", app.esi.contracts_store.StoreBatch },
    .{ "contracts_switch", app.esi.contracts_store.Switch },
    .{ "contracts_stop", app.esi.contracts_store.Stop },
    .{ "project_alerts_claim", app.alerts.projects_watch.Claim },
    .{ "projects_begin", app.esi.projects_store.Begin },
    .{ "projects_page", app.esi.projects_store.StorePage },
    .{ "projects_restart", app.esi.projects_store.Restart },
    .{ "projects_due_details", app.esi.projects_store.DueDetails },
    .{ "projects_detail", app.esi.projects_store.StoreDetail },
    .{ "projects_switch", app.esi.projects_store.Switch },
    .{ "projects_stop", app.esi.projects_store.Stop },
    .{ "industry_alerts_claim", app.alerts.industry_watch.Claim },
    .{ "industry_jobs_store", app.esi.industry_jobs_store.StoreJobs },
    .{ "den_alerts_claim", app.alerts.dens_watch.Claim },
    .{ "stockpile_alerts_claim", app.alerts.stockpiles_watch.Claim },
    .{ "dens_begin", app.esi.dens_store.Begin },
    .{ "dens_storelist", app.esi.dens_store.StoreList },
    .{ "dens_duedens", app.esi.dens_store.DueDens },
    .{ "dens_storeden", app.esi.dens_store.StoreDen },
    .{ "dens_storeoperations", app.esi.dens_store.StoreOperations },
    .{ "dens_dueoperations", app.esi.dens_store.DueOperations },
    .{ "dens_storeoperation", app.esi.dens_store.StoreOperation },
    .{ "dens_switch", app.esi.dens_store.Switch },
    .{ "dens_stop", app.esi.dens_store.Stop },
    .{ "my_characters_list", app.users.my_characters.List },
    .{ "people_list", app.admin.user_reads.ListUsers },
    .{ "planets_who", app.users.planets.WhoList },
    .{ "planets_lines", app.users.planets.Lines },
    .{ "industry_who", app.users.industry.WhoList },
    .{ "industry_jobs", app.users.industry.Jobs },
    .{ "today_needs", app.users.today.Needs },
    .{ "dens_who", app.users.dens.WhoList },
    .{ "dens_lines", app.users.dens.Lines },
    .{ "contracts_page_who", app.users.contracts.WhoContracts },
    .{ "projects_page_who", app.users.contracts.WhoProjects },
    .{ "contracts_page_rows", app.users.contracts.Rows },
    .{ "projects_page_rows", app.users.contracts.Projects },
    .{ "alerts_choose", watch.SetChoices },
    .{ "alerts_seen", watch.MarkSeen },
    .{ "notes_read", app.users.notifications.Read },
    .{ "alert_mail_queue", alert_mail.Queue },
    .{ "alert_mail_drop", alert_mail.Drop },
    .{ "alert_mail_hold", alert_mail.Hold },
    .{ "hook_change", app.alerts.hook.ChangeHook },
    .{ "hook_posted", app.alerts.hook.Posted },
    .{ "hook_failed", app.alerts.hook.Failed },
    .{ "hook_limited", app.alerts.hook.Limited },
    .{ "hook_gone", app.alerts.hook.Gone },
    .{ "hook_drop", app.alerts.hook.Drop },
    .{ "hook_hold", app.alerts.hook.Hold },
    .{ "build_who", app.industry.mine.Who },
    .{ "build_best", app.industry.mine.Best },
    .{ "build_held", app.industry.mine.Held },
    .{ "build_skills", app.industry.mine.Skills },
    .{ "build_system", app.industry.mine.System },
    .{ "build_owned", app.industry.mine.Owned },
    .{ "build_stock", app.industry.mine.Stock },
    .{ "build_activities", app.industry.mine.Activities },
    .{ "build_names", app.industry.mine.Names },
    .{ "build_slots", app.industry.mine.Slots },
    .{ "training_add", app.users.training.AddPlan },
    .{ "training_remove", app.users.training.RemovePlan },
    .{ "training_plan", app.users.training.Plan },
    .{ "attributes_store", app.esi.attributes_store.StoreAttributes },
    .{ "skills_upsert", app.sde.store.UpsertSkills },
};

pub fn main() void {
    comptime assert(migrate.schema.len > 0);
    inline for (migrate.schema, 0..) |migration, index| {
        comptime assert(migration.version == index + 1);
        std.debug.print("{s}\n;\n", .{migration.sql});
    }
    inline for (raced) |action| {
        const Statement = groups.StatementOf(action);
        // tools/groups_race.sh finds each statement as one line beginning "PREPARE ".
        comptime assert(std.mem.findScalar(u8, Statement.text, '\n') == null);
        std.debug.print("PREPARE group_{s} ({s}) AS {s};\n", .{
            @tagName(action), comptime typeNames(Statement.parameter_types), Statement.text,
        });
    }
    inline for (checked) |pair| {
        comptime {
            @setEvalBranchQuota(200_000);
            assert(std.mem.findScalar(u8, pair[1].text, '\n') == null);
        }
        std.debug.print("PREPARE {s} ({s}) AS {s};\n", .{ pair[0], comptime typeNames(pair[1].parameter_types), pair[1].text });
    }
    // A statement with no parameters.
    comptime assert(alert_mail.Pick.parameter_types.len == 0);
    std.debug.print("PREPARE alert_mail_pick AS {s};\n", .{alert_mail.Pick.text});
    comptime assert(app.alerts.hook.Pick.parameter_types.len == 0);
    std.debug.print("PREPARE hook_pick AS {s};\n", .{app.alerts.hook.Pick.text});
    const unparameterized = .{
        .{ "book_stamp", app.industry.fill.Stamp },
        .{ "book_recipes", app.industry.fill.Recipes },
        .{ "book_items", app.industry.fill.Items },
    };
    inline for (unparameterized) |pair| {
        comptime assert(pair[1].parameter_types.len == 0);
        comptime assert(std.mem.findScalar(u8, pair[1].text, '\n') == null);
        std.debug.print("PREPARE {s} AS {s};\n", .{ pair[0], pair[1].text });
    }
}

/// The parameter types as PREPARE lists them: "int8, bool, int8".
fn typeNames(comptime types: []const query.Type) []const u8 {
    comptime assert(types.len > 0);
    var names: []const u8 = "";
    for (types, 0..) |kind, index| {
        names = names ++ (if (index == 0) "" else ", ") ++ @tagName(kind);
    }
    comptime assert(names.len >= 4 * types.len);
    return names;
}
