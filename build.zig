const std = @import("std");
const assert = std.debug.assert;

// Steps:
//   zig build                 build and install the server. Release builds are always safe
//                             (ReleaseSafe): --release, --release=safe, =fast and =small all
//                             build safe. The server is Linux only, so a build for another
//                             operating system stops with a compile error.
//   zig build test            unit tests in src/, the server's tests, its start with the
//                             example config and the command lines it refuses, plus the
//                             startup-trip harness
//   zig build fuzz -Dseed=N   seeded fuzz run (fuzz/main.zig)
//   zig build sim -Dseed=N    seeded deterministic simulation run (sim/main.zig)
//   -Dseeds=K                 with fuzz or sim: K seeds one after another, from -Dseed on,
//                             in one build of the runner

const package = @import("build.zig.zon");

/// The most seeds one fuzz or simulation run takes (-Dseeds): a weekly run takes 20.
const seeds_max: u32 = 1000;

pub fn build(b: *std.Build) void {
    const target = b.standardTargetOptions(.{});
    const optimize = b.standardOptimizeOption(.{ .preferred_optimize_mode = .safe });
    const seed = b.option(u64, "seed", "Seed for the fuzz and simulation runs, and a further seed for the server differential test") orelse 0x5eed;
    const seeds = b.option(u32, "seeds", "How many seeds the fuzz and simulation runs take, one after another from -Dseed") orelse 1;
    if (seeds == 0 or seeds > seeds_max) {
        std.debug.print("-Dseeds takes 1 to {d}, not {d}\n", .{ seeds_max, seeds });
        std.process.exit(2);
    }

    const root = b.createModule(.{
        .root_source_file = b.path("src/root.zig"),
        .target = target,
        .optimize = optimize,
    });

    // Test only: the install guide, whose list of scopes src/users/install_scopes.zig
    // checks against the code.
    root.addAnonymousImport("install_guide", .{ .root_source_file = b.path("docs/install.md") });

    // Test only: the server differential test runs this seed beside its fixed ones.
    const test_options = b.addOptions();
    test_options.addOption(u64, "differential_seed", seed);
    root.addImport("test_options", test_options.createModule());

    // Only Debug and safe exist: the preferred mode turns every --release into safe.
    assert(optimize == .debug or optimize == .safe);

    const tests = b.addTest(.{ .root_module = root });
    const run_tests = b.addRunArtifact(tests);
    const test_step = b.step("test", "Run unit tests, the server's start and refusals, and the startup-trip harness");
    test_step.dependOn(&run_tests.step);

    const server = addServer(b, root, target, optimize, test_step);
    addRanges(b, root, target, optimize, test_step);
    addRunners(b, root, target, optimize, seed, seeds);
    addStartupTrip(b, target, test_step);
    addRules(b, test_step);
    addSpeedPlans(b, root, target, optimize, test_step);
    addEsiSpec(b, root, target, optimize, test_step);
    addSpeed(b, root, target, optimize, server, test_step);
    addLiveCheck(b, target, optimize, test_step);
    // The unit tests, the server's tests and its two starts (one per I/O type), one run per
    // refused server command line, the range generator's tests and its three runs, one per
    // trip case and one per bad argument list, the rules check's tests and its run, and the
    // speed plans' tests and their check that the statement list is complete, the ESI spec
    // check's tests, the speed test's own tests, and the live check's.
    assert(test_step.dependencies.items.len ==
        4 + server_refusals.len + 4 + trip.cases.len + trip.bad_arguments.len + 2 + 2 + 1 + 1 + 1);
}

/// A command line the server must refuse, what it must log and the status it must exit with.
const ServerRefusal = struct {
    name: []const u8,
    arguments: []const []const u8,
    stderr: []const u8,
    exit_code: u8,
};

/// A config path that can't exist, so the server must refuse to start.
const config_missing = "/nonexistent/coalition-connection.zon";

