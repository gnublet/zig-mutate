//! Runner: materialize workspace(s), run each mutant through `zig build test`,
//! and classify by the build's real exit code + output.
//!
//! Phase 1 findings addressed:
//!  - exit-code discipline: classification reads `Term.exited` + build output,
//!    never a shell pipeline.
//!  - no-compile pre-filter: syntactically-invalid mutants are dropped before
//!    paying for a build; semantic compile errors are caught via output.
//! Phase 3: mutants run in parallel across N independent workspaces, since every
//! mutant edits the same file and would otherwise race.

const std = @import("std");
const mutate = @import("mutate.zig");
const cfg = @import("config.zig");

pub const Classification = enum {
    killed, // a test failed — good
    survived, // compiled, all tests passed — gap in tests
    timeout, // exceeded baseline * factor — treated as killed
    no_compile, // mutation didn't build — excluded from score

    pub fn label(c: Classification) []const u8 {
        return switch (c) {
            .killed => "KILLED",
            .survived => "SURVIVED",
            .timeout => "TIMEOUT",
            .no_compile => "no-compile",
        };
    }
};

pub const Options = struct {
    /// Project directory containing build.zig (relative to cwd).
    project_dir: []const u8,
    /// File or directory to mutate, relative to project_dir.
    target_rel: []const u8,
    /// Parallel workers (independent workspaces). 0 = auto (CPU count).
    workers: usize = 0,
    /// Hard cap on auto worker count (each worker is a full `zig build`).
    max_workers: usize = 8,
    /// Multiplier on baseline test time for the per-mutant timeout.
    timeout_factor: u32 = 5,
    /// Minimum timeout floor in milliseconds (covers fast baselines).
    timeout_floor_ms: i64 = 5_000,
    /// Exclude globs + equivalent-mutant suppression list.
    config: cfg.Config = .{},
};

pub const MutantResult = struct {
    file: []const u8, // owned (relative to project_dir)
    label: []const u8, // owned
    line: usize,
    byte_start: usize, // offset of the mutation site in the file source
    byte_end: usize,
    replacement: []const u8, // owned; the spliced-in text
    classification: Classification,

    fn deinit(r: MutantResult, gpa: std.mem.Allocator) void {
        gpa.free(r.file);
        gpa.free(r.label);
        gpa.free(r.replacement);
    }
};

/// Pristine source of a mutated file, retained so reports can show code context.
pub const FileSource = struct {
    file: []const u8, // owned (relative to project_dir)
    source: []const u8, // owned

    fn deinit(s: FileSource, gpa: std.mem.Allocator) void {
        gpa.free(s.file);
        gpa.free(s.source);
    }
};

pub const Summary = struct {
    results: []MutantResult, // owned
    sources: []FileSource = &.{}, // owned; one per mutated file (for reports)
    killed: usize = 0,
    survived: usize = 0,
    timeout: usize = 0,
    no_compile: usize = 0,
    suppressed: usize = 0, // equivalent mutants excluded via config
    workers: usize = 1,

    pub fn scored(s: Summary) usize {
        return s.killed + s.survived + s.timeout;
    }

    /// killed (incl. timeouts) / scored mutants. Returns null if nothing scored.
    pub fn score(s: Summary) ?f64 {
        const denom = s.scored();
        if (denom == 0) return null;
        const num: f64 = @floatFromInt(s.killed + s.timeout);
        return num / @as(f64, @floatFromInt(denom));
    }

    pub fn deinit(s: *Summary, gpa: std.mem.Allocator) void {
        for (s.results) |r| r.deinit(gpa);
        gpa.free(s.results);
        for (s.sources) |src| src.deinit(gpa);
        gpa.free(s.sources);
    }
};

const work_subdir = ".zig-mutate-work";
const skip_dirs = [_][]const u8{ ".zig-cache", "zig-out", ".git" };

