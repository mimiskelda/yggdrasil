# Sindri test skips a no-op run step after a cache hit

- Status: Accepted
- Date: 2026-12-16

## Context

`sindri test` runs every test's run step, also when the test's action came from the cache (HM-285, found by HM-284). A main run with every action a cache hit spent most of its checks job in run steps: `//libs/zig/kdl:test` 466 s, `//libs/zig/build-rules/zig-tests:test` 467 s, `//apps/sindri:native` 609 s, `native-debug` 502 s (run 48679796659's trace).

The two `zig_test` steps do not compile anything. The cached `zig_test` run step is `[ "$#" -gt 0 ] || exit 0` followed by `zig build test "$@"`, so without `--` arguments it exits at once. The 466 s were spent in the step's set-up or waiting (materializing its inputs, mounting toolchains, spawning a shell), not in `zig build`. On run 49648494254 the same steps took 0 s and 28 s. `:native` and `:native-debug` are different. They are `zig_compile` run targets with no action: their run step is the build, so there is no cached result to replay. They run under `sindri test` because the smoke tests depend on them.

## Decision

- **The rule declares it.** A run spec gains an optional boolean, `stops_without_args`. It means that, given no arguments, the run step does nothing, so its result is its target's actions' result. The rule library sets it with `sr.action.stopsWithoutArgs` from the steps it renders: true only when the first step is `stop_unless_args`. A declaration therefore cannot disagree with the script it describes. The cached `zig_test` (`sr.zig.target`), Bun (`sr.bun.cachedTarget`, when it copies no outputs first) and Buf (`sr.buf.cachedTarget`) rules set it. The engine does not inspect scripts.
- **The engine skips only what the cache proves.** Under `sindri test`, a run step is skipped when all of these hold: its run spec says `stops_without_args`; its target owns at least one action and every one was a cache hit (local or remote), with no failed attempt; no `--` arguments reach the step; and `--always-run` is not given. A cache hit is always a successful result: failures are never stored, and remote entries with a non-zero exit are rejected. The cache key covers the inputs, flags, toolchains and platform. A failed or skipped action blocks the step before this check, as before. The test is reported `PASSED (cached, run step skipped)`, and the build event log gets `run_step_skipped` with the new reason `cached`.
- **Everything else still runs.** A target without an action (`hermetic #false`, such as `:toolchain-test`; `smoke_test`; `run_test`), a miss, a flaky retry, `--` arguments, and `sindri run` and `sindri check` all behave as before. A miss runs the step even though it would stop at once. "Replayed" then always means "from the cache", and a miss already pays for the action.
- **`--always-run`** on `sindri test` runs every run step anyway.
- **No protocol bump.** The field is additive in both directions. An older Sindri ignores the unknown key and runs the step, as today. A newer Sindri reading rules from an older release sees no key and runs the step. Workspaces on the current rules release keep working unchanged, so the rule protocol stays at 5 and the rules change is not breaking. The parity goldens of the affected rules gain the key.

## Alternatives rejected

- **The engine skips every run step of a fully cached test without arguments:** the engine would guess. A `bun` replay that copies outputs into the workspace, a `smoke_test`, or a non-hermetic target would stop doing work that the action does not prove.
- **The engine detects `[ "$#" -gt 0 ] || exit 0` in the script:** this would tie the engine to one rendering of the rule library and is invisible to rule authors.
- **Make the `zig_test` run step a no-op after a hit:** it already is one. Its cost is the set-up around it, which only skipping removes.
- **Skip on a fresh successful action too:** this is equally sound, but the summary could no longer say "cached" for every skipped step. A miss already pays for the action, so the set-up is a small extra cost on top.
- **A rule-protocol bump:** nothing reads the key in a way that an older party could misread.

## Consequences

- A fully cached `sindri test` no longer sets up, materializes or spawns the run steps of cached Zig, Bun and Buf tests.
- `:native` and `:native-debug` are untouched. They still build in the workspace on every `sindri test` that reaches the smoke tests, which is most of a cached main run's time. Changing that means making the host `zig_compile` build a cached action, against [0036](0036-sindri-launcher-compiles-the-release-binary.md), and is filed as its own issue. So is the unexplained stall of the no-op steps in run 48679796659.

## Links

- HM-285, HM-284; [0098](0098-cached-zig-test-actions.md), [0101](0101-sindri-test-command.md), [2026-12-15-macos-toolchain-tests-without-the-full-test-action](2026-12-15-macos-toolchain-tests-without-the-full-test-action.md).
- `apps/sindri/src/engine/pipeline.zig` (`replaysCachedActions`), `libs/zig/sindri-rule/src/action.zig` (`stopsWithoutArgs`), `apps/sindri/src/ir/ir.zig`.
