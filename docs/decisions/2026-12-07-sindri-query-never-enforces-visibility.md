# Sindri query never enforces visibility; affected notes and empty-selection messages go to stderr

- Status: Accepted
- Date: 2026-12-07

## Context

hoddmimir issue 1107 (split from the drift audit in hoddmimir issue 687) found three places where `sindri` commands disagreed with each other:

1. `sindri query` enforced the `visibility` block in some forms and not others. A selector query with `--output=graph` failed on a violation, `--output=dot` did not; expression queries never did; with `--affected` (selector or `affected()` in an expression) the graph that selection loads to narrow the targets was checked, so every output failed. [0099](0099-sindri-query-expressions.md) already chose not to enforce visibility in expression queries.
2. Selector queries printed the `--affected` notes (`note: --affected: bun.lock: ...`) on stderr; expression queries dropped them.
3. `build` wrote "no targets selected; nothing to build" to stdout; `run`, `check` and `test` wrote theirs to stderr.

The owner delegated the choices to the orchestrator; this record lets him revisit them.

## Decision

1. `sindri query` never fails on a visibility violation: for every output (`label`, `json`, `graph`, `dot`), for selectors and expressions, and with `--affected`. Selection takes a `check_visibility` flag (default on); query turns it off, so the graph `--affected` preloads is loaded once, unchecked, and reused for the output. `build`, `run`, `check` and `test` keep enforcing visibility, including on that preloaded graph. A violation was never reported only by a query: every build-like command loads the same graph with the check.
2. Expression queries print the same `--affected` notes on stderr as selector queries, one set per `affected()` reference.
3. `build` writes its empty-selection message to stderr, like the other commands; the exit code stays 0. stdout is reserved for a command's result.

## Alternatives rejected

- Enforcing visibility in every query form: a single forbidden dependency would make every query that reaches it fail, including the `rdeps` or `--output=graph` one runs to find it ([0099](0099-sindri-query-expressions.md)).
- Keeping the `--affected` preload checked and loading a second, unchecked graph for query output: loads the graph twice for no gain.
- Leaving `build`'s message on stdout: a caller piping `build`'s stdout would read a status line as a result, and the commands would keep disagreeing.

## Consequences

- `sindri query //x --output=graph` and `sindri query --affected ...` now succeed on a graph with a violation where they used to exit 1. Anything that relied on query to detect violations must run `build`, `check` or `test` instead.
- Expression queries with `affected()` add stderr lines; stdout is unchanged.
- `sindri build` with an empty selection prints nothing on stdout.

## Links

- hoddmimir issue 1107; hoddmimir issue 687.
- [0099](0099-sindri-query-expressions.md).
- `apps/sindri/src/cli/main.zig`, `apps/sindri/src/engine/selection.zig`, `apps/sindri/src/engine/query.zig`.
