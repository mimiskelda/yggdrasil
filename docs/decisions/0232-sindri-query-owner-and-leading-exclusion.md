# 0232. `owner()` names every owning target; a query exclusion needs a left-hand side

- Status: Accepted
- Date: 2026-12-07

## Context

An audit of Sindri (hoddmimir issue 670) found two query-language edge cases. `owner(file)` resolved its file through the `//pkg:all` wildcard, so it skipped publish and serve targets ([0109](0109-sindri-rule-declared-providers.md): they never match a wildcard), and it joined the path to the cwd package without resolving `.` and `..`, so `owner(./x.c)` or `owner(../y/z.c)` owned nothing. A `-pattern` word that opened a term (`deps(-//a:b)`, `//x + -//a:b`) reached pattern selection alone, which reads an exclusion with no inclusion as "everything but it", so it silently meant `//... - //a:b`.

## Decision

- **`owner(file, ...)` returns every target of the file's package that lists it in `srcs`**, publish and serve targets included: the user names a file, not a wildcard, so the wildcard rule of 0109 does not apply. Its paths are normalized: `.` segments drop, `..` steps up, and a path that leaves the workspace owns nothing.
- **A `-pattern` word where the parser expects a term is a syntax error** naming the exclusion and suggesting `//... -pattern`. Between terms it stays the `except` shorthand. Plain selectors (no expression) keep their behaviour: `sindri query -//a:b` still selects everything but `//a:b`, as `build` does.

## Alternatives rejected

- A leading exclusion as the empty set: as silent as the old reading, with the opposite result.
- A leading exclusion as `//... - pattern`, documented: the same word means "subtract from what is on the left" between terms and "subtract from everything" at the start of a term, so `a + -b` would read as `a + (//... - b)`, not `a - b`.
- A path that leaves the workspace as an error: `owner()` of a file outside any package is already empty, not an error.

## Consequences

- A query that relied on a leading exclusion inside an expression now fails with a message that names the fix.

## Links

- hoddmimir issue 670 (audit 1.26).
- `apps/sindri/src/engine/query.zig`, `apps/sindri/src/engine/query_expr.zig`.
