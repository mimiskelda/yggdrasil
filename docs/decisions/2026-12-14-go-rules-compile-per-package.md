# Go rules compile each package once through the CAS

- Status: Accepted
- Date: 2026-12-14

## Context

Up to `build-rules-v8.2.0`, `go_test`, `go_vet` and `go_binary` each ran one `go test`, `go vet` or `go build` with an empty `GOCACHE`. Every action recompiled the standard library, every third-party package it reaches and every workspace package it imports. All of them mounted the module store, whose digest is the whole `go.sum`, so bumping one module re-ran every Go action cold: about 146 in hoddmimir (HM-367). The owner's goal is CI time. HM-367 asks for the shape of Bazel's rules_go and Buck2's Go prelude: the standard library compiled once per platform and toolchain, one compile per package with export data separate from the link archive, tests and binaries linked from those, and vet from export data.

The engine bounds the design. A rule sees no file contents and no platform. Action outputs are files at paths fixed at analysis, with no tree artifacts and no dynamic actions. A store's digest is the digest of all its lock files, and `sync` cannot read the store, so it cannot tell which module provides an import.

## Decision

Step 1 of HM-367, in `sr.go_pkg` and a Go builder the rule library embeds (`libs/zig/sindri-rule/src/go_builder`: a std-only Go program that drives `go tool compile`, `asm`, `link` and `vet` the way `cmd/go` does):

- **`go_workspace`** builds the builder, its modules' info (module paths, Go versions and `godebug` from `go.mod`/`go.work`) and the standard library (`go list -export std`: one export-data tar and four link-archive tars, so no output nears the remote cache's size limit). None of these mount the store, so they key on the toolchain and the `go.mod`/`go.work` files only. A fourth action, the only one that mounts the store, compiles the third-party imports the workspace's `go_third_party` deps name, with their closures, and writes per import path `<path>.x` (export data) and `<path>.a.tar` (the closure's link archives).
- **`go_third_party`** (new) names one third-party import path. `sync` writes one per import path in the workspace root and makes `go-workspace` and each importing package depend on it directly, so a package reads only the third-party outputs it imports.
- **`go_library`** compiles its package once with `go tool compile -o <name>.x -linkobj <name>.a` against its direct imports' export data, with `-lang`, `-trimpath`, `//go:embed` (`-embedcfg`) and assembly. It does not mount the store. A dependent's compile reads only `.x`, so a change that leaves the export data byte-identical (a non-inlined function body) re-runs no dependent compile.
- **`go_binary`** compiles `main` and links it from the closure's archives, with the module info `go version -m` shows and the default `GODEBUG`. With `goos`/`goarch` it keeps `go build` over the store.
- **`go_test`** builds `<name>.test` in one action, generating the test main as `cmd/go` does. With an external test package it recompiles the workspace packages that reach the package under test against the internal test variant, as `go test` does, or the link fails. A second action runs the binary in the package directory with the toolchain's `GOROOT`; its inputs are the binary, the package's sources and its data deps' files, never the lock files, so a test whose binary is unchanged is a cache hit.
- **`go_vet`** runs `go tool vet` with a `vet.cfg` over the direct imports' export data.
- Every one of these actions runs on `Target`, so the standard library, third-party packages and workspace packages of one build come from one platform.

What re-runs:

- **A `go.sum` bump:** the third-party action, then the compiles of packages whose third-party export data changed, the links and the tests. The builder, the standard library and every other compile are cache hits.
- **A leaf package:** its compile, its importers' compiles only where its export data changed, the links of the binaries and tests that reach it, and those tests.
- **A regenerated proto package**, a workspace package most others import: its compile and, when its export data changed (a new field or message does change it), every importer's compile, link and test, transitively, until a package's export data stops changing. That is the same set `go test` would rebuild; the standard library, third-party packages and unrelated packages stay cached.

Measured on hoddmimir (scratch worktree at its `82fb62a3`, changed only by the migration below, pointing `WORKSPACE.kdl` at the local rules and plugin, and `sync`; Go tests and vets, `sindri build --kind go_test --kind go_vet`, toolchains and stores installed, empty action cache, linux x64, 46 cores):

