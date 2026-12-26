//! What a job takes, in whole numbers only: each material's amount after its savings, the
//! job's fee, a sum of ISK, and trips for a cargo hold.
//!
//!   A material's amount is runs × amount × (1 − efficiency) × (1 − the structure's saving)
//!   × (1 − the rigs' saving), rounded to two decimals, then up to a whole number, and
//!   never less than one a run (EVE's own rule).
//!
//!   The fee is the job's estimated item value (each material's amount before any saving
//!   × its adjusted price, summed, × runs) × (the system's cost index × (1 − the
//!   structure's fee saving) + the tax + the SCC surcharge).
//!
//! Units: efficiency in whole percent; savings, tax and surcharge in basis points; a cost
//! index in parts per million; ISK in cents (hundredths); volumes in millionths of a m³.
//! A value that doesn't fit is refused by name, never cut short.

const std = @import("std");
const assert = std.debug.assert;
const by_hand = @import("by_hand.zig");

const whole_bp = by_hand.whole_bp;

pub const Error = error{
    /// A product or sum doesn't fit 64 bits.
    AmountTooLarge,
};

/// Highest material efficiency a blueprint may have, in percent.
pub const efficiency_max: u8 = 10;
/// Most a pilot may ask for at once.
pub const quantity_max: u32 = 1_000_000;
/// Highest cost index, in parts per million: 100%, far above any EVE has shown.
pub const index_max_ppm: u32 = 1_000_000;

/// The savings that apply to one job's materials.
pub const Savings = struct {
    efficiency: u8 = 0,
    structure_bp: u32 = 0,
    rigs_bp: u32 = 0,
};

/// Runs needed to make `quantity` at `per_run` a run: rounded up.
pub fn runsFor(quantity: u32, per_run: u32) u32 {
    assert(quantity >= 1 and quantity <= quantity_max);
    assert(per_run >= 1);
    const runs = quantity / per_run + @intFromBool(quantity % per_run != 0);
    assert(runs >= 1 and runs <= quantity);
    return runs;
}

/// One material's amount for `runs` runs of `base` each, after `savings`.
pub fn materialAmount(runs: u64, base: u32, savings: Savings) Error!u64 {
    assert(runs >= 1 and savings.efficiency <= efficiency_max);
    assert(savings.structure_bp < whole_bp and savings.rigs_bp < whole_bp);
    if (base == 0) return 0;
    // The factors after runs and base stay below 2^34, so only the last product can overflow.
    const factors: u128 = (100 - @as(u128, savings.efficiency)) * (whole_bp - savings.structure_bp) * (whole_bp - savings.rigs_bp);
    const exact = std.math.mul(u128, @as(u128, runs) * base, factors) catch return error.AmountTooLarge;
    // exact / 10^10 is the amount; in hundredths that is exact / 10^8, rounded half up.
    const rounded = std.math.add(u128, exact, 50_000_000) catch return error.AmountTooLarge;
    const hundredths = rounded / 100_000_000;
    const whole = hundredths / 100 + @intFromBool(hundredths % 100 != 0);
    const amount = @max(whole, runs);
    if (amount > std.math.maxInt(u64)) return error.AmountTooLarge;
    assert(amount >= runs);
    return @intCast(amount);
}

/// What a job's fee is computed from.
pub const Fee = struct {
    /// One run's estimated item value, in cents.
    value_per_run_cents: u64,
    runs: u64,
    /// The system's cost index for the activity, or null when no system was chosen.
    index_ppm: ?u32,
    fee_saving_bp: u32,
    tax_bp: u32,
};

/// The job's fee in cents, rounded half up.
pub fn fee(input: Fee) Error!u64 {
    assert(input.runs >= 1 and input.fee_saving_bp < whole_bp);
    assert(input.tax_bp <= by_hand.tax_max_bp);
    const index: u128 = input.index_ppm orelse 0;
    if (index > index_max_ppm) return error.AmountTooLarge;
    // The rate in millionths of a basis point: index × (1 − saving), tax and surcharge.
    const rate: u128 = index * (whole_bp - input.fee_saving_bp) +
        (@as(u128, input.tax_bp) + by_hand.scc_surcharge_bp) * 100 * whole_bp;
    const value: u128 = @as(u128, input.value_per_run_cents) * input.runs;
    const product = std.math.mul(u128, value, rate) catch return error.AmountTooLarge;
    const rounded = std.math.add(u128, product, 5_000_000_000) catch return error.AmountTooLarge;
    const cents = rounded / 10_000_000_000;
    if (cents > std.math.maxInt(u64)) return error.AmountTooLarge;
    assert(rate > 0);
    return @intCast(cents);
}

/// `count` × `each`, refused past 64 bits.
pub fn times(count: u64, each: u64) Error!u64 {
    const product = std.math.mul(u64, count, each) catch return error.AmountTooLarge;
    assert(count == 0 or product / count == each);
    assert(product >= count or each == 0);
    return product;
}

/// `sum` + `more`, refused past 64 bits.
pub fn plus(sum: u64, more: u64) Error!u64 {
    const total = std.math.add(u64, sum, more) catch return error.AmountTooLarge;
    assert(total >= sum and total >= more);
    assert(total - sum == more);
    return total;
}

