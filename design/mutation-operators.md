# Mutation Operators

Operators are the heart of the tool. Start with high-signal, low-false-positive ones;
expand to Zig-specific operators once the pipeline is proven.

## Tier 1 — token-span operators (v1)

Single-token byte-span replacements. Each finds target tokens and emits one mutant per
site.

| Operator | Mutations |
|---|---|
| Arithmetic | `+`↔`-`, `*`↔`/`, `%` swaps; wrapping `+%`/`-%`/`*%` variants |
| Relational | `<`↔`<=`, `>`↔`>=`, `==`↔`!=` |
| Logical    | `and`↔`or` |
| Boolean literal | `true`↔`false` |
| Constant   | `0`/`1` substitution, integer literal ±1 |

## Tier 2 — structural operators (AST, phase 2)

| Operator | Mutations | Status |
|---|---|---|
| Condition negation | `if (c)` → `if (!(c))`; `while (c)` likewise | **done** (Phase 2) |
| **Return-value replacement** | Replace function body with `{ return <default>; }`. cargo-mutants' highest-yield strategy. | **done** (Phase 2b) |
| Statement / call deletion | Remove a statement or void call where type-safe | deferred |

**Condition negation (implemented):** the condition expression's byte span is
located via `std.zig.Ast` (`fullIf`/`fullWhile` → `exactSpan`), then spliced as
`!(<original>)`, keeping the rest of the file byte-exact. Conditions with a payload
capture (`if (opt) |x|`) are skipped — negating an optional/error union won't
type-check and would only generate no-compile noise.

**Return-value replacement (implemented):** locate the fn body block (`fn_decl` →
`node_and_node[1]`) and return type (`FnProto.return_type`) and splice
`{ <param-discards> return <default>; }`. Defaults, by return-type text:

| Return type | Default(s) |
|---|---|
| `bool` | `true`, `false` |
| `iN` / `uN` / `usize` / `isize` / `comptime_int` | `0` |
| `?T` (optional) | `null` |
| contains `!` (error union) | `error.Mutated` |
| `void`, pointers, slices, structs, enums, … | *(skipped — no sound literal)* |

Two Zig-specific rules make these compile rather than become no-compile noise:
- **Exact spans, not `nodeToSpan`.** `nodeToSpan` collapses multi-line spans to one
  token (diagnostics behavior); `exactSpan` uses first/last token offsets for the true
  `[start,end)`.
- **Discard parameters.** Zig errors on unused params, so the body emits `_ = a; _ = b;`
  (names from `FnProto.iterate`) before the `return`.

## Tier 3 — Zig-specific operators (phase 2+)

These exploit Zig's error/optional/resource semantics — bugs here are common and
high-impact, and generic tools can't express them.

| Operator | Mutations |
|---|---|
| Error handling | swap `catch` payload; drop `try` (force unhandled); mutate `orelse` default |
| Optionals | `x orelse y` → `x orelse <other>`; flip null checks |
| Resource cleanup | delete `defer` / `errdefer` (tests should catch leaks/ordering) |
| Control flow | `break`↔`continue` |
| Loop bounds | off-by-one on range ends |

## Skip rules (do not mutate)

- Inside `test {}` blocks — we mutate the code under test, not the tests.
- Inside `comptime` blocks / comptime-only expressions — often uncompilable or
  semantically meaningless; high false-positive rate.
- `unreachable` and `@panic(...)` — already treated as non-executable by coverage tools.
- Generated / vendored paths excluded by config globs.

## Handling bad mutants

- **Uncompilable mutants** are expected and fine — classify as `no-compile` and exclude
  from the score. Many type-driven mutations simply won't build; that's not a failure.
- **Equivalent mutants** (compile + pass but semantically identical) are an industry-wide
  unsolved problem. We do **not** attempt automatic detection — instead support a
  user-maintained suppression list keyed by `(file, line, operator)`.

## Operator interface (sketch)

```zig
pub const Mutation = struct {
    file: []const u8,
    byte_start: usize,
    byte_end: usize,
    replacement: []const u8,
    operator: []const u8, // e.g. "arith:+->-"
    line: usize,
};

pub const Operator = struct {
    name: []const u8,
    // Inspect tokens/AST, append candidate mutations.
    scan: *const fn (ctx: *ScanCtx) anyerror!void,
};
```
