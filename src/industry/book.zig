//! The industry book (roadmap core 84): what the Build page needs of EVE's static data
//! and prices, held in memory at a fixed size.
//!
//!   For each thing that can be made: the published blueprint (manufacturing or reaction)
//!   or planet schematic it comes from, how many a run makes, its inputs, skills and time.
//!   For each item any of them names: its name, group, packaged size and both prices.
//!   Recipes are kept sorted by product and items by type, so a lookup is a binary search.
//!   When two make the same thing the lower ID wins, and the fill logs both.
//!
//!   The book is filled from Postgres (fill.zig) at the start and whenever a table it reads
//!   changes. There are two copies (shelf.zig): pages read the whole current one while the
//!   other fills.
//!
//! Inputs:
//!   Rows read back from Postgres, untrusted: every value is checked, with a named error,
//!   and a book past a limit fails its fill by name.
//!
//! Limits (src/constants.zig):
//!   industry_recipes_max, industry_inputs_max, industry_skills_max, industry_items_max,
//!   industry_groups_max, industry_found_max, sde_name_size_max,
//!   sde_activity_materials_max, sde_activity_skills_max.

const std = @import("std");
const assert = std.debug.assert;
const constants = @import("../constants.zig");
const by_hand = @import("by_hand.zig");

pub const Activity = by_hand.Activity;
pub const recipes_max = constants.industry_recipes_max;
pub const inputs_max = constants.industry_inputs_max;
pub const skills_max = constants.industry_skills_max;
pub const items_max = constants.industry_items_max;
pub const groups_max = constants.industry_groups_max;
pub const found_max = constants.industry_found_max;
pub const name_size_max = constants.sde_name_size_max;
/// Most inputs one recipe takes: a blueprint's materials or a schematic's inputs.
pub const recipe_inputs_max: u32 = @max(constants.sde_activity_materials_max, constants.sde_schematic_types_max);
pub const recipe_skills_max = constants.sde_activity_skills_max;
/// Highest type, blueprint or schematic ID: Postgres keeps them as int4.
pub const id_max: u32 = std.math.maxInt(i32);
/// Longest search the page takes, in bytes.
pub const search_size_max: u32 = 64;
/// Fewest bytes a search must have.
pub const search_size_min: u32 = 2;

comptime {
    assert(recipe_inputs_max <= std.math.maxInt(u8) and recipe_skills_max <= std.math.maxInt(u8));
    assert(name_size_max <= std.math.maxInt(u8));
    assert(recipes_max * recipe_inputs_max >= inputs_max / 2);
    assert(found_max <= std.math.maxInt(u8));
    assert(@sizeOf(Book) <= constants.industry_book_size_max);
}

pub const Error = error{
    /// More recipes than `recipes_max`.
    RecipesTooMany,
    /// More inputs, summed, than `inputs_max`, or one recipe past `recipe_inputs_max`.
    InputsTooMany,
    /// More skills, summed, than `skills_max`, or one recipe past `recipe_skills_max`.
    SkillsTooMany,
    /// More items than `items_max`.
    ItemsTooMany,
    /// More groups than `groups_max`.
    GroupsTooMany,
    /// A value that isn't one the tables allow.
    ValueInvalid,
    /// Rows not in the order the statement sorts them.
    OrderInvalid,
};

pub const Input = struct { type_id: u32, quantity: u32 };
pub const Skill = struct { type_id: u32, level: u8 };

pub const Recipe = struct {
    product: u32,
    /// The blueprint's or schematic's ID.
    source: u32,
    activity: Activity,
    per_run: u32,
    /// Seconds a run takes, before skills.
    time: u32,
    inputs_at: u32,
    inputs_len: u8,
    skills_at: u32,
    skills_len: u8,
};

pub const Item = struct {
    type_id: u32,
    group_id: u32,
    name: [name_size_max]u8,
    name_len: u8,
    /// Packaged size in millionths of a m³; null when the export gives none.
    volume_micro: ?u64,
    average_cents: ?u64,
    adjusted_cents: ?u64,

    pub fn nameSlice(item: *const Item) []const u8 {
        assert(item.name_len <= name_size_max);
        assert(item.type_id > 0);
        return item.name[0..item.name_len];
    }
};

pub const Group = struct {
    id: u32,
    name: [name_size_max]u8,
    name_len: u8,
};