/// src/main.zig exits 2 for a bad command line and 1 for a refused config.
const server_refusals = [_]ServerRefusal{
    .{
        .name = "no config path",
        .arguments = &.{},
        .stderr = "error: usage: coalition-connection [--io=epoll] <config file>, or coalition-connection migrate <config file> <owner password file> (ArgumentCount)\n",
        .exit_code = 2,
    },
    .{
        .name = "an option",
        .arguments = &.{"--help"},
        .stderr = "error: usage: coalition-connection [--io=epoll] <config file>, or coalition-connection migrate <config file> <owner password file> (PathIsOption)\n",
        .exit_code = 2,
    },
    .{
        .name = "an option other than --io=epoll",
        .arguments = &.{ "--io=uring", config_missing },
        .stderr = "error: usage: coalition-connection [--io=epoll] <config file>, or coalition-connection migrate <config file> <owner password file> (OptionUnknown)\n",
        .exit_code = 2,
    },
    .{
        .name = "a missing config file",
        .arguments = &.{config_missing},
        .stderr = "error: config " ++ config_missing ++ ": ConfigUnavailable\n",
        .exit_code = 1,
    },
};

/// The server program, installed by the default step. `zig build test` runs its tests, then
/// starts it through tools/serve_check.zig on docs/config.example.zon, once on each I/O type,
/// with the example's socket path moved into a directory of the check's own: it must say it
/// is ready, answer a GET of / with the page over its local socket, and on SIGTERM close the
/// connection and exit 0, logging nothing but its I/O type's line. Then it starts it with
/// each command line in `server_refusals`.
fn addServer(
    b: *std.Build,
    root: *std.Build.Module,
    target: std.Build.ResolvedTarget,
    optimize: std.lang.Optimize,
    test_step: *std.Build.Step,
) *std.Build.Step.Compile {
    // The version is a semantic version; a malformed one stops the build here.
    const version = std.SemanticVersion.parse(package.version) catch |err| {
        std.debug.panic("build.zig.zon: version {s} is not a semantic version: {t}", .{ package.version, err });
    };
    assert(version.major < 1000 and version.minor < 1000);
    assert(std.mem.eql(u8, package.minimum_zig_version, "0.17.1"));
    const dependencies_before = test_step.dependencies.items.len;
    const options = b.addOptions();
    options.addOption([]const u8, "version", package.version);
    const module = b.createModule(.{
        .root_source_file = b.path("src/main.zig"),
        .target = target,
        .optimize = optimize,
        .imports = &.{
            .{ .name = "coalition_connection", .module = root },
            .{ .name = "build_options", .module = options.createModule() },
        },
    });
    // The app's Quadlet unit, for the test that checks its stop timeouts cover the server's
    // stop.
    module.addAnonymousImport("app_unit", .{ .root_source_file = b.path("deploy/coalition-connection.container") });
    const exe = b.addExecutable(.{ .name = "coalition-connection", .root_module = module });
    b.installArtifact(exe);

    const run_tests = b.addRunArtifact(b.addTest(.{ .root_module = module }));
    test_step.dependOn(&run_tests.step);
    for ([_][]const u8{ "automatic", "epoll" }) |io| {
        const run = serveCheck(b, exe, io);
        // The start runs after the tests, so a failing write shows up as a test first.
        run.step.dependOn(&run_tests.step);
        test_step.dependOn(&run.step);
    }
    for (server_refusals) |refusal| {
        const refused = b.addRunArtifact(exe);
        refused.setName(b.fmt("coalition-connection refuses {s}", .{refusal.name}));
        refused.addArgs(refusal.arguments);
        refused.expectExitCode(refusal.exit_code);
        // A refused start prints no version line.
        refused.expectStdOutEqual("");
        // Checking stderr also captures it, so the expected message doesn't show in the
        // test log as if the run had failed.
        refused.expectStdErrEqual(refusal.stderr);
        refused.step.dependOn(&run_tests.step);
        test_step.dependOn(&refused.step);
    }
    assert(test_step.dependencies.items.len == dependencies_before + 3 + server_refusals.len);
    return exe;
}

