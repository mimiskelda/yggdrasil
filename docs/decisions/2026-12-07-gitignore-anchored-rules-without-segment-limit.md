# Sindri matches anchored gitignore rules at any depth

- Status: Accepted
- Date: 2026-12-07

## Context

Sindri's `.gitignore` matcher (`apps/sindri/src/loader/gitignore.zig`) split an anchored rule (one containing `/`) and the path into fixed buffers of 64 and 256 segments. A longer rule or a deeper path made the rule not match, so a path it ignored counted as not ignored, and a negation it should apply was skipped: a silent wrong answer (hoddmimir issue 1063). `glob_match.zig` had the same limit and dropped it in pull request 28.

## Decision

The matcher walks the rule and the path in place, one `/`-separated segment at a time, with no buffer, no bound and no recursion. Like `matchSegment` within a segment, it remembers only the last non-trailing `**` and, on a mismatch, lets that `**` take one more path segment and retries the rest of the rule; a trailing `**` still needs at least one segment. The old recursion at each `**` was bounded by the 64-segment buffer; without it, a rule of many `**` segments would have overflowed the stack. Its answers are otherwise unchanged; the new tests' cases were checked against `git check-ignore --no-index` (on paths whose parent directories the rule does not match, since git also reports a path under an ignored directory, which Sindri prunes while walking).

## Alternatives rejected

- **Keep a bound and fail when it is exceeded:** a gitignore rule or path that git handles would then stop the load, and no bound is needed once nothing is buffered.
- **Keep the recursion at `**`, now unbounded:** a `.gitignore` line of many `**/` segments overflows the stack and crashes Sindri (found in review).
- **Reuse `glob_match.match`:** its semantics differ (it skips empty segments, `a/**` matches `a`, its segment matcher has no character classes or escapes). Making gitignore matching linear time is hoddmimir issue 677.

## Consequences

- An anchored rule matches at any depth, with constant stack. The tests "anchored rules match beyond 64 pattern and 256 path segments" and "many double-star segments match without deep recursion" pin it for the linear-time rework.
- Matching an anchored rule takes at most time proportional to the rule's segments times the path's, instead of exponential time in the number of `**` segments.

## Links

- hoddmimir issues 1063 and 677
- `apps/sindri/src/loader/gitignore.zig`, `apps/sindri/src/loader/glob_match.zig`