/// Trips to haul `volume_micro` in a hold of `cargo_m3`: rounded up; 0 for nothing.
pub fn trips(volume_micro: u64, cargo_m3: u32) u64 {
    assert(cargo_m3 >= 1);
    const hold: u64 = @as(u64, cargo_m3) * 1_000_000;
    const count = volume_micro / hold + @intFromBool(volume_micro % hold != 0);
    assert(count <= volume_micro);
    return count;
}

const testing = std.testing;

test "cost: one Rifter at efficiency 10 in an NPC station takes what the game says" {
    const savings: Savings = .{ .efficiency = 10 };
    try testing.expectEqual(@as(u64, 28_800), try materialAmount(1, 32_000, savings));
    try testing.expectEqual(@as(u64, 5_400), try materialAmount(1, 6_000, savings));
    try testing.expectEqual(@as(u64, 2_250), try materialAmount(1, 2_500, savings));
    try testing.expectEqual(@as(u64, 450), try materialAmount(1, 500, savings));
}

test "cost: amounts round to two decimals, then up, and never below one a run" {
    // 10 runs × 1 × 0.9 = 9, but never less than 10.
    try testing.expectEqual(@as(u64, 10), try materialAmount(10, 1, .{ .efficiency = 10 }));
    // 3 × 0.99 × 0.98 = 2.9106 → 2.91 → 3.
    try testing.expectEqual(@as(u64, 3), try materialAmount(1, 3, .{ .efficiency = 1, .structure_bp = 200 }));
    // 100 × 0.99 = 99.00 exactly stays 99; 101 × 0.99 = 99.99 goes up to 100.
    try testing.expectEqual(@as(u64, 99), try materialAmount(1, 100, .{ .efficiency = 1 }));
    try testing.expectEqual(@as(u64, 100), try materialAmount(1, 101, .{ .efficiency = 1 }));
    // 1000 × 0.9 × 0.99 × 0.97 = 864.27 → 865; 10001 × 0.9999 = 9999.9999 → 10000.00
    // stays 10000: the rounding to two decimals comes first.
    try testing.expectEqual(@as(u64, 865), try materialAmount(1, 1000, .{ .efficiency = 10, .structure_bp = 100, .rigs_bp = 300 }));
    try testing.expectEqual(@as(u64, 10_000), try materialAmount(1, 10_001, .{ .rigs_bp = 1 }));
    try testing.expectEqual(@as(u64, 0), try materialAmount(5, 0, .{}));
    // The largest: a million runs of 80,000,000 fits.
    try testing.expectEqual(@as(u64, 80_000_000_000_000), try materialAmount(quantity_max, 80_000_000, .{}));
}

test "cost: runs round up" {
    try testing.expectEqual(@as(u32, 1), runsFor(1, 3000));
    try testing.expectEqual(@as(u32, 2), runsFor(3001, 3000));
    try testing.expectEqual(@as(u32, 7), runsFor(7, 1));
}

test "cost: the fee adds the index after its saving, the tax and the surcharge" {
    // 1,000,000.00 ISK a run, 2 runs, index 5% at a Raitaru (3% off), tax 1%: 2,000,000 ×
    // (0.05 × 0.97 + 0.01 + 0.04) = 197,000.00 ISK.
    const cents = try fee(.{ .value_per_run_cents = 100_000_000, .runs = 2, .index_ppm = 50_000, .fee_saving_bp = 300, .tax_bp = 100 });
    try testing.expectEqual(@as(u64, 19_700_000), cents);
    // Without a system only the tax and surcharge count: 0.25% + 4% of 1,000.00.
    try testing.expectEqual(@as(u64, 4_250), try fee(.{ .value_per_run_cents = 100_000, .runs = 1, .index_ppm = null, .fee_saving_bp = 0, .tax_bp = 25 }));
    try testing.expectError(error.AmountTooLarge, fee(.{ .value_per_run_cents = std.math.maxInt(u64), .runs = quantity_max, .index_ppm = index_max_ppm, .fee_saving_bp = 0, .tax_bp = 1000 }));
    try testing.expectError(error.AmountTooLarge, fee(.{ .value_per_run_cents = 1, .runs = 1, .index_ppm = index_max_ppm + 1, .fee_saving_bp = 0, .tax_bp = 0 }));
}

test "cost: sums refuse past 64 bits, and trips round up" {
    try testing.expectError(error.AmountTooLarge, times(std.math.maxInt(u64), 2));
    try testing.expectError(error.AmountTooLarge, plus(std.math.maxInt(u64), 1));
    try testing.expectEqual(@as(u64, 0), trips(0, 100));
    try testing.expectEqual(@as(u64, 1), trips(100_000_000, 100));
    try testing.expectEqual(@as(u64, 2), trips(100_000_001, 100));
}

test "cost: an amount past 64 bits is refused by name, even with runs past 32 bits" {
    try testing.expectEqual(@as(u64, 1) << 40, try materialAmount(@as(u64, 1) << 40, 1, .{}));
    try testing.expectError(error.AmountTooLarge, materialAmount(std.math.maxInt(u64), 2, .{}));
    try testing.expectError(error.AmountTooLarge, materialAmount(@as(u64, 1) << 62, 1 << 30, .{}));
    // A product just under 2^128, whose rounding would pass it.
    try testing.expectError(error.AmountTooLarge, fee(.{ .value_per_run_cents = 221_973_333_151, .runs = 3_607_029_643_558_525_337, .index_ppm = null, .fee_saving_bp = 0, .tax_bp = 25 }));
}
