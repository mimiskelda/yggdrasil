# Sindri and its build rules drop Roc

- Status: Accepted
- Date: 2026-12-08
- Supersedes: [2026-12-08-sindri-rules-in-zig](2026-12-08-sindri-rules-in-zig.md) (Roc and Zig rules side by side, the per-language compile context, "Sindri speaks 2 to 4" and the `rule-parity.ts` runner), [2026-12-08-zig-family-rules-in-zig](2026-12-08-zig-family-rules-in-zig.md) (`platform/Zig.roc` staying for Roc overlay rules), [0148](0148-sindri-rules-from-a-pinned-archive.md) (`platform/` and `host.wasm` in the archive layout, the protocol in `platform/Rule.roc` of point 7, the host source, the Zig pin and the Roc compile digest of point 9, the launcher's host object of point 10, and a consumer needing Roc), [0219](0219-publishing-the-rules-archive.md) (building and checking the host object, the `host` frame of the content hash, `--all-rules` over `.roc` files, and the Roc version consequence), [0141](0141-sindri-compiled-rules-in-the-remote-cache.md) (`roc build` and `roc version` in the compile key), [0143](0143-sindri-concurrent-rule-compiles.md) (concurrent `roc build`s and why they are safe), [0109](0109-sindri-rule-declared-providers.md) (`declared_providers` read from `<rule>.roc`), [0205](0205-sindri-loader-details.md) (point 4's Roc list form of `declared_providers`), [0192](0192-sindri-rule-host-memo-pack-and-fixture-details.md) (the `roc build` flags), [0202](0202-build-rules-platform-core-details.md) (the host shim's allocation header, static input buffer and `List(U8)` layout, and its consequence), [0208](0208-rule-encoder-avoids-list-concat.md), [0225](0225-sindri-affected-rules-dir-global-inputs.md) (`.roc` files, `platform/host.zig` and `platform/targets/**` as global inputs), [0235](0235-sindri-workspace-local-rule-overlay.md) (`.roc` overlay rules and helper modules, the `platform` link of the composed tree, and the protocol read from the base's `platform/Rule.roc`), [0237](0237-sindri-branch-checks-in-parallel-with-compile-caches.md) (roc among the tools `setup-sindri` installs)

## Context

[2026-12-08-sindri-rules-in-zig](2026-12-08-sindri-rules-in-zig.md) moved the build rules from Roc to Zig one family at a time and left the last step for later: delete the Roc platform, host shim, Roc pin, Roc-only engine code and caches (hoddmimir issue 1119, under hoddmimir issue 1049). The last family, terraform, was ported in yggdrasil pull request 99, so no rule here is Roc and nothing builds with the platform any more.

## Decision

- **Removed:** the Roc platform `libs/roc/build-rules/platform/` (its modules, the Zig host shim `host.zig` and the host object the `./sindri` launcher built), the launcher's `SINDRI_ROC`, Sindri's Roc compile path (`roc build --target=wasm32`, `roc version` in the compile key, the Roc rules context digest, the Roc overlay context and the overlay's `platform/` link), reading `declared_providers` and `protocol_version` from Roc text, the check for a rule in both languages, `rule-parity.ts`, `readme-examples.test.ts`, the targets `//libs/roc/build-rules:check`, `:fmt` and `:fmt-check`, and the Roc toolchain pin (`mise.toml`, `WORKSPACE.kdl` `toolchain "roc"`, `setup-sindri`): nothing in this repository runs `roc`. The Zig rules `roc_check`, `roc_format` and `roc_format_check` stay, with their goldens, for a consuming workspace's own Roc code; that workspace declares and pins its own `toolchain "roc"`.
- **Protocol not bumped.** Protocol 4 already allows Zig rules, and a protocol-4 Sindri loads a Zig-only tree, so the new rules work with the previous Sindri. Sindri's supported range narrows from 2..4 to 4..4 (protocols 2 and 3 were Roc-only trees); the version is read only from `sindri-rule/src/protocol.zig`.
- **Roc trees fail with a message.** A rules tree or pinned archive with a top-level `.roc` file (every archive published before this change, protocol 2 to 4), or with `platform/Rule.roc` and no `protocol.zig`, fails naming the file and saying to pin build-rules 7.0.0 or later (`sindri pin rules <url>`) or port the rule to Zig. A `.roc` file in a `rules_overlay` fails naming it and saying to port it to `.zig`. `sindri pin rules` warns when the new archive has `.roc` rules.
- **Archive:** sources only: the top-level `*.zig` rules, the rule library as `sindri-rule/src/*.zig` and `scripts/*`. Its content hash no longer covers a host source or the Zig version. Sindri compiles each rule with the consuming workspace's Zig (`SINDRI_ZIG`, else `zig` on `PATH`).
- **Parity:** the goldens `testdata/parity/<rule>/*.out`, the recorded output of the Roc rules, stay, and `//libs/roc/build-rules/zig-tests:test` keeps checking every Zig rule against them; the runner that compiled the Roc side goes.
- **Renames follow separately:** `libs/roc/build-rules` and `apps/sindri/src/roc_host` keep their paths and labels in this change.

## Alternatives rejected

- **Bumping the protocol to 5:** the previous Sindri would refuse a Zig-only tree it can load, for no wire change, while the new Sindri can detect a Roc tree directly and say what to do.
- **Keeping Roc support for old archives:** it keeps the pre-release compiler, the host shim and the caches the migration was meant to remove.
- **Keeping `rule-parity.ts` with a pinned old `roc`:** the goldens already outlive `roc`.

## Consequences

- A consuming workspace, on its next bump: pins Sindri 5.0.0 or later and build-rules 7.0.0 or later together (`sindri pin rules <url>`); makes sure `zig` is available (protocol 4's Zig rules already needed it); ports every `.roc` file in its `rules_overlay` to `.zig` (helper modules become uppercase `.zig` files); keeps its own `toolchain "roc"` only if it uses `roc_check`, `roc_format` or `roc_format_check`; drops `SINDRI_ROC` from its environment, `pass_through_env` and CI, and any reference to `platform/`.
- The archive still ships sources, so a consumer compiles the rules it uses with its own Zig, or fetches them from a remote cache that holds them; prebuilt rule Wasm in the archive remains a follow-up (hoddmimir issue 1118).

## Links

- hoddmimir issues 1119 and 1049; yggdrasil pull request 99.
- `libs/roc/build-rules/README.md` ("Migrating across a breaking release", "Parity goldens"), `apps/sindri/README.md` ("Rule protocol", "Rule overlay").
