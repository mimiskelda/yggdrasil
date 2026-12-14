# yggdrasil

mimiskelda's public polyglot monorepo, managed with Sindri (`./sindri`). Projects move here from hoddmimir, a private monorepo, one at a time. The first is Sindri, a hermetic build system written in Zig with declarative KDL build files and pure build rules written in Zig, with its build rules and the libraries it is built from.

## Applications

Applications live under `apps/`.

- [Sindri](apps/sindri/README.md)

## Libraries

Libraries live under `libs/<lang>/<lib-name>/`.

Reusable infrastructure components (Pulumi component packages) will live under `infra/<provider>/<name>/` once they move here; none has yet. Deployed infrastructure is out of scope: stacks, their configuration, state references and account identifiers stay in hoddmimir, which builds its deployments from the components published here.

### Zig (`libs/zig/`)

- [Cross fixture](libs/zig/cross-fixture/README.md) (test fixture of cross-compiling Zig binaries with `zig_compile`'s `target`; not released)
- [curl](libs/zig/curl/README.md)
- [KDL](libs/zig/kdl/README.md)
- [Sindri rule library](libs/zig/sindri-rule/README.md)
- [Sindri plugin library](libs/zig/sindri-plugin/README.md)
- [Sindri Go plugin](libs/zig/plugin-go/README.md)
- [Sindri Rust plugin](libs/zig/plugin-rust/README.md)
- [Sindri Terraform / OpenTofu plugin](libs/zig/plugin-terraform/README.md)
- [Sindri TypeScript plugin](libs/zig/plugin-typescript/README.md)

### Build rules (`libs/zig/build-rules/`)

- [Build Rules](libs/zig/build-rules/README.md)

### Go (`libs/go/`)

One root Go module (`go.mod`, `go.sum`; the target `//:go-workspace`) and a `go.work` fixture, built offline through Sindri against the go plugin's module stores ([Go rules](libs/zig/build-rules/README.md#go)). The fixtures below are not released. `./sindri sync` derives each package's `go_library` or `go_binary`, `:test`, `:vet`, `:fmt` and `:fmt-check` targets from the imports. The Go plugin narrows a `go.mod`/`go.sum` change under `--affected` by reading the imports its packages reach from its own module store, with no generated file to commit ([plugin-go](libs/zig/plugin-go/README.md)). [Adding a Go package](CONTRIBUTING.md#go).

- [Greeting fixture](libs/go/greeting-fixture/README.md) (a shared Go library of the root module)
- [Quote fixture](libs/go/quote-fixture/README.md) (a Go binary on `rsc.io/quote/v3` and its transitive modules)
- [UUID fixture](libs/go/uuid-fixture/README.md) (a Go binary on `github.com/google/uuid`)
- [Go workspace fixture](libs/go/work-fixture/README.md) (a `go.work` of three modules)

### Rust (`libs/rust/`)

One root Cargo workspace (`Cargo.toml`, `Cargo.lock`; the target `//:cargo-workspace`), built offline through Sindri ([Rust rules](libs/zig/build-rules/README.md#rust)). Each crate has `:test`, `:fmt-check` and `:clippy` targets, and `//:cargo-lock` checks the lockfile. Crates are released with release-please and never published to crates.io (`publish = false`); the test fixtures (`*-fixture`) are not released. [Adding a crate](CONTRIBUTING.md#rust-crates).

- [Binary fixture](libs/rust/binary-fixture/README.md) (test fixture of the `rust_binary` and `rust_test` rules)
- [Cross fixture](libs/rust/cross-fixture/README.md) (test fixture of Rust cross-compilation, `cc`-crate C sources and Rust release assets)
- [Library fixture](libs/rust/library-fixture/README.md) (test fixture of the `rust_library` and `rust_test` rules)
- [Static library fixture](libs/rust/staticlib-fixture/README.md) (test fixture of the `rust_static_library` rule)

## Toolchains

Bun canary, Zig, Rust and Buf are pinned in two places, for two consumers:

- `mise.toml`: `mise install` provisions them for interactive shells, and the `./sindri` launcher uses mise's `zig` to build Sindri and puts it first on `PATH`, where Sindri finds it to compile the build rules.
- `WORKSPACE.kdl` `toolchain` nodes: build rules request toolchains by name, and Sindri downloads, verifies and mounts them read-only into each action itself, so actions do not depend on what is installed on the host (see [Sindri toolchains](apps/sindri/README.md#toolchains)).

Keep both in sync when bumping a toolchain (see [CONTRIBUTING.md](CONTRIBUTING.md#developer-setup)). The drift test `scripts/toolchain-pins.test.ts` (`./sindri run //:test-scripts`) fails when their versions, or the Bun archive URLs and checksums, differ.

## Decision records

Design decisions and the alternatives they rejected are recorded in [docs/decisions/](docs/decisions/README.md). New records are named `YYYY-MM-DD-short-title.md`; the numbered records up to `0237` keep their names, and those that came from hoddmimir keep their hoddmimir numbers. `bun scripts/decisions.ts` lists them all.

## Contributing

Only the owner contributes to this repository; it does not accept outside pull requests. See [CONTRIBUTING.md](CONTRIBUTING.md) for developer setup, validation and releases.

## License

[MIT](LICENSE).
