# 0160. No code comments, held by a ratchet

- Status: Accepted; uncounted comments and scanned files superseded by 0211
- Date: 2026-12-04

## Context

`AGENTS.md` allowed a comment "only for a constraint or a non-obvious reason the code cannot express". In practice the source held about 18,200 comment lines in 1,119 files (TypeScript, Zig, Roc, Rust, Lua). They fall into four kinds: a tautology that repeats the code, an excuse that lets a hacky implementation stand, a stale note about code that has changed, and a decision record. Only the last is worth keeping, and a source file is the wrong home for it: nothing checks it, and it is not found from `docs/decisions/`.

## Decision

- **Source files hold no comments.** A tautology or stale comment is deleted. An excuse is deleted and an issue is filed to fix the implementation. A decision moves to a record here, or to the README that already covers it.
- **Three kinds of comment are not counted**, because tools or the license read them, not people: a shebang, the license header (`Copyright <year> ...`, `Licensed under ...`), and tool directives (`eslint-disable*`, `oxlint-disable*`, `@ts-expect-error`, `@ts-ignore`, `@ts-nocheck`, `/// <reference`, `zig fmt: on|off`). Doc comments (`/** */`, `///`, `//!`, `##`) are comments and are counted.
- **A ratchet, not a ban in one step.** `scripts/comment-baseline.json` records, per file, how many lines hold a comment. `bun scripts/comment-ratchet.ts` fails when a file has more than its baseline (a file the baseline does not list allows none) and when it has fewer (run `--update`, which lowers entries and never raises one). A moved file takes its old allowance with it on `--update`.
- **Where it runs.** `scripts/validate.ts` runs it as its own step on every run, and `//:test-comments` runs it under `./sindri test //...` (the backstop and release runs).
- **The scanner** (`scripts/comments.ts`) is a hand-written lexer per language that skips strings, templates and regular expressions. It covers `.ts`, `.tsx`, `.mjs`, `.zig`, `.roc`, `.rs` and `.lua` files that git tracks, outside `gen/`.
- **The pass is repeatable.** The `/delete-comment` skill (`.claude/skills/delete-comment/SKILL.md`) classifies and removes the comments under one path. The first pass covered `scripts/`.

## Alternatives rejected

- A lint rule in `bunfig.toml`: Bun's linter has no rule that bans comments, and it reads only JavaScript and TypeScript; half the comment lines are in Zig.
- Deleting every comment in one pull request: each comment has to be read to tell a decision from a tautology, and 15,800 comments cannot be read with care in one change.
- A single repository-wide total as the ratchet: a new comment in one file could hide behind a deletion in another.
- A new build rule that declares `WorkspaceInfo`, so `--affected` always selects the check: it changes `libs/roc/build-rules`, which needs a release and a benchmark run. The step in `validate.ts` reaches the same gate.
- Keeping doc comments on exported functions: the same four kinds occur there, and most restate the signature.

## Consequences

- The count can only fall. About 17,900 comment lines remain after the first pass, and deleting them all removes about 17,900 lines.
- JSON, KDL, YAML, TOML, shell and Markdown files are not scanned.
- A JSX comment (`{/* ... */}`) leaves `{}` behind when `--strip` removes it; remove that by hand.
- The scanner decides "regular expression or division" from the token before a `/`. It was checked against Bun's transpiler on every tracked JavaScript and TypeScript file: blanking the comments it finds changes no file's output.

## Links

- `scripts/comments.ts`, `scripts/comment-ratchet.ts`, `scripts/comment-baseline.json`
- [0086](0086-local-checks-gate-merges.md) (the local suite)
- Issues #863 and #864: the excuses the first pass found in `scripts/`
