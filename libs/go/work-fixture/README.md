# Go workspace fixture

A Go workspace (`go.work`) of three modules, the second shape the Go plugin supports ([plugin-go](../../zig/plugin-go/README.md)): each module has its own `go.mod` and `go.sum`, and the workspace has no `go.work.sum`.

- `shared`: a library on the standard library only.
- `quote`: a library on `shared` (a cross-module import) and `rsc.io/quote/v3`.
- `ids`: a library on `shared` and `github.com/google/uuid`.

`sindri-go-deps.json` is the workspace's dependency map; a bump in `quote/go.mod` affects only the `quote` targets. `release-please.json` registers it as a `simple` component only because every `libs/<lang>/<name>` needs a release marker.

```sh
./sindri test //libs/go/work-fixture/...
./sindri run //libs/go/work-fixture:go-deps   # regenerate the dependency map
```
