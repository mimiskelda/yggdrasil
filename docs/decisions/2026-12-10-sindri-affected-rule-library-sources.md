# `--affected` treats only the Zig rule library's sources as global

- Status: Accepted
- Date: 2026-12-10

## Context

Under a workspace-local `rules_dir`, `--affected` took `<rules_dir>/sindri-rule/**`, and through the symlink its real path (`libs/zig/sindri-rule/**` here), as global inputs. Rule compilation reads only `sindri-rule/src`: the rules context digest (`rule_host/rule_cache.zig`, `computeRulesContextDigest`) hashes the top-level `src/*.zig` files and the non-test files one directory below `src`, and `zig build-exe` gets `src/entry.zig` and `src/root.zig`. An edit to the library's README, CHANGELOG, `build.zig` or `release-please.json` marked every target in the repository affected. [2026-12-08-inputs-name-source-files](2026-12-08-inputs-name-source-files.md) left this narrowing to a follow-up.

## Decision

The library's global inputs are `sindri-rule/src/**/*.zig` and `sindri-rule/src/*/*`, under `rules_dir` and under the library's real path, plus the `sindri-rule` entry of `rules_dir` itself, so retargeting the symlink still marks everything. Any other file of the library is an ordinary package source: it affects the targets that own it.

## Alternatives rejected

- **Only `sindri-rule/src/**/*.zig`, as the issue proposed:** the rules context digest also hashes asset files one directory below `src`, which a rule can embed; a change there would change every rule's cache key while `--affected` selected nothing.
- **Mirror the digest exactly (`src/*.zig`, minus test files and `testdata/`):** a glob cannot express its exclusions, and a `.zig` file deeper in `src` that the library imports is read by the compiler even though the digest does not list it.
- **Keep `sindri-rule/**`:** every documentation edit to the library runs every target in CI.

## Consequences

- An edit to the library's README, CHANGELOG or build files affects only the targets that list them.
- A new kind of file rule compilation reads from the library must be added to these global inputs.

## Links

- Hoddmimir issue 1049; [0225](0225-sindri-affected-rules-dir-global-inputs.md).
- `apps/sindri/src/engine/selection.zig` (`rules_global_inputs`, `zigLibraryInputs`).
