//! Build graph for synod — The council where nodes reach consensus — Raft, membership, and
//! failure detection for Zig.
//!
//! Steps:
//!   zig build            — build library + CLI
//!   zig build test       — run all unit tests
//!   zig build test-strata — run only those of the adapter on strata
//!   zig build test-kill  — kill the leader of three processes 100 times, 3 ways (-- KILLS)
//!   zig build examples   — build the examples into zig-out/bin
//!   zig build bench      — run benchmarks (ReleaseFast recommended)
//!   zig build sim        — seed sweep of the simulator (-Dseeds=N, -Dseed=S, -Dplant=NAME)
//!   zig build docs       — generate API docs into zig-out/docs

const std = @import("std");
const manifest = @import("build.zig.zon");

pub fn build(b: *std.Build) void {
    const target = b.standardTargetOptions(.{});
    const optimize = b.standardOptimizeOption(.{});

    // Public library module — consumers `@import("synod")`
    const mod = add_library_module(b, target);

    // CLI executable (diagnostics, version, small utilities)
    const exe = add_cli_executable(b, mod, target, optimize);
    add_run_step(b, exe);

    // Tests
    const tests = add_test_step(b, mod, exe);

    // Tidy — Tiger Style size-floor checker (line length, function length).
    add_tidy_step(b, tests.step);

    // Benchmarks
    add_bench_step(b, mod, target, tests.step);

    // Simulator seed sweep
    add_sim_step(b, mod, target, tests.step);

    // The adapter on strata, a module of its own
    add_strata_module(b, mod, target, optimize, tests.step);

    // Docs
    add_docs_step(b, tests.mod_tests);
}

/// Handles `add_test_step` wires up, passed on to the steps hanging off `test`.
const TestSteps = struct {
    step: *std.Build.Step,
    mod_tests: *std.Build.Step.Compile,
};

fn add_library_module(b: *std.Build, target: std.Build.ResolvedTarget) *std.Build.Module {
    // The version comes from build.zig.zon so `synod.version` cannot drift from the manifest.
    const options = b.addOptions();
    options.addOption([]const u8, "version", manifest.version);
    return b.addModule("synod", .{
        .root_source_file = b.path("src/root.zig"),
        .target = target,
        .imports = &.{
            .{ .name = "build_options", .module = options.createModule() },
        },
    });
}

fn add_cli_executable(
    b: *std.Build,
    mod: *std.Build.Module,
    target: std.Build.ResolvedTarget,
    optimize: std.builtin.OptimizeMode,
) *std.Build.Step.Compile {
    const exe = b.addExecutable(.{
        .name = "synod",
        .root_module = b.createModule(.{
            .root_source_file = b.path("src/main.zig"),
            .target = target,
            .optimize = optimize,
            .imports = &.{
                .{ .name = "synod", .module = mod },
            },
        }),
    });
    b.installArtifact(exe);
    return exe;
}

fn add_run_step(b: *std.Build, exe: *std.Build.Step.Compile) void {
    const run_step = b.step("run", "Run the CLI");
    const run_cmd = b.addRunArtifact(exe);
    run_step.dependOn(&run_cmd.step);
    run_cmd.step.dependOn(b.getInstallStep());
    run_cmd.addPassthruArgs();
}

fn add_test_step(b: *std.Build, mod: *std.Build.Module, exe: *std.Build.Step.Compile) TestSteps {
    const mod_tests = b.addTest(.{ .root_module = mod });
    const run_mod_tests = b.addRunArtifact(mod_tests);
    const exe_tests = b.addTest(.{ .root_module = exe.root_module });
    const run_exe_tests = b.addRunArtifact(exe_tests);
    const test_step = b.step("test", "Run unit tests");
    test_step.dependOn(&run_mod_tests.step);
    test_step.dependOn(&run_exe_tests.step);
    return .{ .step = test_step, .mod_tests = mod_tests };
}

