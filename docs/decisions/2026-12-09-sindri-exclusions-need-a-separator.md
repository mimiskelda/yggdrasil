# A `-pattern` exclusion needs a separator; `-j<N>` sets the job count

- Status: Accepted
- Date: 2026-12-09
- Supersedes: [0207](0207-sindri-cli-depset-bench-and-build-details.md) (item 1, exclusion patterns and short flags)

## Context

Decision 0207 read any argument of three or more characters that starts with `-` and then a path segment as an exclusion. A relative single-segment pattern (`foo`, meaning `//<cwd>/foo:foo`) is a valid pattern, so `-j4`, `-ci`, `-help`, `-dry-run` and any other single-dash typo of a long flag became an exclusion. That exclusion matched nothing and an exclusion that matches nothing is not an error, so `sindri build //... -j4 -ci` succeeded and ignored both arguments (found by an automated review of Sindri, tracker issue HM-221).

## Decision

- A single-dash argument is an exclusion only when what follows the `-` starts a pattern and contains a `/`, `:` or `*`, or is `...`, with no `=` before that separator (so `-affected=origin/main` is a flag typo, not a pattern): `-//a:b`, `-:t`, `-sub/...`, `-sub:t`, `-*/x`, `-...`. Any other single-dash word is an unknown flag; a bare word such as `-foo` fails with a message that names `--exclude foo` as the way to exclude that package.
- A single-segment relative package is excluded with `--exclude foo` or `-foo:foo`.
- `-j<N>` (digits only, for example `-j4`) is read as `--jobs <N>`, as make and ninja read it. `-j <N>` and `--jobs <N>` are unchanged.

## Alternatives rejected

- Make an exclusion that matches nothing an error: it would break selections that exclude something only some checkouts have, and it would still turn `-j4` into an error about a missing package instead of a flag.
- Keep `-foo` and reject only words that look like known flags: every new flag would have to be added to a list, and an unlisted typo would still exclude nothing.

## Consequences

- A single-dash typo of a flag fails with an unknown-flag error.
- `-foo` no longer excludes the relative package `foo`; nothing in this repository used that form.

## Links

- `apps/sindri/src/cli/main.zig` (`isExclusionPattern`, `parseShortJobs`), `apps/sindri/README.md` ("Patterns").
