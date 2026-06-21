//! zig-mutate CLI.
//!
//! Usage:
//!   zig-mutate <file.zig>                          list candidate mutants
//!   zig-mutate <file.zig> --apply N --out PATH     write mutant #N
//!   zig-mutate run <project_dir> <target_rel>      run mutation testing

const std = @import("std");
const mutate = @import("mutate.zig");
const runner = @import("runner.zig");
const report = @import("report.zig");
const cfg = @import("config.zig");

const RunArgs = struct {
    project_dir: []const u8,
    target_rel: []const u8,
    workers: ?usize = null, // CLI override; null = use config / auto
    json_path: ?[]const u8 = null,
    html_path: ?[]const u8 = null,
    github: bool = false,
    fail_under: ?f64 = null, // CLI override of the score gate
    config_path: ?[]const u8 = null, // default: <project>/.zig-mutate.zon
};

pub fn main(init: std.process.Init) !u8 {
    const gpa = init.gpa;
    const io = init.io;
    const argv = try init.minimal.args.toSlice(init.arena.allocator());

    if (argv.len < 2) {
        usage();
        return 0;
    }

    if (std.mem.eql(u8, argv[1], "run")) {
        if (argv.len < 4) {
            usage();
            return 0;
        }
        var args = RunArgs{ .project_dir = argv[2], .target_rel = argv[3] };
        var i: usize = 4;
        while (i < argv.len) : (i += 1) {
            const a = argv[i];
            const next = if (i + 1 < argv.len) argv[i + 1] else null;
            if (std.mem.eql(u8, a, "-j")) {
                args.workers = try std.fmt.parseInt(usize, next orelse return argErr(a), 10);
                i += 1;
            } else if (std.mem.eql(u8, a, "--config")) {
                args.config_path = next orelse return argErr(a);
                i += 1;
            } else if (std.mem.eql(u8, a, "--json")) {
                args.json_path = next orelse return argErr(a);
                i += 1;
            } else if (std.mem.eql(u8, a, "--html")) {
                args.html_path = next orelse return argErr(a);
                i += 1;
            } else if (std.mem.eql(u8, a, "--github")) {
                args.github = true;
            } else if (std.mem.eql(u8, a, "--fail-under")) {
                args.fail_under = try std.fmt.parseFloat(f64, next orelse return argErr(a));
                i += 1;
            } else {
                std.debug.print("error: unknown option '{s}'\n", .{a});
                return error.UnknownOption;
            }
        }
        return runMutation(gpa, io, args);
    }

    try listOrApply(gpa, io, argv);
    return 0;
}

fn argErr(flag: []const u8) error{MissingArgument} {
    std.debug.print("error: '{s}' requires a value\n", .{flag});
    return error.MissingArgument;
}

fn usage() void {
    std.debug.print(
        \\zig-mutate
        \\  zig-mutate <file.zig>                       list candidate mutants
        \\  zig-mutate <file.zig> --apply N --out PATH  write mutant #N
        \\  zig-mutate run <project_dir> <target_rel> [options]   run mutation testing
        \\
        \\run options (CLI flags override .zig-mutate.zon):
        \\  -j N             parallel workers (default: CPU count)
        \\  --config PATH    config file (default: <project>/.zig-mutate.zon)
        \\  --json PATH      write a JSON report
        \\  --html PATH      write an HTML report
        \\  --github         emit GitHub Actions annotations for survivors (stdout)
        \\  --fail-under PCT  exit 1 if mutation score < PCT (else exit 1 on any survivor)
        \\
    , .{});
}

