# Decision records

Each file here records one design decision: the problem, what was chosen, what was rejected and why, and what follows from it. Records keep the reasoning that would otherwise live only in issue and pull request threads.

## Format

Copy [`TEMPLATE.md`](TEMPLATE.md). Keep a record well under a page. Write only reasoning that was actually recorded (in an issue, pull request, plan or README) and link to it; where a rationale was never written down, say so rather than reconstructing one.

## Names

A new record is named `YYYY-MM-DD-short-title.md`: the date it is written, then a short lowercase kebab-case title, for example `2026-12-07-conflict-free-decision-records.md`. Its `# ` heading is the title alone, with no number, and its `- Date:` line repeats the date in its name. Cite it by its file name: [`2026-12-07-conflict-free-decision-records`](2026-12-07-conflict-free-decision-records.md). No number is allocated, so records written on concurrent branches never collide, and adding a record adds exactly one file and changes none.

Records up to `0237` are numbered (`NNNN-short-title.md`) and keep their names; citations of them by number stay valid. Records that came from hoddmimir, the private monorepo projects move here from, keep their hoddmimir numbers, so the numbering has gaps: a missing number is a hoddmimir record about a project that has not moved here. A reference to such a record names it as hoddmimir's (for example "hoddmimir decision 0017"). No new numbered record is added.

## Status and superseding

A record is `Accepted` once merged, and an accepted record is never edited. To change a decision, add a new record that explains the change and names what it replaces in a `- Supersedes:` line in its header, next to `Status` and `Date`. The line links each superseded record by its file name, and may name several; when only part of a record is superseded, say which part in parentheses after its link, for example `- Supersedes: [0086](0086-local-checks-gate-merges.md) (its merge gate), [2026-12-07-conflict-free-decision-records](2026-12-07-conflict-free-decision-records.md)`. The superseded record is not edited: its "superseded by" is derived from the records that name it. Older records marked superseded in their own `Status` line (`Superseded by NNNN`) keep that line.

## Listing records

There is no committed index. `bun scripts/decisions.ts` prints every record, numbered and dated, as a table of its name, date, status (with the derived "superseded by") and title.

`bun scripts/decisions.ts --check` fails when a file here is named neither `NNNN-short-title.md` nor `YYYY-MM-DD-short-title.md`, a dated record's `- Date:` line differs from its name, a `- Supersedes:` link names no file here, or a numbered record is beyond `0237` (it says how to rename the record). `//:test-decisions` runs it under `./sindri test`, so it gates merges.