/// A target file plus its pristine source and generated mutants.
const FileWork = struct {
    target_rel: []const u8, // owned
    source: [:0]u8, // owned
    muts: []mutate.Mutation, // owned (mutate.freeAll)

    fn deinit(fw: FileWork, gpa: std.mem.Allocator) void {
        gpa.free(fw.target_rel);
        gpa.free(fw.source);
        mutate.freeAll(gpa, fw.muts);
    }
};

const Job = struct { file: usize, mut: usize };

/// Shared state for the worker pool. Lock-free: jobs are handed out via an
/// atomic counter, each worker writes only its own results/error slot, and an
/// atomic flag signals early abort.
const Pool = struct {
    gpa: std.mem.Allocator,
    io: std.Io,
    timeout: std.Io.Timeout,
    files: []const FileWork,
    jobs: []const Job,
    work_paths: []const []const u8,
    next: std.atomic.Value(usize) = .init(0),
    abort: std.atomic.Value(bool) = .init(false),
    worker_results: []std.ArrayList(MutantResult),
    worker_errs: []?anyerror, // one slot per worker, written by that worker only
};

/// Run mutation testing. Caller owns and must deinit the returned Summary.
pub fn run(gpa: std.mem.Allocator, io: std.Io, opts: Options) !Summary {
    // 1. Discover targets and generate all mutants up front.
    const targets = try discoverTargets(gpa, io, opts.project_dir, opts.target_rel);
    defer {
        for (targets) |t| gpa.free(t);
        gpa.free(targets);
    }

    var files: std.ArrayList(FileWork) = .empty;
    defer {
        for (files.items) |fw| fw.deinit(gpa);
        files.deinit(gpa);
    }
    for (targets) |target_rel| {
        if (opts.config.isExcluded(target_rel)) continue;
        const abs = try std.fs.path.join(gpa, &.{ opts.project_dir, target_rel });
        defer gpa.free(abs);
        const source = try std.Io.Dir.cwd().readFileAllocOptions(io, abs, gpa, .unlimited, .of(u8), 0);
        errdefer gpa.free(source);
        const muts = try mutate.generate(gpa, source);
        errdefer mutate.freeAll(gpa, muts);
        try files.append(gpa, .{
            .target_rel = try gpa.dupe(u8, target_rel),
            .source = source,
            .muts = muts,
        });
    }

    // Suppressed (equivalent) mutants stay owned by FileWork but get no job, so
    // they're never run and don't count toward the score.
    var suppressed: usize = 0;
    var jobs: std.ArrayList(Job) = .empty;
    defer jobs.deinit(gpa);
    for (files.items, 0..) |fw, fi| {
        for (fw.muts, 0..) |m, mi| {
            if (opts.config.isSuppressed(fw.target_rel, m.line, m.label)) {
                suppressed += 1;
                continue;
            }
            try jobs.append(gpa, .{ .file = fi, .mut = mi });
        }
    }

    // 2. Decide worker count and materialize that many workspaces.
    const worker_count = blk: {
        if (jobs.items.len == 0) break :blk 1;
        const requested = if (opts.workers > 0) opts.workers else (std.Thread.getCpuCount() catch 1);
        break :blk std.math.clamp(requested, 1, @min(opts.max_workers, jobs.items.len));
    };

    const work_paths = try materializeWorkspaces(gpa, io, opts.project_dir, worker_count);
    defer {
        const cwd = std.Io.Dir.cwd();
        for (work_paths) |wp| {
            cwd.deleteTree(io, wp) catch {};
            gpa.free(wp);
        }
        gpa.free(work_paths);
    }

    // 3. Baseline must be green (in workspace 0); also sets the timeout budget.
    const started = std.Io.Clock.now(.awake, io);
    const baseline = try zigBuildTest(gpa, io, work_paths[0], .none);
    defer freeRun(gpa, baseline);
    const baseline_ms: i64 = started.untilNow(io, .awake).toMilliseconds();
    if (!termOk(baseline.term)) return error.BaselineNotGreen;

    const budget_ms = @max(opts.timeout_floor_ms, baseline_ms * @as(i64, @intCast(opts.timeout_factor)));
    const timeout: std.Io.Timeout = .{ .duration = .{ .raw = .fromMilliseconds(budget_ms), .clock = .awake } };

    if (jobs.items.len == 0) return .{ .results = &.{}, .suppressed = suppressed, .workers = 1 };

    // 4. Run the worker pool.
    const worker_results = try gpa.alloc(std.ArrayList(MutantResult), worker_count);
    defer gpa.free(worker_results);
    for (worker_results) |*wr| wr.* = .empty;
    defer for (worker_results) |*wr| {
        for (wr.items) |r| r.deinit(gpa);
        wr.deinit(gpa);
    };

    const worker_errs = try gpa.alloc(?anyerror, worker_count);
    defer gpa.free(worker_errs);
    @memset(worker_errs, null);

    var pool: Pool = .{
        .gpa = gpa,
        .io = io,
        .timeout = timeout,
        .files = files.items,
        .jobs = jobs.items,
        .work_paths = work_paths,
        .worker_results = worker_results,
        .worker_errs = worker_errs,
    };

    const threads = try gpa.alloc(std.Thread, worker_count - 1);
    defer gpa.free(threads);
    for (threads, 1..) |*t, id| t.* = try std.Thread.spawn(.{}, worker, .{ &pool, id });
    worker(&pool, 0); // worker 0 runs on the main thread
    for (threads) |t| t.join();

    for (worker_errs) |maybe_err| {
        if (maybe_err) |e| return e;
    }

    // 5. Merge per-worker results, sort, tally.
    var summary = try assemble(gpa, worker_results, worker_count);
    errdefer summary.deinit(gpa);
    summary.suppressed = suppressed;
    summary.sources = try collectSources(gpa, files.items);
    return summary;
}

