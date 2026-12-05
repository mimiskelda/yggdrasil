# 0099. Sindri graph queries are an expression language over the selectors

- Status: Accepted
- Date: 2026-12-01

## Context

`sindri query` selected roots by pattern, `--tags`, `--kind` and `--affected` and could not answer graph questions: what depends on a target, why A depends on B, what a target pulls in. Bazel's `query` and Buck2's `uquery` answer them with `deps`, `rdeps`, `somepath`, `allpaths`, `owner`, filters and set operations. BUILD files stay purely declarative (no macros), and the queries must work on the parse-only target graph, as `--affected` does.

## Decision

`sindri query` takes a Bazel-style expression (owner's choice among the options in #501): `deps(x[, depth])`, `rdeps(universe, x[, depth])`, `somepath(a, b)`, `allpaths(a, b)`, `owner(file, ...)`, `kind(glob, x)`, `tags(filter, x)`, `attr(name, glob, x)`, `affected([ref])`, and `+`/`union`, `^`/`intersect`, `-`/`except` (left-associative, one precedence). Atoms are the existing patterns, resolved by the existing selection code. The existing flags stay and filter the expression's result (`--kind` as `kind`, `--tags` as `tags`, `--exclude` as `except`, `--affected` as `^ affected`). An argument with whitespace, a parenthesis, or an operator word turns the arguments into an expression; plain selectors keep their exact old behaviour and cost. A new `--output=dot` prints Graphviz DOT, for expressions and plain selectors.

- `attr` and `kind` match globs (`glob_match`, as `--kind` does), not regular expressions: Sindri has no regex engine, and globs are what every other Sindri filter uses.
- Queries do not enforce the `visibility` block: they describe the declared graph, so `rdeps(//..., x)` must list a dependent a build would reject (this repository has one, `//apps/brokkr/agent:vm-test`). Builds still enforce it.
- The graph is loaded only when a function needs edges or metadata (or for DOT); `owner` loads the file's package (nearest `BUILD.kdl`).
- Evaluation is pure (`query_expr.zig`, `query_graph.zig`, bit sets over label-sorted nodes); `query.zig` is the I/O shell.

## Alternatives rejected

- Flags composed with the existing selectors (`--rdeps-of`, `--deps-of --depth`, `--path-from/--path-to`, `--all-paths`): no nesting (no "deps of the rdeps of X"), no union or intersection of two graph results, and every pair of flags needs an interaction rule (does `--kind` apply before or after `--deps-of`?). It only looks simpler for the single-operator case.
- An expression language that replaces the flags: breaks every existing `--kind`/`--tags`/`--affected` invocation in scripts and CI for no gain, since the flags map onto expression filters exactly.
- Regular expressions for `attr`: would need a regex engine in Sindri for one function.
- Enforcing visibility in queries: one forbidden dep anywhere in the universe would make every `rdeps(//..., x)` fail, which is the question one asks while fixing it.

## Consequences

- Plain selector queries are unchanged, so the existing `query` benchmark scenarios do not move; expression queries pay for one selection per distinct pattern plus one graph load.
- `owner` sees only non-`manual` targets of the file's package (it resolves `//pkg:all`).
- Configured and action-graph queries (`cquery`, `aquery`) remain out of scope.

## Links

- Issue #501; `apps/sindri/README.md`, "Graph queries".
