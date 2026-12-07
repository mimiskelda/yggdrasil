---
name: delete-comment
description: Classify and delete the code comments under a path (tautology, stale, excuse, decision record), file issues for excuses, move decisions to docs/decisions, and tighten the comment ratchet. Use when asked to delete or clean up comments, or to lower the comment baseline.
argument-hint: <path prefix, e.g. libs/ts/tea/>
---

# Delete comments under a path

Decision [0160](../../../docs/decisions/0160-no-code-comments.md) bans code comments and holds the count down with a ratchet. This skill clears one path. Pick a path with at most a few hundred comments, so each one is read. `bun scripts/comment-ratchet.ts --report` shows the totals, and `--report <path>` those of one path.

## Steps

1. List the comments: `bun scripts/comment-ratchet.ts --list <path>` prints `file:line: text` for every counted comment. Shebangs, license headers, tool directives, LuaLS annotations (`---@...`, `--[[@as ...]]`) and the Rust safety comments clippy enforces (a `// SAFETY:` comment on `unsafe` code, a `/// # Safety` doc section) are not listed and stay ([0211](../../../docs/decisions/0211-comment-ratchet-exemptions.md)); neither are generated files (`gen/`, `testdata/golden/`, `testdata/<fixture>/gen/`).
2. Read each comment next to its code and put it in exactly one category:
   - **Tautology**: repeats what the code, a name, a type, a test name or an error message already says.
   - **Stale**: describes code, behaviour or a plan that is no longer there.
   - **Excuse**: explains why a shortcut is acceptable ("deliberately minimal", "good enough for", "stopgap", "for now", a hand-rolled parser or type declaration, an unhandled case).
   - **Decision record**: a non-obvious choice, constraint or rejected alternative that the code cannot show.
3. For each **excuse**, search for an open issue first (`gh issue list --search`). File one only when there is none: title `fix(<scope>): ...`, body with the file, the quoted comment, what the proper implementation is, and "Done when". Attach it to the project that owns the code ([`docs/standing-rules.md`](../../../docs/standing-rules.md), Ownership).
4. For each **decision record**, search `docs/decisions/`, `CONTRIBUTING.md` and the READMEs next to the code first. When the decision is already written there, the comment is a duplicate: delete it. Otherwise add a record from `docs/decisions/TEMPLATE.md` named `YYYY-MM-DD-short-title.md` (no number; see `docs/decisions/README.md`), one record per decision or closely related group. Write only what the comment recorded; where it gave no rationale for an alternative, write "rationale not recorded". Never edit an accepted record.
5. Delete every comment under the path: `bun scripts/comment-ratchet.ts --strip <path>`. Then fix what a deletion leaves behind by hand: `{}` from a JSX comment, an empty `catch` or block the linter rejects, a doubled blank line in Zig, Roc, Rust or Lua. Do not change behaviour and do not rename things in the same pull request.
6. Format and tighten: `./sindri run //:fmt`, the matching Zig, Roc or Rust `:fmt` target for the path, then `bun scripts/comment-ratchet.ts --update`. Commit `scripts/comment-baseline.json` with the change. `--update` never raises an entry; if it reports a file above its baseline, a comment was added and must go.
7. Run the checks for the path from `AGENTS.md` (`bun scripts/validate.ts` runs the local suite), then push and merge once the required check passes.
8. Report: how many comments fell in each category, the issues filed, the records added, and the lines removed (`git diff --shortstat`).

## Rules

- When a comment could be a decision or a tautology, check whether a test or an error message already states it. If one does, it is a tautology.
- An excuse is never "kept for now". The comment goes and the issue carries the debt.
- A change to `apps/sindri`, `libs/zig` or `libs/roc/build-rules` is comment-only here, but still follows the benchmark rule in `AGENTS.md`.