/// Retain each mutated file's pristine source so reports can render code context.
fn collectSources(gpa: std.mem.Allocator, files: []const FileWork) ![]FileSource {
    var list: std.ArrayList(FileSource) = .empty;
    errdefer {
        for (list.items) |s| s.deinit(gpa);
        list.deinit(gpa);
    }
    for (files) |fw| {
        const file = try gpa.dupe(u8, fw.target_rel);
        errdefer gpa.free(file);
        try list.append(gpa, .{ .file = file, .source = try gpa.dupe(u8, fw.source) });
    }
    return list.toOwnedSlice(gpa);
}

fn worker(pool: *Pool, id: usize) void {
    const work_path = pool.work_paths[id];
    const list = &pool.worker_results[id];
    while (true) {
        if (pool.abort.load(.monotonic)) return;
        const i = pool.next.fetchAdd(1, .monotonic);
        if (i >= pool.jobs.len) return;
        processJob(pool, work_path, list, pool.jobs[i]) catch |e| {
            pool.worker_errs[id] = e;
            pool.abort.store(true, .monotonic);
            return;
        };
    }
}

fn processJob(
    pool: *Pool,
    work_path: []const u8,
    list: *std.ArrayList(MutantResult),
    job: Job,
) !void {
    const gpa = pool.gpa;
    const io = pool.io;
    const cwd = std.Io.Dir.cwd();
    const fw = pool.files[job.file];
    const m = fw.muts[job.mut];

    const target_in_work = try std.fs.path.join(gpa, &.{ work_path, fw.target_rel });
    defer gpa.free(target_in_work);

    const mutated = try mutate.apply(gpa, fw.source, m);
    defer gpa.free(mutated);

    const cls: Classification = blk: {
        // Cheap pre-filter: skip the build if it can't even parse.
        if (!try mutate.parsesClean(gpa, mutated)) break :blk .no_compile;

        try cwd.writeFile(io, .{ .sub_path = target_in_work, .data = mutated });
        const r = zigBuildTest(gpa, io, work_path, pool.timeout) catch |err| switch (err) {
            error.Timeout => break :blk .timeout,
            else => return err,
        };
        defer freeRun(gpa, r);
        break :blk classify(r);
    };

    const file_copy = try gpa.dupe(u8, fw.target_rel);
    errdefer gpa.free(file_copy);
    const label_copy = try gpa.dupe(u8, m.label);
    errdefer gpa.free(label_copy);
    try list.append(gpa, .{
        .file = file_copy,
        .label = label_copy,
        .line = m.line,
        .byte_start = m.byte_start,
        .byte_end = m.byte_end,
        .replacement = try gpa.dupe(u8, m.replacement),
        .classification = cls,
    });

    // Restore pristine source before this worker's next mutant.
    try cwd.writeFile(io, .{ .sub_path = target_in_work, .data = fw.source });
}

