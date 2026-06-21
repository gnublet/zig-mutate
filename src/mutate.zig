//! Phase 0 spike: token-span mutation generation.
//!
//! Validates the core design assumption — that we can use Zig's stdlib
//! tokenizer to locate operator tokens by byte offset and produce mutant
//! source as a pure byte-span splice, with zero external dependencies and
//! without reformatting the file.

const std = @import("std");

pub const Mutation = struct {
    /// Byte offset where the original token starts.
    byte_start: usize,
    /// Byte offset just past the original token.
    byte_end: usize,
    /// Text to splice in place of [byte_start, byte_end). Owned (gpa).
    replacement: []const u8,
    /// Operator label, e.g. "arith:+ -> -". Owned (gpa).
    label: []const u8,
    /// 1-based line of the mutation site (for reporting).
    line: usize,

    /// Original lexeme being replaced (a slice into the source).
    pub fn original(m: Mutation, source: []const u8) []const u8 {
        return source[m.byte_start..m.byte_end];
    }

    pub fn deinit(m: Mutation, gpa: std.mem.Allocator) void {
        gpa.free(m.label);
        gpa.free(m.replacement);
    }
};

/// Free a slice of mutations and the slice itself.
pub fn freeAll(gpa: std.mem.Allocator, muts: []Mutation) void {
    for (muts) |m| m.deinit(gpa);
    gpa.free(muts);
}

const OperatorRule = struct {
    tag: std.zig.Token.Tag,
    /// Human-readable family, e.g. "arith".
    family: []const u8,
    /// Candidate replacements for this token.
    replacements: []const []const u8,
};

/// Tier-1 token-span operators. One entry per source token tag.
const rules = [_]OperatorRule{
    .{ .tag = .plus, .family = "arith", .replacements = &.{"-"} },
    .{ .tag = .minus, .family = "arith", .replacements = &.{"+"} },
    .{ .tag = .asterisk, .family = "arith", .replacements = &.{"/"} },
    .{ .tag = .slash, .family = "arith", .replacements = &.{"*"} },
    .{ .tag = .angle_bracket_left, .family = "rel", .replacements = &.{ "<=", ">" } },
    .{ .tag = .angle_bracket_left_equal, .family = "rel", .replacements = &.{"<"} },
    .{ .tag = .angle_bracket_right, .family = "rel", .replacements = &.{ ">=", "<" } },
    .{ .tag = .angle_bracket_right_equal, .family = "rel", .replacements = &.{">"} },
    .{ .tag = .equal_equal, .family = "rel", .replacements = &.{"!="} },
    .{ .tag = .bang_equal, .family = "rel", .replacements = &.{"=="} },
    .{ .tag = .keyword_and, .family = "logic", .replacements = &.{"or"} },
    .{ .tag = .keyword_or, .family = "logic", .replacements = &.{"and"} },
};

/// A half-open byte range [start, end) that must not be mutated.
pub const Span = struct { start: usize, end: usize };

const TokenInfo = struct { tag: std.zig.Token.Tag, start: usize, end: usize };

fn tokenize(gpa: std.mem.Allocator, source: [:0]const u8) ![]TokenInfo {
    var list: std.ArrayList(TokenInfo) = .empty;
    errdefer list.deinit(gpa);
    var tok = std.zig.Tokenizer.init(source);
    while (true) {
        const t = tok.next();
        try list.append(gpa, .{ .tag = t.tag, .start = t.loc.start, .end = t.loc.end });
        if (t.tag == .eof) break;
    }
    return list.toOwnedSlice(gpa);
}

/// Byte ranges that must not be mutated: `test {}` blocks and `comptime {}`
/// blocks. We don't mutate the tests themselves, and comptime mutations are
/// usually uncompilable or meaningless (see design/mutation-operators.md).
pub fn computeSkipSpans(gpa: std.mem.Allocator, tokens: []const TokenInfo) ![]Span {
    var spans: std.ArrayList(Span) = .empty;
    errdefer spans.deinit(gpa);

    var i: usize = 0;
    while (i < tokens.len) : (i += 1) {
        const t = tokens[i];
        if (t.tag != .keyword_test and t.tag != .keyword_comptime) continue;

        // Walk forward to the opening brace, allowing `test "name"` / `test ident`.
        var j = i + 1;
        while (j < tokens.len and
            (tokens[j].tag == .string_literal or tokens[j].tag == .identifier)) : (j += 1)
        {}
        if (j >= tokens.len or tokens[j].tag != .l_brace) continue; // not a block form

        // Brace-match to the end of the block.
        var depth: usize = 0;
        var k = j;
        const block_start = t.start;
        while (k < tokens.len) : (k += 1) {
            switch (tokens[k].tag) {
                .l_brace => depth += 1,
                .r_brace => {
                    depth -= 1;
                    if (depth == 0) {
                        try spans.append(gpa, .{ .start = block_start, .end = tokens[k].end });
                        i = k; // resume scanning after this block
                        break;
                    }
                },
                else => {},
            }
        }
    }
    return spans.toOwnedSlice(gpa);
}