/// The files deploy/ci keeps for CI: the two lists it generates from, and what they
/// generate, which src/ranges_main.zig's tests require to match.
const ranges_fixtures = [_]struct { name: []const u8, path: []const u8 }{
    .{ .name = "ci_ips_v4", .path = "deploy/ci/ips-v4" },
    .{ .name = "ci_ips_v6", .path = "deploy/ci/ips-v6" },
    .{ .name = "ci_real_ip", .path = "deploy/ci/real-ip.conf" },
    .{ .name = "ci_ranges_geo", .path = "deploy/ci/ranges.geo" },
    .{ .name = "ci_ipset_ipv4", .path = "deploy/ci/cloudflare-ipv4.xml" },
    .{ .name = "ci_ipset_ipv6", .path = "deploy/ci/cloudflare-ipv6.xml" },
};

/// The range generator (src/ranges_main.zig), installed beside the server. `zig build test`
/// runs its tests, then runs it on deploy/ci's lists and with --check on deploy/ci's files,
/// both of which must succeed silently, and with no arguments, which must be refused as a
/// bad command line.
fn addRanges(
    b: *std.Build,
    root: *std.Build.Module,
    target: std.Build.ResolvedTarget,
    optimize: std.lang.Optimize,
    test_step: *std.Build.Step,
) void {
    assert(root.root_source_file != null);
    const dependencies_before = test_step.dependencies.items.len;
    const module = b.createModule(.{
        .root_source_file = b.path("src/ranges_main.zig"),
        .target = target,
        .optimize = optimize,
        .imports = &.{.{ .name = "coalition_connection", .module = root }},
    });
    for (ranges_fixtures) |fixture| {
        module.addAnonymousImport(fixture.name, .{ .root_source_file = b.path(fixture.path) });
    }
    const exe = b.addExecutable(.{ .name = "coalition-connection-ranges", .root_module = module });
    b.installArtifact(exe);
    const run_tests = b.addRunArtifact(b.addTest(.{ .root_module = module }));
    test_step.dependOn(&run_tests.step);

    const run = b.addRunArtifact(exe);
    run.setName("coalition-connection-ranges generates deploy/ci's files");
    run.addFileArg(b.path("deploy/ci/ips-v4"));
    run.addFileArg(b.path("deploy/ci/ips-v6"));
    _ = run.addOutputDirectoryArg("ranges");
    run.expectExitCode(0);
    run.expectStdErrEqual("");
    run.step.dependOn(&run_tests.step);
    test_step.dependOn(&run.step);

    const checked = b.addRunArtifact(exe);
    checked.setName("coalition-connection-ranges --check passes deploy/ci's files");
    checked.addArg("--check");
    checked.addDirectoryArg(b.path("deploy/ci"));
    _ = checked.addOutputDirectoryArg("checked");
    checked.expectExitCode(0);
    checked.expectStdErrEqual("");
    checked.step.dependOn(&run_tests.step);
    test_step.dependOn(&checked.step);

    const refused = b.addRunArtifact(exe);
    refused.setName("coalition-connection-ranges refuses no arguments");
    refused.expectExitCode(2);
    refused.expectStdErrEqual("error: usage: coalition-connection-ranges <IPv4 list> <IPv6 list> " ++
        "<output directory> (ArgumentCount)\n");
    refused.step.dependOn(&run_tests.step);
    test_step.dependOn(&refused.step);
    assert(test_step.dependencies.items.len == dependencies_before + 4);
}

/// The run of tools/serve_check.zig that starts the built server on the example config, on
/// the I/O type `io` names (`automatic`, the server's own choice, or `epoll`, through
/// `--io=epoll`), asks it for the page and stops it. The check prints why on failure and
/// exits 1.
fn serveCheck(b: *std.Build, exe: *std.Build.Step.Compile, io: []const u8) *std.Build.Step.Run {
    assert(std.mem.eql(u8, exe.name, "coalition-connection"));
    assert(std.mem.eql(u8, io, "automatic") or std.mem.eql(u8, io, "epoll"));
    const tool = b.addExecutable(.{
        .name = "serve_check",
        .root_module = b.createModule(.{
            .root_source_file = b.path("tools/serve_check.zig"),
            .target = b.graph.host,
            .optimize = .safe,
        }),
    });
    // The stand-in Postgres the check answers the server's logins and migration with.
    tool.root_module.addAnonymousImport("pg_stand_in", .{ .root_source_file = b.path("src/pg/stand_in.zig") });
    const run = b.addRunArtifact(tool);
    run.setName(b.fmt("coalition-connection serves the page and stops on SIGTERM ({s})", .{io}));
    run.addArtifactArg(exe);
    run.addFileArg(b.path("docs/config.example.zon"));
    run.addArg(package.version);
    run.addArg(io);
    run.expectExitCode(0);
    // Checking stderr also captures it: a passing check prints nothing.
    run.expectStdErrEqual("");
    return run;
}