/// Move per-worker results into one sorted Summary. Takes ownership of the
/// result entries (the caller's defer then frees only empty lists).
fn assemble(
    gpa: std.mem.Allocator,
    worker_results: []std.ArrayList(MutantResult),
    worker_count: usize,
) !Summary {
    var all: std.ArrayList(MutantResult) = .empty;
    errdefer {
        for (all.items) |r| r.deinit(gpa);
        all.deinit(gpa);
    }
    for (worker_results) |*wr| {
        try all.appendSlice(gpa, wr.items);
        wr.clearRetainingCapacity(); // ownership moved into `all`
    }

    std.mem.sort(MutantResult, all.items, {}, lessByFileLine);

    var summary: Summary = .{ .results = &.{}, .workers = worker_count };
    for (all.items) |r| switch (r.classification) {
        .killed => summary.killed += 1,
        .survived => summary.survived += 1,
        .timeout => summary.timeout += 1,
        .no_compile => summary.no_compile += 1,
    };
    summary.results = try all.toOwnedSlice(gpa);
    return summary;
}

fn lessByFileLine(_: void, a: MutantResult, b: MutantResult) bool {
    return switch (std.mem.order(u8, a.file, b.file)) {
        .lt => true,
        .gt => false,
        .eq => a.line < b.line,
    };
}

/// Create `count` clean working copies of the project: `.zig-mutate-work-<i>`.
fn materializeWorkspaces(
    gpa: std.mem.Allocator,
    io: std.Io,
    project_dir: []const u8,
    count: usize,
) ![][]const u8 {
    const cwd = std.Io.Dir.cwd();
    var paths: std.ArrayList([]const u8) = .empty;
    errdefer {
        for (paths.items) |p| {
            cwd.deleteTree(io, p) catch {};
            gpa.free(p);
        }
        paths.deinit(gpa);
    }
    for (0..count) |i| {
        const wp = try std.fmt.allocPrint(gpa, "{s}/{s}-{d}", .{ project_dir, work_subdir, i });
        errdefer gpa.free(wp);
        cwd.deleteTree(io, wp) catch {};
        try cwd.createDirPath(io, wp);
        try copyTree(gpa, io, project_dir, wp);
        try paths.append(gpa, wp);
    }
    return paths.toOwnedSlice(gpa);
}

/// Resolve `target_rel` (relative to project_dir) to a list of `.zig` files.
/// If it's a file, returns just it; if a directory, all `.zig` files beneath it.
/// Caller owns each path and the slice.
fn discoverTargets(
    gpa: std.mem.Allocator,
    io: std.Io,
    project_dir: []const u8,
    target_rel: []const u8,
) ![][]const u8 {
    const cwd = std.Io.Dir.cwd();
    const abs = try std.fs.path.join(gpa, &.{ project_dir, target_rel });
    defer gpa.free(abs);

    // A directory? If openDir fails, treat it as a single file.
    var dir = cwd.openDir(io, abs, .{ .iterate = true }) catch {
        var list: std.ArrayList([]const u8) = .empty;
        errdefer list.deinit(gpa);
        try list.append(gpa, try gpa.dupe(u8, target_rel));
        return list.toOwnedSlice(gpa);
    };
    defer dir.close(io);

    var list: std.ArrayList([]const u8) = .empty;
    errdefer {
        for (list.items) |p| gpa.free(p);
        list.deinit(gpa);
    }
    var walker = try dir.walk(gpa);
    defer walker.deinit();
    while (try walker.next(io)) |entry| {
        if (entry.kind != .file) continue;
        if (!std.mem.endsWith(u8, entry.path, ".zig")) continue;
        const rel = try std.fs.path.join(gpa, &.{ target_rel, entry.path });
        errdefer gpa.free(rel);
        try list.append(gpa, rel);
    }
    return list.toOwnedSlice(gpa);
}

