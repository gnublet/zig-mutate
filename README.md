# zig-mutate

A **mutation testing** tool for [Zig](https://ziglang.org). It measures *test-suite
quality*, not just coverage: it makes small, semantically-meaningful edits to your code
("mutants"), reruns your tests against each, and reports which mutants your tests
**catch** (killed) versus **miss** (survived). Surviving mutants are precise, actionable
gaps in your tests.

> Coverage tells you a line *ran*. Mutation testing tells you whether a test would
> actually *fail* if that line were wrong.

Built in pure Zig with **zero external dependencies** — it uses the standard library's
own tokenizer, parser (`std.zig.Ast`), and `std.process` to mutate, rebuild, and test.

Requires **Zig 0.16.0**.

---

## Why this exists

As of mid-2026 there was no dedicated mutation testing tool for Zig — the ecosystem had
property testing, metamorphic testing, and coverage (kcov), but nothing measuring test
quality. Every mature ecosystem converged on mutation testing (PIT/Java, Stryker/JS,
cargo-mutants/Rust, mutmut/Python); zig-mutate fills that gap. Zig is an especially good
fit: it targets systems/embedded/crypto code where correctness is paramount, and its
built-in `test {}` blocks mean codebases already have suites to mutate against.

The design notes, market analysis, and phase-by-phase findings live in [`design/`](design/).

---

## Features

- **Tier-1 operators** (token-level, formatting-preserving): arithmetic, relational,
  logical, and boolean-literal swaps.
- **Tier-2 operators** (AST-driven): condition negation, return-value replacement
  (the highest-yield strategy), and bare-call-statement deletion.
- **Skips noise**: never mutates inside `test {}` / `comptime {}` blocks; drops mutants
  that don't compile (excluded from the score, not counted as caught).
- **Parallel**: runs mutants across N independent workspaces (`-j N`, default = CPU count).
- **CI-ready reporting**: terminal (with per-file breakdown), JSON, an interactive
  dark-themed HTML report (code view with clickable mutation markers, à la Stryker), and
  GitHub Actions annotations; a `--fail-under` score gate.
- **Config file**: `.zig-mutate.zon` for excludes and equivalent-mutant suppression.
- **Usable as a CLI, a `zig build` step, or a library.**

---

## How it works

```
 discover .zig targets
        │
        ▼
 parse + tokenize (std.zig)            ┌──────── mutation operators ────────┐
        │                             │ Tier-1 (token splice): + - * / etc. │
        ├─ generate mutants ──────────│ Tier-2 (AST): negate cond,          │
        │   (skip test/comptime)      │   return-value, delete call stmt    │
        ▼                             └─────────────────────────────────────┘
 run baseline `zig build test`  (must be green; sets timeout budget)
        │
        ▼
 ┌───────────────────────── worker pool (N workspaces) ─────────────────────────┐
 │  atomic job queue → each worker, in its own .zig-mutate-work-<i>:             │
 │     splice mutant → `zig build test` → classify by exit code + output         │
 └──────────────────────────────────────────────────────────────────────────────┘
        │
        ▼
 aggregate → score → report (terminal / JSON / HTML / GitHub annotations)
```

**Classification.** A failing test and a compile error both make `zig build test` exit
non-zero, so the exit code alone is ambiguous. zig-mutate inspects the build output —
`pass`/`tests passed` means the tests actually ran (→ **killed** or **survived** by exit
code); their absence means compilation failed first (→ **no-compile**, excluded from the
score). A cheap parse pre-filter drops syntactically-invalid mutants before any build.

```
mutation score = killed / (killed + survived + timeout)
```

`no-compile` and `suppressed` mutants are excluded from the denominator.

### Architecture

| Module | Responsibility |
|---|---|
| [`src/mutate.zig`](src/mutate.zig) | Mutation operators; generates mutants from source |
| [`src/runner.zig`](src/runner.zig) | Workspaces, parallel pool, `zig build test`, classification |
| [`src/report.zig`](src/report.zig) | Terminal / JSON / HTML / GitHub-annotation output |
| [`src/config.zig`](src/config.zig) | `.zig-mutate.zon` parsing, excludes, suppression |
| [`src/main.zig`](src/main.zig) | CLI |
| [`src/root.zig`](src/root.zig) | Public library API (`@import("zig_mutate")`) |

---

## Installation

### Build from source

```sh
git clone <repo> zig-mutate && cd zig-mutate
zig build                 # produces ./zig-out/bin/zig-mutate
./zig-out/bin/zig-mutate run <project_dir> <target>
```

### As a dependency

Fetch it into your `build.zig.zon`:

```sh
zig fetch --save <url-or-path-to-zig-mutate>
```

Then in your `build.zig`, add a `mutate` step that runs the tool on your sources:

```zig
const zm = b.dependency("zig_mutate", .{ .target = target, .optimize = optimize });
const run = b.addRunArtifact(zm.artifact("zig-mutate"));
run.addArgs(&.{ "run", ".", "src" }); // mutate ./src
if (b.args) |args| run.addArgs(args);
const mutate_step = b.step("mutate", "Run mutation testing");
mutate_step.dependOn(&run.step);
```

Now `zig build mutate` mutation-tests your project. For the programmatic API, import the
module instead: `exe.root_module.addImport("zig_mutate", zm.module("zig_mutate"));`.

---

## Usage

```
zig-mutate run <project_dir> <target> [options]
```

- `<project_dir>` — directory containing your `build.zig` (its `test` step is run).
- `<target>` — a `.zig` file **or** a directory (all `.zig` files beneath it are mutated),
  relative to `<project_dir>`.

### Options (CLI flags override the config file)

| Flag | Meaning |
|---|---|
| `-j N` | Parallel workers (default: CPU count) |
| `--config PATH` | Config file (default: `<project>/.zig-mutate.zon`) |
| `--json PATH` | Write a JSON report |
| `--html PATH` | Write an HTML report |
| `--github` | Emit GitHub Actions annotations for survivors (to stdout) |
| `--fail-under PCT` | Exit 1 if score < PCT; otherwise exit 1 on any survivor |

### Example

```sh
$ zig-mutate run sample src/math.zig
zig-mutate: sample (target src/math.zig)
building workspace(s) + baseline...

mutants:
  src/math.zig:5    arith:+ -> -         KILLED
  src/math.zig:9    rel:> -> >=          KILLED
  src/math.zig:13   negate:cond          KILLED
  src/math.zig:4    return:i32 -> 0      KILLED
  ...

per file:
  src/math.zig             100%  (10/10 killed)

summary: 10 killed, 0 survived, 0 timeout, 0 no-compile (8 worker(s))
mutation score: 100.0% (10/10 scored mutants)
```

A **surviving** mutant means a test gap:

```
  src/calc.zig:4    arith:+ -> -         SURVIVED   ← double(0) only ever tests 0
```

### Generating reports (HTML / JSON)

Add `--html PATH` to write a self-contained, color-coded HTML report (open it in any
browser), and/or `--json PATH` for a machine-readable one. Both can be combined with the
terminal output and with each other:

```sh
# Mutation-test ./src and write an HTML report
zig-mutate run . src --html mutation-report.html

# HTML + JSON together
zig-mutate run . src --html mutation-report.html --json mutation-report.json

# macOS: open it straight after the run
zig-mutate run . src --html /tmp/report.html && open /tmp/report.html
```

Try it on the bundled [`sample/`](sample/) project (from the repo root, after `zig build`):

```sh
zig build                                              # build ./zig-out/bin/zig-mutate
./zig-out/bin/zig-mutate run sample src --html sample-report.html
open sample-report.html                                # macOS (or just open it in a browser)
```

That `sample/` run scores 100%, so every row is green. To see what **surviving** mutants
look like (red rows), point it at the deliberately under-tested fixture instead:

```sh
./zig-out/bin/zig-mutate run sample_gap src --html sample_gap-report.html
```

Pre-generated copies of both are checked in under [`examples/`](examples/) —
[`examples/sample-report.html`](examples/sample-report.html) (100%, all green) and
[`examples/sample_gap-report.html`](examples/sample_gap-report.html) (survivors in red).

The HTML report is an interactive single-page view (inspired by Stryker's), dark-themed
and self-contained — no external assets, so you can commit it or upload it as a CI
artifact:

- **File navigator** sidebar — switch between every tested file; each shows its score, a
  progress bar, and a survivor count.
- **Source view with inline markers** — a colored dot (●) sits at the *exact column*
  where each mutation happens, not just the line, so you can see precisely what was
  changed. Color = result (green killed, red survived, yellow timeout, grey no-compile);
  multiple mutants at one spot merge into a single marker tinted by the worst result.
- **Click a marker** to pop up every mutation at that point — its operator, the
  `original → replacement` diff, and whether it was killed or survived.

### Exit codes

`0` = gate passed, `1` = gate failed (survivors, or score below `--fail-under`).
Other non-zero = an error (e.g. the baseline test suite isn't green).

### Other subcommands

```sh
zig-mutate <file.zig>                       # list candidate mutants (no build)
zig-mutate <file.zig> --apply N --out PATH  # write mutant #N to PATH (for inspection)
```

---

## Configuration

Drop a `.zig-mutate.zon` in your project directory (or pass `--config PATH`). All fields
are optional; CLI flags win. See [`.zig-mutate.example.zon`](.zig-mutate.example.zon).

```zig
.{
    .workers = 0,            // 0 = auto (CPU count)
    .timeout_factor = 5,     // per-mutant timeout = baseline × this
    .fail_under = 80.0,      // CI gate on score%; omit to gate on any survivor

    // Skip files (globs relative to project dir; `*` is wildcard).
    .exclude = .{ "src/generated/*", "*.gen.zig" },

    // Equivalent mutants — compile + pass but are semantically identical to the
    // original. Mark them to exclude from the run and the score.
    .suppress = .{
        .{ .file = "src/math.zig", .line = 42, .operator = "arith:+ -> -" },
    },
}
```

**Equivalent mutants** are an industry-wide unsolved problem (they can't be detected
automatically in general), so zig-mutate lets you suppress them by exact
`(file, line, operator)` — copy the values straight from the report.

---

## CI integration (GitHub Actions)

```yaml
jobs:
  mutation:
    runs-on: ubuntu-latest
    steps:
      - uses: actions/checkout@v4
      - uses: mlugg/setup-zig@v1
        with: { version: 0.16.0 }
      - run: zig build               # build zig-mutate
      - run: |
          ./zig-out/bin/zig-mutate run . src \
            --github --json mutation.json --fail-under 75
```

`--github` prints `::warning file=…,line=…::` annotations (surfaced inline on the PR) to
stdout; `--fail-under` fails the job if the score drops too low; `--json` produces an
artifact. The human-readable report goes to stderr, so it never corrupts the annotations.

---

## Operators

| Tier | Operator | Example |
|---|---|---|
| 1 | Arithmetic | `a + b` → `a - b` |
| 1 | Relational | `x < y` → `x <= y`, `x > y` |
| 1 | Logical | `a and b` → `a or b` |
| 1 | Boolean literal | `true` → `false` |
| 2 | Condition negation | `if (c)` → `if (!(c))` |
| 2 | Return-value replacement | body → `{ return <default>; }` (bool/int/optional/error) |
| 2 | Call-statement deletion | `log(x);` → *(removed)* |

Return-value replacement emits `_ = param;` discards (Zig errors on unused params) and is
skipped for types without a sound literal (pointers, structs, slices). See
[`design/mutation-operators.md`](design/mutation-operators.md) for the full catalog and rationale.

---

## Development

```sh
zig build test     # unit tests (mutate, report, config, root)
zig build mutate   # dogfood: mutation-test the bundled sample/ project
```

`sample/` is a clean, well-tested fixture (100% score); `sample_gap/` has a deliberate
test gap that produces survivors — handy for seeing the tool flag a real problem.

---

## Status & roadmap

Phases 0–5 are complete: spike → MVP → integration → performance (parallelism) →
reporting/CI → packaging. Deferred (need external sources, documented in
[`design/roadmap.md`](design/roadmap.md)):

- **Coverage-guided selection** — only mutate executed lines (needs kcov; fragile on macOS).
- **Changed-lines mode** — only mutate a PR diff (needs git).

Zig is pre-1.0, so `std.zig.Ast` is the main churn risk; all stdlib-AST contact is kept in
`mutate.zig` to localize it.

## License

MIT.