/// A recipe as its row gives it, before it is added.
pub const RecipeRow = struct {
    product: u32,
    source: u32,
    activity: Activity,
    per_run: u32,
    time: u32,
    /// "type:quantity" pairs, comma separated; empty for none.
    inputs: []const u8,
    /// "type:level" pairs, comma separated; empty for none.
    skills: []const u8,
};

/// What adding a recipe did.
pub const Added = union(enum) {
    added,
    /// Another source with a lower ID already makes the product: it stays.
    duplicate: u32,
};

pub const Book = struct {
    recipe_count: u32 = 0,
    input_count: u32 = 0,
    skill_count: u32 = 0,
    item_count: u32 = 0,
    group_count: u32 = 0,
    /// Products two sources make, of which only the lower ID was kept.
    duplicates: u32 = 0,
    /// What the tables read were when the book was filled (fill.zig).
    stamp: u64 = 0,
    recipes: [recipes_max]Recipe = undefined,
    inputs: [inputs_max]Input = undefined,
    skills: [skills_max]Skill = undefined,
    items: [items_max]Item = undefined,
    groups: [groups_max]Group = undefined,

    /// Empties the book in place: it is too large to copy. Its counts may be undefined
    /// (a book just allocated), so none is read first.
    pub fn clear(book: *Book) void {
        book.recipe_count = 0;
        book.input_count = 0;
        book.skill_count = 0;
        book.item_count = 0;
        book.group_count = 0;
        book.duplicates = 0;
        book.stamp = 0;
        assert(book.recipes_empty());
        assert(book.item_count == 0 and book.group_count == 0);
    }

    fn recipes_empty(book: *const Book) bool {
        return book.recipe_count == 0 and book.input_count == 0 and book.skill_count == 0;
    }

    /// Adds a recipe; rows come sorted by product, then by source.
    pub fn addRecipe(book: *Book, row: *const RecipeRow) Error!Added {
        assert(book.recipe_count <= recipes_max);
        assert(book.input_count <= inputs_max and book.skill_count <= skills_max);
        try checkIds(row);
        if (book.recipe_count > 0) {
            const last = &book.recipes[book.recipe_count - 1];
            if (row.product < last.product) return error.OrderInvalid;
            if (row.product == last.product) {
                if (row.source <= last.source) return error.OrderInvalid;
                book.duplicates += 1;
                return .{ .duplicate = last.source };
            }
        }
        if (book.recipe_count == recipes_max) return error.RecipesTooMany;
        const inputs_at = book.input_count;
        const skills_at = book.skill_count;
        errdefer book.input_count = inputs_at;
        errdefer book.skill_count = skills_at;
        const inputs_len = try book.readInputs(row.inputs);
        const skills_len = try book.readSkills(row.skills);
        book.recipes[book.recipe_count] = .{
            .product = row.product,
            .source = row.source,
            .activity = row.activity,
            .per_run = row.per_run,
            .time = row.time,
            .inputs_at = inputs_at,
            .inputs_len = inputs_len,
            .skills_at = skills_at,
            .skills_len = skills_len,
        };
        book.recipe_count += 1;
        return .added;
    }

    fn readInputs(book: *Book, text: []const u8) Error!u8 {
        assert(book.input_count <= inputs_max);
        assert(text.len <= std.math.maxInt(u32));
        var pairs = Pairs{ .text = text };
        var count: u8 = 0;
        while (try pairs.next()) |pair| {
            if (count == recipe_inputs_max or book.input_count == inputs_max) return error.InputsTooMany;
            if (pair.value == 0 or pair.value > std.math.maxInt(i32)) return error.ValueInvalid;
            book.inputs[book.input_count] = .{ .type_id = pair.id, .quantity = pair.value };
            book.input_count += 1;
            count += 1;
        }
        assert(count <= recipe_inputs_max);
        return count;
    }

    fn readSkills(book: *Book, text: []const u8) Error!u8 {
        assert(book.skill_count <= skills_max);
        assert(text.len <= std.math.maxInt(u32));
        var pairs = Pairs{ .text = text };
        var count: u8 = 0;
        while (try pairs.next()) |pair| {
            if (count == recipe_skills_max or book.skill_count == skills_max) return error.SkillsTooMany;
            if (pair.value > 5) return error.ValueInvalid;
            book.skills[book.skill_count] = .{ .type_id = pair.id, .level = @intCast(pair.value) };
            book.skill_count += 1;
            count += 1;
        }
        assert(count <= recipe_skills_max);
        return count;
    }

    /// Adds an item; rows come sorted by type.
    pub fn addItem(book: *Book, item: *const Item) Error!void {
        assert(book.item_count <= items_max);
        assert(item.name_len <= name_size_max);
        if (item.type_id == 0 or item.type_id > id_max or item.group_id == 0 or item.group_id > id_max) return error.ValueInvalid;
        if (book.item_count > 0 and item.type_id <= book.items[book.item_count - 1].type_id) return error.OrderInvalid;
        if (book.item_count == items_max) return error.ItemsTooMany;
        book.items[book.item_count] = item.*;
        book.item_count += 1;
    }

    /// Adds a group if the book hasn't got it, keeping groups sorted by ID.
    pub fn addGroup(book: *Book, id: u32, name: []const u8) Error!void {
        assert(book.group_count <= groups_max);
        if (id == 0 or id > id_max or name.len > name_size_max) return error.ValueInvalid;
        const at = lowerBound(Group, book.groups[0..book.group_count], id, groupKey);
        if (at < book.group_count and book.groups[at].id == id) return;
        if (book.group_count == groups_max) return error.GroupsTooMany;
        var move = book.group_count;
        while (move > at) : (move -= 1) {
            assert(move <= groups_max);
            book.groups[move] = book.groups[move - 1];
        }
        book.groups[at].id = id;
        @memcpy(book.groups[at].name[0..name.len], name);
        book.groups[at].name_len = @intCast(name.len);
        book.group_count += 1;
        assert(book.groups[at].id == id);
    }

    pub fn recipeOf(book: *const Book, product: u32) ?*const Recipe {
        assert(book.recipe_count <= recipes_max);
        const at = lowerBound(Recipe, book.recipes[0..book.recipe_count], product, recipeKey);
        if (at < book.recipe_count and book.recipes[at].product == product) return &book.recipes[at];
        assert(at <= book.recipe_count);
        return null;
    }

    /// The index in `recipes` of the product's recipe, if the book has one.
    pub fn recipeIndex(book: *const Book, product: u32) ?u32 {
        assert(book.recipe_count <= recipes_max);
        const at = lowerBound(Recipe, book.recipes[0..book.recipe_count], product, recipeKey);
        if (at < book.recipe_count and book.recipes[at].product == product) return at;
        assert(at <= book.recipe_count);
        return null;
    }

    pub fn itemOf(book: *const Book, type_id: u32) ?*const Item {
        assert(book.item_count <= items_max);
        const at = lowerBound(Item, book.items[0..book.item_count], type_id, itemKey);
        if (at < book.item_count and book.items[at].type_id == type_id) return &book.items[at];
        assert(at <= book.item_count);
        return null;
    }

    /// The group's English name; empty for one the book hasn't got.
    pub fn groupName(book: *const Book, group_id: u32) []const u8 {
        assert(book.group_count <= groups_max);
        const at = lowerBound(Group, book.groups[0..book.group_count], group_id, groupKey);
        if (at < book.group_count and book.groups[at].id == group_id) return book.groups[at].name[0..book.groups[at].name_len];
        assert(at <= book.group_count);
        return "";
    }

    pub fn inputsOf(book: *const Book, recipe: *const Recipe) []const Input {
        assert(recipe.inputs_len <= recipe_inputs_max);
        assert(recipe.inputs_at + recipe.inputs_len <= book.input_count);
        return book.inputs[recipe.inputs_at..][0..recipe.inputs_len];
    }

    pub fn skillsOf(book: *const Book, recipe: *const Recipe) []const Skill {
        assert(recipe.skills_len <= recipe_skills_max);
        assert(recipe.skills_at + recipe.skills_len <= book.skill_count);
        return book.skills[recipe.skills_at..][0..recipe.skills_len];
    }

    /// The product's name, or empty when the book has no item for it.
    pub fn nameOf(book: *const Book, type_id: u32) []const u8 {
        assert(type_id > 0);
        assert(book.item_count <= items_max);
        const item = book.itemOf(type_id) orelse return "";
        return item.nameSlice();
    }

    /// Things whose name, or whose blueprint's or formula's name, holds `needle` in any
    /// case, those starting with it first, each part in the book's order; at most
    /// `found_max`, each named by what is made. Returns how many, and whether more matched
    /// than fit.
    pub fn search(book: *const Book, needle: []const u8, out: *[found_max]u32) Found {
        assert(needle.len >= search_size_min and needle.len <= search_size_max);
        assert(book.recipe_count <= recipes_max);
        var found: Found = .{};
        for ([2]bool{ true, false }) |starting| {
            for (book.recipes[0..book.recipe_count]) |*recipe| {
                const by_product = std.ascii.findIgnoreCase(book.nameOf(recipe.product), needle);
                // A planet schematic's ID is no item's: only blueprints and formulas count.
                const by_source = if (recipe.activity == .planet) null else std.ascii.findIgnoreCase(book.nameOf(recipe.source), needle);
                if (by_product == null and by_source == null) continue;
                const at = @min(by_product orelse std.math.maxInt(usize), by_source orelse std.math.maxInt(usize));
                if ((at == 0) != starting) continue;
                if (found.count == found_max) {
                    found.more = true;
                    return found;
                }
                out[found.count] = recipe.product;
                found.count += 1;
            }
        }
        assert(found.count <= found_max);
        return found;
    }
};