/// Classify a finished `zig build test`. Exit code alone is ambiguous: a
/// compile error and a failing test both exit non-zero. We disambiguate via the
/// build output — a mutant that doesn't compile must be excluded from the score,
/// not counted as killed (Phase 1 finding: signed `/` needs @divTrunc, so e.g.
/// `a * b` -> `a / b` is a compile error, not a caught bug).
fn classify(r: std.process.RunResult) Classification {
    switch (r.term) {
        .exited => |code| if (code == 0) return .survived,
        else => {}, // killed by signal
    }
    return if (testsRan(r.stdout) or testsRan(r.stderr)) .killed else .no_compile;
}

/// True if the Zig build actually executed the test step (vs. failing to
/// compile beforehand). "N pass" / "tests passed" only appear once tests run;
/// a failed compile step instead surfaces as "compile test ... errors".
fn testsRan(out: []const u8) bool {
    return std.mem.indexOf(u8, out, " pass") != null or
        std.mem.indexOf(u8, out, "tests passed") != null;
}

fn termOk(t: std.process.Child.Term) bool {
    return switch (t) {
        .exited => |code| code == 0,
        else => false,
    };
}

fn zigBuildTest(
    gpa: std.mem.Allocator,
    io: std.Io,
    work_path: []const u8,
    timeout: std.Io.Timeout,
) !std.process.RunResult {
    return std.process.run(gpa, io, .{
        .argv = &.{ "zig", "build", "test" },
        .cwd = .{ .path = work_path },
        .timeout = timeout,
    });
}

fn freeRun(gpa: std.mem.Allocator, r: std.process.RunResult) void {
    gpa.free(r.stdout);
    gpa.free(r.stderr);
}

/// Recursively copy `src` -> `dst`, skipping build caches, VCS, and any of our
/// own workspace dirs (so re-runs never recurse into a leftover workspace).
fn copyTree(gpa: std.mem.Allocator, io: std.Io, src: []const u8, dst: []const u8) !void {
    const cwd = std.Io.Dir.cwd();
    var src_dir = try cwd.openDir(io, src, .{ .iterate = true });
    defer src_dir.close(io);
    var dst_dir = try cwd.openDir(io, dst, .{});
    defer dst_dir.close(io);

    var walker = try src_dir.walk(gpa);
    defer walker.deinit();

    while (try walker.next(io)) |entry| {
        if (topComponentSkipped(entry.path)) continue;
        switch (entry.kind) {
            .directory => try dst_dir.createDirPath(io, entry.path),
            .file => {
                if (std.fs.path.dirname(entry.path)) |d| try dst_dir.createDirPath(io, d);
                try src_dir.copyFile(entry.path, dst_dir, entry.path, io, .{});
            },
            else => {},
        }
    }
}

fn topComponentSkipped(path: []const u8) bool {
    const first = if (std.mem.indexOfScalar(u8, path, std.fs.path.sep)) |i| path[0..i] else path;
    if (std.mem.startsWith(u8, first, work_subdir)) return true; // .zig-mutate-work-*
    for (skip_dirs) |s| {
        if (std.mem.eql(u8, first, s)) return true;
    }
    return false;
}