const Runner = struct {
    name: []const u8,
    path: []const u8,
    description: []const u8,
};

/// The seeded fuzz and simulation runs, and the print of the SQL tools/groups_race.sh runs.
/// Test harnesses: built and run by their own steps,
/// never installed with the program.
fn addRunners(
    b: *std.Build,
    root: *std.Build.Module,
    target: std.Build.ResolvedTarget,
    optimize: std.lang.Optimize,
    seed: u64,
    seeds: u32,
) void {
    assert(seeds >= 1);
    assert(seeds <= seeds_max);
    const runners = [_]Runner{
        .{ .name = "fuzz", .path = "fuzz/main.zig", .description = "Run the seeded fuzzer" },
        .{ .name = "sim", .path = "sim/main.zig", .description = "Run a seeded simulation" },
        .{ .name = "groups-sql", .path = "tools/groups_sql.zig", .description = "Print the schema, the raced group statements and the inventory statements for tools/groups_race.sh and tools/inventory_check.sh" },
    };
    const steps_before = b.top_level_steps.count();
    assert(root.root_source_file != null);
    const options = b.addOptions();
    options.addOption(u64, "seed", seed);
    options.addOption(u32, "seeds", seeds);
    const options_module = options.createModule();
    for (runners) |runner| {
        const module = b.createModule(.{
            .root_source_file = b.path(runner.path),
            .target = target,
            .optimize = optimize,
            .imports = &.{
                .{ .name = "coalition_connection", .module = root },
                .{ .name = "build_options", .module = options_module },
            },
        });
        const exe = b.addExecutable(.{ .name = runner.name, .root_module = module });
        const run = b.addRunArtifact(exe);
        const step = b.step(runner.name, runner.description);
        step.dependOn(&run.step);
    }
    assert(b.top_level_steps.count() == steps_before + runners.len);
}

/// Startup-trip harness (sim/startup_trip.zig): a tripped assertion ends the process, so
/// `zig build test` builds the harness once and runs it as a child process once per case,
/// naming the case as its argument, and each run must exit with the code its case expects.
/// Each bad argument list must exit with the bad-argument code and say why. Always safe
/// (ReleaseSafe), the production mode: the guard is an assertion, compiled out where
/// assertions are off. Never installed.
fn addStartupTrip(b: *std.Build, target: std.Build.ResolvedTarget, test_step: *std.Build.Step) void {
    assert(trip.cases.len > 0);
    assert(trip.cases.len <= trip.cases_max);
    const dependencies_before = test_step.dependencies.items.len;
    const trip_root = b.createModule(.{
        .root_source_file = b.path("src/root.zig"),
        .target = target,
        .optimize = .safe,
    });
    const module = b.createModule(.{
        .root_source_file = b.path("sim/startup_trip.zig"),
        .target = target,
        .optimize = .safe,
        .imports = &.{.{ .name = "coalition_connection", .module = trip_root }},
    });
    const exe = b.addExecutable(.{ .name = "startup_trip", .root_module = module });
    for (trip.cases) |trip_case| {
        const run = b.addRunArtifact(exe);
        run.setName(b.fmt("startup_trip {s}", .{trip_case.name}));
        run.addArg(trip_case.name);
        // A passing case prints nothing; checking that also captures stderr.
        run.expectStdErrEqual("");
        run.expectExitCode(trip.expectedExit(trip_case));
        test_step.dependOn(&run.step);
    }
    for (trip.bad_arguments, 0..) |bad, index| {
        const run = b.addRunArtifact(exe);
        run.setName(b.fmt("startup_trip bad argument list {d}", .{index}));
        run.addArgs(bad.arguments);
        // Checking stderr also captures it, so the expected message doesn't show in the
        // test log as if the run had failed.
        run.expectStdErrEqual(bad.stderr);
        run.expectExitCode(trip.exit_bad_argument);
        test_step.dependOn(&run.step);
    }
    assert(test_step.dependencies.items.len == dependencies_before + trip.cases.len + trip.bad_arguments.len);
}

