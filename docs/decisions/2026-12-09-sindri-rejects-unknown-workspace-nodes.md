# Sindri rejects unknown top-level WORKSPACE.kdl nodes

- Status: Accepted
- Date: 2026-12-09

## Context

An automated review of Sindri (issue HM-222) found that `WORKSPACE.kdl`'s loader read the top-level nodes it knew and skipped every other one. A misspelt block (`visibilty { ... }`, `rule_dir "..."`) loaded without a word and its setting never applied, so a visibility policy or a rules source could be lost silently. Nested blocks (`external`, `visibility`, `execution`, plugin stores) already rejected unknown children, and decision [0228](0228-sindri-parser-edge-cases.md) set the direction that Sindri's parsers reject input that would misbuild.

## Decision

A top-level `WORKSPACE.kdl` node other than `workspace`, `rules_dir`, `rules`, `rules_overlay`, `tags`, `plugin`, `affected`, `timeout`, `flaky_attempts`, `visibility`, `execution`, `toolchain` or `external` fails the load. The error names the node, its `WORKSPACE.kdl:line:column` and the accepted names, and says the node is not read and should be removed or corrected. The change is breaking: a workspace that still carries a node an older Sindri read and the current one does not (such as an old top-level `sync` block) stops loading until that node is removed.

## Alternatives rejected

- Keep skipping unknown nodes: a typo keeps disabling a setting without notice, which is the failure the review reported.
- Warn and continue: Sindri has no warning channel for loading, and a warning on every command in CI is easy to ignore; a misspelt `visibility` block would still build with no policy.
- A "did you mean" suggestion: the accepted names fit on one line, so listing them is enough without an edit-distance heuristic.

## Consequences

- Adding a top-level node to `WORKSPACE.kdl` means adding it to the loader's accepted list; an older Sindri then rejects a workspace that uses it, as it would reject any node it cannot honour.
- Downstream workspaces remove obsolete nodes when they update Sindri; the release notes mark the change as breaking.

## Links

- `apps/sindri/src/loader/workspace.zig` (`parseReporting`), `apps/sindri/README.md` ("Usage").
