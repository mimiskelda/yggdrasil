# 0199. Sindri reporting details: failure report tails, log names and quoting, stream ownership, event buffers, the diagnostic, trace locking and the profile version

- Status: Accepted
- Date: 2026-12-04

## Context

The comments in Sindri's progress, report, profile, trace and diagnostic files (`apps/sindri/src/engine/progress.zig`, `failure_report.zig`, `test_report.zig`, `profile.zig`, `events.zig`, `trace.zig`, `diagnostic.zig`) were removed under [0160](0160-no-code-comments.md) (#896). Most of what they said is already in [0105](0105-sindri-live-progress-tree.md), [0107](0107-sindri-remote-execution-stages.md), [0111](0111-sindri-zig-progress-pipe-handoff.md), [0101](0101-sindri-test-command.md), [0103](0103-sindri-flaky-test-attempts.md), [0134](0134-sindri-spool-action-streams.md), [0159](0159-sindri-execution-platforms.md) and `apps/sindri/README.md` ("Progress", "Failed actions", "Profiling", "Tracing"). This record keeps the details that were written nowhere else.

## Decision

- **Failure report tails.** A stream's shown tail is its last 40 lines, then cut to the byte cap at a line start when one lies in range, otherwise at the cap moved forward past any UTF-8 continuation bytes, so a cut never lands inside a character. A trailing newline ends the last line; it does not start an empty one.
- **Log file names.** An action's log name keeps the label's letters, digits, `-` and `.`, and puts one `_` between two kept runs that other characters separated; leading and trailing runs of other characters are dropped (`//apps/c:out#0` is `apps_c_out_0.log`). A name that would be empty or start with `.` gets a leading `_`, so a log is never hidden or parent-relative.
- **The command line** in a report is written so a POSIX shell reads each argument back as one word: an argument of only letters, digits and `_@%+=:,./-` is written as is, anything else in single quotes with `'` written as `'\''`.
- **`ActionFailure.recordStreams` takes ownership** of both streams (bytes from its allocator or open files) and replaces anything recorded before; `record` stores copies.
- **The log is best effort.** Failing to write `.sindri/logs/` still prints the report.
- **`Diagnostic.set` formats the new message before freeing the old one**, so a caller can wrap the current message with more context. When formatting fails to allocate, the previous message stays.
- **Event buffers.** An `ActionEvent`'s `label` and `worker` are valid only during the listener's call (the remote executor reuses the decoded message's buffer), so a listener that keeps them copies them before returning.
- **Trace locking.** `Trace` has no lock of its own: worker threads record while holding the scheduler's state mutex, and the main thread records nothing while they do. Recording never fails the build; a span that cannot be allocated is counted in `dropped_events`. Worker threads are named `worker <n>` in the order of their first span.
- **The profile JSON `version`** goes up when a field is renamed or removed.
- **Peak RSS** is `getrusage`'s `maxrss`, which Darwin reports in bytes and Linux and the BSDs in kibibytes; Sindri reports bytes, and 0 where it is not supported.
- **Progress line names.** An action's line is sized for ` attempt 100/100 99h59m` plus ` (<worker>)`; a longer label is cut so that suffix always shows.
- **Dependency status in `sindri test`.** A test whose dependencies include a failed or skipped one is skipped; it is incompatible only when one is incompatible and none failed.
- **The test cone.** `sindri test` keeps the actions of its tests and every target they depend on, transitively, renumbering `depends_on`. An action depends only on actions of its own target and the targets it depends on, so a set closed under dependencies keeps every dependency.

## Alternatives rejected

- Rationale not recorded.

## Consequences

- The details above now live here instead of beside the code; tests in the same files check the tail cut, log names, quoting and the profile and trace output.

## Links

- #896, #882; decisions [0160](0160-no-code-comments.md), [0105](0105-sindri-live-progress-tree.md), [0111](0111-sindri-zig-progress-pipe-handoff.md), [0134](0134-sindri-spool-action-streams.md).
- `apps/sindri/src/engine/failure_report.zig`, `diagnostic.zig`, `trace.zig`, `profile.zig`, `progress.zig`, `test_report.zig`.
