# plugin-go

The Go [plugin](../../../apps/sindri/README.md#plugins). It is a Wasm module with three capabilities:

- `sync` (sync protocol 3) derives every Go target, its `srcs` and its `deps` from `go.mod`, `go.work` and the `.go` files' imports ([Sync](#sync)).
- `store` (store protocol 4) turns the `go.sum` and `go.work.sum` files of a Go module or workspace into a read-only, fully extracted Go module cache (the `GOMODCACHE` layout), so `go build`, `go test` and the other commands that only read modules run offline inside a sandboxed action ([Declaring a store](#declaring-a-store)).
- `affected` (affected protocol 3) narrows `--affected` for a change to `go.mod`, `go.sum`, `go.work` or `go.work.sum` to the Go targets whose packages' import closure reaches a module that changed, reading module sources from its own store ([Affected](#affected)).

It is pure: Sindri reads the files and passes them in, and the plugin has no disk, network, clock or environment.

## A consuming workspace

One root `go.mod` and `go.sum`:

```kdl
// WORKSPACE.kdl
plugin "go" url="https://github.com/mimiskelda/yggdrasil/releases/download/plugin-go-v<version>/plugin-go.wasm" sha256="<64 lowercase hex>" {
    sync {
        include "**"
    }
    affected "**/go.work" "**/go.work.sum" "**/go.mod" "**/go.sum"
}
toolchain "go" version="1.27.5" strip_components=1 {
    path "bin"
    // one `platform os=... arch=... url=... sha256=...` per execution platform, from go.dev/dl
}
```

The plugin node declares no store: each `go_workspace` target defines the store of its own lock files ([Declaring a store](#declaring-a-store)), so a `go.work` with modules `app` and `lib` uses the same node. The workspace also pins the [build rules](../build-rules/README.md#go), which provide the `go_*` rules. Then run `./sindri sync` and commit the `BUILD.kdl` files; nothing else is generated. Sync writes the root `BUILD.kdl`'s Go targets, for one root `go.mod` whose packages import `rsc.io/quote/v3` and `github.com/google/uuid`:

```kdl
go_workspace "go-workspace" {
    srcs "go.mod" "go.sum"
    deps ":github.com_google_uuid" ":rsc.io_quote_v3"
}

go_third_party "github.com_google_uuid" {
    importpath "github.com/google/uuid"
}

go_third_party "rsc.io_quote_v3" {
    importpath "rsc.io/quote/v3"
}
```

and, in each package directory, for example `apps/a` (`package main`, with tests, importing `rsc.io/quote/v3` from `main.go` and `github.com/google/uuid` only from `main_test.go`):

```kdl
go_binary "a" {
    srcs "main.go"
    deps "//:go-workspace" "//:rsc.io_quote_v3" "//libs/go/x"
}

go_test "test" {
    srcs "main.go" "main_test.go"
    deps "//:github.com_google_uuid" "//:go-workspace" "//:rsc.io_quote_v3" "//libs/go/x"
}

go_vet "vet" {
    srcs "main.go" "main_test.go"
    deps "//:github.com_google_uuid" "//:go-workspace" "//:rsc.io_quote_v3" "//libs/go/x"
}

go_fmt "fmt" {
    srcs "main.go" "main_test.go"
}

go_fmt_check "fmt-check" {
    srcs "main.go" "main_test.go"
}
```

## Sync

Sync reads `**/*.go`, `**/go.mod`, `**/go.sum`, `**/go.work`, `**/go.work.sum` and `**/BUILD.kdl` within the plugin's `include`/`exclude`, and asks Sindri for the path (not the contents) of every other file there, to resolve `//go:embed` patterns ([decision](../../../docs/decisions/2026-12-14-go-sync-keeps-embed-srcs-in-line.md)).

- **Go workspace roots.** A root is the directory of a `go.work`, or of a `go.mod` that is not a `use` module of one. Each root gets `go_workspace "go-workspace"`, whose `srcs` are its lock inputs: the `go.work` and `go.work.sum`, each main module's `go.mod` and `go.sum`, and the `go.mod` of each local-directory `replace` target. A `use` directory or local `replace` target outside the root fails sync.
- **Third-party packages.** Each root gets one `go_third_party` target, in the root's directory, for every third-party import path that a `.go` file (test files included) of a package under the root imports. An import is third-party when it is not `"C"`, its first path element contains a `.` (so it is not standard library), and it is not a workspace package: neither equal to nor under (at a `/` boundary) the module path of any `go.mod` sync read, other roots' modules and local `replace` targets included. The target is named after the import path with every `/` (and `:` or `\`) replaced by `_`, so `rsc.io/quote/v3` becomes `rsc.io_quote_v3`; a name that another target in that directory already has, or that two import paths share, gets `-2`, `-3`, ... in import path order. It has no `srcs` and no deps, and gets `importpath "<path>"` when sync creates it. The root's `go_workspace` target depends on all of them, so the third-party packages are known when the workspace is analysed.
- **Store.** Sync writes no store: the `go_workspace` target defines it from the `go.sum` and `go.work.sum` files among its `srcs`. A module without dependencies has no `go.sum` and defines no store.
- **Packages.** A package is a directory with `.go` files under a module's `go.mod`. Directories named `testdata` or `vendor`, or starting with `.` or `_`, and files starting with `.` or `_` are skipped, as Go skips them. A file whose `//go:build` constraint cannot hold without the `ignore` tag is skipped; other constraints (`windows`, `linux && arm64`) keep the file, so `srcs` cover every platform. Each package gets `go_library "<name>"`, or `go_binary "<name>"` for `package main`, named after the import path's last element (`-lib` / `-bin` appended for a name the other targets use), with the non-test files and `provides` its import path; `go_test "test"` when it has `_test.go` files; `go_vet "vet"`, `go_fmt "fmt"` and `go_fmt_check "fmt-check"`. Test and vet targets list every file of the package.
- **Deps.** Every target but the fmt ones depends on its root's `go-workspace`. An import of a workspace package (across modules in a `go.work` too) becomes a dep on that package's library target, and a third-party import a dep on its root's `go_third_party` target for that import path; library and binary targets count only their non-test files' imports, test and vet targets every file's. Standard library imports are left to the toolchain, and `import "C"` is ignored (cgo is not supported).
- **Embedded files.** Sync resolves each `//go:embed` pattern against the package directory's files as Go does: a pattern matches files and directories by `path.Match`, a directory brings every file under it except names starting with `.` or `_` (unless the pattern starts with `all:`), and nothing below a nested `go.mod` counts. The library and binary targets own their non-test files' embedded files, the test and vet targets every file's; the fmt targets own only `.go` files. A pattern without wildcards that names a file becomes a literal in `srcs`, one that matches through a directory the glob `p/**`, and one with `*` the glob itself (a pattern with `?`, `[` or `\` lists its files as literals). A pattern that matches nothing adds nothing, and the build reports Go's error. Sync then keeps these targets' `srcs` in line like any other: a missing `.go` or embedded file is added, a stale entry removed, a hand-written glob that still matches a file kept, and an entry marked `(keep)` left alone. With a Sindri that sends no path listing (one before this change), the patterns become the globs `p` and `p/**` of a created target, and sync leaves those targets' `srcs` alone.
- **Other Go targets.** A `go_library`, `go_binary`, `go_test`, `go_vet`, `go_fmt` or `go_fmt_check` target that a package's `BUILD.kdl` already has under another name (a hand-written `go_binary "native"` with `goos`/`goarch`, say) is maintained like its rule's own target: `srcs` and `deps` as above, `provides` never. A library or binary target in a directory with only `_test.go` files is left alone. Mark a target `(keep)` to keep sync out of it entirely; a skipped rule's targets are left alone too.

### Rules and skips

The plugin answers Sindri's `declare` request with the files above and every rule it can emit, so `sync` checks them against the workspace's rules before resolving ([Sindri README, Sync](../../../apps/sindri/README.md#sync), [decision](../../../docs/decisions/2026-12-10-sync-plugins-declare-their-rules.md)):

| Rule | Kind | Default name | When |
|:--|:--|:--|:--|
| `go_workspace` | required | `go-workspace` | every `go.work`, and every `go.mod` outside one; every Go target depends on it |
| `go_third_party` | required | the import path, `/` replaced by `_` | every third-party package a Go workspace's packages import, in the workspace root |
| `go_library` | required | the import path's last element | every Go package other than `main`, and every other `go_library` its `BUILD.kdl` has |
| `go_binary` | default | the import path's last element | every `main` package, and every other `go_binary` its `BUILD.kdl` has |
| `go_test` | default | `test` | every package with `_test.go` files, and every other `go_test` its `BUILD.kdl` has |
| `go_vet` | default | `vet` | every package, and every other `go_vet` its `BUILD.kdl` has |
| `go_fmt` | default | `fmt` | every package, and every other `go_fmt` its `BUILD.kdl` has |
| `go_fmt_check` | default | `fmt-check` | every package, and every other `go_fmt_check` its `BUILD.kdl` has |

A `skip` in the plugin's `sync` block stops `sync` from creating or maintaining a rule's targets, in the whole scope or in the package directories `in=` matches:

```kdl
plugin "go" wasm="//libs/zig/plugin-go:wasm" {
    sync {
        include "**"
        skip "go_fmt"
        skip "go_vet" "go_test" in="libs/go/generated/**"
    }
}
```

The plugin returns no target of a skipped rule in a skipped directory, and no other target keeps a dep on one. A target of a skipped rule already in a `BUILD.kdl` stays as written, untouched by `sync`. The names stay the same: a package named `test` is still `test-lib` with `go_test` skipped. `go_workspace`, `go_third_party` and `go_library` are required and cannot be skipped; use `exclude` to keep the plugin out of a directory. A `default` rule the workspace does not provide is skipped with a warning.

## Affected

Every Go target reads its root's lock files through `go-workspace`, so without help a module bump would make every Go target affected. The plugin narrows that to the targets whose packages can see the change. It reads module sources from its own store during `--affected` and needs no generated file ([decision](../../../docs/decisions/2026-12-09-go-affected-from-the-module-store.md)).

- **Inputs.** The plugin asks for every `.go` file, `go.mod`, `go.sum`, `go.work` and `go.work.sum` at the merge base and in the working tree. For each Go workspace root whose lock files changed, it uses the store that lists the root's lock files (the one its `go_workspace` target defines), and reads from it round by round ([affected protocol 3](../../../apps/sindri/README.md#writing-an-affected-plugin)): the `go.mod` of each module the module graph loads (`cache/download/<esc mod>/@v/<esc ver>.mod`), each reached module's `.ziphash`, and the `.go` files of each package directory its imports reach (`<esc mod>@<esc ver>/<dir>/*.go`). Sindri materialises the store for the working-tree lock files if it is not on disk yet. Only that store is read; the merge base's modules are never fetched.
- **Closure.** A candidate's closure starts at its package's non-test files, plus its `_test.go` files for `go_test` and `go_vet`, and follows imports through workspace packages and through the non-test files of third-party packages. Build constraints are ignored, except that a file that needs the `ignore` tag is skipped, so the closure covers every platform and custom tag. Each import is checked against every module path that is a path prefix of it (nested modules included), and read from each such module's single pinned version.
- **Stable modules.** A module is unchanged when its `go.sum` / `go.work.sum` zip pins are the same at both revisions and name one version `v`, the module graph the plugin rebuilds from the store selects `v`, and either the workspace's `require` lines for it are unchanged with `v` as their highest version, or no module whose requirement changed can reach it in the module graph. Graph pruning follows Go: a pruned module (`go` 1.17 or later) contributes only its own requirements, and an unpruned one its whole requirement graph. A module that is replaced by another module, or excluded, never counts as unchanged.
- **Decision.** The plugin keeps a `go_library`, `go_binary`, `go_test` or `go_vet` candidate when its closure touches a module that is not unchanged, when its module's `go.mod` changed a directive other than `require`, `exclude`, `replace` and `retract` (`go`, `toolchain`, `godebug`, `tool`, `ignore` or an unknown one), or when its package cannot be read. It keeps every Go candidate of a root when `go.work` changed, when a `replace` or `exclude` directive changed, when a local replacement's `go.mod` changed, when a `go.mod` hash changed for the same version, when the root cannot be read at either revision, or when a `go.mod` the module graph needs is missing from the store or no store lists the root's lock files. It also keeps every candidate of another rule and every reader of a lock file that no root covers, and never names a `go_workspace` or `go_third_party` target. Dependents follow as usual. So a `go.sum`-only change that no closure reaches affects no Go target, and a bump of a module that only one app reaches, directly or transitively, affects only that app.
- **Fallback.** A module that the closure reaches, pinned by one zip line, whose sources or `.ziphash` are missing from the store makes the plugin answer `global`, and Sindri falls back to every target that reads the changed file; so does a store that cannot be installed. Sindri falls back the same way when a read breaks one of its caps. An import of a module with no zip pin at either revision is not a change: Go builds neither revision.

## Declaring a store

A store is defined by a target, not by `WORKSPACE.kdl` ([decision](../../../docs/decisions/2026-12-10-target-defined-plugin-stores.md)). The `go_workspace` rule defines one with plugin `go` over the `go.sum` and `go.work.sum` files among its `srcs`, in `srcs` order, and names it by its own label; a workspace whose `srcs` hold none (a module without dependencies) defines none. Sync writes the `go_workspace` target, so a consuming workspace declares nothing more:

```kdl
// BUILD.kdl, a go.work at the root with the modules `app` and `lib`
go_workspace "go-workspace" {
    srcs "app/go.mod" "app/go.sum" "go.work" "go.work.sum" "lib/go.mod" "lib/go.sum"
}
```

A store with no Go workspace target of its own (a fixture, say) is a `plugin_store` target with `plugin "go"` and its lock files as `srcs`. A module version two lock files pin to the same hash is stored once.

## Store layout

For each `<module> <version>` the lock files pin, with `<esc mod>` and `<esc ver>` the module path and version escaped as Go escapes them (`module.EscapePath`, `module.EscapeVersion`: each uppercase letter becomes `!` and its lowercase, so `github.com/BurntSushi/toml` is `github.com/!burnt!sushi/toml`):

| go.sum line | Store contents |
|:--|:--|
| `<mod> <ver>/go.mod h1:<hash>` | `cache/download/<esc mod>/@v/<esc ver>.mod`, the module's `go.mod`, downloaded from `https://proxy.golang.org/<esc mod>/@v/<esc ver>.mod`; and `cache/download/<esc mod>/@v/<esc ver>.info`, `{"Version":"<ver>","Time":"0001-01-01T00:00:00Z"}` (what Go writes for a version without a time; `go list -m` reads it) |
| `<mod> <ver> h1:<hash>` | `<esc mod>@<esc ver>/`, the extracted sources of `https://proxy.golang.org/<esc mod>/@v/<esc ver>.zip`; and `cache/download/<esc mod>/@v/<esc ver>.ziphash`, `h1:<hash>` |

So every pinned module's `go.mod` is at `cache/download/<esc mod>/@v/<esc ver>.mod` and its sources at `<esc mod>@<esc ver>/`, which is where Go's module loader looks. The module zips themselves are not kept. Go records most dependencies only by their `go.mod` (`/go.mod` lines); only modules whose packages a build can need get a zip line, and only those are extracted.

## Verification

A `go.sum` pins a module only by its `h1:` hash (Go's dirhash: the sha256 of a sorted list of each file's sha256 and name), never by the sha256 of the zip. Every download is therefore pinned by `checked`: the `h1:` string, which Sindri requires to occur verbatim in one of the lock files. After Sindri writes the store, the check round recomputes each module's `h1:` from the store's listing (for an extracted zip, every file under `<esc mod>@<esc ver>/`, named `<mod>@<ver>/<file>`; for a `.mod` file, the single name `go.mod`) and answers with the destinations whose hash matches the lock. A changed, missing or extra file fails the install, naming the module, the version, the lock file and line, the pinned hash and the hash of what was downloaded; nothing is published.

Lock files are parsed strictly: each non-blank line is `<module> <version>[/go.mod] h1:<base64 sha256>`, anything else fails naming the file and line. A module path or version that could leave or confuse the store layout (a leading `/`, an empty, `.` or `..` element, a backslash, a NUL, a `!` or any character Go does not allow) fails the same way, as does a module path of more than 16 elements, and the same module version pinned to different hashes in two lock files fails naming both. The platform is ignored: module sources are the same everywhere.

## Using the store in an action

An action requests the store by role and label, with the label a target in its deps closure that defines it, and sees it read-only at `$SINDRI_TOOLCHAIN_<ROLE>`. The `go_*` rules request their `go_workspace` dep's store under the role `go_modules` (`$SINDRI_TOOLCHAIN_GO_MODULES`); a `genrule` names its own with `stores "<role>=<label>"`. Run Go with exactly this environment:

| Variable | Value |
|:--|:--|
| `GOMODCACHE` | `$SINDRI_TOOLCHAIN_<ROLE>` |
| `GOPROXY` | `off` |
| `GOFLAGS` | `-mod=readonly` |
| `GOSUMDB` | `off` |
| `GOTOOLCHAIN` | `local` |
| `GOENV` | `off` |
| `GOCACHE`, `GOPATH` | writable directories inside the action |
| `CGO_ENABLED` | `0`, unless the action brings a C toolchain |
| `GOWORK` | `off` for a single-module build; the `go.work` path in workspace mode |

With it, `go build`, `go test`, `go vet`, `go run`, `go list -m all`, `go mod graph` and `go mod verify` work offline against the read-only store, for a single module and in workspace mode with pins split between `go.sum` and `go.work.sum`. What does not work is anything that needs a module the lock files do not pin, or the module zips themselves: `go mod download`, `go get` and `go mod tidy`. Run those outside Sindri and commit the updated `go.sum`.

## Build and test

```sh
./sindri run //libs/zig/plugin-go:test           # unit tests (native)
./sindri build //libs/zig/plugin-go:wasm         # the module, sindri-out/libs/zig/plugin-go/plugin-go.wasm
./sindri run //libs/zig/plugin-go:fmt-check
./sindri run //libs/zig/plugin-go:sync-test      # sync through the engine on temporary workspaces
./sindri run //libs/zig/plugin-go:affected-test  # --affected through the engine and real module stores on temporary git repositories
./sindri test //libs/zig/plugin-go:fixture-single-check //libs/zig/plugin-go:fixture-work-check
```

The fixture targets are the store's end-to-end proof: `testdata/single` (one go.mod) and `testdata/work` (a go.work whose `golang.org/x/text` pin is only in go.work.sum) import `rsc.io/quote/v3`, and their genrules run `go vet`, `go test`, `go run` and `go list -m all` with the pinned `go` toolchain against their stores, with exactly the environment above: each store is defined by a `plugin_store` target (`:fixture-single-store`, `:fixture-work-store`) and requested by the genrule through its deps under the role `go_fixture_single` or `go_fixture_work` ([decision](../../../docs/decisions/2026-12-10-target-defined-plugin-stores.md)). The repository's own Go code ([`libs/go`](../../go)) is the sync and affected proof in place: the root module and the `libs/go/work-fixture` go.work.

- `src/go_sum.zig`: the `go.sum` / `go.work.sum` parser.
- `src/go_mod.zig`, `src/go_work.zig`: the `go.mod` and `go.work` parsers and their directive fingerprints.
- `src/go_source.zig`: the `.go` scanner (package clause, imports, `//go:build`, `//go:embed`).
- `src/module_path.zig`: module path and version checks and Go's escaping.
- `src/store.zig`: the plan over all lock files and the check round's `h1:` verification.
- `src/sync.zig`: the sync answer.
- `src/embed.zig`: `//go:embed` patterns against the path listing, and Go's `path.Match`.
- `src/go_root.zig`: Go workspace roots and their lock inputs.
- `src/semver.zig`: Go's semantic version order.
- `src/affected.zig`: the affected decision: the module graph, stable modules, import closures and the read rounds.
- `src/root.zig`: the capabilities; `src/wasm.zig`: the exports Sindri calls, through [sindri-plugin](../sindri-plugin/README.md).
