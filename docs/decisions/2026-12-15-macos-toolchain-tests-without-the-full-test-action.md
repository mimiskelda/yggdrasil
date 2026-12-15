# The macOS toolchain job runs its filtered tests without the full test action

- Status: Accepted
- Date: 2026-12-15
- Supersedes: [0231](0231-macos-toolchain-job-on-main-only.md) (its command, `./sindri run //apps/sindri:test -- <filters>`, and the full test action it builds first)

## Context

The macOS toolchain job ran `./sindri run //apps/sindri:test -- -Dtest-filter=toolchain -Dtest-filter=Sandbox`. `run` first builds the `//apps/sindri:test` action, every Sindri test, and only then re-runs `zig build test` in the workspace with the filters. On a push that changes Sindri the job compiled and ran the whole suite before the 54 tests it exists for: the step took 3.7 to 12 minutes (median 10.3, p90 13.0) against the job's 15-minute budget, on scarce macOS runners (HM-287, found by HM-284). 0231 already named "a filtered test target with no full action" as the way to shorten it.

## Decision

- **`zig_test` takes `flags`.** Options appended to `zig build test`, in the cached action and in the workspace run, as `zig_compile` and `zig_install` already take them.
- **`//apps/sindri:toolchain-test`.** A second `zig_test` of the Sindri package with `hermetic #false` and `flags "-Dtest-filter=toolchain" "-Dtest-filter=Sandbox" "-Dtest-filter=process_group"`: an uncached run target that builds and runs only the filtered tests in the workspace, with the same deps and toolchain options as `:test`. The job and `bun scripts/validate.ts` on darwin run `./sindri run //apps/sindri:toolchain-test`.
- **`process_group` joins the filters.** Without the full action the job no longer ran `engine/process_group.zig` on macOS, whose session, wait and terminal constants differ between Darwin and Linux (`spawn_setsid`, `W_NOWAIT`, `TIOCSCTTY`) and whose tests include the controlling-terminal test of #202. Its 16 tests keep that coverage on macOS: 70 tests instead of 54 (two of each are the anonymous `test {}` blocks that always run).
- **Linux skips it.** `reusable-ci.yaml` (`SKIP_TESTS`) and `validate.ts` exclude `-//apps/sindri:toolchain-test` from `./sindri test //...`: on Linux `:test` already runs those tests, and an uncached run would recompile the test binary on every Sindri change.

## Alternatives rejected

- **A rule mode that runs the `--` re-run without building the action:** a Sindri-wide change to what `run` builds first, for one job; the separate target needs one rule attribute.
- **A cached `zig_test` with the filters:** a cache hit would skip the real toolchain installs and sandbox runs, which 0231 keeps uncached on purpose.
- **Keeping only the two original filters:** the job would stop running the Darwin-specific process-group code it used to cover through the full action.
- **Running the rest of the full suite on macOS elsewhere:** outside this change; the Linux jobs keep the full suite, and macOS gets the tests that exercise its platform code.

## Consequences

- A Sindri-touching push to main no longer compiles and runs about 900 tests on macOS before the filtered ones; it is first measured on the first such push after the merge.
- The rest of Sindri's suite no longer runs on macOS in CI. A Darwin-only path outside the three filters is caught only if its tests are named into them.
- A new test that needs macOS coverage goes into a file or name the filters select, or the filters grow.

## Links

- HM-287, HM-284; [0231](0231-macos-toolchain-job-on-main-only.md).
- `apps/sindri/BUILD.kdl`, `libs/zig/build-rules/zig_test.zig`, `.github/workflows/reusable-macos-toolchains.yaml`, `.github/workflows/reusable-ci.yaml`, `scripts/validate.ts`.
