# 0205. Sindri loader details: attempt cap, toolchain names, the `package` block and attribute order, `declared_providers` text, visibility defaults, `select` branches, pattern paths, arena-backed parsers

- Status: Accepted
- Date: 2026-12-04

## Context

The code comments of `apps/sindri/src/loader/` recorded several choices that neither `apps/sindri/README.md` nor an earlier record ([0030](0030-sindri-action-timeouts.md), [0058](0058-sindri-glob-excludes.md), [0079](0079-sindri-sync-skips-git-ignored-files.md), [0103](0103-sindri-flaky-test-attempts.md), [0109](0109-sindri-rule-declared-providers.md), [0114](0114-sindri-built-in-behaviours.md), [0121](0121-sindri-retire-behavioural-tags.md), [0133](0133-sindri-affected-deleted-glob-match.md), [0148](0148-sindri-rules-from-a-pinned-archive.md), [0159](0159-sindri-execution-platforms.md)) states. Decision [0160](0160-no-code-comments.md) removes code comments, so they are written down here.

## Decision

1. **Attempt cap** (`attempts.zig`). A `flaky_attempts` count is at most 100, so a typo cannot rerun a failing test without end.
2. **Toolchain names** (`workspace.zig`). A toolchain name is `[a-z][a-z0-9_]*` because it becomes an exec-root directory and a `SINDRI_TOOLCHAIN_<NAME>` variable.
3. **The `package` block** (`build_file.zig`). A top-level `package` node with no argument is the file's default block; a `package` node with one argument is an ordinary rule invocation, since rule nodes always have exactly one. The block may appear anywhere in the file, at most once, and holds only `tags` and `sync` children. A target's `tags` children take literal string arguments only, and a `tags=` property is rejected, so tags never reach `attrs`. A `runs_on { select { ... } }` branch's properties are its conditions, not part of the value. Scalar properties on a target node become attributes, except `timeout=`, `flaky_attempts=` and `runs_on=` (rejected; those are children) and `tags=` (rejected). `srcs` and `deps` keep their written order (each glob's matches sorted), and `attrs` are sorted by key so the target's JSON is deterministic.
4. **Reading `declared_providers` as text** (`rule_decl.zig`). The list must start a line (`declared_providers = [`); an indented definition is a local binding, not the rule's declaration. It may span lines, as `roc format` writes long lists, and holds only string literals without escapes, separated by commas and whitespace.
5. **Reading `protocol_version` as text** (`rule_protocol.zig`). A line that starts with the name but is not an assignment (the `protocol_version : U32` annotation) is skipped.
6. **Visibility defaults** (`workspace.zig`). A dependency within one package is always allowed; without a `visibility` block every dependency is allowed; otherwise at least one `allow_deps` rule must match both packages. An `allow_deps` rule takes every `to=` property and the positional strings that follow it.
7. **`select` branches** (`select.zig`). A branch is `os=".." arch=".." feature=".." <value>`, the same conditions after `when`, or `default <value>`. The one matching non-default branch wins, else `default`; two matching branches, or two `default` branches, are ambiguous.
8. **The current package of a relative pattern** (`pattern.zig`). It is computed from the working directory by lexical path math: `.` and `..` segments and repeated or trailing slashes are normalized, symlinks are not resolved, and a directory outside the workspace has none.
9. **Arena-backed parsers.** `gitignore.parse`, `rule_decl.parse` and `pattern.parse` take an arena: they return a list's items rather than an owned slice, and a `Pattern` has no `deinit` (an error leaves what was allocated to the arena). The parsed gitignore rules borrow from the `.gitignore` source and its directory, so both must outlive matching.
10. **Tag derivation** (`target_tags.zig`). A derive template's `{placeholder}` must name a declared key, which may be declared after the `derive`; derived tags are validated like written ones, and a template matches a package as deep as or deeper than itself.

## Alternatives rejected

- None recorded.

## Consequences

- A typo in `flaky_attempts` fails the load instead of rerunning a test hundreds of times.
- A rule's `declared_providers` list cannot be computed or built from constants; it must be a literal at the start of a line.

## Links

- `apps/sindri/src/loader/`, issue #902, epic #882.