fn inSkipSpan(spans: []const Span, offset: usize) bool {
    for (spans) |s| {
        if (offset >= s.start and offset < s.end) return true;
    }
    return false;
}

/// Generate all mutations for `source`, excluding test/comptime blocks. Combines
/// Tier-1 token-span operators with Tier-2 AST operators (condition negation).
/// Caller owns the returned slice; free with `freeAll`.
pub fn generate(gpa: std.mem.Allocator, source: [:0]const u8) ![]Mutation {
    const tokens = try tokenize(gpa, source);
    defer gpa.free(tokens);
    const skip = try computeSkipSpans(gpa, tokens);
    defer gpa.free(skip);

    var out: std.ArrayList(Mutation) = .empty;
    errdefer {
        for (out.items) |m| m.deinit(gpa);
        out.deinit(gpa);
    }

    // Tier-1: token-span operators.
    for (tokens) |t| {
        if (t.tag == .eof) break;
        if (inSkipSpan(skip, t.start)) continue;

        // Boolean-literal flips: `true`/`false` are identifiers, not keywords.
        if (t.tag == .identifier) {
            const text = source[t.start..t.end];
            const flip: ?[]const u8 =
                if (std.mem.eql(u8, text, "true")) "false" else if (std.mem.eql(u8, text, "false")) "true" else null;
            if (flip) |repl| {
                try append(gpa, &out, .{
                    .byte_start = t.start,
                    .byte_end = t.end,
                    .replacement = try gpa.dupe(u8, repl),
                    .label = try std.fmt.allocPrint(gpa, "bool:{s} -> {s}", .{ text, repl }),
                    .line = lineOf(source, t.start),
                });
            }
            continue;
        }

        for (rules) |rule| {
            if (rule.tag != t.tag) continue;
            const orig = source[t.start..t.end];
            for (rule.replacements) |repl| {
                try append(gpa, &out, .{
                    .byte_start = t.start,
                    .byte_end = t.end,
                    .replacement = try gpa.dupe(u8, repl),
                    .label = try std.fmt.allocPrint(gpa, "{s}:{s} -> {s}", .{ rule.family, orig, repl }),
                    .line = lineOf(source, t.start),
                });
            }
        }
    }

    // Tier-2: AST operators.
    try appendAstMutations(gpa, source, skip, &out);

    return out.toOwnedSlice(gpa);
}

/// Append a mutation, freeing its owned strings if the list append itself fails.
fn append(gpa: std.mem.Allocator, out: *std.ArrayList(Mutation), m: Mutation) !void {
    errdefer m.deinit(gpa);
    try out.append(gpa, m);
}

/// Exact byte range [start, end) covering a node's full source text. Unlike
/// `Ast.nodeToSpan`, this does NOT collapse multi-line spans to one line — that
/// behavior is for diagnostics and would truncate e.g. a multi-line fn body to
/// just its `{`.
fn exactSpan(ast: *const std.zig.Ast, node: std.zig.Ast.Node.Index) Span {
    const first = ast.firstToken(node);
    const last = ast.lastToken(node);
    return .{
        .start = ast.tokenStart(first),
        .end = ast.tokenStart(last) + @as(u32, @intCast(ast.tokenSlice(last).len)),
    };
}