/// The speed test (tools/speed.zig): `zig build speed -- <mode> ...` runs it on the built
/// server (tools/speed.sh sets up Postgres, Valkey and the config first). `zig build test`
/// runs its tests. Never installed.
fn addSpeed(
    b: *std.Build,
    root: *std.Build.Module,
    target: std.Build.ResolvedTarget,
    optimize: std.lang.Optimize,
    server: *std.Build.Step.Compile,
    test_step: *std.Build.Step,
) void {
    assert(std.mem.eql(u8, server.name, "coalition-connection"));
    const dependencies_before = test_step.dependencies.items.len;
    const module = b.createModule(.{
        .root_source_file = b.path("tools/speed.zig"),
        .target = target,
        .optimize = optimize,
        .imports = &.{.{ .name = "coalition_connection", .module = root }},
    });
    test_step.dependOn(&b.addRunArtifact(b.addTest(.{ .root_module = module })).step);
    const exe = b.addExecutable(.{ .name = "speed", .root_module = module });
    const step = b.step("speed", "Load the built server (-- sessions | run <config> <socket> <seconds> <baseline|none> <work> | long <config> <socket> <seconds> <work>)");
    const run = b.addRunArtifact(exe);
    run.addArtifactArg(server);
    run.addPassthruArgs();
    run.has_side_effects = true;
    step.dependOn(&run.step);
    assert(test_step.dependencies.items.len == dependencies_before + 1);
}

/// The live check's program (tools/live_check.zig): the stand-in for EVE and Discord, and
/// the check that drives the built server against it. `zig build live-check` puts it in
/// zig-out/bin for tools/live_check.sh, which runs both; `zig build test` runs its tests.
/// Never part of the default install.
fn addLiveCheck(
    b: *std.Build,
    target: std.Build.ResolvedTarget,
    optimize: std.lang.Optimize,
    test_step: *std.Build.Step,
) void {
    const dependencies_before = test_step.dependencies.items.len;
    const module = b.createModule(.{
        .root_source_file = b.path("tools/live_check.zig"),
        .target = target,
        .optimize = optimize,
    });
    test_step.dependOn(&b.addRunArtifact(b.addTest(.{ .root_module = module })).step);
    const exe = b.addExecutable(.{ .name = "live-check", .root_module = module });
    const step = b.step("live-check", "Build the live check's program into zig-out/bin (tools/live_check.sh runs it)");
    step.dependOn(&b.addInstallArtifact(exe, .{}).step);
    assert(test_step.dependencies.items.len == dependencies_before + 1);
    assert(step.dependencies.items.len == 1);
}

