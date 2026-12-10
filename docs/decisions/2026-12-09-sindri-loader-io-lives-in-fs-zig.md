# Sindri's loader keeps its I/O in fs.zig, and diagnostics do none

- Status: Accepted
- Date: 2026-12-09

## Context

`apps/sindri/README.md` calls `src/loader/` the functional core, and [`2026-12-09-sindri-source-layers`](2026-12-09-sindri-source-layers.md) puts `src/diagnostic/` at the bottom of the layers. An automated review (tracker issue HM-210) found I/O in both, and checking `main` confirmed all four leads:

- `loader/fs.zig` held the workspace file names and pure helpers (`lessThanStr`, `containsStr`, `isCleanRelativePath`, `isBuildFile` and others) beside `findWorkspaceRoot` and `expandGlob`. Of the 21 source modules that imported it, 20 used only the pure part.
- `loader/rule_file.zig` listed a rules directory (`list`, `listAbs`), and only `engine/` called them.
- `loader/build_file.zig` hid globbing behind `GlobExpander`, then defined `DirGlobCtx`, which walks a real directory, in the same file.
- `diagnostic/diagnostic.zig` held a process-global random key, drew it from `io.random`, and opened and read files when it rendered a message (`writeInclude`, `writeMessage`).

## Decision

- The pure part of `loader/fs.zig` moves to `loader/path.zig`, which does no I/O. `loader/fs.zig` is the loader's only I/O module: `findWorkspaceRoot`, `expandGlob` and `DirGlob`, the `GlobExpander` over a package directory (the old `DirGlobCtx`).
- Listing a rules directory moves to `engine/rules_source.zig` (`ruleNames`, `ruleNamesIn`). `loader/rule_file.zig` keeps the pure name rules.
- `writeInclude`, `writeMessage` and their key move to `engine/failure_report.zig`, the only module that writes an include. `diagnostic/diagnostic.zig` keeps the `Diagnostic` text container and `report`, with no I/O and no global state.

## Alternatives rejected

- Moving `DirGlobCtx` and the rule directory listing to `engine/`, as the review suggested: the listing moved there, because only `engine/` lists rules, but `DirGlob` stays beside `expandGlob` in `loader/fs.zig`, so globbing a package directory has one home and `build_file.zig` tests its evaluation with an in-memory file list.
- A `diagnostic/include.zig` beside the container: it would still put file reads and global state in the lowest layer.
- Carrying report includes as structured data on `Diagnostic` instead of an in-band marker: messages wrap earlier messages by formatting them as text, so the marker survives wrapping where a side list would need every wrap to copy it. That is a larger change than this finding.

## Consequences

- A module that needs a workspace file name or a path predicate imports `loader/path.zig` and takes no I/O dependency.
- The include key is still process-global; it now lives in the engine layer, next to the report writer that uses it.

## Links

- Tracker issue HM-210.
- [`2026-12-09-sindri-source-layers`](2026-12-09-sindri-source-layers.md).
