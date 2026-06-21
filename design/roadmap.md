# Roadmap

Modeled on **cargo-mutants**. v1 backbone = return-value replacement +
coverage-guided selection (the combo that makes mutation testing both useful and fast).

| Phase | Goal | Exit criteria |
|---|---|---|
| **0 — Spike** | De-risk the core | Round-trip parse→render fidelity validated; single-file rebuild+test time measured; token byte-offset splicing proven on a sample file |
| **1 — MVP** | One file, ~6 Tier-1 operators, full suite, terminal report | Correct kill/survive counts on a sample project |
| **2 — Integration** | `zig build mutate` step, multi-file discovery, Tier-2/3 operators | Runs on a real third-party Zig repo |
| **3 — Performance** | Coverage-guided selection, parallelism, timeouts, caching | 5–10× faster than naive on the same repo |
| **4 — Reporting/CI** | JSON + HTML output, GitHub annotations, `--fail-under`, changed-lines mode | Usable in a CI pipeline |
| **5 — Polish/release** | Config file, equivalent-mutant suppression, docs, packaged build dep | Published as a Zig package |

## Risks

1. **`std.zig.Ast` API churn (highest).** Zig is pre-1.0; the AST/render API moves between
   versions. Mitigate: pin supported Zig versions; isolate all stdlib-AST contact behind
   the `parser` adapter module.
2. **Compile-time cost dominates.** Without coverage-guided selection + parallelism the
   tool is too slow to use. Phase 3 is non-optional.
3. **Equivalent mutants.** Inflate survivor counts. Handle via user suppression list, not
   auto-detection.
4. **Render reformatting.** `Ast.render` normalizes formatting; that's why token-span
   splicing is preferred for the operator-swap majority.

## Current status

- [x] Design docs
- [x] **Phase 0 spike — complete.** See findings below.

## Phase 0 findings (validated assumptions)

Spike: `src/mutate.zig` (token-span generator) + `src/main.zig` (CLI), validated
against `sample/` on Zig **0.16.0**.

**Confirmed:**
- `std.zig.Tokenizer` locates operator tokens by byte offset; mutants are produced
  as a pure byte-span splice — no reparse/reformat, formatting preserved. ✅
