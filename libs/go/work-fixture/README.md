# Go workspace fixture

A Go workspace (`go.work`) of three modules, the second shape the Go plugin supports ([plugin-go](../../zig/plugin-go/README.md)): each module has its own `go.mod` and `go.sum`, and the workspace has no `go.work.sum`.

- `shared`: a library on the standard library only, with a printf wrapper `Sayf`.
- `quote`: a library on `shared` (a cross-module import) and `rsc.io/quote/v3` that calls `shared.Sayf`, so its `go_vet` checks the format through `shared`'s vet facts.
- `ids`: a library on `shared` and `github.com/google/uuid`.

A bump in `quote/go.mod` affects only the `quote` targets: the Go plugin narrows a lock-file change by reading the imports its packages reach from its own module store ([plugin-go](../../zig/plugin-go/README.md)). As a `*-fixture`, it is not a release-please component.

```sh
./sindri test //libs/go/work-fixture/...
```