pub const Found = struct { count: u8 = 0, more: bool = false };

fn checkIds(row: *const RecipeRow) Error!void {
    assert(row.inputs.len <= std.math.maxInt(u32));
    assert(row.skills.len <= std.math.maxInt(u32));
    if (row.product == 0 or row.product > id_max or row.source == 0 or row.source > id_max) return error.ValueInvalid;
    if (row.per_run == 0 or row.per_run > id_max or row.time > id_max) return error.ValueInvalid;
}

fn recipeKey(recipe: *const Recipe) u32 {
    return recipe.product;
}
fn itemKey(item: *const Item) u32 {
    return item.type_id;
}
fn groupKey(group: *const Group) u32 {
    return group.id;
}

/// The first index whose key is at least `key`, in a slice sorted by key.
fn lowerBound(comptime T: type, items: []const T, key: u32, comptime keyOf: fn (*const T) u32) u32 {
    assert(items.len <= std.math.maxInt(u32));
    var low: u32 = 0;
    var high: u32 = @intCast(items.len);
    var steps: u32 = 0;
    while (low < high) : (steps += 1) {
        assert(steps <= 32);
        const middle = low + (high - low) / 2;
        if (keyOf(&items[middle]) < key) low = middle + 1 else high = middle;
    }
    assert(low <= items.len);
    return low;
}