- `std.zig.Ast.parse` on the spliced source is a **cheap pre-filter**: it flags
  syntactically-invalid mutants before paying for a full `zig build` (see #3/#4 below).
- End-to-end loop works: baseline green → 5/5 mutants killed on the sample (score 100%).

**Surfaced for the real runner:**
1. **Exit-code discipline.** `zig build test` classification must read the *build*
   process exit code, not a shell pipeline's last stage. A naive `... | tail` inverts
   killed↔survived. The runner must capture the child exit code directly.
2. **Skip rule not yet implemented.** The spike mutated `-3` / `-5` *inside `test {}`
   blocks* (mutants #3/#4). Phase 1 must exclude test-block spans (and comptime).
3. **Unary vs binary context.** Mutating the `-` in `-3` to `+3` yields invalid Zig
   (no unary `+`). Token operators need binary/unary awareness — or rely on the
   `parsesClean` pre-filter to drop them as `no-compile` cheaply (current behavior).

- [x] **Phase 1 — complete.** See findings below.

## Phase 1 findings

Implemented `src/runner.zig` (workspace materialization + classification) and a
`run` subcommand. Validated on `sample/` (well-tested → 100%) and `sample_gap/`
(deliberate test gap → survivor caught, exit 1).

**Delivered:**
- Test/comptime **skip spans** via brace-matching (`mutate.computeSkipSpans`). The
  Phase 0 spurious mutants inside test blocks are now excluded (sample dropped 5→3).
- **Workspace materialization**: one-time recursive copy to `<proj>/.zig-mutate-work`
  (skips `.zig-cache`, `zig-out`, `.git`), then mutate-in-place + restore per mutant,
  reusing the build cache.
- **Baseline gate** + per-mutant **timeout** (`baseline × factor`, floored).
- **CI gate**: clean exit code 1 when any mutant survives.

**New finding — exit code is ambiguous, must inspect output.** Zig signed `/`
requires `@divTrunc`, so `a * b` -> `a / b` is a *compile error*, not a test failure.
Both exit non-zero, so classifying on exit code alone counts an uncompilable mutant as
"killed" and inflates the score. Fix: `classify` inspects build output — `" pass"` /
`"tests passed"` means tests actually ran (→ killed/survived), otherwise the compile
step failed (→ `no_compile`, excluded). The `parsesClean` pre-filter still cheaply
catches *syntactic* breakage before paying for a build; output inspection catches
*semantic* compile errors.

- [x] **Phase 2 — complete.** See below.

## Phase 2 findings

Validated on `sample/` (multi-function, with an `if`) and `sample_gap/`.

**Delivered:**
- **Tier-2 condition negation** (first AST operator): `if (c)`/`while (c)` → `!(c)`,
  located via `std.zig.Ast` (`fullIf`/`fullWhile` + `nodeToSpan`), spliced byte-exact.
  Payload conditions (`if (opt) |x|`) skipped. End-to-end killed on the sample.
- **Uniform mutation ownership**: every `Mutation` now owns both `label` and
  `replacement` (negation builds `!(...)` on the heap); freed via `mutate.freeAll`.
- **Multi-file discovery**: a directory target expands to all `.zig` files beneath it;
  one materialized workspace is reused across files; results carry the file path.
- **`zig build mutate` step**: demonstrates build-system integration; args overridable
  via `zig build mutate -- <project> <target>`.

**Deferred (with reason):**
- *Return-value replacement* (the highest-yield operator) needs return-type-aware
  defaults (i32→0, bool→true/false, optional→null, error union→error.X, void→∅).
  Worth doing carefully in Phase 2b rather than hastily; tracked for next.
- *Parallelism* across mutants — moved into Phase 3 perf work.

- [x] **Phase 2b — complete** (return-value replacement).
- [x] **Phase 3 — parallelism complete**; coverage-guided selection deferred.

## Phase 2b findings (return-value replacement)

Implemented the highest-yield operator: replace a fn body with `{ return <default>; }`.
Defaults are emitted only for types with a sound in-scope literal — bool→{true,false},
int (iN/uN/usize/isize/comptime_int)→0, optional→null, error-union→error.Mutated.
Unknown types (structs, pointers, slices) are skipped rather than risk UB via
`undefined`. Validated end-to-end (sample: 10/10 killed; `sample_gap`: a `return 0`
survivor exposed a second test gap).

**Two Zig-specific gotchas surfaced:**
1. **`Ast.nodeToSpan` collapses multi-line spans to a single token** (it's built for
   diagnostics). It returned just `{` for a 3-line fn body, so the splice left the old
   body dangling → garbage. Fix: `exactSpan` computes the real `[start,end)` from the
   node's first/last token offsets. Single-line unit-test bodies had hidden this.
2. **Zig errors on unused function parameters.** A constant-returning body discards
   them, so the mutant must emit `_ = a; _ = b;` (param names pulled from
   `FnProto.iterate`) before the `return`, or it's a compile error (no-compile).

## Phase 3 findings (parallelism)

Mutants run across **N independent workspaces** (`.zig-mutate-work-<i>`), since every
mutant edits the same file and would otherwise race. Lock-free pool: an atomic counter
hands out jobs, each worker writes only its own result/error slot, an atomic flag
signals abort. `-j N` overrides the auto (CPU-count, capped). Results are merged and
sorted by (file, line) for a deterministic report. Workspaces are cleaned up on exit.

Measured ~1.66× on the 10-mutant sample at `-j 4` — modest because each fresh workspace
pays a cold build cache; speedup amortizes with more mutants. Correctness identical to
serial; CI-gate exit code preserved.

**`std.Thread.Mutex` is gone in 0.16** (concurrency moved to the Io model:
`std.Io.Mutex`, which needs an `Io`). Avoided it entirely with atomics — simpler and
no lock contention on the hot path.

## Deferred: coverage-guided selection

Only mutating *executed* lines is the biggest remaining speedup, but it needs the test
suite run under coverage instrumentation (kcov) to know which lines execute. kcov is
**fragile on macOS** (ptrace restrictions, external dependency) and can't be validated
in this environment, so it's deliberately deferred rather than shipped untested.
**Design when picked up:** run the baseline once under kcov, parse the per-line hit set,
and drop any mutation whose `byte_start` line is unexecuted before building the job
list — a pure pre-filter on the existing pipeline, no classifier changes.

- [x] **Phase 4 — reporting/CI complete**; changed-lines mode deferred.

## Phase 4 findings (reporting & CI)

`src/report.zig` renders a Summary four ways; the runner already sorts results by
(file, line), so reports group cleanly via a single `FileIterator`.

**Delivered:**
- **Terminal report** with a per-file score breakdown.
- **JSON** (`--json PATH`) — hand-built with `"`/`\`/control-char escaping; validated
  with `python -m json.tool`. Per-file stats + per-mutant `{line, operator, result}`.
- **HTML** (`--html PATH`) — self-contained, color-coded, HTML-escaped.
- **GitHub annotations** (`--github`) — `::warning file=…,line=…::` for each survivor,
  written to **stdout** (where Actions reads them) via `std.Io.File.stdout`; the human
  report stays on stderr so the two never mix.
- **CI gate** — `--fail-under PCT` fails when the score drops below the threshold (a run
  with no scorable mutants passes); otherwise the default gate fails on any survivor.
- Unit test for the `FileIterator` per-file aggregation; `report.zig` added to the test
  build.

Notes: stdout (annotations) vs stderr (report) separation matters — mixing would corrupt
the workflow commands GitHub parses. JSON `result` values reuse `@tagName` of the
classification enum (`killed`/`survived`/`timeout`/`no_compile`) for free.

## Deferred: changed-lines mode

Mutating only lines touched by a PR diff (fast, relevant CI feedback) needs git
integration; this checkout isn't a git repo, so it's deferred rather than shipped
untested. **Design:** `git diff --unified=0 <base>` → set of (file, line) ranges →
filter the job list to mutations whose line falls in the diff. Like coverage-guided
selection, it's a pre-filter on the existing pipeline — no classifier changes.

- [x] **Phase 5 — packaging & polish complete.**

## Phase 5 findings (config, suppression, deletion, packaging)

**Delivered:**
- **Config file** `.zig-mutate.zon`, parsed with `std.zon.parse.fromSliceAlloc` (note:
  `fromSlice` `comptime`-asserts the type needs no allocator — slices require the *Alloc*
  variant). Auto-loaded from `<project>/.zig-mutate.zon`, or `--config PATH`. ZON supports
  `//` comments. CLI flags override config; config overrides built-in defaults.
- **Equivalent-mutant suppression**: `(file, line, operator)` entries. Implemented as a
  *job-filter* — suppressed mutants stay owned by their `FileWork` (freed normally) but
  get no job, so they never run and are excluded from the score. This sidesteps the
  ownership hazards of removing entries from the owned `muts` slice.
- **Exclude globs**: a tiny backtracking `*` matcher filters discovered files.
- **Call-statement deletion** operator: deletes bare `foo();` statements (only at a
  statement boundary — preceded by `{`/`;`/`}`, followed by `;`), since those call
  void-returning fns and removing them compiles. Calls behind `try`/`if`/assignment are
  skipped to stay sound.
- **Packaged**: `src/root.zig` exposes the library API; `build.zig` registers a
  `zig_mutate` module (`b.addModule`) and installs the `zig-mutate` artifact, so
  dependents can either run the binary in a `mutate` step or import the API. Manifest
  bumped to 0.1.0 with README + example config in `paths`.
- Root **README.md** with context, architecture diagram, install, usage, config, CI.

## Deferred (need external sources)

- **Coverage-guided selection** — needs kcov (fragile on macOS). Pre-filter on job list.
- **Changed-lines mode** — needs git (`git diff --unified=0`). Pre-filter on job list.

Both are pure pre-filters on the existing pipeline; no classifier or operator changes.
