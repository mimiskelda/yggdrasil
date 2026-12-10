# A Zig rule's compile key covers only its source and the library, enforced by an import check

- Status: Accepted
- Date: 2026-12-09
- Supersedes: [2026-12-08-sindri-rules-in-zig](2026-12-08-sindri-rules-in-zig.md) (only the sentence of "Loading model (a)" that says Zig rules use every top-level `.zig` file, `sindri-rule/src/*.zig` and `zig version`)

## Context

A review of Sindri (tracker issue HM-203) found two costs in the rules context digest that every Zig rule's compile key is built from:

- The digest hashed every top-level `<rule>.zig` in `rules_dir` (66 files here). Editing one rule changed the compile key of every rule, so each rule a build used was recompiled (about 1.5 s each, cold) and missed the remote cache. The record that set the key chose this as a safe superset. The same record says a rule imports only `std` and `sindri_rule` (and, in an overlay, uppercase helper modules), never another rule, and [0235](0235-sindri-workspace-local-rule-overlay.md) rejected one digest over all overlay rules for the same reason. But nothing enforced that: the rule is compiled as a module rooted at `rules_dir`, so `@import("genrule.zig")` or `@embedFile` of a sibling compiles.
- Every build ran `zig version`, even when every rule was cached. It took about 25 ms per process on darwin-arm64, and a warm `sindri build` runs analysis twice, so about 55 ms of a 61 ms warm build of `//libs/zig/kdl:test`.

The review also counted reading and hashing the rules tree (476 KB) and reading each used rule up to three times. Measured, that costs 1-2 ms, so it stays as it is.

## Decision

- **Key.** The Zig rules context digest covers the library (`sindri-rule/src/*.zig` and the files it embeds one directory down) and `zig version`, not the rules. Its recipe string becomes `sindri-zig-rules-v2`, so every rule recompiles once. A rule's compile key is still `sha256(rule source || context digest)`. An overlay's context still adds every overlay helper module to the base context, so a helper that only another helper imports is covered too.
- **Import check.** Before compiling a rule, Sindri tokenizes it with `std.zig.Tokenizer`, so a string, a comment or a `zig fmt: off` region can neither hide nor fake an import. It refuses the rule, as a compile failure naming the file and line, when it has an `@import` of anything but `std`, `builtin` or `sindri_rule`, an `@import` whose argument is not a string literal, an `@embedFile` or a `@cImport`. A rule in an overlay may also import an uppercase helper (`Helper.zig`, no directory); each helper it reaches is checked the same way, transitively. Only a compile runs the check: a rule served from the local or remote cache passed it when it was compiled under the same key, so warm builds pay nothing.
- **`zig version` cache.** Sindri resolves `zig` (`SINDRI_ZIG`, else the first executable `zig` on `PATH`), takes its real path, and caches the version in `<store>/cache/rules/zig-version-<sha256 of the real path>` with the binary's size, modification and change times and inode. It reuses the entry while those match and were at least 2 s old when recorded (the source cache's racy-stat rule). It caches only a native executable whose real name is `zig`: a `#!` script (an asdf shim, a wrapper) or a binary named otherwise (mise's shim resolves to `mise`) can run a different Zig without changing, so it is asked on every build. The version is asked from the resolved path, so the binary asked is the binary keyed.

All 66 rules in `libs/zig/build-rules`, and every rule fixture in the repository, pass the import check.

## Alternatives rejected

- **Dropping the rules from the key without the check:** a rule that imported a sibling would be served stale Wasm after the sibling changed, silently.
- **Hashing, per rule, the files it imports:** a key that follows imports needs the same scan, and also needs to resolve paths inside `rules_dir` and the library; refusing what the record already forbids is simpler and keeps the key flat.
- **Scanning the raw text for `@import(`:** a string or a comment would trip it, and an unusual spelling (an escaped path, a doc comment between the parenthesis and the literal) would slip past.
- **Building the rule from a directory that holds only it:** Zig would then refuse sibling imports itself, but compile errors would name a copied path, and each compile would copy files.
- **Hashing the rules tree through the workspace source cache:** saves about 1-2 ms, not worth the coupling; `rules_dir` is often an archive in the store, outside the workspace.
- **Caching `zig version` without the native-binary condition:** a version manager's shim keeps its stat while the pin it resolves changes, and Sindri would key rules on the old version.

## Consequences

- Editing one rule recompiles only that rule; editing the library or upgrading `zig` still recompiles every rule.
- A rule that imports anything beyond `std`, `builtin` and `sindri_rule` (or an overlay helper), or embeds a file, no longer compiles. None does today.
- A warm build no longer spawns `zig` when the binary is a native `zig`: on darwin-arm64 a warm `sindri build //libs/zig/kdl:test` went from 61.4 ms to 11.7 ms (hyperfine, 30 runs).
- A Zig launcher that picks its version per directory and is installed as a native binary named `zig` would be keyed on the first version it reported; point `SINDRI_ZIG` at the real toolchain in that case.

## Links

- Tracker issue HM-203 (section 1.4 of the review), under epic HM-199.
- `apps/sindri/src/rule_host/rule_imports.zig`, `apps/sindri/src/rule_host/zig_version.zig`, `apps/sindri/src/rule_host/rule_cache.zig` (`computeRulesContextDigest`, `checkImports`), `apps/sindri/src/engine/pipeline.zig` (`computeRuleContextDigest`).
- `apps/sindri/README.md`, "Rule evaluation caches".
