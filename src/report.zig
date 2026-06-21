//! Phase 4: reporting & CI output. Renders a Summary as a terminal report (with
//! per-file breakdown), machine-readable JSON, a self-contained HTML page, and
//! GitHub Actions annotations for surviving mutants.

const std = @import("std");
const runner = @import("runner.zig");

pub const Meta = struct {
    project: []const u8,
    target: []const u8,
};

const FileStats = struct {
    file: []const u8,
    killed: usize = 0,
    survived: usize = 0,
    timeout: usize = 0,
    no_compile: usize = 0,

    fn scored(s: FileStats) usize {
        return s.killed + s.survived + s.timeout;
    }
    fn score(s: FileStats) ?f64 {
        const d = s.scored();
        if (d == 0) return null;
        return @as(f64, @floatFromInt(s.killed + s.timeout)) / @as(f64, @floatFromInt(d));
    }
    fn add(s: *FileStats, c: runner.Classification) void {
        switch (c) {
            .killed => s.killed += 1,
            .survived => s.survived += 1,
            .timeout => s.timeout += 1,
            .no_compile => s.no_compile += 1,
        }
    }
};

/// Small buffered text builder over an ArrayList(u8).
const Out = struct {
    gpa: std.mem.Allocator,
    list: *std.ArrayList(u8),

    fn raw(o: Out, s: []const u8) !void {
        try o.list.appendSlice(o.gpa, s);
    }
    fn print(o: Out, comptime fmt: []const u8, args: anytype) !void {
        const s = try std.fmt.allocPrint(o.gpa, fmt, args);
        defer o.gpa.free(s);
        try o.list.appendSlice(o.gpa, s);
    }
};

// ---------------------------------------------------------------- terminal ---

/// Human-readable report to stderr (via std.debug.print). Results are assumed
/// sorted by (file, line) — the runner guarantees this.
pub fn terminal(summary: runner.Summary, meta: Meta) void {
    std.debug.print("\nmutants:\n", .{});
    for (summary.results) |r| {
        std.debug.print("  {s}:{d:<4} {s:<20} {s}\n", .{
            r.file, r.line, r.label, r.classification.label(),
        });
    }

    std.debug.print("\nper file:\n", .{});
    var it = FileIterator{ .results = summary.results };
    while (it.next()) |grp| {
        const st = grp.stats;
        if (st.score()) |s| {
            std.debug.print("  {s:<24} {d:>3.0}%  ({d}/{d} killed)\n", .{
                st.file, s * 100.0, st.killed + st.timeout, st.scored(),
            });
        } else {
            std.debug.print("  {s:<24}  n/a  ({d} no-compile)\n", .{ st.file, st.no_compile });
        }
    }
    _ = meta;

    std.debug.print("\nsummary: {d} killed, {d} survived, {d} timeout, {d} no-compile", .{
        summary.killed, summary.survived, summary.timeout, summary.no_compile,
    });
    if (summary.suppressed != 0) std.debug.print(", {d} suppressed", .{summary.suppressed});
    std.debug.print(" ({d} worker(s))\n", .{summary.workers});

    if (summary.score()) |s| {
        std.debug.print("mutation score: {d:.1}% ({d}/{d} scored mutants)\n", .{
            s * 100.0, summary.killed + summary.timeout, summary.scored(),
        });
    } else {
        std.debug.print("mutation score: n/a (no scorable mutants)\n", .{});
    }
}

// -------------------------------------------------------------------- JSON ---