/// Returns a process exit code: 0 on clean, 1 if the CI gate fails.
fn runMutation(gpa: std.mem.Allocator, io: std.Io, args: RunArgs) !u8 {
    std.debug.print("zig-mutate: {s} (target {s})\n", .{ args.project_dir, args.target_rel });

    // Load .zig-mutate.zon (explicit path, or default in the project dir).
    const default_cfg_path = try std.fs.path.join(gpa, &.{ args.project_dir, ".zig-mutate.zon" });
    defer gpa.free(default_cfg_path);
    const cfg_path = args.config_path orelse default_cfg_path;
    const config: cfg.Config = (try cfg.load(gpa, io, cfg_path)) orelse .{};
    defer cfg.free(gpa, config);
    if (args.config_path != null or config.suppress.len != 0 or config.exclude.len != 0)
        std.debug.print("config: {s} ({d} suppressed, {d} exclude rules)\n", .{ cfg_path, config.suppress.len, config.exclude.len });

    std.debug.print("building workspace(s) + baseline...\n", .{});

    // CLI flags override config; config overrides built-in defaults.
    const fail_under = args.fail_under orelse config.fail_under;
    var summary = runner.run(gpa, io, .{
        .project_dir = args.project_dir,
        .target_rel = args.target_rel,
        .workers = args.workers orelse config.workers,
        .timeout_factor = config.timeout_factor,
        .config = config,
    }) catch |err| switch (err) {
        error.BaselineNotGreen => {
            std.debug.print("error: baseline `zig build test` is not green — fix tests first\n", .{});
            return err;
        },
        else => return err,
    };
    defer summary.deinit(gpa);

    const meta = report.Meta{ .project = args.project_dir, .target = args.target_rel };
    report.terminal(summary, meta);
    if (args.json_path) |p| try report.writeJson(gpa, io, p, meta, summary);
    if (args.html_path) |p| try report.writeHtml(gpa, io, p, meta, summary);
    if (args.github) try report.githubAnnotations(gpa, io, meta, summary);

    return gate(fail_under, summary);
}

/// CI gate. With a fail-under threshold, fail when the score falls below it (a
/// run with no scorable mutants passes). Otherwise fail on any survivor.
fn gate(fail_under: ?f64, summary: runner.Summary) u8 {
    if (fail_under) |threshold| {
        const pct = (summary.score() orelse 1.0) * 100.0;
        if (pct < threshold) {
            std.debug.print("FAIL: score {d:.1}% < fail-under {d:.1}%\n", .{ pct, threshold });
            return 1;
        }
        return 0;
    }
    return if (summary.survived > 0) 1 else 0;
}

fn listOrApply(gpa: std.mem.Allocator, io: std.Io, argv: []const [:0]const u8) !void {
    const path = argv[1];

    var apply_index: ?usize = null;
    var out_path: ?[]const u8 = null;
    var i: usize = 2;
    while (i < argv.len) : (i += 1) {
        if (std.mem.eql(u8, argv[i], "--apply") and i + 1 < argv.len) {
            apply_index = try std.fmt.parseInt(usize, argv[i + 1], 10);
            i += 1;
        } else if (std.mem.eql(u8, argv[i], "--out") and i + 1 < argv.len) {
            out_path = argv[i + 1];
            i += 1;
        }
    }

    const source = try std.Io.Dir.cwd().readFileAllocOptions(io, path, gpa, .unlimited, .of(u8), 0);
    defer gpa.free(source);

    const muts = try mutate.generate(gpa, source);
    defer mutate.freeAll(gpa, muts);

    if (apply_index) |n| {
        if (n >= muts.len) {
            std.debug.print("error: mutant #{d} out of range (have {d})\n", .{ n, muts.len });
            return error.OutOfRange;
        }
        const m = muts[n];
        const mutated = try mutate.apply(gpa, source, m);
        defer gpa.free(mutated);
        const dest = out_path orelse path;
        try std.Io.Dir.cwd().writeFile(io, .{ .sub_path = dest, .data = mutated });
        std.debug.print("applied #{d} [{s}] at line {d} -> {s}\n", .{ n, m.label, m.line, dest });
        return;
    }

    std.debug.print("{s}: {d} candidate mutants\n", .{ path, muts.len });
    for (muts, 0..) |m, idx| {
        std.debug.print("  #{d:<3} line {d:<4} {s:<16} `{s}` -> `{s}`\n", .{
            idx, m.line, m.label, m.original(source), m.replacement,
        });
    }
}
