# Sindri matches anchored gitignore rules at any depth

- Status: Accepted
- Date: 2026-12-07

## Context

Sindri's `.gitignore` matcher (`apps/sindri/src/loader/gitignore.zig`) split an anchored rule (one containing `/`) and the path into fixed buffers of 64 and 256 segments. A longer rule or a deeper path made the rule not match, so a path it ignored counted as not ignored, and a negation it should apply was skipped: a silent wrong answer (hoddmimir issue 1063). `glob_match.zig` had the same limit and dropped it in pull request 28.

## Decision

The matcher walks the rule and the path in place, one `/`-separated segment at a time, with no buffer and no bound. It recurses only at a `**` segment, as before, so the stack grows with the number of `**` segments in the rule, not with the path's depth. Its answers are otherwise unchanged; the new test's cases were checked against `git check-ignore --no-index`.

## Alternatives rejected

- **Keep a bound and fail when it is exceeded:** a gitignore rule or path that git handles would then stop the load, and no bound is needed once nothing is buffered.
- **Reuse `glob_match.match`, which is linear:** its semantics differ (it skips empty segments, `a/**` matches `a`, its segment matcher has no character classes or escapes). Making gitignore matching linear is hoddmimir issue 677; this change leaves its time complexity as it was.

## Consequences

- An anchored rule matches at any depth, and the test "anchored rules match beyond 64 pattern and 256 path segments" pins it for the linear rework.
- Matching time is unchanged: still backtracking at each `**`.

## Links

- hoddmimir issues 1063 and 677
- `apps/sindri/src/loader/gitignore.zig`, `apps/sindri/src/loader/glob_match.zig`
