//! The simulation fuzz library: the harness module, its program, and the build API packages use.
//! A package's fuzzer is its own package, next to the code it explores: a build.zig calling
//! addFuzzer with its explorer, and a fuzzer.zon beside it, by which the suite finds it.

const std = @import("std");
const protocols_build = @import("protocols");
const fuzz_package = @import("fuzz");

pub const Options = struct {
    /// The fuzzer's name: its program is NAME-fuzzer.
    name: []const u8,
    /// The package's explorer: a file declaring `pub fn create() ?simulation_fuzz.Explorer`.
    explorer: std.Build.LazyPath,
    /// This package's name in the fuzzer's build.zig.zon.
    dependency: []const u8 = "simulation_fuzz",
};

pub fn build(b: *std.Build) void {
    const target = b.standardTargetOptions(.{});
    const optimize = b.standardOptimizeOption(.{});
    const verify = b.option(bool, "verify", "Check every still path against its full tick, as Debug does") orelse false;
    const vanilla = b.dependency("vanilla", .{ .target = target, .optimize = optimize }).module("lightning_rod_vanilla_1_21_6");
    const protocols = protocols_build.select(b, target, optimize, protocols_build.option(b));
    b.dependency("minecraft_packets", .{ .target = target, .optimize = optimize }).module("minecraft_packets").addImport("protocols", protocols);
    const sessions = b.dependency("sessions", .{ .target = target, .optimize = optimize }).module("sessions");
    // The checks of the simulation against itself, in any mode: the entities every package shares
    // take these options in place of their own.
    const entities = vanilla.import_table.get("entities").?;
    if (verify) {
        const options = b.addOptions();
        options.addOption(bool, "verify", true);
        entities.addImport("verify_options", options.createModule());
    }
    const lightning_rod = b.dependency("lightning_rod", .{ .target = target, .optimize = optimize });
    _ = b.addModule("simulation_fuzz", .{
        .root_source_file = b.path("src/lib.zig"),
        .target = target,
        .optimize = optimize,
        .imports = &.{
            .{ .name = "chunks", .module = b.dependency("chunks", .{ .target = target, .optimize = optimize }).module("chunks") },
            .{ .name = "inventories", .module = b.dependency("inventories", .{ .target = target, .optimize = optimize }).module("inventories") },
            .{ .name = "players", .module = b.dependency("players", .{ .target = target, .optimize = optimize }).module("players") },
            .{ .name = "replication", .module = b.dependency("replication", .{ .target = target, .optimize = optimize }).module("replication") },
            .{ .name = "lightning_rod", .module = lightning_rod.module("lightning_rod") },
            .{ .name = "vanilla", .module = vanilla },
            .{ .name = "game_data", .module = vanilla.import_table.get("game_data").? },
            .{ .name = "entities", .module = entities },
            .{ .name = "terrain", .module = vanilla.import_table.get("terrain").? },
            .{ .name = "sessions", .module = sessions },
            .{ .name = "networking", .module = sessions.import_table.get("networking").? },
            .{ .name = "protocols", .module = protocols },
            .{ .name = "tps", .module = b.dependency("tps", .{ .target = target, .optimize = optimize }).module("tps") },
        },
    });
    b.addNamedLazyPath("runtime", lightning_rod.namedLazyPath("runtime"));
    if (b.dep_prefix.len != 0) return;
    // Standalone, this package's own fuzzer, the registry explorer alone, the suite, and the
    // tests of the server the fuzzer runs.
    program(b, b, "registry", b.path("src/no_explorer.zig"));
    suite(b);
    const step = b.step("test", "Run the tests of the server the fuzzer runs");
    for ([_][]const u8{ "src/stop_test.zig", "src/corruption_test.zig", "src/swarm_test.zig", "src/stepper_test.zig", "src/explosion_test.zig", "src/random_tick_rules_test.zig" }) |file| {
        const tests = b.addTest(.{ .root_module = b.createModule(.{
            .root_source_file = b.path(file),
            .target = target,
            .optimize = optimize,
            .imports = &.{
                .{ .name = "simulation_fuzz", .module = b.modules.get("simulation_fuzz").? },
                .{ .name = "lightning_rod", .module = lightning_rod.module("lightning_rod") },
            },
        }) });
        tests.root_module.addObjectFile(b.named_lazy_paths.get("runtime").?);
        step.dependOn(&b.addRunArtifact(tests).step);
    }
}

/// A package's fuzzer: the registry explorer and the package's own, with every check.
pub fn addFuzzer(b: *std.Build, options: Options) void {
    const target = b.standardTargetOptions(.{});
    const optimize = b.standardOptimizeOption(.{});
    const verify = b.option(bool, "verify", "Check every still path against its full tick, as Debug does") orelse false;
    const releases = b.option([]const u8, "releases", "Comma-separated protocol releases, every supported one by default") orelse "";
    const library = b.dependency(options.dependency, .{ .target = target, .optimize = optimize, .verify = verify, .releases = releases });
    program(b, library.builder, options.name, options.explorer);
}

