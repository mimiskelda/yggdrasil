# Conflict-free decision records: dated names, no committed index, supersession stated by the new record

- Status: Accepted
- Date: 2026-12-07
- Supersedes: the Numbering and "Status and superseding" rules and the Records table of the [decision records README](README.md) (no record set them)

## Context

Many workers run at once, and several of them add a decision record on concurrent branches. Two things collided (#42; the same change is hoddmimir's issue 1072, under its project 348):

1. Records were named `NNNN-short-title.md` with the next sequential number, so two branches picked the same number.
2. Every record appended a row to the `## Records` table at the end of `docs/decisions/README.md`, and superseding a record edited an old row and the old record's `Status` line.

Both forced a rebase conflict, or a renumbering, on whichever branch merged second.

## Decision

- **Names.** A new record is named `YYYY-MM-DD-short-title.md` (the date it is written, lowercase kebab-case title) and is cited by that file name. No number is allocated. Numbered records keep their names, and citations of them stay valid; no new numbered record is added after `0237`.
- **No committed index.** The `## Records` table is removed from the README and nothing replaces it in the repository. `bun scripts/decisions.ts` lists every record on demand: name, date, title from the `# ` heading, and status with the derived "superseded by".
- **Superseding without editing old files.** A new record states what it supersedes in a `- Supersedes:` line in its header, next to `Status` and `Date`, linking each superseded record and saying which part when it supersedes only part. The superseded record is not edited; "superseded by" is derived. Existing `Superseded by NNNN` status lines stay as they are.
- **Check.** `bun scripts/decisions.ts --check` fails on a file name that matches neither form, a dated record whose name and `- Date:` line differ, a `- Supersedes:` link to no file in `docs/decisions/`, and a numbered record beyond `0237`, telling its author how to rename it. `//:test-decisions` runs it under `./sindri test`, so it gates merges.

Adding a record now adds exactly one file, and no existing file changes.

## Alternatives rejected

- Naming records after their issue number: every decision would need an issue first, and an issue could hold only one record.
- Keeping `NNNN` and assigning the number at merge under the `scripts/validate.ts` lock: the number is unknown while the record is written and cited, and the lock is per machine, so workers on other machines still collide.
- A generated index committed by workers: branches still conflict on the generated file.
- An index regenerated only by a post-merge job on `main`: a bot commit on every record, and CI spend for it.

## Consequences

- Two records written on the same day sort by title, not by merge order; the date is the only order.
- The table held relations that no record states. These links to older records are now held only by the records' prose, or nowhere, and the listing does not derive them: 0058 changes 0031's root-package targets (0058 does not mention 0031) and 0032's explicit `gen/` globs; 0059 amends 0034; 0061 amends 0042; 0087 replaces 0083's crate index and 0088 its test package default; 0236 adds to 0135; 0142 reverses 0141's rejection of prefetching. Accepted records are not edited to add them.
- The table's one-line summaries are gone; the listing shows each record's heading instead.
- Branches that add a numbered record after this merges fail the check after they rebase, and the error says how to rename the file.

## Links

- #42; hoddmimir issue 1072.
- [`README.md`](README.md), [`TEMPLATE.md`](TEMPLATE.md), `scripts/decisions.ts`, `//:test-decisions` in the root `BUILD.kdl`.