fn add_tidy_step(b: *std.Build, test_step: *std.Build.Step) void {
    const tidy_exe = b.addExecutable(.{
        .name = "tidy",
        .root_module = b.createModule(.{
            .root_source_file = b.path("tools/tidy.zig"),
            .target = b.graph.host,
        }),
    });
    const run_tidy = b.addRunArtifact(tidy_exe);
    run_tidy.setCwd(b.path("."));
    const tidy_step = b.step("tidy", "Check line length and function length limits");
    tidy_step.dependOn(&run_tidy.step);
    test_step.dependOn(&run_tidy.step);

    const tidy_tests = b.addTest(.{ .root_module = tidy_exe.root_module });
    const run_tidy_tests = b.addRunArtifact(tidy_tests);
    test_step.dependOn(&run_tidy_tests.step);
}

fn add_bench_step(
    b: *std.Build,
    mod: *std.Build.Module,
    target: std.Build.ResolvedTarget,
    test_step: *std.Build.Step,
) void {
    const bench = b.addExecutable(.{
        .name = "synod-bench",
        .root_module = b.createModule(.{
            .root_source_file = b.path("bench/main.zig"),
            .target = target,
            .optimize = .ReleaseFast,
            .imports = &.{
                .{ .name = "synod", .module = mod },
            },
        }),
    });
    const run_bench = b.addRunArtifact(bench);
    run_bench.addPassthruArgs();
    const bench_step = b.step("bench", "Run benchmarks");
    bench_step.dependOn(&run_bench.step);

    const bench_tests = b.addTest(.{ .root_module = bench.root_module });
    const run_bench_tests = b.addRunArtifact(bench_tests);
    test_step.dependOn(&run_bench_tests.step);
}

/// `zig build sim`: `tools/sim.zig` in ReleaseSafe, so the sweep keeps its assertions on.
/// `-Dseed=S` replays one seed; otherwise `-Dseeds=N` (default 1000) seeds from `-Dseed_start`.
fn add_sim_step(
    b: *std.Build,
    mod: *std.Build.Module,
    target: std.Build.ResolvedTarget,
    test_step: *std.Build.Step,
) void {
    const seeds = b.option(u64, "seeds", "Seeds `zig build sim` runs (default 1000)");
    const seed = b.option(u64, "seed", "Replay exactly this seed with `zig build sim`");
    const seed_start = b.option(u64, "seed_start", "First seed of the sweep (default 0)");
    const plant = b.option([]const u8, "plant", "Plant a fault the sweep must catch");
    const like = b.option([]const u8, "like", "Whose settings the nodes have: stress or zoltraak");
    const jobs = b.option(u32, "jobs", "Seeds to run at the same time (default one per CPU)");

    const sim = b.addExecutable(.{
        .name = "synod-sim",
        .root_module = b.createModule(.{
            .root_source_file = b.path("tools/sim.zig"),
            .target = target,
            .optimize = .ReleaseSafe,
            .imports = &.{
                .{ .name = "synod", .module = mod },
            },
        }),
    });
    const run_sim = b.addRunArtifact(sim);
    if (seed) |value| run_sim.addArg(b.fmt("--seed={d}", .{value}));
    if (seeds) |value| run_sim.addArg(b.fmt("--seeds={d}", .{value}));
    if (seed_start) |value| run_sim.addArg(b.fmt("--seed-start={d}", .{value}));
    if (plant) |value| run_sim.addArg(b.fmt("--plant={s}", .{value}));
    if (like) |value| run_sim.addArg(b.fmt("--like={s}", .{value}));
    if (jobs) |value| run_sim.addArg(b.fmt("--jobs={d}", .{value}));
    const sim_step = b.step("sim", "Run the simulator over a window of seeds");
    sim_step.dependOn(&run_sim.step);

    const sim_tests = b.addTest(.{ .root_module = sim.root_module });
    const run_sim_tests = b.addRunArtifact(sim_tests);
    test_step.dependOn(&run_sim_tests.step);
}

