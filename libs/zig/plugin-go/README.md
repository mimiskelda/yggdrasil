# plugin-go

The Go [plugin](../../../apps/sindri/README.md#plugins). It is a Wasm module with one capability, `store` (store protocol 3): it turns the `go.sum` and `go.work.sum` files of a Go module or workspace into a read-only, fully extracted Go module cache (the `GOMODCACHE` layout), so `go build`, `go test` and the other commands that only read modules run offline inside a sandboxed action. It is pure: Sindri reads the lock files and passes them in, and the plugin has no disk, network, clock or environment.

## Declaring a store

A store lists every lock file whose pins it holds. The first is `lockfile=`; each `lockfile` child node adds more. The store name is free, and a workspace can declare several stores from this plugin.

A single module, `go.mod` and `go.sum` at the workspace root:

```kdl
// WORKSPACE.kdl
plugin "go" wasm="//libs/zig/plugin-go:wasm" {
    store "go_modules" lockfile="go.sum"
}
```

A Go workspace, `go.work` at the root with the modules `app` and `lib`:

```kdl
plugin "go" wasm="//libs/zig/plugin-go:wasm" {
    store "go_modules" lockfile="go.work.sum" {
        lockfile "app/go.sum" "lib/go.sum"
    }
}
```

Several independent modules without a `go.work` share one store that lists all their `go.sum` files (`lockfile="svc/a/go.sum" { lockfile "svc/b/go.sum" }`); a module version two lock files pin to the same hash is stored once.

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

An action requests the store like a toolchain and sees it read-only at `$SINDRI_TOOLCHAIN_<STORE>` (`$SINDRI_TOOLCHAIN_GO_MODULES` for `go_modules`). Run Go with exactly this environment:

| Variable | Value |
|:--|:--|
| `GOMODCACHE` | `$SINDRI_TOOLCHAIN_<STORE>` |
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
./sindri run //libs/zig/plugin-go:test        # unit tests (native)
./sindri build //libs/zig/plugin-go:wasm      # the module, sindri-out/libs/zig/plugin-go/plugin-go.wasm
./sindri run //libs/zig/plugin-go:fmt-check
./sindri test //libs/zig/plugin-go:fixture-single-check //libs/zig/plugin-go:fixture-work-check
```

The fixture targets are the end-to-end proof: `testdata/single` (one go.mod) and `testdata/work` (a go.work whose `golang.org/x/text` pin is only in go.work.sum) import `rsc.io/quote/v3`, and their genrules run `go vet`, `go test`, `go run` and `go list -m all` with the pinned `go` toolchain against the `go_fixture_single` and `go_fixture_work` stores (`WORKSPACE.kdl`), with exactly the environment above.

- `src/go_sum.zig`: the `go.sum` / `go.work.sum` parser.
- `src/module_path.zig`: module path and version checks and Go's escaping.
- `src/store.zig`: the plan over all lock files and the check round's `h1:` verification.
- `src/root.zig`: the capability answer.
- `src/wasm.zig`: the exports Sindri calls.