/// Tier-2: AST operators. Parses `source` once and walks every node, emitting:
///  - condition negation: `if (c)`/`while (c)` -> `!(c)`
///  - return-value replacement: replace a fn body with `{ return <default>; }`
/// Spans are located via the AST; splices stay byte-exact so formatting is kept.
fn appendAstMutations(
    gpa: std.mem.Allocator,
    source: [:0]const u8,
    skip: []const Span,
    out: *std.ArrayList(Mutation),
) !void {
    var ast = try std.zig.Ast.parse(gpa, source, .zig);
    defer ast.deinit(gpa);
    if (ast.errors.len != 0) return; // don't mutate unparseable input

    const node_count = ast.nodes.len;
    var i: usize = 0;
    while (i < node_count) : (i += 1) {
        const node: std.zig.Ast.Node.Index = @enumFromInt(i);
        try negateCondition(gpa, &ast, source, skip, node, out);
        try replaceReturnValue(gpa, &ast, source, skip, node, out);
        try deleteCallStatement(gpa, &ast, source, skip, node, out);
    }
}

/// Delete a bare call statement `foo();`. Such statements call void-returning
/// functions (Zig forbids ignoring a non-void value), so removing them compiles
/// and changes behavior — a clean deletion mutation. We only target calls at a
/// statement boundary (preceded by `{`/`;`/`}`, followed by `;`); calls behind
/// `try`/`if`/assignment are skipped to stay sound.
fn deleteCallStatement(
    gpa: std.mem.Allocator,
    ast: *const std.zig.Ast,
    source: [:0]const u8,
    skip: []const Span,
    node: std.zig.Ast.Node.Index,
    out: *std.ArrayList(Mutation),
) !void {
    var buf: [1]std.zig.Ast.Node.Index = undefined;
    _ = ast.fullCall(&buf, node) orelse return;

    const first = ast.firstToken(node);
    const last = ast.lastToken(node);
    const semi = last + 1;
    if (first == 0 or semi >= ast.tokens.len) return;
    if (ast.tokenTag(semi) != .semicolon) return;
    switch (ast.tokenTag(first - 1)) {
        .l_brace, .semicolon, .r_brace => {}, // statement boundary
        else => return,
    }

    const start = ast.tokenStart(first);
    const end = ast.tokenStart(semi) + 1; // ';' is one byte
    if (inSkipSpan(skip, start)) return;

    try append(gpa, out, .{
        .byte_start = start,
        .byte_end = end,
        .replacement = try gpa.dupe(u8, ""),
        .label = try gpa.dupe(u8, "delete:call"),
        .line = lineOf(source, start),
    });
}

/// Negate an `if`/`while` condition. Payload conditions (`if (opt) |x|`) are
/// skipped: negating an optional/error union won't type-check (no-compile noise).
fn negateCondition(
    gpa: std.mem.Allocator,
    ast: *const std.zig.Ast,
    source: [:0]const u8,
    skip: []const Span,
    node: std.zig.Ast.Node.Index,
    out: *std.ArrayList(Mutation),
) !void {
    const cond_node, const has_payload = blk: {
        if (ast.fullIf(node)) |f| break :blk .{ f.ast.cond_expr, f.payload_token != null };
        if (ast.fullWhile(node)) |f| break :blk .{ f.ast.cond_expr, f.payload_token != null };
        return;
    };
    if (has_payload) return;

    const span = exactSpan(ast, cond_node);
    if (inSkipSpan(skip, span.start)) return;

    const cond_text = source[span.start..span.end];
    try append(gpa, out, .{
        .byte_start = span.start,
        .byte_end = span.end,
        .replacement = try std.fmt.allocPrint(gpa, "!({s})", .{cond_text}),
        .label = try gpa.dupe(u8, "negate:cond"),
        .line = lineOf(source, span.start),
    });
}

