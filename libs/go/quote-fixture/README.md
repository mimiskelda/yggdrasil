# Quote fixture

A Go binary of the root Go module (`/go.mod`) that prints a greeting from [`greeting-fixture`](../greeting-fixture/README.md) and `rsc.io/quote/v3`, which brings in `rsc.io/sampler` and `golang.org/x/text` transitively. It is a test fixture of the Go rules and of the Go plugin's `affected` narrowing ([plugin-go](../../zig/plugin-go/README.md)): a bump of any of those three modules affects it, and a bump of `github.com/google/uuid` does not. `release-please.json` registers it as a `simple` component only because every `libs/<lang>/<name>` needs a release marker.

```sh
./sindri run //libs/go/quote-fixture        # build the binary
./sindri run //libs/go/quote-fixture:test   # its test, offline against the go_modules store
```
