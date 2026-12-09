# Inputs name source files; no catch-all globs

- Status: Accepted
- Date: 2026-12-08
- Supersedes: [0148-sindri-rules-from-a-pinned-archive](0148-sindri-rules-from-a-pinned-archive.md) (the `README.md` entry of the archive layout)

## Context

Several targets took a whole directory (`glob "libs/roc/build-rules/**"`, `.github/actions/**`, `libs/zig/sindri-rule/**`), and `WORKSPACE.kdl`'s `affected` global inputs listed `apps/sindri/**`, `libs/zig/kdl/**` and `libs/zig/curl/**`. Each matched files its target never uses, so an edit to any of them reran the target, and an edit under `apps/sindri` reran every target. The rules archive also packed, and hashed, a file the rules never read.

## Decision

- A target's inputs are the source files it uses, named by what they are: its sources by type (`*.zig`, `*.roc`, `*.ts`, ...), its own test files, its fixtures directory, and each data file it reads by name. A glob over a directory with no type is not an input.
- The `affected` global inputs follow the same rule: the source files and build files Sindri is built from.
- The rules archive packs the files the archive is for (rules, platform, Zig rule library sources, rule scripts) and its content hash covers exactly those, so the hash still names the archive's bytes.

## Alternatives rejected

- **Keep catch-all globs and add exclude lists:** every new kind of unrelated file needs another exclusion; the list describes what a target does not use instead of what it does.
- **Keep a file in the archive but out of its hash:** two archives with one name could differ.

## Consequences

- A test that reads an unlisted file fails in its sandbox; the fix is to list that file.
- A new source type or data file a target reads must be added to its `srcs`; a new file Sindri's binary is built from must be added to the global inputs.
- The archive hash changes once when this lands.
- Sindri's built-in rules-dir global input `sindri-rule/**` is still a directory glob; narrowing it to the library's sources is an engine change left to a follow-up.

## Links

- `BUILD.kdl`, `WORKSPACE.kdl`, `libs/roc/build-rules/rules-archive.ts`; [0225](0225-sindri-affected-rules-dir-global-inputs.md).
