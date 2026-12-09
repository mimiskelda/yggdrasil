# UUID fixture

A Go binary of the root Go module (`/go.mod`) that prints a name-based UUID from `github.com/google/uuid` through [`greeting-fixture`](../greeting-fixture/README.md). It is a test fixture of the Go rules and of the Go plugin's `affected` narrowing ([plugin-go](../../zig/plugin-go/README.md)): a bump of `github.com/google/uuid` affects it, and a bump of `rsc.io/quote/v3` does not. `release-please.json` registers it as a `simple` component only because every `libs/<lang>/<name>` needs a release marker.

```sh
./sindri run //libs/go/uuid-fixture
./sindri run //libs/go/uuid-fixture:test
```
