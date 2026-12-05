# 0148. Sindri takes its build rules from a pinned archive

- Status: Accepted
- Date: 2026-12-03

## Context

The owner is splitting this repository into a private one (hoddmimir) and a public one (yggdrasil). Sindri and its rules (`libs/roc/build-rules`) will be developed in yggdrasil. hoddmimir will install a Sindri release and build with yggdrasil's rules ([#786](https://github.com/mimiskelda/hoddmimir/issues/786)). Today a workspace can only name a local `rules_dir`, and several things assume the rules sit at `libs/roc/build-rules` in the workspace they build:

- Rules run helper scripts by workspace path: `libs/roc/build-rules/buf-generate.ts` (`platform/Buf.roc`, with `proto/BUILD.kdl` depending on `//libs/roc/build-rules:buf-generate`), `scripts/release-config.ts` (`release_config*.roc`), `scripts/npm-package-checks.ts` (`npm_package.roc`, through `//:npm-package-checks`) and `scripts/npm-publish.ts` (`npm_publish.roc`, which imports the check script's `scope` and `registry`).
- The `./sindri` launcher builds the platform host object at the hard-coded `libs/roc/build-rules/platform/targets/wasm32/host.wasm`. It also hashes `zig_compile.roc` and `platform/Rust.roc` into Sindri's source hash, because those rules build Sindri's own release binary.
- The rule protocol ("v2") appears only in comments (`wasm_host.zig`, `host.zig`, `platform/Rule.roc`, `platform/main.roc`). Nothing checks it.
- The compile context digest hashes every file under `rules_dir`, except dot-named ones ([#794](https://github.com/mimiskelda/hoddmimir/issues/794) narrows it).

Some of today's code already works for rules outside the workspace:

- `rules_dir` may already point outside the workspace, and compile keys use paths relative to it ([0112](0112-sindri-shared-local-store.md), [0141](0141-sindri-compiled-rules-in-the-remote-cache.md) to [0143](0143-sindri-concurrent-rule-compiles.md)).
- `externals.installArchive` fetches, verifies (before extracting) and extracts `http_archive`s and toolchains, under a lock and with an `.extracted` marker.
- Selection reads rule sources for `declared_providers` ([0109](0109-sindri-rule-declared-providers.md)) whenever `rules_dir` is set and a pattern is a wildcard, or `--provides`, `provides()`, `sindri test` or `--affected` needs them. So the rules must be on disk before most queries.

## Decision

### Agreed with the owner (#786, 2026-12-03)

- Rules are referenced remotely and versioned separately from the Sindri binary.
- Scope is rules only. Depending on another repository's targets (`@repo//pkg:target`) is out of scope, but the reference format leaves room for it.
- The reference is a pinned archive: a URL and a sha256 in `WORKSPACE.kdl`, never a branch or tag name.
- The archive carries the rules, the platform, a prebuilt `platform/targets/wasm32/host.wasm` and the helper scripts the rules run. It carries no tests.
- An archive is published for each release of the rules, and for each rules content hash on main (as `sindri-prebuilt-<hash>` is for the binary).
- Rules reach their helper files through a rules root that Sindri passes in, not through a workspace path. Generic scripts travel in the package. Workspace policy (the npm package check) is supplied by the consuming workspace.
- Root target conventions (`//:bun-workspace`, `//:cargo-workspace`, `//:zig-cc-runtime`, `//:buf-workspace`) stay conventions the consumer provides.
- Rules declare the rule protocol version, and Sindri checks it at load.
- A local override points Sindri at a rules checkout.
- The compile digest covers compile inputs only, so a local rules tree and its archive produce the same keys.
- The publishing job compiles every rule and uploads the results to the remote cache. Precompiled rule Wasm inside the archive is a later follow-on.

### Details settled here

**1. Syntax.** A `rules` block names the archive with one `http_archive` child:

```kdl
rules {
    http_archive url="https://github.com/<owner>/yggdrasil/releases/download/build-rules-v2.7.0/sindri-rules-<hash>.tar.gz" sha256="<64 lowercase hex>"
}
```

- A workspace has exactly one rules source: `rules_dir "<path>"` or `rules { … }`. Both, or neither, fail to load (neither fails only for commands that need rules, as today).
- `url` and `sha256` are required, given as properties as on `toolchain` `platform` nodes, and `sha256` must be 64 lowercase hex digits. Nothing else is accepted, including `git_repo` and other properties.
- The sha256 is the pin. A URL that contains a release tag is fine, because the bytes are checked against the sha256.
- This repository keeps `rules_dir "libs/roc/build-rules"`.
- Room for cross-repository targets: the child node names the kind of source. A later `repository "<name>" { http_archive … }` node, serving `@<name>//pkg:target`, can reuse the same child grammar and parser. A later `rules { repository "<name>" path="…" }` can then take the rules from such a repository. Neither is built now.

**2. Archive layout.** Entries sit at the archive root, with no wrapping directory, because `http_archive` has no `strip_prefix`:

```
*.roc                               the rules
platform/*.roc                      the platform (rules use `platform "platform/main.roc"`)
platform/targets/wasm32/host.wasm   prebuilt, byte-identical to the in-repo build (#791 checks)
scripts/**                          helper files the rules run, and only those
README.md
```

- "No tests" means test files. Left out: tests (`*.test.*`), `CHANGELOG.md`, `BUILD.kdl`, `release-please.json`, `tsconfig.json` and `platform/host.zig`.
- Inline Roc `expect`s stay in the `.roc` files they test. Removing them would change the compile inputs, and with them the compile keys the archive must share with the local tree.
- Everything under `scripts/` ships, so the scripts' tests live outside `scripts/`.
- The archive is `.tar.gz` and reproducible: entries sorted, mtime 0, owner 0:0, modes 0644 or 0755, and no gzip name or time (#791).

**3. Where the fetched rules live.** They are extracted once per machine into the shared store ([0112](0112-sindri-shared-local-store.md)) at `<store>/rules/<archive sha256>/`, read-only, through `externals.installArchive`: lock, `.extracted` marker, then rename. The rules root is that directory.

- They do not go per worktree under `.sindri/tools/`. Externals stay there only because their workspace-relative path is part of the rule input. The rules root never enters a rule input or a key (decision 5), so it can live anywhere.
- The dot-named marker is outside the compile digest.
- `sindri cache gc` treats a rules tree as it treats a toolchain tree: least recently used, whole trees only, and never while a process holds the store lock.

**4. When the fetch happens.** Sindri resolves the rules root lazily, once per process, the first time a command needs rules: rule declarations in selection, the rule engine in `build`, `run` and `test`, or `--provides` in `query`. Commands that need no rules fetch nothing: `query` with explicit patterns, `cache`, and `sync` with `.wasm` resolvers.

- Selection still evaluates no rule. Fetching is not evaluation.
- Warm, resolving the root costs one `stat` of the marker. Cold, it is one download and extraction per machine. The benchmark gate covers both (#793).
- Offline, an extracted tree needs no network. So does an archive still in `LocalCas`, which is extracted again without downloading.
- Without either, the command fails before selection. The error names the URL and the fetch error and points at the override. There is no fallback to other rules.

**5. How a rule receives its rules root.** Rules see their helper files as a read-only tree that Sindri mounts like a toolchain, under the reserved name `rule_scripts`.

- An action or run spec requests it in its existing `toolchains` list (`toolchains: ["bun", "rule_scripts"]`). It gets the mount at `_toolchains/rule_scripts`, and `SINDRI_TOOLCHAIN_RULE_SCRIPTS` names it by an absolute path: locally, in a run target, and remotely through the engine launcher ([0146](0146-sindri-remote-toolchain-launcher.md)).
- The mount is the rules root's `scripts/` directory. A rule runs `bun "$SINDRI_TOOLCHAIN_RULE_SCRIPTS/buf-generate.ts"`.
- The mount's digest is the Merkle root of that directory's contents, so a local tree and its archive give the same action keys. Sindri computes it only when an action requests the mount: from the marker's tree file for the archive, and through the source stat cache for a local directory.
- `rule_scripts` is reserved in the whole mount namespace: `WORKSPACE.kdl` may not use it for a `toolchain`, `bun_packages` or `cargo_crates` name (they share one namespace, and a mount resolves by name).
- This needs no change to the rule protocol, and it puts no machine path in a rule input.

**6. Which scripts travel and which the consumer supplies.** A script travels in `scripts/` if it implements what a rule does. It stays in the consuming workspace if it encodes that workspace's policy. A rule takes a policy script as a label attribute with no default, and the consumer supplies it.

- `buf-generate.ts` (with `buf-generate-routing.ts`) travels, and `proto/BUILD.kdl` drops its dep on `//libs/roc/build-rules:buf-generate`. Before it can travel, its workspace values become arguments the target sets, with nothing assumed when they are absent: the `mimiskelda` scope, `proto/vendor` and the `@mimiskelda/protoc-gen-rex-lua` plugin.
- `npm-package-checks.ts` splits. Its policy part (the `@mimiskelda/` scope and the registry) is supplied by the consumer, as agreed. Its generic tarball checks (`checkTarball`, `archiveCountProblems`, `validPackageName`, `validVersion` and the helpers behind them) travel in `scripts/`.
- `npm-publish.ts` travels. It imports the generic checks from `scripts/`, and it gets the scope and registry from the consumer's policy, not by import. #788 covers the packaged publisher with a dry-run test.
- `release-config.ts` (with its generator) encodes this workspace's layout and release types. It is expected to be consumer-supplied, through a required `script` attribute.
- [#788](https://github.com/mimiskelda/hoddmimir/issues/788) confirms each choice for the last two scripts in its pull request and gives the reason.

**7. The rule protocol version.** Rules declare it in `platform/Rule.roc` as a member of the `Rule` type's body (`protocol_version = 2`, used as `Rule.protocol_version`), so it is compiled and type-checked with the platform.

- Sindri reads it as text once per process when it resolves the rules root: exactly one line whose text, after leading whitespace, is `protocol_version = <integer>`. That is `loader/rule_decl.zig`'s approach to `declared_providers`, but it allows the indentation of a member. It reads it before reading any declaration or evaluating any rule, at the cost of one small file read and no compile.
- Sindri accepts a closed range, `min..max`. Today the range is `2..2`, so a later Sindri can still speak an older protocol it keeps support for.
- A missing literal, or a version outside the range, fails at load with both versions and the side to update:
  `rules at <root> speak rule protocol 3; this Sindri (2.8.0) speaks 2: update Sindri, or pin rules for protocol 2`
- Below the range, the message says to update the rules pin instead.
- Bump the version when the Wasm ABI (exports, imports), the rule input fields Sindri sends, or the output fields Sindri reads change shape or meaning. Adding a rule, editing a platform module's internals, or changing a script does not bump it.

**8. The local override.** `--rules-dir=<path>`, or `SINDRI_RULES_DIR` when the flag is absent, following the `--flag` and `SINDRI_<FLAG>` convention. It takes precedence over either rules source in `WORKSPACE.kdl`.

- A relative path resolves against the workspace root, as `rules_dir` and `SINDRI_CACHE_DIR` do. Typical use: `SINDRI_RULES_DIR=../yggdrasil/libs/roc/build-rules`.
- Sindri prints one stderr line naming the override and the pin it replaces.
- Sindri never forwards the variable into actions or run steps.
- The launcher resolves the override exactly as Sindri does (flag, then variable, then `WORKSPACE.kdl`) before it prepares a host object (decision 10).
- `--affected` cannot see changes in a rules root outside the workspace, and the pin's own changes show only as a `WORKSPACE.kdl` change. So with an override, or a `rules_dir` outside the workspace, every target is affected. A local tree outside the workspace already misses its own changes today.

**9. Per-hash naming and the compile digest.**

- The rules content hash is the sha256 over a recipe version string (`sindri-rules-package-v1`) and the source files that go into the archive. Files are framed as `RulesContextHasher` frames them (`file\0`, then the length-prefixed relative path, the normalized mode (0644 or 0755) and the contents, in sorted order).
- Since the host object is built, not committed, the hash covers `platform/host.zig` and the Zig pin in its place.
- The recipe version is bumped whenever the host build flags or the archive construction change, so the hash names every input of the archive's bytes.
- The hash is computable from a checkout without building anything, so the main pipeline knows whether to build before it builds (as `./sindri --launcher-hash` does for the binary).
- Each hash is published as the prerelease `sindri-rules-<hash>` (full hex), with the asset `sindri-rules-<hash>.tar.gz` and a `.sha256` sidecar.
- A release of the rules (tag `build-rules-v<version>` here) copies that same asset, never rebuilt, so the file name identifies the content in either place. Release assets are never deleted, so a release is the durable pin. Per-hash prereleases are pruned as in [0004](0004-sindri-prebuilt-binaries.md): they are for trying an unreleased rule change. A consumer pinned to one moves to a release before it is pruned, or keeps building from its store offline. #792's bump command warns when it writes a per-hash pin.
- The archive's bytes are a function of the content hash. The compile digest (#794: the rules' and platform's `.roc` files and `host.wasm` by relative path, plus the Roc version) is a function of a subset of the archive and the consumer's Roc.
- So a script- or README-only change gives a new archive but no new compile keys.
- Two archives share compiled rules exactly when their compile files match and both sides run the same Roc. A consumer that pins a different Roc compiles its own.

**10. The launcher.** It reads the rules source from `SINDRI_RULES_DIR` and `WORKSPACE.kdl`, not from a hard-coded path. For a local directory (`rules_dir` or the override), it keeps today's freshness check: it rebuilds the host object when it is missing or when `host.zig` or the Zig version changed (the stamp, kept per rules directory). For an archive, it does nothing: Sindri fetches the archive, host object included.

- The two rule files in the source hash exist because this repository builds Sindri with these rules. They stay tied to the in-repo `rules_dir` wherever Sindri is built from source.
- A workspace that pins a Sindri release does not compute that hash.

## Alternatives rejected

- **A git revision (`git_repo`) as the source** (owner): the host object is not in git, so every consumer would need Zig, and Sindri would build it outside the fetched tree. It also needs git, and fetches a whole repository for one directory.
- **Bundling the rules in the Sindri release** (owner): the rules would version with the binary.
- **Reusing `external { http_archive }` for the rules:** externals are fetched lazily after evaluation, per worktree, and their paths are rule inputs. The rules are needed before selection and must not enter rule inputs.
- **A `rules_archive url= sha256=` node, or `rules_dir` taking a URL:** neither names the kind of source, so neither leaves an obvious place for a repository reference later.
- **Extracting per worktree under `.sindri/tools/`:** every worktree would fetch and extract the same archive. Nothing about the rules root is worktree-specific.
- **Passing the rules root in the rule input** (a `rules_root` field): it would put a machine path into every evaluation key. A relative path cannot reach the store. It is also a protocol change.
- **An unhashed `SINDRI_RULES_ROOT` environment variable for actions:** the scripts would run without being action inputs, so a script change would not change any key.
- **A new action field for rule files instead of the reserved mount:** it changes the rule protocol, while the toolchain mount already has the digest, the sandbox mount, the remote launcher and run-target support.
- **Keeping helper scripts as label dependencies (`//libs/roc/build-rules:buf-generate`):** a consumer cannot depend on another repository's targets (out of scope).
- **The protocol version in a manifest file, or exported from the Wasm:** nothing ties a manifest to the code ([0109](0109-sindri-rule-declared-providers.md) rejected a manifest for the same reason). A Wasm export is known only after `roc build`, which load must not need.
- **An exact version match only:** it would prevent a Sindri from accepting older rules after an additive protocol change, and a range costs nothing.
- **Naming the per-hash archive by the compile digest:** the compile digest leaves out the scripts and includes the consumer's Roc. Two different archives would share a name.
- **Naming it by the archive's own sha256:** that is known only after building, so the pipeline could not skip a hash it already published.
- **An override only in `WORKSPACE.kdl`:** it would be committed by accident, and it is a per-developer setting.

## Consequences

- A consumer needs Roc while compile keys include `roc version` and a cold rule must be built. The table's follow-on (precompiled Wasm in the archive) removes both.
- Fetching needs no authentication. yggdrasil's releases are public. A private rules repository would need a token that Sindri's fetch cannot send today (noted in #791).
- Changing the pin marks every target affected, as any `WORKSPACE.kdl` change does (#790 confirms with a test).
- The store's layout gains `rules/`. Older Sindri versions ignore it, so `v1` stays.
- Every rule and helper script in this repository moves or changes once (#788). Every rule recompiles once with #789's literal and #794's digest. Action keys change only for the actions that run moved scripts.

## Links

- Epic [#786](https://github.com/mimiskelda/hoddmimir/issues/786). This record is [#787](https://github.com/mimiskelda/hoddmimir/issues/787). Implementation: [#788](https://github.com/mimiskelda/hoddmimir/issues/788) (paths and scripts), [#789](https://github.com/mimiskelda/hoddmimir/issues/789) (protocol), [#790](https://github.com/mimiskelda/hoddmimir/issues/790) (archive source, store, override, launcher), [#791](https://github.com/mimiskelda/hoddmimir/issues/791) (publishing), [#792](https://github.com/mimiskelda/hoddmimir/issues/792) (pin bump), [#793](https://github.com/mimiskelda/hoddmimir/issues/793) (end-to-end and benchmark), [#794](https://github.com/mimiskelda/hoddmimir/issues/794) (compile digest).
- Decisions [0004](0004-sindri-prebuilt-binaries.md), [0109](0109-sindri-rule-declared-providers.md), [0112](0112-sindri-shared-local-store.md), [0141](0141-sindri-compiled-rules-in-the-remote-cache.md), [0142](0142-sindri-prefetch-compiled-rules.md), [0143](0143-sindri-concurrent-rule-compiles.md), [0146](0146-sindri-remote-toolchain-launcher.md).
- `apps/sindri/src/loader/workspace.zig`, `src/engine/externals.zig`, `src/engine/toolchains.zig`, `src/engine/rule_decls.zig`, `src/engine/selection.zig`, `src/roc_host/rule_cache.zig`, `src/roc_host/wasm_host.zig`. Also the `sindri` launcher and `libs/roc/build-rules/platform/`.