/// `synod_strata`: what synod keeps on a disk through strata (`src/adapters/strata.zig`). Whoever
/// uses it adds the import of strata, so nobody gets one that they did not ask for, or a second
/// one. Only this repository's own tests take the one in build.zig.zon.
fn add_strata_module(
    b: *std.Build,
    mod: *std.Build.Module,
    target: std.Build.ResolvedTarget,
    optimize: std.builtin.OptimizeMode,
    test_step: *std.Build.Step,
) void {
    const imports: []const std.Build.Module.Import = &.{.{ .name = "synod", .module = mod }};
    const root = b.path("src/adapters/strata.zig");
    _ = b.addModule("synod_strata", .{
        .root_source_file = root,
        .target = target,
        .imports = imports,
    });
    if (!b.isRoot()) return;
    const strata = b.lazyDependency("strata", .{
        .target = target,
        .optimize = optimize,
    }) orelse return; // Fetched by now, and the build starts again.
    const tests = b.addTest(.{
        .root_module = b.createModule(.{
            .root_source_file = root,
            .target = target,
            .optimize = optimize,
            .imports = imports,
        }),
    });
    tests.root_module.addImport("strata", strata.module("strata"));
    const strata_step = b.step("test-strata", "Run only the tests of the adapter on strata");
    strata_step.dependOn(&b.addRunArtifact(tests).step);
    test_step.dependOn(strata_step);

    const adapter = b.createModule(.{
        .root_source_file = root,
        .target = target,
        .optimize = optimize,
        .imports = imports,
    });
    adapter.addImport("strata", strata.module("strata"));
    add_journal_steps(b, target, optimize, &.{
        .{ .name = "synod", .module = mod },
        .{ .name = "synod_strata", .module = adapter },
    }, test_step);
}

/// The example, a journal on three machines, and the test that kills its leader again and again.
fn add_journal_steps(
    b: *std.Build,
    target: std.Build.ResolvedTarget,
    optimize: std.builtin.OptimizeMode,
    imports: []const std.Build.Module.Import,
    test_step: *std.Build.Step,
) void {
    const journal = b.addExecutable(.{
        .name = "journal",
        .root_module = b.createModule(.{
            .root_source_file = b.path("examples/journal.zig"),
            .target = target,
            .optimize = optimize,
            .imports = imports,
        }),
    });
    const examples_step = b.step("examples", "Build the examples into zig-out/bin");
    examples_step.dependOn(&b.addInstallArtifact(journal, .{}).step);

    const kill = b.addExecutable(.{
        .name = "journal-kill",
        .root_module = b.createModule(.{
            .root_source_file = b.path("tests/journal_kill.zig"),
            .target = target,
            .optimize = optimize,
        }),
    });
    const kill_step = b.step("test-kill", "Kill the leader of three processes 100 times, 3 ways");
    var before: ?*std.Build.Step = null;
    for ([_][]const u8{ "behind", "ahead", "own-disk" }) |mode| {
        const run_kill = b.addRunArtifact(kill);
        run_kill.addArtifactArg(journal);
        run_kill.addArg(mode);
        run_kill.addPassthruArgs();
        // One after the other: with six nodes at once the elections would be about the machine.
        if (before) |step| run_kill.step.dependOn(step);
        before = &run_kill.step;
        kill_step.dependOn(&run_kill.step);
    }
    test_step.dependOn(&journal.step);
    test_step.dependOn(&kill.step);
}

fn add_docs_step(b: *std.Build, mod_tests: *std.Build.Step.Compile) void {
    const docs = b.addInstallDirectory(.{
        .source_dir = mod_tests.getEmittedDocs(),
        .install_dir = .prefix,
        .install_subdir = "docs",
    });
    const docs_step = b.step("docs", "Generate API documentation");
    docs_step.dependOn(&docs.step);
}
