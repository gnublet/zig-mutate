//! Phase 5: optional `.zig-mutate.zon` configuration.
//!
//! Sets defaults for a run and, crucially, carries the equivalent-mutant
//! suppression list — the standard way to silence mutants that compile and pass
//! but are semantically identical to the original (an unsolved problem to detect
//! automatically, so we let the user mark them).

const std = @import("std");

/// One suppressed (equivalent) mutant, matched by file + line + operator label.
pub const Suppression = struct {
    /// Path relative to the project dir, e.g. "src/math.zig".
    file: []const u8,
    line: usize,
    /// Operator label exactly as reported, e.g. "arith:+ -> -".
    operator: []const u8,
};

pub const Config = struct {
    /// Parallel workers; 0 = auto (CPU count).
    workers: usize = 0,
    /// Per-mutant timeout multiplier over the baseline test time.
    timeout_factor: u32 = 5,
    /// CI gate: fail when score% < this. null = gate on any survivor instead.
    fail_under: ?f64 = null,
    /// Glob patterns (relative to project dir) of files to skip. `*` is wildcard.
    exclude: []const []const u8 = &.{},
    /// Equivalent mutants to exclude from the run and the score.
    suppress: []const Suppression = &.{},

    /// True if (file, line, operator) is on the suppression list.
    pub fn isSuppressed(c: Config, file: []const u8, line: usize, operator: []const u8) bool {
        for (c.suppress) |s| {
            if (s.line == line and
                std.mem.eql(u8, s.file, file) and
                std.mem.eql(u8, s.operator, operator)) return true;
        }
        return false;
    }

    /// True if `file` (relative to project dir) matches any exclude pattern.
    pub fn isExcluded(c: Config, file: []const u8) bool {
        for (c.exclude) |pat| {
            if (globMatch(pat, file)) return true;
        }
        return false;
    }
};

/// Load config from `path`. Returns null if the file does not exist (callers
/// then use `Config{}`). On success, free with `free`.
pub fn load(gpa: std.mem.Allocator, io: std.Io, path: []const u8) !?Config {
    const source = std.Io.Dir.cwd().readFileAllocOptions(io, path, gpa, .unlimited, .of(u8), 0) catch |err| switch (err) {
        error.FileNotFound => return null,
        else => return err,
    };
    defer gpa.free(source);

    return try std.zon.parse.fromSliceAlloc(Config, gpa, source, null, .{ .ignore_unknown_fields = true });
}

pub fn free(gpa: std.mem.Allocator, config: Config) void {
    std.zon.parse.free(gpa, config);
}

/// Minimal glob: `*` matches any (possibly empty) run of characters, including
/// path separators. Everything else is literal. Enough for "*.gen.zig",
/// "src/generated/*", "*vendor*".
pub fn globMatch(pattern: []const u8, text: []const u8) bool {
    // Iterative backtracking matcher.
    var p: usize = 0;
    var t: usize = 0;
    var star: ?usize = null;
    var star_t: usize = 0;
    while (t < text.len) {
        if (p < pattern.len and (pattern[p] == text[t])) {
            p += 1;
            t += 1;
        } else if (p < pattern.len and pattern[p] == '*') {
            star = p;
            star_t = t;
            p += 1;
        } else if (star) |sp| {
            p = sp + 1;
            star_t += 1;
            t = star_t;
        } else return false;
    }
    while (p < pattern.len and pattern[p] == '*') p += 1;
    return p == pattern.len;
}

test "globMatch wildcard and literal patterns" {
    try std.testing.expect(globMatch("src/math.zig", "src/math.zig"));
    try std.testing.expect(!globMatch("src/math.zig", "src/other.zig"));
    try std.testing.expect(globMatch("*.gen.zig", "model.gen.zig"));
    try std.testing.expect(globMatch("src/generated/*", "src/generated/a/b.zig"));
    try std.testing.expect(globMatch("*vendor*", "deps/vendor/lib.zig"));
    try std.testing.expect(!globMatch("*.gen.zig", "model.zig"));
}

test "isSuppressed matches on file+line+operator" {
    const cfg = Config{ .suppress = &.{
        .{ .file = "src/math.zig", .line = 5, .operator = "arith:+ -> -" },
    } };
    try std.testing.expect(cfg.isSuppressed("src/math.zig", 5, "arith:+ -> -"));
    try std.testing.expect(!cfg.isSuppressed("src/math.zig", 6, "arith:+ -> -"));
    try std.testing.expect(!cfg.isSuppressed("src/math.zig", 5, "rel:> -> <"));
}
