# Sindri names each label's failure log injectively

- Status: Accepted
- Date: 2026-12-07
- Supersedes: [0103-sindri-flaky-test-attempts](0103-sindri-flaky-test-attempts.md) (the `<test>_run.attempt-<n>.log` name), [2026-12-07-sindri-bound-run-step-and-ci-report-memory](2026-12-07-sindri-bound-run-step-and-ci-report-memory.md) (the `<test>_run.log` name)

## Context

A failed action's full report goes to `.sindri/logs/<name>.log`, and a failed run step's output to the same directory under its test's label with `#run` appended. `failure_report.logFileName` turned every run of characters other than letters, digits, `-` and `.` into one `_`, so labels that differ only in separators shared a file: `//a:b_c#0` and `//a_b:c#0` both wrote `a_b_c_0.log` (hoddmimir issue 1062). When both failed in one run, the second overwrote the first's log. Since [2026-12-07-sindri-bound-run-step-and-ci-report-memory](2026-12-07-sindri-bound-run-step-and-ci-report-memory.md) the `--ci` report and a large failed run step's output are streamed from those files when Sindri prints, so the first failure's printed report showed the second's output.

## Decision

The log name is an injective, readable encoding of the label, then `.log` (or `.attempt-<n>.log` for a failed attempt):

- A leading `//` is dropped; a leading `@` (an external repository) is kept; any other label starts with `%%`, and the label `//` alone is `%`.
- Lowercase letters, digits and `-` are kept. `/` becomes `_`, `:` becomes `+` and `#` becomes `=`.
- Every other byte, uppercase letters, `_` and `.` included, becomes `%` and two uppercase hex digits.

So `//apps/c:out#0` logs to `apps_c+out=0.log`, its run step to `apps_c+out=run.log`, `@tools//bin:zig-cc#12` to `@tools__bin+zig-cc=12.log`, and `//a:b_c#0` and `//a_b:c#0` to `a+b%5Fc=0.log` and `a%5Fb+c=0.log`. Each kept character and each replacement stands for one byte and no replacement is the start of another, so the encoding can be decoded and two labels never share a name. The name never contains a `.` before its suffix, so a label cannot collide with another's attempt log, and never starts with `.`. Escaping uppercase letters keeps names distinct on case-insensitive file systems (the macOS default), where `//a:X` and `//a:x` would otherwise share a file. Every character used is one `writeShellQuoted` leaves unquoted, so printed paths can be pasted into a shell.

## Alternatives rejected

- A hash of the label as the name: unique, but a user can no longer find a target's log by looking at `.sindri/logs/`.
- The old name with a short hash appended: readable and unique in practice, but not injective, and two names per target pattern to explain.
- Keep `:` and `#` literally: `:` separates entries in `PATH`-like lists and confuses `scp` and `make`, and `#` starts a shell comment after a space.
- Map `:` or `#` to `.`: a label could then end in `.attempt-<n>` and collide with another label's attempt log.
- Give each retained report its own temporary file: fixes the `--ci` report but leaves the user-facing logs overwriting each other.

## Consequences

- Log file names change for every target; the documented paths in `apps/sindri/README.md` change with them. Old logs under the old names are left in `.sindri/logs/` until the directory is cleaned.
- Names with uppercase letters, `_` or `.` are longer and less readable (`%5F`, `%2E`). Labels long enough to exceed the file system's 255-byte name limit fail to log, as before, and fall back to the in-memory report.

## Links

- hoddmimir issue 1062; decisions [0103](0103-sindri-flaky-test-attempts.md) and [2026-12-07-sindri-bound-run-step-and-ci-report-memory](2026-12-07-sindri-bound-run-step-and-ci-report-memory.md).
- `apps/sindri/src/engine/failure_report.zig` (`logFileName`), `apps/sindri/src/engine/keep_going_e2e_test.zig`.
- `apps/sindri/README.md`, "sindri test", "Flaky tests" and "Failed actions".
