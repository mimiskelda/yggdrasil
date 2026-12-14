# A Go binary for a named platform links per package

- Status: Accepted
- Date: 2026-12-14
- Supersedes: [2026-12-14-go-rules-compile-per-package](2026-12-14-go-rules-compile-per-package.md) (its `go_binary` with `goos`/`goarch` keeping `go build`)

## Context

After per-package compiles ([2026-12-14-go-rules-compile-per-package](2026-12-14-go-rules-compile-per-package.md)), a `go_binary` with `goos`/`goarch` still ran `go build -trimpath` over the module store, recompiling the standard library, every third-party package and every workspace package per binary, and re-running on any `go.sum` change (HM-370). A rule sees no platform, its outputs are fixed paths, and a target's actions cannot vary by dependent; Sindri runs every action of every target it evaluates.

The `goos`/`goarch` of hoddmimir's release binaries (`regent`, the two tracker plugins and `protoscope`, each `native`) are a `select` on the host's `os` and `arch`: they always name the platform the build runs on, and the release pipeline builds each platform natively.

## Decision

- **`go_binary` with `goos`/`goarch`** has one link action on `Target` that never mounts the store. It compares the named platform with `go env GOOS`/`GOARCH` where it runs: when they match it links from the host's per-package archives, as a native `go_binary` does; otherwise it links, under `GOOS`/`GOARCH`, from the archives its workspace builds for that platform; when the workspace does not list the platform it fails, naming the fix.
- **`go_workspace`** takes `platforms`, a list of `GOOS/GOARCH`. For each, its standard library action also writes `<name>.<goos>_<goarch>.std.*` and its third-party action `<name>.<goos>_<goarch>.third_party/<path>.{x,a.tar}`, each a builder run under that `GOOS`/`GOARCH` after the host's (each run is parallel inside). `GoToolsInfo` and `GoThirdPartyInfo` key them by platform (`std_x@<goos>_<goarch>`, `x@<goos>_<goarch>:<path>`).
- **`go_library`** compiles once more per listed platform, in the same action and in parallel with the host compile, into `<name>.<goos>_<goarch>.{x,a}`, exposed as `x@…` and `link@…` (the closure's archives) in `GoPackageInfo`. A package with no files for a platform compiles to empty outputs (`-optional`), as does a third-party root with none. Vet facts stay host-only.
- The root workspace here lists `darwin/arm64`; `//libs/go/quote-fixture:darwin-arm64` cross-compiles to it and `:darwin-arm64-check` checks the arm64 Mach-O header.

Measured on a scratch copy of hoddmimir at `3ce1ae1e` (local plugin-go, `sync`, and each `native` target given its package's synced deps, which `sync` does not maintain for it yet), building the four `native` targets with an empty action cache, linux x64, 46 cores under a load of 20 to 80 from other builds, so times are rough; both rule sets ran on the same base:

| Run | Before (`9117b9c`): run / cached, wall | After: run / cached, wall |
|:--|:--|:--|
| Cold | 75 / 0, 79.8 s | 75 / 0, 39.2 s |
| Nothing changed | 0 / 75, 0.2 s | 0 / 75, 0.2 s |
| A string in a function body of `libs/go/xdg` | 5 / 70, 15.5 s | 5 / 70, 3.2 s |
| `github.com/BurntSushi/toml` v1.6.0 → v1.5.0 (imported by one package) | 7 / 68, 20.5 s | 5 / 70, 8.5 s |

The action counts match because both evaluate the same graph (the libraries the binaries depend on compile either way); before, each of the four links was a whole `go build` mounting the store, so after the bump links that do not reach the module re-ran as well.

## Alternatives rejected

- **Keep `go build` for a platform the workspace does not list:** the link would have to mount the store for the fallback, so every `goos`/`goarch` binary would re-run on any `go.sum` change.
- **One action per platform in each `go_library`:** a target's actions run in order and a dependent waits for all of them, so they would lengthen every compile chain; one action runs the platform compiles in parallel with the host's.
- **Compile a cross binary's closure inside its own action:** nothing would be shared between the binaries of a platform.
- **Configuration transitions in the engine:** the right long-term shape, but an engine change; `platforms` needs none.

## Consequences

- Listing a platform makes every build of the workspace compile it too (cached after the first): extra CPU, little wall time, since it runs beside the host compile.
- A `go_binary` that names its platform now needs the same `go_library` and `go_third_party` deps as a native one; `sync` does not keep a hand-written one in line yet (HM-366).
- The link action runs on `Target`, so a cross binary built on two hosts is two cache entries.

## Links

- HM-370; HM-367, HM-366.