/// "id:value" pairs, comma separated, each part decimal digits.
pub const Pairs = struct {
    text: []const u8,
    at: u32 = 0,

    pub const Pair = struct { id: u32, value: u32 };

    pub fn next(pairs: *Pairs) Error!?Pair {
        assert(pairs.at <= pairs.text.len);
        if (pairs.at == pairs.text.len) return null;
        if (pairs.at > 0) {
            if (pairs.text[pairs.at] != ',') return error.ValueInvalid;
            pairs.at += 1;
        }
        const id = try pairs.number(':');
        const value = try pairs.number(',');
        if (id == 0 or id > id_max) return error.ValueInvalid;
        assert(pairs.at <= pairs.text.len);
        return .{ .id = id, .value = value };
    }

    /// Digits up to `end` or the text's end; at least one, at most ten, fitting u32.
    fn number(pairs: *Pairs, end: u8) Error!u32 {
        const start = pairs.at;
        assert(start <= pairs.text.len);
        while (pairs.at < pairs.text.len and pairs.at - start <= 10 and std.ascii.isDigit(pairs.text[pairs.at])) pairs.at += 1;
        const digits = pairs.text[start..pairs.at];
        if (digits.len == 0 or digits.len > 10) return error.ValueInvalid;
        if (end == ':') {
            if (pairs.at == pairs.text.len or pairs.text[pairs.at] != ':') return error.ValueInvalid;
            pairs.at += 1;
        } else if (pairs.at < pairs.text.len and pairs.text[pairs.at] != end) return error.ValueInvalid;
        const value = std.fmt.parseUnsigned(u64, digits, 10) catch return error.ValueInvalid;
        if (value > std.math.maxInt(u32)) return error.ValueInvalid;
        assert(pairs.at > start);
        return @intCast(value);
    }
};

