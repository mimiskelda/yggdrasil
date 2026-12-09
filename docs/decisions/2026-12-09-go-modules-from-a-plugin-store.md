# Go modules offline from a plugin store

- Status: Accepted
- Date: 2026-12-09
- Supersedes: [2026-12-07-sindri-plugins-sync-and-store](2026-12-07-sindri-plugins-sync-and-store.md) ("an archive's sha256 must appear verbatim in the lock file" as the only pin, and one lock file per store), [2026-12-07-bun-packages-from-the-typescript-plugin](2026-12-07-bun-packages-from-the-typescript-plugin.md) (store protocol 2 as the protocol Sindri speaks)

## Context

Go support in Sindri comes as a plugin, in three pieces: this one (a pinned Go toolchain and a store of the modules a workspace's go.sum files pin, so actions build offline), generic lock-file narrowing for `--affected` (engine), and the plugin's `sync` capability with the Go rules. The owner asked for two workspace shapes: one root go.mod / go.sum shared by many apps and libraries, and a go.work with a go.mod / go.sum per module plus go.work.sum; and for no Go code in the engine.

Store protocol 2 did not fit Go:

- go.sum pins a module only by `h1:`, Go's dirhash of the module zip's file tree (and of its go.mod), never by an archive sha256. Protocol 2 required every archive's sha256 or sha512 verbatim in the lock file.
- A module needs its zip and its go.mod, a raw file. Protocol 2 only unpacked archives, and plugin-written files must be small UTF-8 text.
- A go.work workspace verifies against several go.sum files and go.work.sum together. Protocol 2 took one lock file per store.

Go 1.26 was tested by hand before choosing a layout: with an extracted module cache (`<mod>@<ver>/` sources, `cache/download/<mod>/@v/<ver>.mod`, `.ziphash` holding the zip's `h1:` and `.info`, no zips), made read-only, `GOMODCACHE=<store> GOPROXY=off GOFLAGS=-mod=readonly GOSUMDB=off GOTOOLCHAIN=local` runs `go build`, `go test`, `go vet`, `go run`, `go list -m all`, `go mod graph` and `go mod verify` offline, in single-module and go.work mode, with pins split between a go.sum and go.work.sum. `go mod download` wants the zips and fails; actions do not need it.

## Decision

**Store protocol 3**, generic additions only (Sindri speaks only 3, as [2026-12-08-sindri-speaks-only-current-protocols](2026-12-08-sindri-speaks-only-current-protocols.md) requires; plugin-typescript, plugin-rust and plugin-terraform move to it unchanged in behaviour):

- **Several lock files.** `store "<name>" lockfile="<first>" { lockfile "<more>"… }`. The request carries `lockfiles`, every file in order. The key uses the lock file's sha256 when there is one (existing keys do not change) and a digest of every path and sha256 otherwise. The sync protocol still names each store's first lock file only.
- **`checked` pins.** An archive may be pinned by `checked`, a string that must occur verbatim in one of the lock files (the hash-in-lock rule still holds: no registry answer introduces a pin). Sindri does not hash the download against it; the plugin verifies the unpacked tree in the check round, which a plan with a `checked` archive must request, and answers with `verified`, the dests it checked. Sindri fails the install when a `checked` archive's dest is missing from it, so a plugin cannot skip one by accident. A `checked` archive may unpack only regular files and directories, because the listing the plugin checks holds only regular files; a symlink in one fails the install.
- **`file` format.** An archive with `format: "file"` is written unchanged to its dest, so binary or large single files (a go.mod, a jar) need no fetch round and count against the archive limit, not the 64-URL fetch limit.
- **Checked-pin cache.** A `checked` download goes into the CAS like any blob (content-addressed, so it gains no trust there), and `cache/pins/checked/<sha256 of the pin and format>` points at it only after a check round accepted it; a failed check drops the entries it read. The next store with the same module reuses the blob without the network, and the check still verifies it.

**plugin-go** (`libs/zig/plugin-go`) offers `store` 3:

- **Layout.** The store is the extracted, read-only module cache tested above, holding every module version the lock files pin: each `/go.mod h1:` line gives `cache/download/<esc mod>/@v/<esc ver>.mod` (a `file` archive from proxy.golang.org) and its `.info`; each zip line gives `<esc mod>@<esc ver>/` (the zip, its module path stripped) and its `.ziphash`. Every pinned module's go.mod is there, so the Go rules can read the whole requirement graph.
- **Verification.** Every archive is `checked` by its `h1:`; the check round computes Go's Hash1 from Sindri's listing (zip trees named `<mod>@<ver>/<file>`, a go.mod named `go.mod`), as plugin-terraform does for providers.
- **Shapes.** One root go.mod: `store "go_modules" lockfile="go.sum"`. A go.work: `lockfile="go.work.sum"` plus a `lockfile` child per module go.sum, one store for the workspace, since a Go build has one module cache. Independent modules: one store listing every go.sum (a module version has one `h1:`, so the union never conflicts; two lock files that disagree fail the install naming both).
- **Toolchain.** `toolchain "go"` 1.27.5 in `WORKSPACE.kdl`, the same in `mise.toml`, checked by `scripts/toolchain-pins.ts`.
- **Proof.** `//libs/zig/plugin-go:fixture-single` and `:fixture-work` run `go vet`, `go test` and `go run` with the pinned toolchain against the `go_fixture_single` and `go_fixture_work` stores, offline, on a module that imports `rsc.io/quote/v3` (and through it `rsc.io/sampler` and `golang.org/x/text`); in the go.work fixture `golang.org/x/text` is pinned only in go.work.sum.

## Alternatives rejected

- **A committed sha256 companion lock file:** already rejected in [2026-12-07-sindri-plugins-sync-and-store](2026-12-07-sindri-plugins-sync-and-store.md); it is a second source of truth that drifts from go.sum.
- **Engine-side `h1:` verification:** Go-specific code in the engine, which the owner ruled out.
- **Trusting the first download (sha256 learnt by the plugin):** the hash-in-lock rule would not hold.
- **A `GOPROXY=file://` tree of zips:** several stores would compose through a GOPROXY list, but every action would unpack every zip it uses into a writable module cache again, and per-package Go rules want sources on disk. The extracted cache is unpacked once per store.
- **A vendor directory (`-mod=vendor`):** per main module, not per workspace, and it drops the go.mod files of modules that contribute no package, which the rules need for the module graph.
- **Fetching go.mod files in fetch rounds:** 4 rounds of 64 URLs cap a store at 256 go.mod files, which real module graphs exceed, and response bodies are not verified against a pin.
- **One store per go.sum in a go.work:** a Go build reads one module cache, so the action could not combine them.
- **Reading go.work to find the go.sum files:** a plugin sees only its lock files, and the key must be computable without running it; the go.sum list is explicit in `WORKSPACE.kdl` instead.

## Consequences

- Sindri's next release is breaking: plugins that offer `store` 2 fail with "update the plugin", so the three released plugins are re-released at store 3 with it.
- Every `checked` module is verified after it is unpacked, so a tampered download is detected before the store is published, but it was in the CAS (unreferenced) meanwhile.
- A go.work's go.sum files must be listed in `WORKSPACE.kdl`; the Go `sync` capability (piece 3) can check that list against go.work.
- Modules come from proxy.golang.org only; private modules and other proxies are not supported yet.
- `go mod download`, `go get` and `go mod tidy` do not work in actions; they change or need what the lock files do not pin.

## Links

- `apps/sindri/README.md` (Store capability), `apps/sindri/src/engine/plugin_store.zig`, `libs/zig/plugin-go/README.md`, `libs/zig/plugin-go/BUILD.kdl`
