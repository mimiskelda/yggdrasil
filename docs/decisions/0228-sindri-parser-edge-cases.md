# 0228. Sindri parsers reject inputs that would misbuild, and a repeated BUILD attribute keeps its last value

- Status: Accepted
- Date: 2026-12-07

## Context

An audit of Sindri's parsers (hoddmimir issue 668) found inputs they accepted but handled wrongly: a crate listed twice in `Cargo.lock` and two `bun.lock` versions that differ only by leading zeros (`1.02.0`, `1.2.0`) both extract into one store folder from parallel jobs; a BUILD target named with `/`, `:` or `\` cannot be addressed by a label; a `select` branch's conditions were validated only up to the first one that failed on the host; and a property given twice on a target (`mode="a" mode="b"`) left two `mode` entries, which a rule read as a JSON object with a repeated key while `query` read the first.

## Decision

- `Cargo.lock`: a crate whose name and version repeat is an error naming it. `bun.lock`: a version with a leading zero in any numeric part is an invalid version, as semver defines it.
- A target name containing `/`, `:` or `\` is an error, the characters a label's target part rejects.
- Every condition of every `select` branch is validated, whichever branch matches, so the result does not depend on the host.
- A repeated target attribute keeps one entry with the last value given, whether it is repeated as a property or as a child, as children already did and as the KDL library's property lookup does.
- `bun.lock` stays strict JSON with trailing commas: Bun does not write comments into it, and a commented lockfile already fails as invalid JSON.

## Alternatives rejected

- Rejecting a repeated attribute as an error, as `timeout`, `flaky_attempts` and `runs_on` already are: it would start rejecting BUILD files that were accepted before, while last-wins only removes the inconsistency between readers.
- De-duplicating a repeated crate instead of rejecting it: Cargo never writes one, so a repeat means a hand-edited or corrupt lockfile.
- Accepting JSONC comments in `bun.lock`: no producer writes them.

## Consequences

A BUILD file with a malformed `select` branch now fails on every host instead of only where that branch is reached. No BUILD file in this repository is affected by any of these changes.

## Links

- hoddmimir issue 668.
- `apps/sindri/src/engine/cargo_lock.zig`, `bun_lock.zig`; `apps/sindri/src/loader/build_file.zig`, `select.zig`.
