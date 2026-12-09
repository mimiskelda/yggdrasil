# Greeting fixture

A Go library package of the root Go module (`/go.mod`), shared by [`quote-fixture`](../quote-fixture/README.md) and [`uuid-fixture`](../uuid-fixture/README.md). It is a test fixture of the Go rules and of the Go plugin's `sync` and `affected` capabilities ([plugin-go](../../zig/plugin-go/README.md)), not a library to use. It imports only the standard library, so no module bump affects it. `release-please.json` registers it as a `simple` component only because every `libs/<lang>/<name>` needs a release marker.

```sh
./sindri run //libs/go/greeting-fixture:test
```
