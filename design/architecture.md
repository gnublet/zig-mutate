# Architecture

## Pipeline

```
discover source files
   → parse / tokenize (std.zig.Ast)
   → generate mutant catalog
   → run baseline test suite (must be green; record timing)
   → for each mutant:
         splice into a temp workspace copy
         `zig build test` (with timeout = baseline_time × factor)
         classify: killed | survived | timeout | no-compile
   → aggregate → report (score, per-file, per-operator, surviving diffs)
```

## Components

| Component | Responsibility |
|---|---|
| `discovery` | Find source files to mutate (respect include/exclude globs; never test files) |
| `parser`    | Thin adapter over `std.zig.Ast` — isolates all stdlib-AST contact (version risk) |
| `operators` | Pluggable mutation operators; each yields a list of candidate mutations |
| `catalog`   | Collected mutations across files; supports filtering (coverage-guided, changed-lines) |
| `runner`    | Materializes a mutant in a temp workspace, invokes `zig build test`, classifies result |
| `scheduler` | Parallel execution across mutants, timeout enforcement, progress |
| `report`    | Terminal / JSON / HTML output; `--fail-under` gating; CI annotations |

The `parser` adapter is deliberately the **only** module that touches `std.zig.Ast`
internals, so Zig version churn is contained to one place.

## Mutation strategy — hybrid, two tiers

1. **Token-span splicing (v1, primary).** Tokenize, locate a target token, replace just
   its byte span in a copy of the file. Fast, formatting-preserving, clean diffs. Covers
   all operator-replacement mutants (arithmetic, relational, logical, literals).

2. **AST-level rewrite (phase 2+).** Parse to `std.zig.Ast`, transform nodes, render back.
   Needed for *structural* mutants that aren't a single-token change: return-value
   replacement, statement/call deletion, condition negation.

Token-span is preferred wherever possible because `Ast.render` reformats the whole file
(zig-fmt style), which is harmless for recompile-and-discard but produces noisy diffs.

## Classification

| Result | Meaning | Counts toward score? |
|---|---|---|
| **killed** | A test failed (assertion, or runtime safety panic) | yes (numerator) |
| **survived** | Compiled, all tests passed | yes (denominator) |
| **timeout** | Exceeded `baseline × factor` (likely mutant-induced infinite loop) | killed-equivalent |
| **no-compile** | Mutation didn't type-check | excluded |
| **equivalent** | User-suppressed: semantically identical to original | excluded |

`mutation score = killed / (total − no-compile − equivalent)`

**Classifying killed vs no-compile:** a failing test and a compile error both make
`zig build test` exit non-zero, so the exit code alone is ambiguous. The runner inspects
build output — `" pass"` / `"tests passed"` means the test step actually ran (→ killed or
survived by exit code); their absence means compilation failed first (→ no-compile,
excluded). A cheap `std.zig.Ast.parse` pre-filter drops *syntactically* invalid mutants
before any build; output inspection catches *semantic* compile errors (e.g. Zig signed
`/` requiring `@divTrunc`).

## Performance (make-or-break)

Cost is `N mutants × test-suite time`. Status of each lever:

- **Parallelism** across mutants using independent workspaces — **done** (Phase 3). A
  lock-free worker pool over `N` copies (`.zig-mutate-work-<i>`); `-j N` overrides the
  CPU-count auto. Each mutant edits the same file, so workspaces must be separate.
- **Per-mutant timeout** = `baseline_time × factor` — **done** (Phase 1); catches
  infinite loops introduced by mutants.
- **Baseline gate** — **done**; run the unmutated suite first (in workspace 0), abort if
  not green.
- **No-compile pre-filter** — **done**; `parsesClean` drops syntactic breakage before a
  build, and output inspection excludes semantic compile errors from the score.
- **Coverage-guided selection** — *deferred* (largest remaining speedup). Only mutate
  lines the suite executes, via an instrumented baseline (kcov). Deferred because kcov
  is fragile on macOS; design is a pure pre-filter on the job list (drop mutants on
  unexecuted lines). See roadmap.

## Reporting & CI (Phase 4)

`src/report.zig` renders one Summary four ways. The runner sorts results by (file, line),
so a single `FileIterator` groups per file for all formats.

- **Terminal** (default) — mutant list + per-file score breakdown, on **stderr**.
- **`--json PATH`** — machine-readable: totals, per-file stats, per-mutant
  `{line, operator, result}` (result = `@tagName` of the classification).
- **`--html PATH`** — interactive single-page report (Stryker-style): dark theme, file
  navigator, source view with a clickable marker at each mutation's exact column, and
  popups showing the `original → replacement` diff + result. Self-contained: the runner
  retains each mutated file's source (`Summary.sources`) and emits it plus per-mutant
  `{line, col, orig, repl, status}` as embedded JSON that client JS renders.
- **`--github`** — `::warning file=…,line=…::` per survivor, on **stdout** (where Actions
  reads workflow commands). Kept off stderr so the report can't corrupt them.
- **`--fail-under PCT`** — CI gate on score; default gate fails on any survivor.

## Distribution

- A CLI binary, **and**
- A Zig package exposing a `zig build mutate` build step for consumers.
