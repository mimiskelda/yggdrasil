# Sindri bounds the memory of `sindri test` run-step output and of the `--ci` failure report

- Status: Accepted
- Date: 2026-12-07

## Context

[0134](0134-sindri-spool-action-streams.md) spools a running action's streams to disk past 64 KiB, but left two places that held a whole stream in memory (hoddmimir issue 694). First, `sindri test` captured each run step's output through `process_group.run`, then copied stdout and stderr into one buffer that every failed test kept until the end of the run. Second, under `--ci` the untruncated failure report was rendered into the `Diagnostic`, once per failed action; with `--keep-going` (always on for `sindri test`) every report was held until printed. Measured before this change (ReleaseFast, macOS, peak memory footprint), a test whose run step printed 300 MiB peaked at 607 MiB, and a failing action printing 300 MiB under `--ci` (`sindri build --ci -k`, or `sindri test --ci`) at 1288 MiB.

## Decision

- **Run steps spool like actions.** `sindri test` runs each run step through `process_group.runCaptured` with a spool in `.sindri/run/` (unlinked at once, as in 0134). Output that fits in 64 KiB per stream stays in memory, exactly as before.
- **A large failed output is saved, not held.** When a failed run step's output was spooled, Sindri writes it (stdout, then stderr, as before) to `.sindri/logs/<test>_run.log` and keeps only the path and length; the failure log streams it from there when it prints. A failed attempt's log (`<test>_run.attempt-<n>.log`) is streamed from the spool too. If the log cannot be written, the output is read into memory as before rather than lost.
- **The `--ci` report is included by reference.** The full report is already streamed into `.sindri/logs/<label>.log`. Under `--ci` the `Diagnostic` now holds an include marker for that file instead of its content, and the CLI streams the file in place of the marker when it prints the error. The printed text is unchanged. The marker is a NUL byte, a per-process random key, the path and a NUL byte, so output that an action prints into a truncated report cannot forge one and make Sindri print another file. Without a log (no workspace root, or the write failed) the report is rendered in memory as before.

## Alternatives rejected

- Keep each failed test's spooled stream open until the summary prints: every failed test with large output would hold up to two descriptors until the end, and a run with many such failures could exhaust the descriptor limit.
- Print only a tail of a large failed run step's output and point at the log: output a user needs disappears from the terminal and CI logs, a behaviour change nobody asked for (0134 rejected caps for the same reason).
- Print the `--ci` report to stderr when the action fails, outside the `Diagnostic`: it would change the order of the output and need the output lock that the action-output replay owns.
- Give the `Diagnostic` structured parts (text or file) instead of a marker: every place that wraps a message (`"... {s}"` with the old message, the keep-going join and summary) would have to change, for the same result.

## Consequences

- Peak memory no longer grows with output: 3.8 MiB for the 300 MiB run step and 4.2 MiB for the 300 MiB `--ci` action (3.9 and 4.2 MiB at 50 MiB), against 607 and 1288 MiB before. The bytes printed to stderr are identical to before.
- `sindri run` does not capture output; `RunOptions.capture_output` on `sindri run` targets (used by tests of the engine) still keeps it in memory.
- Every printer of a `Diagnostic` that may hold an action's failure report must use `diagnostic.writeMessage`; the CLI's error paths do.
- A failed test with large output leaves `.sindri/logs/<test>_run.log`, overwritten when it fails again, as action logs are.

## Links

- hoddmimir issue 694; decision [0134](0134-sindri-spool-action-streams.md).
- `apps/sindri/src/engine/pipeline.zig` (`runTests`, `keepRunOutput`), `apps/sindri/src/engine/test_report.zig` (`Output`), `apps/sindri/src/engine/diagnostic.zig` (`writeInclude`, `writeMessage`), `apps/sindri/src/engine/failure_report.zig` (`persist`).
- `apps/sindri/README.md`, "sindri test" and "Failed actions".
