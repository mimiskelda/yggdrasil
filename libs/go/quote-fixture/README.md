# Quote fixture

A Go binary of the root Go module (`/go.mod`) that prints a greeting from [`greeting-fixture`](../greeting-fixture/README.md) and `rsc.io/quote/v3`, which brings in `rsc.io/sampler` and `golang.org/x/text` transitively. It is a test fixture of the Go rules and of the Go plugin's `affected` narrowing ([plugin-go](../../zig/plugin-go/README.md)): a bump of any of those three modules affects it, and a bump of `github.com/google/uuid` does not. `darwin-arm64` cross-compiles it for `darwin/arm64`, which the root `go_workspace` lists in `platforms`, from per-package archives, and `darwin-arm64-check` checks that the result is an arm64 Mach-O binary. As a `*-fixture`, it is not a release-please component.

```sh
./sindri run //libs/go/quote-fixture        # build the binary
./sindri run //libs/go/quote-fixture:test   # its test, offline against the module store `//:go-workspace` defines
```