pub fn writeJson(
    gpa: std.mem.Allocator,
    io: std.Io,
    path: []const u8,
    meta: Meta,
    summary: runner.Summary,
) !void {
    var buf: std.ArrayList(u8) = .empty;
    defer buf.deinit(gpa);
    const o = Out{ .gpa = gpa, .list = &buf };

    try o.raw("{\n  \"project\": ");
    try jsonStr(o, meta.project);
    try o.raw(",\n  \"target\": ");
    try jsonStr(o, meta.target);
    try o.print(",\n  \"workers\": {d},\n", .{summary.workers});
    if (summary.score()) |s| {
        try o.print("  \"score\": {d:.4},\n", .{s});
    } else {
        try o.raw("  \"score\": null,\n");
    }
    try o.print("  \"totals\": {{ \"killed\": {d}, \"survived\": {d}, \"timeout\": {d}, \"no_compile\": {d}, \"suppressed\": {d} }},\n", .{
        summary.killed, summary.survived, summary.timeout, summary.no_compile, summary.suppressed,
    });

    try o.raw("  \"files\": [\n");
    var it = FileIterator{ .results = summary.results };
    var first_file = true;
    while (it.next()) |grp| {
        if (!first_file) try o.raw(",\n");
        first_file = false;
        const st = grp.stats;
        try o.raw("    { \"file\": ");
        try jsonStr(o, st.file);
        try o.print(", \"killed\": {d}, \"survived\": {d}, \"timeout\": {d}, \"no_compile\": {d}, ", .{
            st.killed, st.survived, st.timeout, st.no_compile,
        });
        if (st.score()) |s| try o.print("\"score\": {d:.4}", .{s}) else try o.raw("\"score\": null");
        try o.raw(",\n      \"mutants\": [\n");
        for (grp.items, 0..) |r, i| {
            if (i != 0) try o.raw(",\n");
            try o.print("        {{ \"line\": {d}, \"operator\": ", .{r.line});
            try jsonStr(o, r.label);
            try o.print(", \"result\": \"{s}\" }}", .{@tagName(r.classification)});
        }
        try o.raw("\n      ]\n    }");
    }
    try o.raw("\n  ]\n}\n");

    try std.Io.Dir.cwd().writeFile(io, .{ .sub_path = path, .data = buf.items });
}

fn jsonStr(o: Out, s: []const u8) !void {
    try o.raw("\"");
    for (s) |c| switch (c) {
        '"' => try o.raw("\\\""),
        '\\' => try o.raw("\\\\"),
        '\n' => try o.raw("\\n"),
        '\r' => try o.raw("\\r"),
        '\t' => try o.raw("\\t"),
        else => if (c < 0x20) try o.print("\\u{x:0>4}", .{c}) else try o.list.append(o.gpa, c),
    };
    try o.raw("\"");
}

// -------------------------------------------------------------------- HTML ---