// ---- Tests -------------------------------------------------------------------------------

const testing = std.testing;

/// The two real blueprints of the build's records, as the fill's rows give them.
pub const rifter_row: RecipeRow = .{ .product = 587, .source = 691, .activity = .manufacturing, .per_run = 1, .time = 6000, .inputs = "34:32000,35:6000,36:2500,37:500", .skills = "3380:1" };
pub const reaction_row: RecipeRow = .{ .product = 16679, .source = 46209, .activity = .reaction, .per_run = 3000, .time = 10800, .inputs = "4051:5,16659:100,16662:100", .skills = "45746:3" };

pub fn testItem(type_id: u32, group_id: u32, name: []const u8, volume_micro: ?u64, average: ?u64, adjusted: ?u64) Item {
    var item: Item = .{ .type_id = type_id, .group_id = group_id, .name = undefined, .name_len = @intCast(name.len), .volume_micro = volume_micro, .average_cents = average, .adjusted_cents = adjusted };
    @memcpy(item.name[0..name.len], name);
    return item;
}

test "book: the two real blueprints read as recipes" {
    const book = try testing.allocator.create(Book);
    defer testing.allocator.destroy(book);
    book.* = .{};
    try testing.expectEqual(Added.added, try book.addRecipe(&rifter_row));
    try testing.expectEqual(Added.added, try book.addRecipe(&reaction_row));
    const rifter = book.recipeOf(587).?;
    try testing.expectEqual(@as(u32, 691), rifter.source);
    try testing.expectEqual(Activity.manufacturing, rifter.activity);
    const inputs = book.inputsOf(rifter);
    try testing.expectEqual(@as(usize, 4), inputs.len);
    try testing.expectEqual(Input{ .type_id = 34, .quantity = 32000 }, inputs[0]);
    try testing.expectEqual(Input{ .type_id = 37, .quantity = 500 }, inputs[3]);
    try testing.expectEqual(Skill{ .type_id = 3380, .level = 1 }, book.skillsOf(rifter)[0]);
    const reaction = book.recipeOf(16679).?;
    try testing.expectEqual(@as(u32, 3000), reaction.per_run);
    try testing.expectEqual(Activity.reaction, reaction.activity);
    try testing.expectEqual(@as(u8, 3), book.skillsOf(reaction)[0].level);
    try testing.expect(book.recipeOf(588) == null);
}

test "book: the lower ID wins a product two make, and order is checked" {
    const book = try testing.allocator.create(Book);
    defer testing.allocator.destroy(book);
    book.* = .{};
    _ = try book.addRecipe(&rifter_row);
    var second = rifter_row;
    second.source = 999;
    try testing.expectEqual(Added{ .duplicate = 691 }, try book.addRecipe(&second));
    try testing.expectEqual(@as(u32, 1), book.duplicates);
    second.source = 600;
    try testing.expectError(error.OrderInvalid, book.addRecipe(&second));
    second.product = 500;
    try testing.expectError(error.OrderInvalid, book.addRecipe(&second));
    try testing.expectEqual(@as(u32, 1), book.recipe_count);
}

test "book: malformed or oversized lists are refused by name and leave nothing" {
    const book = try testing.allocator.create(Book);
    defer testing.allocator.destroy(book);
    book.* = .{};
    const bad = [_][]const u8{ "34", "34:", ":5", "34:5,", "34:5;35:6", "0:5", "34:0", "34:99999999999", "a:1", "34:5,,35:6" };
    for (bad) |text| {
        var row = rifter_row;
        row.inputs = text;
        try testing.expectError(error.ValueInvalid, book.addRecipe(&row));
        try testing.expectEqual(@as(u32, 0), book.input_count);
    }
    var row = rifter_row;
    row.skills = "3380:6";
    try testing.expectError(error.ValueInvalid, book.addRecipe(&row));
    try testing.expectEqual(@as(u32, 0), book.input_count);
    var long: [33 * 6]u8 = undefined;
    var w: std.Io.Writer = .fixed(&long);
    for (0..recipe_inputs_max + 1) |n| try w.print("{s}{d}:1", .{ if (n == 0) "" else ",", 10 + n });
    row = rifter_row;
    row.inputs = w.buffered();
    try testing.expectError(error.InputsTooMany, book.addRecipe(&row));
    row.inputs = "";
    row.per_run = 0;
    try testing.expectError(error.ValueInvalid, book.addRecipe(&row));
    try testing.expectEqual(@as(u32, 0), book.recipe_count);
}