/// Replace a function body with `{ return <default>; }` for each default the
/// return type admits. The highest-yield operator (cargo-mutants' backbone): if a
/// test still passes when the function just returns a constant, the test is weak.
/// Defaults are emitted only for types with a sound, in-scope literal — unknown
/// types (structs, pointers, slices) are skipped rather than risk UB via undefined.
fn replaceReturnValue(
    gpa: std.mem.Allocator,
    ast: *const std.zig.Ast,
    source: [:0]const u8,
    skip: []const Span,
    node: std.zig.Ast.Node.Index,
    out: *std.ArrayList(Mutation),
) !void {
    if (ast.nodeTag(node) != .fn_decl) return;

    var buf: [1]std.zig.Ast.Node.Index = undefined;
    const proto = ast.fullFnProto(&buf, node) orelse return;
    const rt_node = proto.ast.return_type.unwrap() orelse return;
    const rt_span = exactSpan(ast, rt_node);
    const rt_text = source[rt_span.start..rt_span.end];

    const body_node = ast.nodeData(node).node_and_node[1];
    const body = exactSpan(ast, body_node);
    if (inSkipSpan(skip, body.start)) return;

    const defaults = returnDefaults(rt_text);
    if (defaults.len == 0) return;

    // Zig errors on unused parameters, so a constant-returning body must discard
    // them: `{ _ = a; _ = b; return <default>; }`.
    var discards: std.ArrayList(u8) = .empty;
    defer discards.deinit(gpa);
    var it = proto.iterate(ast);
    while (it.next()) |param| {
        const nt = param.name_token orelse continue;
        const name = ast.tokenSlice(nt);
        if (std.mem.eql(u8, name, "_")) continue;
        try discards.appendSlice(gpa, "_ = ");
        try discards.appendSlice(gpa, name);
        try discards.appendSlice(gpa, "; ");
    }

    for (defaults) |default| {
        try append(gpa, out, .{
            .byte_start = body.start,
            .byte_end = body.end,
            .replacement = try std.fmt.allocPrint(gpa, "{{ {s}return {s}; }}", .{ discards.items, default }),
            .label = try std.fmt.allocPrint(gpa, "return:{s} -> {s}", .{ rt_text, default }),
            .line = lineOf(source, body.start),
        });
    }
}

/// Default return expressions for a return type, by source text. Conservative:
/// only types with a sound literal are handled; everything else returns `&.{}`.
fn returnDefaults(rt: []const u8) []const []const u8 {
    if (std.mem.indexOfScalar(u8, rt, '!') != null) return &.{"error.Mutated"}; // error union
    if (std.mem.eql(u8, rt, "void")) return &.{};
    if (std.mem.eql(u8, rt, "bool")) return &.{ "true", "false" };
    if (rt.len > 0 and rt[0] == '?') return &.{"null"}; // optional
    if (isIntType(rt)) return &.{"0"};
    return &.{};
}

fn isIntType(rt: []const u8) bool {
    if (std.mem.eql(u8, rt, "usize") or std.mem.eql(u8, rt, "isize") or
        std.mem.eql(u8, rt, "comptime_int")) return true;
    // iN / uN where N is one or more digits (e.g. i32, u8, u3).
    if (rt.len >= 2 and (rt[0] == 'i' or rt[0] == 'u')) {
        for (rt[1..]) |c| {
            if (c < '0' or c > '9') return false;
        }
        return true;
    }
    return false;
}

/// Produce mutated source by splicing `m.replacement` into `source`.
/// Result is null-terminated so it can be fed straight back to the parser.
pub fn apply(gpa: std.mem.Allocator, source: []const u8, m: Mutation) ![:0]u8 {
    var buf: std.ArrayList(u8) = .empty;
    errdefer buf.deinit(gpa);
    try buf.appendSlice(gpa, source[0..m.byte_start]);
    try buf.appendSlice(gpa, m.replacement);
    try buf.appendSlice(gpa, source[m.byte_end..]);
    return buf.toOwnedSliceSentinel(gpa, 0);
}

test "generates arithmetic and relational mutants and splices cleanly" {
    const gpa = std.testing.allocator;
    const src =
        \\fn f(a: i32, b: i32) bool {
        \\    return a + b < 10 and true;
        \\}
    ;
    const muts = try generate(gpa, src);
    defer freeAll(gpa, muts);

    // Tier-1: `+`->`-`, `<`->{`<=`,`>`}, `and`->`or`, `true`->`false` = 5.
    // Tier-2: `f` returns bool, so return-value replacement adds {true,false} = 2.
    try std.testing.expectEqual(@as(usize, 7), muts.len);

    // Each mutant must splice back into syntactically valid Zig.
    for (muts) |m| {
        const mutated = try apply(gpa, src, m);
        defer gpa.free(mutated);
        try std.testing.expect(try parsesClean(gpa, mutated));
    }
}

test "does not mutate inside test or comptime blocks" {
    const gpa = std.testing.allocator;
    const src =
        \\fn f(a: i32) i32 {
        \\    return a + 1;
        \\}
        \\test "t" {
        \\    _ = f(2 + 3);
        \\}
        \\comptime {
        \\    _ = 4 + 5;
        \\}
    ;
    const muts = try generate(gpa, src);
    defer freeAll(gpa, muts);

    // The `+` inside test/comptime is skipped. Eligible: the `+` in f() (Tier-1)
    // plus f's return-value replacement `{ return 0; }` (i32) = 2 mutants.
    try std.testing.expectEqual(@as(usize, 2), muts.len);
    try std.testing.expectEqual(@as(usize, 2), muts[0].line); // token op comes first
}