pub fn writeHtml(
    gpa: std.mem.Allocator,
    io: std.Io,
    path: []const u8,
    meta: Meta,
    summary: runner.Summary,
) !void {
    var buf: std.ArrayList(u8) = .empty;
    defer buf.deinit(gpa);
    const o = Out{ .gpa = gpa, .list = &buf };

    try o.raw(
        \\<!doctype html><html><head><meta charset="utf-8"><title>zig-mutate report</title>
        \\<style>
        \\body{font:14px system-ui,sans-serif;margin:2rem;color:#222}
        \\h1{font-size:1.3rem} table{border-collapse:collapse;margin:.5rem 0 1.5rem}
        \\td,th{border:1px solid #ddd;padding:.25rem .6rem;text-align:left}
        \\.killed{color:#137333}.survived{color:#c5221f;font-weight:600}
        \\.timeout{color:#b06000}.no_compile{color:#888}
        \\.score{font-weight:600}
        \\</style></head><body>
        \\
    );
    try o.raw("<h1>zig-mutate report</h1>\n<p>");
    try htmlEsc(o, meta.project);
    try o.raw(" &middot; target ");
    try htmlEsc(o, meta.target);
    try o.print(" &middot; {d} worker(s)</p>\n", .{summary.workers});

    if (summary.score()) |s| {
        try o.print("<p class=score>mutation score: {d:.1}% ({d}/{d} killed)</p>\n", .{
            s * 100.0, summary.killed + summary.timeout, summary.scored(),
        });
    } else {
        try o.raw("<p class=score>mutation score: n/a</p>\n");
    }
    try o.print("<p>{d} killed, {d} survived, {d} timeout, {d} no-compile</p>\n", .{
        summary.killed, summary.survived, summary.timeout, summary.no_compile,
    });

    var it = FileIterator{ .results = summary.results };
    while (it.next()) |grp| {
        const st = grp.stats;
        try o.raw("<h2>");
        try htmlEsc(o, st.file);
        try o.raw("</h2>\n<table><tr><th>line</th><th>operator</th><th>result</th></tr>\n");
        for (grp.items) |r| {
            try o.print("<tr><td>{d}</td><td>", .{r.line});
            try htmlEsc(o, r.label);
            try o.print("</td><td class={s}>{s}</td></tr>\n", .{ @tagName(r.classification), r.classification.label() });
        }
        try o.raw("</table>\n");
    }
    try o.raw("</body></html>\n");

    try std.Io.Dir.cwd().writeFile(io, .{ .sub_path = path, .data = buf.items });
}

fn htmlEsc(o: Out, s: []const u8) !void {
    for (s) |c| switch (c) {
        '&' => try o.raw("&amp;"),
        '<' => try o.raw("&lt;"),
        '>' => try o.raw("&gt;"),
        '"' => try o.raw("&quot;"),
        else => try o.list.append(o.gpa, c),
    };
}

// ------------------------------------------------------- GitHub annotations ---

/// Emit `::warning::` workflow commands for each surviving mutant to stdout,
/// where GitHub Actions reads them. File paths are made repo-relative by
/// prefixing the project dir.
pub fn githubAnnotations(gpa: std.mem.Allocator, io: std.Io, meta: Meta, summary: runner.Summary) !void {
    var buf: std.ArrayList(u8) = .empty;
    defer buf.deinit(gpa);
    const o = Out{ .gpa = gpa, .list = &buf };

    for (summary.results) |r| {
        if (r.classification != .survived) continue;
        try o.print("::warning file={s}/{s},line={d}::Surviving mutant: {s}\n", .{
            meta.project, r.file, r.line, r.label,
        });
    }
    if (buf.items.len != 0) try std.Io.File.stdout().writeStreamingAll(io, buf.items);
}

// --------------------------------------------------------------- internal ---

/// Iterates contiguous same-file runs of results (which the runner sorts by
/// file), yielding the slice and aggregated stats for each file.
const FileIterator = struct {
    results: []const runner.MutantResult,
    i: usize = 0,

    const Group = struct { items: []const runner.MutantResult, stats: FileStats };

    fn next(it: *FileIterator) ?Group {
        if (it.i >= it.results.len) return null;
        const start = it.i;
        const file = it.results[start].file;
        var stats = FileStats{ .file = file };
        while (it.i < it.results.len and std.mem.eql(u8, it.results[it.i].file, file)) : (it.i += 1) {
            stats.add(it.results[it.i].classification);
        }
        return .{ .items = it.results[start..it.i], .stats = stats };
    }
};

test "FileIterator groups contiguous files and aggregates per-file scores" {
    const R = runner.MutantResult;
    const results = [_]R{
        .{ .file = "a.zig", .label = "x", .line = 1, .classification = .killed },
        .{ .file = "a.zig", .label = "x", .line = 2, .classification = .survived },
        .{ .file = "b.zig", .label = "x", .line = 1, .classification = .killed },
        .{ .file = "b.zig", .label = "x", .line = 2, .classification = .no_compile },
    };
    var it = FileIterator{ .results = &results };

    const a = it.next().?;
    try std.testing.expectEqualStrings("a.zig", a.stats.file);
    try std.testing.expectEqual(@as(usize, 2), a.items.len);
    try std.testing.expectEqual(@as(f64, 0.5), a.stats.score().?); // 1 killed / 2 scored

    const b = it.next().?;
    try std.testing.expectEqualStrings("b.zig", b.stats.file);
    try std.testing.expectEqual(@as(f64, 1.0), b.stats.score().?); // no_compile excluded

    try std.testing.expect(it.next() == null);
}