/// The speed test's query plans (tools/speed_plans.zig). `zig build speed-sql -- <mode>`
/// prints the schema or the statements to explain, or checks what psql printed for them
/// (tools/speed_plans.sh runs all of it on a real Postgres). `zig build test` runs its tests
/// and checks its statement list against the tree, which must pass silently. Never installed.
fn addSpeedPlans(
    b: *std.Build,
    root: *std.Build.Module,
    target: std.Build.ResolvedTarget,
    optimize: std.lang.Optimize,
    test_step: *std.Build.Step,
) void {
    const dependencies_before = test_step.dependencies.items.len;
    const steps_before = b.top_level_steps.count();
    const module = b.createModule(.{
        .root_source_file = b.path("tools/speed_plans.zig"),
        .target = target,
        .optimize = optimize,
        .imports = &.{.{ .name = "coalition_connection", .module = root }},
    });
    const run_tests = b.addRunArtifact(b.addTest(.{ .root_module = module }));
    test_step.dependOn(&run_tests.step);
    const exe = b.addExecutable(.{ .name = "speed_plans", .root_module = module });
    const complete = b.addRunArtifact(exe);
    complete.setName("speed_plans lists every statement");
    complete.addArg("complete");
    complete.addDirectoryArg2(b.path("."), .{});
    complete.has_side_effects = true;
    complete.expectExitCode(0);
    complete.expectStdErrEqual("");
    test_step.dependOn(&complete.step);
    const step = b.step("speed-sql", "Print the speed test's schema or plans, or check psql's output (-- schema | plans | check <file>)");
    const shown = b.addRunArtifact(exe);
    shown.addPassthruArgs();
    shown.has_side_effects = true;
    step.dependOn(&shown.step);
    assert(test_step.dependencies.items.len == dependencies_before + 2);
    assert(b.top_level_steps.count() == steps_before + 1);
}

/// The code rules check (tools/rules_check.zig), run on the repository by `zig build rules`.
/// `zig build test` runs its tests and then the check itself, which must pass silently.
/// Always safe, on the host, and run every time: it reads the whole tree, which the build's
/// cache doesn't track. Never installed.
/// The check of ESI's published spec (tools/esi_spec_check.zig). `zig build esi-spec --
/// <openapi.json>` checks a downloaded spec (tools/esi_spec_check.sh downloads it); `zig
/// build test` runs its tests. Never installed.
fn addEsiSpec(
    b: *std.Build,
    root: *std.Build.Module,
    target: std.Build.ResolvedTarget,
    optimize: std.lang.Optimize,
    test_step: *std.Build.Step,
) void {
    const dependencies_before = test_step.dependencies.items.len;
    const steps_before = b.top_level_steps.count();
    const module = b.createModule(.{
        .root_source_file = b.path("tools/esi_spec_check.zig"),
        .target = target,
        .optimize = optimize,
        .imports = &.{.{ .name = "coalition_connection", .module = root }},
    });
    const run_tests = b.addRunArtifact(b.addTest(.{ .root_module = module }));
    test_step.dependOn(&run_tests.step);
    const exe = b.addExecutable(.{ .name = "esi_spec_check", .root_module = module });
    const step = b.step("esi-spec", "Check a downloaded ESI spec against the app's routes (-- <openapi.json>)");
    const shown = b.addRunArtifact(exe);
    shown.addPassthruArgs();
    shown.has_side_effects = true;
    step.dependOn(&shown.step);
    assert(test_step.dependencies.items.len == dependencies_before + 1);
    assert(b.top_level_steps.count() == steps_before + 1);
}

fn addRules(b: *std.Build, test_step: *std.Build.Step) void {
    const dependencies_before = test_step.dependencies.items.len;
    const steps_before = b.top_level_steps.count();
    const module = b.createModule(.{
        .root_source_file = b.path("tools/rules_check.zig"),
        .target = b.graph.host,
        .optimize = .safe,
    });
    const run_tests = b.addRunArtifact(b.addTest(.{ .root_module = module }));
    test_step.dependOn(&run_tests.step);
    const exe = b.addExecutable(.{ .name = "rules_check", .root_module = module });
    const run = b.addRunArtifact(exe);
    run.setName("rules_check passes the tree");
    run.addDirectoryArg2(b.path("."), .{});
    run.has_side_effects = true;
    run.expectExitCode(0);
    // Checking stderr also captures it: a passing check prints nothing.
    run.expectStdErrEqual("");
    run.step.dependOn(&run_tests.step);
    test_step.dependOn(&run.step);
    const step = b.step("rules", "Check the code rules on src, fuzz, sim and tools");
    const shown = b.addRunArtifact(exe);
    shown.addDirectoryArg2(b.path("."), .{});
    shown.has_side_effects = true;
    step.dependOn(&shown.step);
    assert(test_step.dependencies.items.len == dependencies_before + 2);
    assert(b.top_level_steps.count() == steps_before + 1);
}

const trip = @import("sim/startup_trip_cases.zig");