test "book: items and groups look up by ID, and search finds names starting first" {
    const book = try testing.allocator.create(Book);
    defer testing.allocator.destroy(book);
    book.* = .{};
    _ = try book.addRecipe(&.{ .product = 100, .source = 1, .activity = .manufacturing, .per_run = 1, .time = 1, .inputs = "", .skills = "" });
    _ = try book.addRecipe(&rifter_row);
    try book.addItem(&testItem(100, 25, "Imperial Rifter", null, null, null));
    try book.addItem(&testItem(587, 25, "Rifter", 2_500_000_000, 50_000_000, 40_000_000));
    try testing.expectError(error.OrderInvalid, book.addItem(&testItem(587, 25, "Rifter", null, null, null)));
    try book.addGroup(25, "Frigate");
    try book.addGroup(18, "Mineral");
    try book.addGroup(25, "Frigate");
    try testing.expectEqual(@as(u32, 2), book.group_count);
    try testing.expectEqualStrings("Frigate", book.groupName(25));
    try testing.expectEqualStrings("Mineral", book.groupName(18));
    try testing.expectEqualStrings("", book.groupName(19));
    try testing.expectEqualStrings("Rifter", book.nameOf(587));
    var out: [found_max]u32 = undefined;
    const found = book.search("rif", &out);
    try testing.expectEqual(@as(u8, 2), found.count);
    try testing.expectEqual(@as(u32, 587), out[0]);
    try testing.expectEqual(@as(u32, 100), out[1]);
    try testing.expect(!found.more);
    try testing.expectEqual(@as(u8, 0), book.search("zz", &out).count);
}

test "book: a search finds a blueprint or formula by its own name and opens what it makes" {
    const book = try testing.allocator.create(Book);
    defer testing.allocator.destroy(book);
    book.* = .{};
    _ = try book.addRecipe(&rifter_row);
    // A planet schematic's ID may be any item's: its name is never searched.
    _ = try book.addRecipe(&.{ .product = 2393, .source = 691, .activity = .planet, .per_run = 20, .time = 1800, .inputs = "", .skills = "" });
    _ = try book.addRecipe(&reaction_row);
    try book.addItem(&testItem(587, 25, "Rifter", null, null, null));
    try book.addItem(&testItem(691, 105, "Rifter Blueprint", null, null, null));
    try book.addItem(&testItem(2393, 1, "Bacteria", null, null, null));
    try book.addItem(&testItem(16679, 2, "Fullerides", null, null, null));
    try book.addItem(&testItem(46209, 3, "Fullerides Reaction Formula", null, null, null));
    var out: [found_max]u32 = undefined;
    var found = book.search("blueprint", &out);
    try testing.expectEqual(@as(u8, 1), found.count);
    try testing.expectEqual(@as(u32, 587), out[0]);
    found = book.search("formula", &out);
    try testing.expectEqual(@as(u8, 1), found.count);
    try testing.expectEqual(@as(u32, 16679), out[0]);
    // Found by both names, a thing is listed once; starting with the needle comes first.
    found = book.search("ful", &out);
    try testing.expectEqual(@as(u8, 1), found.count);
    found = book.search("rifter", &out);
    try testing.expectEqual(@as(u8, 1), found.count);
    try testing.expectEqual(@as(u32, 587), out[0]);
}

test "book: a search stops at its limit and says more matched" {
    const book = try testing.allocator.create(Book);
    defer testing.allocator.destroy(book);
    book.* = .{};
    for (1..found_max + 2) |n| {
        _ = try book.addRecipe(&.{ .product = @intCast(n), .source = @intCast(n), .activity = .manufacturing, .per_run = 1, .time = 1, .inputs = "", .skills = "" });
        try book.addItem(&testItem(@intCast(n), 1, "Thing", null, null, null));
    }
    var out: [found_max]u32 = undefined;
    const found = book.search("th", &out);
    try testing.expectEqual(@as(u8, found_max), found.count);
    try testing.expect(found.more);
}
