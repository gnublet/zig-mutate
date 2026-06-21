# zig-mutate — Design Overview

A mutation testing tool for Zig: it measures **test-suite quality**, not just coverage.
Coverage tells you a line *ran*; mutation testing tells you whether your tests would
actually *catch a bug* on that line.

## How it works (one paragraph)

`zig-mutate` parses your Zig source, generates small semantically-meaningful changes
("mutants") — e.g. flipping `+` to `-`, `<` to `<=`, `true` to `false`, or replacing a
function body with a default return — recompiles each mutant, and runs your test suite
against it. If a test fails, the mutant is **killed** (good — your tests caught the bug).
If every test still passes, the mutant **survived** (a gap in your tests). The
**mutation score** is `killed / (total − uncompilable − equivalent)`.

## Market analysis: is there a need?

**The gap is real.** As of mid-2026 there is no dedicated mutation testing tool for Zig.
The adjacent tools cover different things:

- Property testing — proptest.zig, zigthesis
- Metamorphic testing — marble
- General test framework — zig-test-framework
- Coverage — kcov, callgrind/grindcov

None measure test-suite quality. Mature ecosystems all converged on mutation testing
(PIT/Java, Stryker/JS, **cargo-mutants**/Rust, mutmut/Python). Zig has the gap unfilled.

**The need is genuine but niche.**

- **For it:** Zig targets systems/embedded/crypto/allocator code — the highest-value
  domain for mutation testing. Built-in `test {}` blocks make test suites unusually
  common, so there's something to mutate against.
- **Against it:** Small pre-1.0 community; mutation testing is compute-heavy, which bites
  harder amid build/API churn.

Honest framing: a fill-a-gap / research / portfolio project, not a large commercial
market. But the technical case for building it **in Zig** is unusually strong.

## Why Zig makes this especially feasible

The decisive enabler: Zig ships its **tokenizer, parser (`std.zig.Ast`), and renderer
(`Ast.render`) in the standard library**. We can parse Zig → mutate → emit valid Zig in
**pure Zig with zero external dependencies**. Two extra wins:

- **Tokens carry byte offsets**, so simple operator swaps are a *byte-span splice* on a
  copy of the source — no reparse/reformat, original formatting preserved, clean diffs.
- **Debug-mode safety checks** (integer overflow → panic, bounds checks) kill many
  arithmetic / off-by-one mutants for free, even without an explicit assertion.

## Document map

- [architecture.md](architecture.md) — pipeline, components, mutation strategy
- [mutation-operators.md](mutation-operators.md) — the operator catalog and skip rules
- [roadmap.md](roadmap.md) — phased plan, exit criteria, risks

## Prior art we model on

**cargo-mutants** (Rust) is the closest analogue: same language tier, AST-via-stdlib
approach, proven UX. Its backbone — **return-value replacement + coverage-guided
selection** — is what makes it both useful and fast, and it maps cleanly onto Zig.