/// The program, and its steps: fuzz runs the seeds asked for, as often as asked, or one input of
/// the coverage guided target from its file. Coverage runs that target: under `--fuzz -j1` inputs
/// Zig's fuzzer chooses, without it the target's corpus.
fn program(b: *std.Build, library: *std.Build, name: []const u8, explorer: std.Build.LazyPath) void {
    const fuzz = library.modules.get("simulation_fuzz").?;
    const runtime = library.named_lazy_paths.get("runtime").?;
    const package = b.createModule(.{
        .root_source_file = explorer,
        .target = fuzz.resolved_target,
        .optimize = fuzz.optimize,
        .imports = &.{.{ .name = "simulation_fuzz", .module = fuzz }},
    });
    const executable = b.addExecutable(.{
        .name = b.fmt("{s}-fuzzer", .{name}),
        .root_module = b.createModule(.{
            .root_source_file = library.path("src/fuzzer.zig"),
            .target = fuzz.resolved_target,
            .optimize = fuzz.optimize,
            .imports = &.{
                .{ .name = "simulation_fuzz", .module = fuzz },
                .{ .name = "explorer", .module = package },
            },
        }),
    });
    executable.root_module.addObjectFile(runtime);
    b.installArtifact(executable);
    const seeds = b.option([]const u8, "seeds", "Seeds the fuzz step runs, as first-last") orelse "1-4";
    const mode = b.option([]const u8, "mode", "replay: the straight run replayed from its start, crash: crashed after chosen ticks, sweep: after every tick of a short run, power: power cut at chosen I/O operations on a simulated disk") orelse "crash";
    const ticks = b.option([]const u8, "ticks", "Ticks of events after the warm ticks") orelse "200";
    const bytes = b.option([]const u8, "bytes", "A file of one coverage guided input the fuzz step runs in place of the seeds, as .zig-cache/f/crash keeps a failed one");
    const run = b.addRunArtifact(executable);
    if (bytes) |path| {
        run.addPrefixedFileArg("--bytes=", .{ .cwd_relative = path });
    } else run.addArgs(&.{ b.fmt("--seeds={s}", .{seeds}), b.fmt("--mode={s}", .{mode}), b.fmt("--ticks={s}", .{ticks}) });
    run.has_side_effects = true;
    b.step("fuzz", "Run the fuzzer's seeds, every run held to the straight one").dependOn(&run.step);
    const mutation_seed = b.option(u32, "mutation-seed", "The seed of the coverage guided fuzzer's mutations") orelse 0;
    const tests = b.addTest(.{
        .name = b.fmt("{s}-coverage", .{name}),
        // The native Debug backend does not emit the coverage tables required by fuzzing.
        .use_llvm = true,
        .root_module = b.createModule(.{
            .root_source_file = library.path("src/coverage.zig"),
            .target = fuzz.resolved_target,
            .optimize = fuzz.optimize,
            .imports = &.{
                .{ .name = "simulation_fuzz", .module = fuzz },
                .{ .name = "explorer", .module = package },
            },
        }),
        .filters = &.{"coverage guided"},
        // One thread, as the harness runs, and what the simulation logs judged by the harness.
        .test_runner = .{ .path = fuzz_package.fuzzRunner(library.dependency("fuzz", .{}).builder, mutation_seed, .printed), .mode = .server },
    });
    tests.root_module.addObjectFile(runtime);
    steer(b, tests.root_module);
    const coverage = b.addRunArtifact(tests);
    // Fuzz discovery needs the test results even when the corpus already passed.
    coverage.has_side_effects = true;
    b.step("coverage", "Run the coverage guided target on its corpus, or with --fuzz -j1 on inputs Zig's fuzzer chooses").dependOn(&coverage.step);
}

/// The modules whose coverage guides Zig's fuzzer, by the names they are imported as: the harness
/// and explorer, the gameplay they steer (vanilla and its plugins, entities, players, inventories,
/// block edits, random ticks, the simulated domains) and terrain, whose streaming, light memory and
/// generation answer it. The counters of the rest, an atomic increment on every edge, took 87% of
/// an input's time in hot loops nothing steers (std, the lighting engine, chunks, the storage
/// tables), measured 2026-12-21.
const steered = [_][]const u8{ "simulation_fuzz", "explorer", "vanilla", "entities", "players", "inventories", "world_blocks", "random_ticks", "domains", "terrain" };
/// Every vanilla plugin module is imported by a name that begins so.
const steered_prefix = "vanilla_";

fn isSteered(name: []const u8) bool {
    if (std.mem.startsWith(u8, name, steered_prefix)) return true;
    for (steered) |each| if (std.mem.eql(u8, name, each)) return true;
    return false;
}

