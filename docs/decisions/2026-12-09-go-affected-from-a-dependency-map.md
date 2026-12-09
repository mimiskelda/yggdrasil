# Go `--affected` narrows by a committed per-package dependency map

- Status: Accepted
- Date: 2026-12-09

## Context

This is the third and last piece of Go support. With one root `go.mod` and `go.sum` shared by many Go apps, every Go target reads both files, so before this change every module bump made every Go target affected and reran every test. The owner wants a bump of module M to affect exactly the Go targets whose packages have M (at the changed version) in the transitive closure of their imports, and their dependents. This has to work for a single root `go.mod` and for a `go.work` with a `go.mod` and `go.sum` per module. It must never select too few targets.

The `affected` capability ([2026-12-09-sindri-affected-plugin-capability](2026-12-09-sindri-affected-plugin-capability.md)) lets the Go plugin remove candidates, but the plugin is pure. It sees the workspace's files at the merge base and in the working tree, and not the module store. `go.mod` and `go.sum` list modules flat. From workspace files alone, a package's direct imports map to modules by the longest module-path prefix, but the closure through third-party modules does not.

## Decision

- **A committed dependency map per Go workspace root.** Each Go workspace root R (the directory of a `go.work`, or of a `go.mod` outside one) has a committed `sindri-go-deps.json`. For each Go package of R's main modules it holds two sorted sets of `module@version` (a replacement is written as `=>path@version`, or `=>dir:<dir>` for a local directory). `build` is the closure of `go list -deps`, and `test` is the closure of the package's test binary. Standard library and workspace modules are left out. Each set is the union over linux, darwin and windows on amd64 and arm64.
- **Generated offline by rules.** `go_deps` (a fix run target) writes the map. `go_deps_check` (a cached check) regenerates it and fails when it differs. Both run a small standard-library Go program, embedded in the rules, against the plugin store with `GOPROXY=off`. `sindri sync` creates both targets at every root, so CI fails on a stale map, as it does for `//:release-config` and `sync --check`.
- **The map pins what it was generated from.** It lists its `inputs`: the root's `go.work`, `go.work.sum`, each main module's `go.mod` and `go.sum`, and the `go.mod` of each local `replace` target. It carries a digest of those files' contents. The plugin computes the input list and the digest itself at both revisions. If either side's map is missing, unparsable, lists other inputs or carries another digest, the plugin answers `global`, and the engine falls back to every target that reads the changed file.
- **Otherwise the plugin compares per target.** A `go_library`/`go_binary` candidate compares its package's `build` set, and a `go_test`/`go_vet` candidate its `test` set, between the two revisions. The plugin keeps the candidate when any of these hold:
  - the set changed;
  - the set holds a module whose `go.sum` / `go.work.sum` hash changed for the same version;
  - its module's `go.mod` changed a directive other than `require`, `exclude`, `replace` and `retract` (`go`, `toolchain`, `godebug`, `tool`, `ignore` or an unknown one);
  - the `go.work` changed a directive other than `use` and `replace`;
  - its package is missing from the map at either side.

  `replace`, `exclude` and `use` changes need no rule of their own, because they show up in the sets. A `go.sum`-only change that leaves every set alone affects no Go target.
- **Answers name targets, not packages.** An answered package would also select every package below it, and a root module's package is `""`. The plugin therefore names the candidates it keeps. It never names a `go_workspace` target: that target is only the lock files, and naming it would make every Go target affected through its dependents. It always keeps candidates of other rules (the map check, genrules that read a `go.sum`) and readers of a lock file that no map covers.
- **Sync checks the store declaration.** The sync request's `stores` entries now carry `lockfiles`, every lock file of the store, besides `lockfile`. Sindri adds the field and resolvers ignore it, so sync stays at protocol 1. Sync fails when the store covering a Go workspace does not list every `go.sum` and `go.work.sum` of that workspace, or when two stores cover it.

## Alternatives rejected

- **Direct imports plus the module requirement graph, from workspace files.** Third-party `go.mod` files are in the store, not in the workspace. Without them the plugin cannot follow requirements past the main module. Treating every indirect module as reachable from every package that imports a third-party module selects nearly everything on any indirect bump. Committing every dependency's `go.mod` as well is a second vendor tree.
- **Per-package generated files (one map beside each package).** These give the same information with many more files to regenerate and review. The digest check would also need one lock-file digest per file, and a module bump would touch dozens of files instead of one.
- **Vendoring (`go mod vendor`).** `vendor/modules.txt` records which packages are used, not which workspace package imports them. Vendoring also puts every dependency's source in the repository.
- **Running `go list` during `--affected`.** Selection would need the toolchain, the store and the network or a warm cache. It would also run outside the pure, cached plugin model.
- **Answering global whenever a Go target is missing from the map.** That falls back for every target that reads the file. Keeping just that target is as safe and narrower, and the map check fails in CI anyway.

## Consequences

- Every change to a Go workspace's `go.mod`, `go.sum`, `go.work` or `go.work.sum` must come with `./sindri run //<root>:go-deps`. Otherwise `go-deps-check` fails, and `--affected` falls back to every Go target for that change. An import added to a `.go` file also changes the map, which the check catches.
- The sets are unions over five platforms. They ignore custom build tags (`-tags`), so a package built only under a custom tag can miss a module in its set. Such a workspace can widen `platforms` on `go_deps`/`go_deps_check`, but not the tags.
- `//go:embed` patterns become globs in a created target's `srcs`. Sync does not keep `srcs` of a target with embedded files in line, because sync reads only `.go` files.
- A `go.work` `use` directory or local `replace` target outside the workspace root is refused.
- cgo is out of scope: actions run with `CGO_ENABLED=0`.

## Links

- `libs/zig/plugin-go/README.md`, `libs/zig/plugin-go/src/affected.zig`, `libs/zig/plugin-go/src/sync.zig`, `libs/zig/sindri-rule/src/go.zig`, `libs/zig/build-rules/README.md` (Go rules), `apps/sindri/README.md` (Writing an affected plugin, Writing a sync plugin)
- [2026-12-09-go-modules-from-a-plugin-store](2026-12-09-go-modules-from-a-plugin-store.md), [2026-12-09-sindri-affected-plugin-capability](2026-12-09-sindri-affected-plugin-capability.md)