| Run | Before (`build-rules-v8.1.0`): actions run / cached, wall | After: actions run / cached, wall |
|:--|:--|:--|
| Cold | 148 / 0, 246.6 s | 308 / 0, 38.5 s |
| Nothing changed | 0 / 148, 0.1 s | 0 / 308, 2.7 s |
| One module downgraded in `go.mod`/`go.sum` (imported by one package) | 148 / 0, 224.5 s | 10 / 298, 11.3 s |
| A string in a leaf package's function body | 10 / 138, 27.7 s | 12 / 296, 7.5 s |
| A regenerated proto package (an exported constant added to a `gen/go/<name>-proto/v1` package with 22 importers) | 64 / 84, 134.0 s | 100 / 208, 8.5 s |

After the bump, the builder, the standard library and every compile that does not reach the module were cache hits; the 10 actions are the third-party action and the compiles, vets, test builds and test runs of the importing package and the packages above it. After the proto change the 100 actions are its compile, its importers' compiles, the vets, and 29 test builds and runs: every Go test that reaches it, as before, but each against cached compiles of everything else. The no-change run is slower after because it checks twice as many cached actions.

## Alternatives rejected

- **Keep one `go test`/`go vet` per target and seed `GOCACHE`** from a shared action: `GOCACHE` is keyed by Go, not by the CAS, a cache tree is not a fixed set of output files, and its entries embed absolute action IDs, so it is either one huge output re-keyed by every change or unsound.
- **One whole-store action for all third-party packages without per-import outputs:** every package would read every third-party archive, so a package that does not import a changed module would still rebuild.
- **Standard library per package, as Buck2 does:** about 380 compile actions per platform for no gain, since the standard library changes only with the toolchain. One `go list -export std` action, as rules_go's `go install std`, takes 10 s on 46 cores.
- **One target per third-party module or package, keyed on its own module's files, now:** `sync` cannot read the store to map an import to its module, and a store's digest is its whole lock file, so every such action would still re-key on any `go.sum` change. It needs the engine change filed as a follow-up.
- **Vendoring third-party sources into the repository:** large commits, and it bypasses the module store and its verification.
- **External tests rejected, as Buck2 does:** hoddmimir uses them, and two of its packages need the test-variant recompile.
- **Passing analysis facts between packages to `vet`, as rules_go's nogo does:** a `.vetx` output per package and a vet compile per package; filed as a follow-up. Vet's cross-package checks (printf wrappers in another package) are lost until then.

## Consequences

- **Migration** (build-rules README, "Migrating across a breaking release"): pin the new `plugin-go` with these rules, run `./sindri sync` and commit the `go_third_party` targets and deps it writes. Every Go package a target imports must now be a `go_library`. In hoddmimir the generated packages `gen/go/<name>-proto/v<N>` are `filegroup` trees of `buf_generate`, listed as `(keep)` deps, so it also needs: the pattern tree `go/*` in place of the seven `go/<name>-proto=filegroup` trees of `//proto:generate` and `//proto:generate-check` ([2026-12-14-buf-generate-pattern-trees](2026-12-14-buf-generate-pattern-trees.md)), the generated `gen/go/*/BUILD.kdl` files deleted, `"gen/go/**"` added to the go plugin's `sync` `include`, a visibility rule `allow_deps from="gen/go/**" to=""` (the generated packages now depend on `//:go-workspace` and its `go_third_party` targets), and the `(keep)` deps on the old filegroups removed. The measurement above ran exactly that.
- Test runs get the files of their data deps and the toolchain's `GOROOT` (a `-trimpath` binary has no `runtime.GOROOT()`); a hoddmimir test that type-checks generated code from source needs it.
- The builder is Go source compiled by the first action of each workspace, keyed on the toolchain; it is tested by `//libs/zig/sindri-rule:go-builder-check`.
- `CGO_ENABLED=0` stays; cgo is not supported per package.
- Follow-ups: HM-369 (each third-party package keyed on its own module: per-module store digests, or a `sync` that reads the store), HM-370 (per-package builds for cross-compiled `go_binary`), HM-371 (vet facts between packages).

## Links

- HM-367; the rules_go and Buck2 comparison in the pull request.
- [2026-12-09-go-modules-from-a-plugin-store](2026-12-09-go-modules-from-a-plugin-store.md), [2026-12-10-target-defined-plugin-stores](2026-12-10-target-defined-plugin-stores.md).