/// Gives the coverage test its own copy of every module it reaches, instrumented when steered and
/// otherwise not. Copies, because the fuzzer program and other tests share the modules, and the
/// flag would instrument them as well. The root keeps the build's flag, which its test runner
/// needs, and std, which would take the root's, is given as a module of its own, uninstrumented.
fn steer(b: *std.Build, root: *std.Build.Module) void {
    root.addImport("std", b.createModule(.{ .root_source_file = b.graph.path(.zig_lib, "std/std.zig"), .fuzz = false }));
    var originals: std.ArrayList(*std.Build.Module) = .empty;
    var copies: std.ArrayList(*std.Build.Module) = .empty;
    originals.append(b.allocator, root) catch @panic("OOM");
    copies.append(b.allocator, root) catch @panic("OOM");
    var at: usize = 0;
    while (at < copies.items.len) : (at += 1) {
        const module = copies.items[at];
        module.import_table = module.import_table.clone(b.allocator) catch @panic("OOM");
        for (module.import_table.keys(), module.import_table.values()) |name, *imported| {
            const known = std.mem.indexOfScalar(*std.Build.Module, originals.items, imported.*);
            const copy = if (known) |index| copies.items[index] else copy: {
                const copy = b.allocator.create(std.Build.Module) catch @panic("OOM");
                copy.init(b, .{ .existing = imported.* });
                copy.cached_graph = .{ .modules = &.{}, .names = &.{} };
                copy.fuzz = false;
                originals.append(b.allocator, imported.*) catch @panic("OOM");
                copies.append(b.allocator, copy) catch @panic("OOM");
                break :copy copy;
            };
            if (isSteered(name)) copy.fuzz = true;
            imported.* = copy;
        }
    }
}

/// Every fuzzer of the repository, found by its fuzzer.zon, each run one after another through
/// its own build with the seeds, mode and ticks given here, and each coverage guided target on its
/// corpus.
fn suite(b: *std.Build) void {
    const step = b.step("fuzzers", "Run every package's fuzzer, one after another");
    const root = std.Io.Dir.cwd().realPathFileAlloc(b.graph.io, b.root.joinString(b.allocator, "../..") catch @panic("OOM"), b.allocator) catch @panic("repository root");
    var directory = std.Io.Dir.cwd().openDir(b.graph.io, root, .{ .iterate = true }) catch @panic("repository root");
    defer directory.close(b.graph.io);
    var walker = directory.walk(b.allocator) catch @panic("OOM");
    defer walker.deinit();
    var found: std.ArrayList([]const u8) = .empty;
    while (walker.next(b.graph.io) catch @panic("walking the repository")) |entry| {
        // A fuzzer is a package next to the code it explores, three levels down at most.
        const deep = std.mem.count(u8, entry.path, std.fs.path.sep_str) >= 3;
        if (entry.kind == .directory and (deep or entry.basename[0] == '.' or std.mem.eql(u8, entry.basename, "zig-pkg") or std.mem.eql(u8, entry.basename, "zig-out"))) {
            walker.leave(b.graph.io);
            continue;
        }
        if (entry.kind != .file or !std.mem.eql(u8, entry.basename, "fuzzer.zon")) continue;
        found.append(b.allocator, b.pathJoin(&.{ root, std.fs.path.dirname(entry.path) orelse "." })) catch @panic("OOM");
    }
    std.sort.pdq([]const u8, found.items, {}, struct {
        fn less(_: void, a: []const u8, c: []const u8) bool {
            return std.mem.lessThan(u8, a, c);
        }
    }.less);
    var arguments: std.ArrayList([]const u8) = .empty;
    var optimize: []const []const u8 = &.{};
    for ([_][]const u8{ "seeds", "mode", "ticks", "optimize" }) |name| {
        const value = b.option([]const u8, b.fmt("suite-{s}", .{name}), b.fmt("The {s} each fuzzer of the suite runs with", .{name})) orelse continue;
        const argument = b.fmt("-D{s}={s}", .{ name, value });
        arguments.append(b.allocator, argument) catch @panic("OOM");
        if (std.mem.eql(u8, name, "optimize")) optimize = b.allocator.dupe([]const u8, &.{argument}) catch @panic("OOM");
    }
    chain(b, found.items, step, "fuzz", arguments.items);
    chain(b, found.items, b.step("coverages", "Run every package's coverage guided target on its corpus, one after another"), "coverage", optimize);
}

/// A step of every fuzzer's own build, one after another, each with every check.
fn chain(b: *std.Build, paths: []const []const u8, step: *std.Build.Step, name: []const u8, arguments: []const []const u8) void {
    var previous: ?*std.Build.Step = null;
    for (paths) |path| {
        const run = b.addSystemCommand(&.{ b.graph.zig_exe, "build", name, "-Dverify" });
        run.setName(b.fmt("{s} {s}", .{ name, path }));
        run.setCwd(.{ .cwd_relative = path });
        run.addArgs(arguments);
        run.has_side_effects = true;
        if (previous) |before| run.step.dependOn(before);
        previous = &run.step;
        step.dependOn(&run.step);
    }
}