test "negates if/while conditions but skips payload captures" {
    const gpa = std.testing.allocator;
    const src =
        \\fn f(a: bool, o: ?u8) u8 {
        \\    if (a) return 1;
        \\    while (a) {}
        \\    if (o) |v| return v;
        \\    return 0;
        \\}
    ;
    const muts = try generate(gpa, src);
    defer freeAll(gpa, muts);

    var negations: usize = 0;
    for (muts) |m| {
        if (std.mem.eql(u8, m.label, "negate:cond")) {
            negations += 1;
            // Splice must wrap the original condition and stay valid Zig.
            const mutated = try apply(gpa, src, m);
            defer gpa.free(mutated);
            try std.testing.expect(try parsesClean(gpa, mutated));
        }
    }
    // `if (a)` and `while (a)` are negated; `if (o) |v|` (payload) is skipped.
    try std.testing.expectEqual(@as(usize, 2), negations);
}

test "deletes bare call statements, skips calls behind try/assignment" {
    const gpa = std.testing.allocator;
    const src =
        \\fn log(x: i32) void {}
        \\fn g() !i32 { return 1; }
        \\fn f() !void {
        \\    log(1);
        \\    const v = try g();
        \\    try logf();
        \\    _ = v;
        \\}
        \\fn logf() !void {}
    ;
    const muts = try generate(gpa, src);
    defer freeAll(gpa, muts);

    var deletions: usize = 0;
    for (muts) |m| {
        if (std.mem.eql(u8, m.label, "delete:call")) {
            deletions += 1;
            const mutated = try apply(gpa, src, m);
            defer gpa.free(mutated);
            try std.testing.expect(try parsesClean(gpa, mutated));
        }
    }
    // Only `log(1);` is a bare statement call. `try g()`/`try logf()` (behind try)
    // and the call in `const v = ...` are skipped.
    try std.testing.expectEqual(@as(usize, 1), deletions);
}

test "return-value replacement covers bool/int/optional/error, skips unknown" {
    const gpa = std.testing.allocator;
    const src =
        \\fn b() bool { return cond(); }
        \\fn n() i32 { return compute(); }
        \\fn o() ?u8 { return maybe(); }
        \\fn e() !u32 { return fallible(); }
        \\fn p() *u8 { return ptr(); }
        \\fn v() void { work(); }
        \\fn cond() bool { return true; }
        \\fn compute() i32 { return 1; }
        \\fn maybe() ?u8 { return 0; }
        \\fn fallible() !u32 { return 1; }
        \\fn ptr() *u8 { return undefined; }
        \\fn work() void {}
    ;
    const muts = try generate(gpa, src);
    defer freeAll(gpa, muts);

    var ret: usize = 0;
    var defaults: std.ArrayList([]const u8) = .empty;
    defer defaults.deinit(gpa);
    for (muts) |m| {
        if (std.mem.startsWith(u8, m.label, "return:")) {
            ret += 1;
            const mutated = try apply(gpa, src, m);
            defer gpa.free(mutated);
            try std.testing.expect(try parsesClean(gpa, mutated));
            try defaults.append(gpa, m.replacement);
        }
    }
    // Every fn with a sound default contributes: the 6 "callee" helpers add the
    // same set again. bool×2 (true,false), i32, ?u8, !u32 per pair → 5 per group
    // × 2 groups = 10. Pointer and void return types yield no return-value mutants.
    try std.testing.expectEqual(@as(usize, 10), ret);
}

fn lineOf(source: []const u8, offset: usize) usize {
    var line: usize = 1;
    for (source[0..offset]) |c| {
        if (c == '\n') line += 1;
    }
    return line;
}

/// Returns true if `source` parses with no errors — i.e. the mutant is at
/// least syntactically valid Zig. (Type errors still surface at compile time.)
pub fn parsesClean(gpa: std.mem.Allocator, source: [:0]const u8) !bool {
    var ast = try std.zig.Ast.parse(gpa, source, .zig);
    defer ast.deinit(gpa);
    return ast.errors.len == 0;
}
