# Sindri Build Rules

Every build rule used in this repository. Sindri (`apps/sindri/`) has no rules of its own. For a target with rule `<rule>`, it compiles `<rules_dir>/<rule>.zig` to Wasm with the mise-pinned `zig`, against the rule library [`libs/zig/sindri-rule`](../../zig/sindri-rule/README.md), and evaluates it in Wasmtime ([decision](../../../docs/decisions/2026-12-08-sindri-rules-in-zig.md)). `WORKSPACE.kdl` sets `rules_dir "libs/zig/build-rules"`. No rule assumes where it lives: another workspace can point `rules_dir` here, or [pin a published archive](#pinning-the-published-archive) of this directory, as long as it provides the [conventions below](#what-a-consuming-workspace-provides). If a BUILD.kdl rule has no matching `.zig` file, the build fails with an error that names the rule and the directory searched.

Rules are pure functions with no I/O. They receive the resolved target as data and return actions, an optional run spec, providers, and the depsets those refer to.

Every rule declares, in a top-level literal, the exact set of providers each of its targets carries, for example `pub const declared_providers = .{ "DefaultInfo", "TestInfo" };`. The rule library requires it and fails a result whose providers differ from it, and Sindri parses it from the source (string literals only, in one top-level `pub const`) to select targets by provider without evaluating them (`--provides`, `provides()`, `sindri test`; [decision 0109](../../../docs/decisions/0109-sindri-rule-declared-providers.md)). A provider a rule adds only to be selectable has no fields (`sr.target.withMarker`), like `PublishInfo`. A publish rule re-exports the provider of the artefact it ships, so a query tells its kinds of publish apart: `npm_publish` re-exports `NpmPackageInfo` and `github_release_asset` `ReleaseAssetInfo` (`sindri query --provides PublishInfo 'provides(NpmPackageInfo, //libs/...)'`; [decision 0116](../../../docs/decisions/0116-sindri-github-release-asset-rule.md)).

Sindri has a closed set of built-in behaviours, each a field-less provider: `TestInfo` (a test), `CheckInfo` (a check that writes nothing and reports a verdict), `FixInfo` (rewrites workspace files in place), `PublishInfo` and `ServeInfo`. A rule declares at most one of them, besides any number of other providers; a rule whose `declared_providers` holds two does not compile. A behaviour holds on every success path of the rule, cached action or run target alike, so a rule whose mode would depend on an attribute is two rules instead (`bun_fmt` and `bun_fmt_check`).

- `TestInfo` (`sr.target.asTest`): `bun_test`, `zig_test`, `rust_test`, `smoke_test` and `run_test`. `sindri test` selects the targets whose rule declares it; a new test rule opts in the same way.
- `CheckInfo` (`sr.target.asCheck`): `bun_fmt_check`, `bun_lint`, `bun_check`, `bun_fmt_check_workspace`, `bun_lint_workspace`, `bun_check_workspace`, `zig_fmt_check`, `roc_format_check`, `roc_check`, `rust_fmt_check`, `rust_clippy`, `cargo_lockfile`, `buf_lint`, `buf_breaking`, `buf_generate_check`, `release_config_check`, `terraform_fmt_check` and `terraform_validate`.
- `FixInfo` (`sr.target.asFix`): `bun_fmt`, `zig_fmt`, `roc_format`, `rust_fmt`, `buf_generate`, `release_config` and `terraform_fmt`. Each rejects the retired `check` attribute with an error naming its `_check` counterpart.
- `PublishInfo` (`sr.target.asPublish`): `npm_publish`, `github_release_asset`, `bun_deploy`, `terraform_apply`, `terraform_destroy` and `terraform_modules_vendor`. A wildcard pattern skips their targets, and `sindri run --dry-run` gives their run step `SINDRI_DRY_RUN=1`, which the rule or its script must honour; a `bun_deploy` target says its script does with `dry_run #true`, and without it refuses a dry run before the script starts; `terraform_apply` and `terraform_destroy` run `plan` (`plan -destroy`) instead, and `terraform_modules_vendor` downloads without replacing the vendored tree.
- `ServeInfo` (`sr.target.asServe`): `bun_serve`. A wildcard skips its targets; `sindri run` runs one alone, without the workspace default timeout.

Two more built-in providers are markers that `--affected` reads, not behaviours: a rule may declare either beside any one behaviour ([decision 0121](../../../docs/decisions/0121-sindri-retire-behavioural-tags.md); [Affected targets](../../../apps/sindri/README.md#affected-targets)).

- `AllPackagesInfo` (`sr.target.asAllPackages`): `bun_install`. The target acts on every Bun workspace package, so a lockfile or root manifest change affects it whichever package's dependencies changed.
- `WorkspaceInfo` (`sr.target.asWorkspace`): `bun_lint_workspace`, `bun_fmt_check_workspace`, `bun_check_workspace` and `release_config_check`. The target reads workspace files no `srcs` can list, so `--affected` always selects it.

Two target children belong to Sindri and never reach a rule: `tags` (selection) and `timeout` (the target's wall-clock limit, which overrides WORKSPACE.kdl's; see the [Sindri README](../../../apps/sindri/README.md#timeouts)).

## What a consuming workspace provides

The rules assume nothing about the workspace they build beyond these conventions ([decision 0148](../../../docs/decisions/0148-sindri-rules-from-a-pinned-archive.md)). `testdata/consumer` is a minimal workspace that follows them; `consumer.test.ts` (`//:test-rules-consumer`) copies it outside this repository, points its `rules_dir` back here and builds a Bun, a Buf and an npm package target.

- Root targets the rules' error messages and docs name, which the workspace's own targets list in `deps`:
  - `//:bun-workspace`: a `bun_workspace` target of the root `package.json`, `bun.lock` and `bunfig.toml` (and any lint or format settings), for every cached Bun action. It defines the typescript plugin's store of the packages its `bun.lock` pins.
  - `//:cargo-workspace`: a `cargo_workspace` target of the root `Cargo.toml`, `Cargo.lock` and `rustfmt.toml`, for every Rust action. It defines the rust plugin's crate store of its `Cargo.lock`.
  - `//:zig-cc-runtime`: a `zig_cc_runtime` target, for every Cargo target.
  - `//:buf-workspace`: `buf.yaml` and `buf.gen.yaml`, for the cached Buf actions.
  - `//<R>:go-workspace`: a `go_workspace` target in each Go workspace root `<R>` (the directory of a `go.work`, or of a `go.mod` no `go.work` uses), whose `srcs` are its lock files, for every Go target in that workspace. It defines the go plugin's store of the modules its `go.sum` / `go.work.sum` pin.
- `WORKSPACE.kdl` toolchains under the names the rules request: `bun` (the Bun rules get their package store from the `bun_workspace` dep, not from `WORKSPACE.kdl`; the workspace needs only a `plugin "typescript"` node), `buf`, `zig`, `rust`, `opentofu` (for the `terraform_*` rules unless a target names another), `roc` (only for the `roc_*` rules, which check a workspace's own Roc code), `go` (for the `go_*` rules, which get their module store from the `go_workspace` dep, not from `WORKSPACE.kdl`; the workspace needs only a `plugin "go"` node), and the ones a target names itself. `rule_scripts` is reserved (below).
- `zig` for Sindri itself: it compiles every rule with the workspace's Zig (`SINDRI_ZIG`, else `zig` on `PATH`; the `./sindri` launcher passes the mise pin). Nothing else compiles rules.
- Policy the rules take as attributes with no default: `npm_package`'s `policy` (a module exporting `scope` and `registry`, and for `npm_publish` `packageNames`), `release_config`'s and `release_config_check`'s `script`, and `buf_generate`'s and `buf_generate_check`'s `scope`, `header` and `gen_root`. Their `trees` and `plugin_binaries` declare the generated languages the rules do not know (see `buf_generate.zig` below).
- Layout the Buf rules fix: protos at `<org>/<name>/v<N>/` inside the `buf.yaml` module (wherever the module lives), generated packages under `<gen_root>/<lang>/<name>` with `<gen_root>/BUILD.kdl` as `//<gen_root>:tree`. The staging roots `ts` and `lua` (a plugin's `out:` in `buf.gen.yaml`) are split into TypeScript and Lua packages; any other output belongs to a tree the targets declare: `<lang>/<dir>`, which is both the plugin's `out:` and the package's place under `<gen_root>`, or `<lang>/*`, which keeps each directory under `<lang>/` as a package.

## Pinning the published archive

yggdrasil publishes these rules as an archive ([decision 0148](../../../docs/decisions/0148-sindri-rules-from-a-pinned-archive.md), [decision 0219](../../../docs/decisions/0219-publishing-the-rules-archive.md)). A workspace with no rules of its own pins one in `WORKSPACE.kdl`, in place of `rules_dir`:

```kdl
rules {
    http_archive url="https://github.com/mimiskelda/yggdrasil/releases/download/build-rules-v<version>/sindri-rules-<hash>.tar.gz" sha256="<sha256>"
}
```

- **A release** is the pin to use. Each `build-rules-v<version>` release carries `sindri-rules-<hash>.tar.gz` and `sindri-rules-<hash>.tar.gz.sha256`, whose first field is the `sha256` to pin. Release assets are never deleted.
- **A commit on main**: every rules change on main is published as the prerelease `sindri-rules-<hash>` (`https://github.com/mimiskelda/yggdrasil/releases/download/sindri-rules-<hash>/sindri-rules-<hash>.tar.gz`), for trying a rule change before it is released. Only the five newest are kept; move the pin to a release before yours is pruned (a machine that already extracted it keeps building offline).
- `<hash>` is the rules content hash: `bun libs/zig/build-rules/rules-archive.ts hash` prints it from a checkout without building. A change to a rule, the rule library (`sindri-rule/src/*.zig` and any file one directory below `src` that it embeds) or a script gives a new one, because the hash covers exactly the files the archive carries; no other file does ([decision](../../../docs/decisions/2026-12-08-inputs-name-source-files.md)).
- The releases are public, so the fetch needs no token. Sindri's archive fetch sends no credentials, so a fork published from a private repository cannot be pinned this way; use the local override instead.
- Pair the pin with a Sindri release that speaks the rule protocol `protocol_version` in `sindri-rule/src/protocol.zig` declares; a mismatch fails at load naming both versions.
- **Bumping it**: `sindri pin rules` downloads, verifies and extracts the new archive, prints its rule protocol (warning when the running Sindri does not speak it) and rewrites only `url=` and `sha256=` ([Sindri README, Pin](../../../apps/sindri/README.md#pin)). Releases cut after decision 0226 also carry `sindri-rules.sha256`, a stable-named copy of the checksum line, so a version or a hash fits a URL template:

  ```sh
  sindri pin rules 2.10.0 --from='https://github.com/mimiskelda/yggdrasil/releases/download/build-rules-v{}/sindri-rules.sha256'
  sindri pin rules <hash> --from='https://github.com/mimiskelda/yggdrasil/releases/download/sindri-rules-{}/sindri-rules-{}.tar.gz'
  ```

  Sindri cannot tell a release from a prerelease, so it does not warn about a per-hash pin: keep the hash form for trying a change.
- **Local override**: to change a rule while working in the consuming workspace, run Sindri with `--rules-dir <path to a yggdrasil checkout>/libs/zig/build-rules` (or `SINDRI_RULES_DIR`). It replaces the pin for that command.
- **Compiling nothing**: the publishing job compiles every rule from the archive into yggdrasil's remote cache (instance `yggdrasil`). A consumer whose remote cache token can read that instance, and which runs the same Zig, fetches each compiled rule instead of compiling it. Without it, the first build on a machine compiles the rules it uses, once.

The archive is built by `//libs/zig/build-rules:archive` (`rules-archive.ts pack`) and holds only sources: the top-level `*.zig` rules, the rule library as `sindri-rule/src/*.zig` plus any non-test file one directory below `src` that it embeds (none today) (from `libs/zig/sindri-rule`, `--zig-library`) and `scripts/*` (the [helper scripts](#helper-scripts-rule_scripts)), at the archive root, sorted, mtime 0, owner 0:0, modes 0644 or 0755, gzip with no name or time. It has no prebuilt Wasm: the consuming workspace's Sindri compiles each rule with its own Zig. The same sources give the same bytes. `consumer.test.ts` checks that a workspace pinned to it builds without compiling a rule the local tree already compiled, and that an archive for another rule protocol fails with both versions.

## Migrating across a breaking release

- **A `go_binary` for a named platform links per package** ([decision 2026-12-14-go-cross-builds-per-package](../../../docs/decisions/2026-12-14-go-cross-builds-per-package.md)). It no longer builds from the module store, so it needs the `go_library` and `go_third_party` deps a native `go_binary` of its package has (`sync` does not write them on a hand-written target yet: copy them from the package's synced `go_binary`); one whose `goos`/`goarch` always equal the platform it builds on (a `select` on the host's `os` and `arch`, as release binaries do) needs nothing else. One that cross-compiles, such as `goos "darwin"` built on Linux, fails naming the fix until its `go_workspace` lists the platform: add `platforms "darwin/arm64"` (one `GOOS/GOARCH` string per platform) to it; `./sindri sync` keeps the attribute. Vet facts ([decision 2026-12-14-go-vet-facts-from-compiles](../../../docs/decisions/2026-12-14-go-vet-facts-from-compiles.md)) need no change, but every Go target must come from the same rules release.
- **Go packages compile per package** ([decision 2026-12-14-go-rules-compile-per-package](../../../docs/decisions/2026-12-14-go-rules-compile-per-package.md)). Pin the new `plugin-go` together with these rules, run `./sindri sync` and commit what it writes: a `go_third_party` target per third-party import path in each Go workspace root, `go-workspace`'s deps on them, and each package target's direct deps on the ones it imports. Until sync has run, a package that imports a third-party path fails with `run ./sindri sync`. Every Go package a target imports must now be a `go_library`, because its sources are compiled once there and no longer by each importer: a generated Go package kept as a `filegroup` (a `buf_generate` tree `go/<dir>=filegroup`, listed as `(keep)` deps) fails with `import ... is not compiled by any dep of this target`. Route those with the pattern tree `go/*` instead (in `buf_generate` and `buf_generate_check`), delete the generated `filegroup` `BUILD.kdl` files under it, add its directory (such as `gen/go/**`) to the go plugin's `sync` `include`, let it depend on the workspace root in `visibility` if a rule confines it (the generated packages now depend on `//:go-workspace` and its `go_third_party` targets), remove the `(keep)` deps on the old filegroups, and run `./sindri sync`, which writes a `go_library` per generated package and the deps on it.
- **The Buf layout and the npm policy file are the consumer's** ([decision 2026-12-07-consumer-supplied-buf-layout-and-npm-policy](../../../docs/decisions/2026-12-07-consumer-supplied-buf-layout-and-npm-policy.md)). Every `buf_generate` and `buf_generate_check` that uses the packaged generator needs `header` and `gen_root`; to keep the generated files as they were, set `header "Generated by ./sindri run //proto:generate from proto/. DO NOT EDIT."` and `gen_root "gen"`, then regenerate: only the comment of `gen/BUILD.kdl` changes. `npm_publish` imports the policy from its run's inputs instead of the workspace, so a policy that reads other workspace files finds them through `SINDRI_WORKSPACE_ROOT`, which every run step gets, not from its own location.
- **`npm_publish` takes the names to privacy-check from the policy** ([decision 0224](../../../docs/decisions/0224-npm-publish-names-from-the-policy.md)). It no longer reads `release-please-config.json` or passes `--release-config`. Export `packageNames` from the npm policy module, for example to keep the old set:

  ```ts
  import { fileURLToPath } from 'node:url';

  export async function packageNames(): Promise<string[]> {
    const root = `${process.env.SINDRI_WORKSPACE_ROOT ?? fileURLToPath(new URL('..', import.meta.url))}/`;
    const config = await Bun.file(`${root}release-please-config.json`).json();
    const names = [];
    for (const [dir, entry] of Object.entries(config.packages)) {
      if (entry['release-type'] !== 'node') continue;
      const manifest = Bun.file(`${root}${dir}/package.json`);
      if (!(await manifest.exists())) continue;
      const { name } = await manifest.json();
      if (typeof name === 'string' && name.startsWith(scope)) names.push(name);
    }
    return names;
  }
  ```

  `npm_publish` runs it with `SINDRI_WORKSPACE_ROOT` set; the fallback assumes the policy sits one directory below the workspace root (such as `scripts/npm-package-policy.ts`). Do not resolve workspace files from the module's own location: the publish imports the policy from its run's inputs and runs in a temporary directory.

## Helper scripts (`rule_scripts`)

The programs rules run that are part of what a rule does (`buf-generate.ts` with `buf-generate-routing.ts`, `npm-package-checks.ts`, `npm-publish.ts`, and `workspace-lock.ts`, which every Bun run step's workspace install runs under) live in `scripts/`. A rule never names them by a workspace path: it requests the reserved toolchain-style mount `rule_scripts` in an action's or run spec's `toolchains` and runs `Cmd.init("bun").args(ctx, &.{.{ .toolchain_path = .{ .name = "rule_scripts", .path = "buf-generate.ts" } }})`, which renders as `bun "$SINDRI_TOOLCHAIN_RULE_SCRIPTS"/'buf-generate.ts'`. Scripts there may import only each other and runtime built-ins; their tests live outside `scripts/` (everything under it ships with the rules). Scripts that encode a workspace's policy are not here: the workspace supplies them through an attribute.

The mount's contract, which a rules archive keeps too:

- **Where:** `<rules root>/scripts`, where the rules root is `rules_dir` (resolved against the workspace root; it may lie outside the workspace) or, for an archive, its extracted tree. `WORKSPACE.kdl` may not use `rule_scripts` as a `toolchain` name, and a store request may not use it as a role.
- **Digest:** the Merkle root (REAPI `Directory` tree) of that directory: every regular file by relative path, content digest and executable bit, nothing skipped; a symlink or special file fails the build. The action key takes `sha256("sindri-rule-scripts-v1\0" ‖ root hash ‖ u64le(root size))`, and remote execution grafts the tree itself. Locally, file contents go through the source stat cache (keyed workspace-relative inside the workspace, absolute outside). The digest is part of the action key of exactly the actions that request the mount, as a toolchain's digest is, so changing a script re-runs those actions and no others. It depends only on the directory's contents, so a local tree and its archive give the same keys. Sindri computes it once per process, during analysis, only when some target requests the mount.
- **What an action sees:** `SINDRI_TOOLCHAIN_RULE_SCRIPTS`, an absolute path to the directory (read-only under bwrap and remotely). Locally the action's `_toolchains/rule_scripts` is a symlink to the directory itself and the variable names that link (so the directory is writable without a sandbox, and a script edited during a build runs under the key computed at analysis; the scripts must not write there); under bwrap it is a read-only bind at `/sindri/toolchains/rule_scripts`; under remote execution the tree is grafted into the input root at `_toolchains/rule_scripts` and the engine launcher ([decision 0146](../../../docs/decisions/0146-sindri-remote-toolchain-launcher.md)) exports `SINDRI_TOOLCHAIN_RULE_SCRIPTS="$PWD/_toolchains/rule_scripts"`. A run target gets the directory's absolute path.
- No machine path enters a rule input, and the rule protocol does not change.

## Rules

Generic rules:

- `genrule.zig`: Runs `cmd` with `/bin/sh -c` over `srcs` and the files of `deps` to produce `outs` (or `out`). The rule qualifies output paths with the package path. `PATH=/usr/bin:/bin` can be overridden or extended by `env "K=V"` entries, and `toolchains` (a name or a list) puts pinned toolchains ahead of it on `PATH` (see [Toolchains](#toolchains)). `stores` (a `role=label` entry or a list) requests the plugin stores of `plugin_store` deps under those roles (see [Target-defined stores](#target-defined-stores)).
- `concat_files.zig`: Concatenates the files of `deps` and its own `srcs` into `out`. Duplicates are dropped and the first occurrence wins. `out` defaults to `<name>.concat`.
- `run_binary.zig`: Runs `entrypoint` (a string or a list of strings, required, non-empty) over `srcs` and the files of `deps`. Only the host variables named in `pass_through_env` are passed; names and `PREFIX*` patterns both work.
- `run_test.zig`: `run_binary` (same attributes) as a test: it passes when `entrypoint` exits 0. For checks of build outputs no other test rule covers (`//:rust-toolchain-check`, `//libs/rust/cross-fixture:check-linux`). Exposes `TestInfo`.
- `smoke_test.zig`: Runs the executable from a dep's `ExecutableInfo` (for example a `bun_compile` target) once with `args`, in a fresh empty home with only `PATH=/usr/bin:/bin`, and checks `exit_code` (default `0`) and at most one of `expected_output` (exact), `output_matches` (`grep -E`) or `expected_output_from` (a package-relative JSON file and field, default `version`). Runnable; `sindri run` runs the dep target first. `expected_output_from` reads the file with the pinned `bun` toolchain. Exposes `TestInfo`. Its shell is a `Script` step (`script_lines`) that gets the executable and the check as quoted variables and defines `smoke_run`, then a `Run` of `smoke_run` with `args` as typed arguments; `smoke_test.test.mjs` runs that step as it renders.
- `release_asset.zig`: Stages the executable from its deps' `ExecutableInfo` (typically `smoke_test` targets) as `<out_dir>/<asset_name>-<os>-<arch>` plus a `.sha256` sidecar (`out_dir` defaults to `dist/release-assets`), after checking that its format and CPU match `os` and `arch` (`x64` or `arm64`): an ELF `e_machine` for `linux`, a Mach-O `cputype` for `darwin` (a universal binary needs a slice for `arch`). Set `os` and `arch` with `select` so `sindri run --os/--arch` picks them. With `version_from` (a package-relative JSON file and optionally a field, default `version`, read with the `bun` toolchain) the asset embeds that version: the step fails when the field is missing or empty and writes it to `<asset>.version`, which `github_release_asset` binds the release version to. Exposes `ReleaseAssetInfo` (`path`, `version_file`) and re-exports `ExecutableInfo`. Runnable; `sindri run` runs the dep targets first (each once). Its shell is `Script` steps with the asset as quoted variables: the format check (`check_lines`), the version (`version_lines`, only with `version_from`) and the staging (`stage_lines`); `release_asset.test.mjs` runs them as the run step renders them.
- `github_release_asset.zig`: Uploads the asset of its `release_asset` dep (exactly one, found through `ReleaseAssetInfo`) and its `.sha256` to one existing GitHub release with `gh release upload`, then checks the release lists both. `sindri run` builds and validates the asset first; the run step only checks the asset against its `.sha256` and uploads it. The release is passed in after `--`, never computed: `--tag <tag>` (required; the release must exist, the rule never creates or edits one), `--version <version>` (the tag must end with `-v<version>`, and an asset with a `.version` requires it and must match), `--clobber` and `--dry-run`. `sindri run --dry-run` (`SINDRI_DRY_RUN=1`) runs every check that needs no network and prints the upload without calling `gh`. `gh` comes from the host `PATH`; `GH_TOKEN`, `GITHUB_TOKEN`, `GH_REPO` and `GH_HOST` pass through. Declares `PublishInfo` and re-exports `ReleaseAssetInfo`.
- `ts_library.zig`, `zig_library.zig`, `zig_binary.zig`: Source groups. They have no actions and expose `srcs` plus the files of `deps` as `DefaultInfo.files`. `ts_library` also forwards its deps' `BunWorkspaceInfo` (`store` is `""` when they reach no Bun workspace), so a Bun target that depends on the library finds the workspace's store.
- `bun_workspace.zig`: A Bun workspace's `package.json`, `bun.lock` and `bunfig.toml` as a source group, plus `BunWorkspaceInfo` (`store`, its own label) and `StoreInfo` (its label, plugin `typescript`); it defines the typescript plugin's store over its own `bun.lock`, which must be among its `srcs`. See [Bun](#bun).
- `filegroup.zig`: A source group that belongs to no language, like `ts_library`: no actions, and `DefaultInfo.files` is `srcs` plus the files of `deps`. For workspace-level files of a toolchain that has no library rule of its own ([decision 2026-12-09-filegroup-rule](../../../docs/decisions/2026-12-09-filegroup-rule.md)); a package's sources use its language's rule.
- `plugin_store.zig`: Defines the store of the plugin `plugin` (required) over its `srcs`, the lock files (at least one), in order: a source group of the lock files that also exposes `StoreInfo` (`label`, its own label, and `plugin`) and returns the store definition. See [Target-defined stores](#target-defined-stores).
- `terraform_module.zig`: A Terraform or OpenTofu module's source files, as a source group like `ts_library`: no actions, no toolchain and no network, and `DefaultInfo.files` is `srcs` plus the files of `deps` (the local modules it calls), so a change in a called module affects its callers. It also exposes `TerraformModuleInfo` (`dir`, the module's directory, and `store`, its own label when it defines a store, else empty), which the other `terraform_*` rules ([Terraform / OpenTofu](#terraform--opentofu)) find the module by. When its `srcs` hold the module's own lock file (`.terraform.lock.hcl` in its directory, not a subdirectory), it defines the `terraform` plugin's store from it, identified by its label, which `terraform_validate` mounts; `WORKSPACE.kdl` then needs a `plugin "terraform"` node ([decision `2026-12-10-target-defined-plugin-stores`](../../../docs/decisions/2026-12-10-target-defined-plugin-stores.md)). It declares and always returns `StoreInfo`, so `--affected` learns its store when the lock file changes. The [`terraform` sync resolver](../../zig/plugin-terraform/README.md) creates these targets and keeps their `srcs` and `deps` in line ([decision 0229](../../../docs/decisions/0229-terraform-sync-resolver.md)).

Repository workflow rules (runnable with `sindri run`):

Bun rules request the pinned `bun` toolchain and call `bun` by name. Most of them are **cached actions** (`sr.bun.cachedTarget`): the command runs in Sindri's sandbox over the target's declared inputs (`srcs` and the files of `deps`) and is skipped while those inputs, `bun.lock` and the Bun pin are unchanged.

- **`node_modules`.** An action that needs dependencies runs `bun install --frozen-lockfile --offline` inside its sandbox. Bun installs only the workspace packages whose `package.json` is among the inputs, exactly as `bun.lock` pins them, from the read-only package store Sindri fetched from the lockfile (the typescript plugin's store, defined by the `bun_workspace` target, requested beside the `bun` toolchain under the role `bun_packages` with the label from `BunWorkspaceInfo`; see [Target-defined stores](#target-defined-stores) and the [plugin's README](../../zig/plugin-typescript/README.md#store)). An installing action reads `BunWorkspaceInfo` from its direct deps (`//:bun-workspace` itself, or a `ts_library` that forwards it) and fails at analysis when they reach none (`add the workspace's bun_workspace target ... to its deps`) or two different ones. The script links the store's entries into a writable cache directory, `.sindri-bun-cache` in the exec root, because Bun will not use a read-only one. No action needs the network or sets `requires-network`. The install is the `install` flag of `sr.bun.cachedTarget`; `bun lint` and `bun fmt --check` need no install.
- **Inputs.** Bun targets in packages depend on `//:bun-workspace` (the `bun_workspace` target of the root `package.json`, `bun.lock`, `bunfig.toml` and `.prettierignore`) and on the package's `ts_library`, whose `srcs` must cover every file the tests read (fixtures under `testdata/`, for example): the sandbox has nothing else.
- **Environment.** `HOME` is a fresh directory in the sandbox, `TMPDIR` is `/tmp` and `PATH` is the toolchain plus `/usr/bin:/bin`.
- **Output.** The action's own output is what Sindri captures and prints: on stderr after it runs and again on a cache hit (`From <action> (cached):`, which `--no-action-output` hides), and in the failure report (its tail, with the full output in `.sindri/logs/`) when it fails; a failing action is not cached. No log file is written. `sindri run` builds the action first and copies its outputs into the workspace (`bun_compile`, `bun_build`). Arguments after `--` re-run the steps in the workspace with them, after `bun install --frozen-lockfile`, uncached.
- **`hermetic #false`** turns a cached `bun_test` back into a run target in the workspace, uncached, for tests that run `./sindri` or read outside a sandbox (`//:test-actions`, `//:test-stacks`); their `srcs` and `deps` are still what `--affected` selects them by. `bun_lint`, `bun_fmt_check` and `bun_check` are always cached and reject `hermetic`, naming their `_workspace` rule: the whole-tree checks (`//:lint`, `//:fmt-check`, `//:check`), whose inputs cannot be listed, use `bun_lint_workspace`, `bun_fmt_check_workspace` and `bun_check_workspace`.

Run targets (`bun_install`, `bun_run`, `bun_fmt`, the `bun_*_workspace` checks, and a `hermetic #false` `bun_test`) run from the workspace root after `bun install --frozen-lockfile`, and arguments after `--` on `sindri run` are appended to the Bun command. Bun's own output (the install banner, dependency builds) goes to stderr, so the program's stdout stays clean for redirection.

The install writes the shared `node_modules`, and Sindri runs run steps concurrently, so it runs under `scripts/workspace-lock.ts` (from the [`rule_scripts` mount](#helper-scripts-rule_scripts)): an exclusive `flock(2)` on a file named after the workspace root in `${XDG_CACHE_HOME:-~/.cache}/sindri/workspace-locks/` (private to the user, opened without following a symlink), held only while `bun install` runs and released when it exits, however it exits; signals the script receives go to the install, and it waits for the install to end. `bun_install`'s second install, with the arguments after `--`, runs under it too. Installs in one workspace run one at a time (from any number of Sindri processes); the commands after them, such as the tests of every `hermetic #false` `bun_test`, still run in parallel. The run step names no Sindri lock, which would hold for the whole step and serialize the commands too ([decision 2026-12-08-bun-workspace-install-lock](../../../docs/decisions/2026-12-08-bun-workspace-install-lock.md)). Where Bun cannot load `flock` (no glibc, musl or macOS libc), the script warns and installs without the lock.

- `bun_install.zig`: Installs the workspace from `bun.lock` (`bun install --frozen-lockfile`). Run target. Declares `AllPackagesInfo`.
- `bun_test.zig`: Runs tests: `bun test ./<path>...` for `paths` (skipping test files that match `exclude`); else, for `package_name` (required without `paths`), builds `<name>...` and runs its `test` script. Cached action; `hermetic #false` makes it a run target, to which `pass_through_env` adds host variables (a cached test rejects it). Exposes `TestInfo`. `./sindri test //...` runs every package's tests.
- `bun_fmt.zig`: Formats `paths` (default `.`) with `bun fmt`. Run target, since it rewrites files.
- `bun_fmt_check.zig`: Checks that `paths` (default `.`) are formatted (`bun fmt --check`). Cached action; rejects `hermetic`.
- `bun_lint.zig`: Lints `paths` (default `.`) with `bun lint`. Cached action; rejects `hermetic`.
- `bun_check.zig`: Type-checks with `bun check --build -p` for each of `tsconfigs` (default `tsconfig.json`), stopping at the first that fails, then for each argument after `--` (`sr.bun.typeCheck`: one `Run` per tsconfig, then a `RunEach` over the extra ones). Cached action; rejects `hermetic`.
- `bun_fmt_check_workspace.zig`, `bun_lint_workspace.zig`, `bun_check_workspace.zig`: The same checks over the workspace (`paths` and `tsconfigs` workspace-relative), for whole-tree checks whose inputs cannot be listed. Run targets, uncached. Declare `WorkspaceInfo`.
- `bun_run.zig`: Runs `bun run <script>` in the package directory for `script`; else `bun <entry_point>` from the root; else `bun "$@"`. `pass_through_env` adds host variables; `toolchains` requests pinned toolchains besides `bun` (for example `pulumi`). `package_name` names the workspace package whose workspace dependencies (not the package itself; `bun run --filter '<name>^...' --if-present build`) are built first, for an entry point that imports workspace libraries, which export their built `dist/`. Run target.
- `bun_deploy.zig`, `bun_serve.zig`: `bun_run` (same attributes, `sr.bun.scriptOrEntryTarget`) for a script that changes the outside world (a stack's `pulumi`, a deploy; `PublishInfo`) or never finishes (a dev server; `ServeInfo`).
- `bun_build.zig`: Bundles `entry_points` (required) into `outdir` (default `dist/<package>`) with `bun build`; `target` defaults to `bun`, and `flags` adds options. Cached action whose outputs are `outs` (relative to `outdir`; default: each entry point's name with `.js`).
- `bun_compile.zig`: Compiles `entry_point` to a standalone executable at `output_path` (both required) with `bun build --compile --aot`; `aot #false` drops `--aot`, `flags` adds options, and `package_name` names a workspace package to build (with its dependencies) first. Cached action; its run step copies the executable to `output_path`. It exposes `ExecutableInfo` for `smoke_test` and `release_asset`.
- `npm_package.zig`: Packs a workspace TypeScript package into a validated archive, `dist/<package dir>/<scope>-<name>.tgz` (the version is inside the archive). Two cached actions:
  - The pack action builds the package and its workspace dependencies (`bun run --filter '<name>...' build`, after `bun install --frozen-lockfile`) and packs it with `bun pm pack`. Its inputs are `srcs` (list `README.md` there) and the files of `deps`, which must include `//:bun-workspace` and the package's `ts_library`, but not the policy.
  - The validation action runs the rules' deterministic archive checks (`scripts/npm-package-checks.ts` here, run from the [`rule_scripts` mount](#helper-scripts-rule_scripts)) offline: a name in the policy's scope and a valid version, the policy's registry with restricted access, no unresolved `workspace:` ranges, no tests, TypeScript sources or credentials files. The policy is the consuming workspace's: the required `policy` attribute (no default) names one of `deps` whose single file is a module exporting `scope` (such as `@acme/`) and `registry` (an `https:` URL). Only this action reads it, so changing the policy, or a check script, revalidates archives without repacking them. The policy may be a source file or a generated one: `NpmPackageInfo.publish_files` carries it with the archive, and `npm_publish` reads it from its run's inputs, not the workspace. The policy target provides that one file; a policy that reads other workspace files finds them through `SINDRI_WORKSPACE_ROOT`.

  Both are built from `Action` steps; Sindri prints their output, also on a cache hit. The validation action has no outputs: Sindri runs every action of a dependency before its dependents, so nothing uses an archive that failed the checks. `DefaultInfo.files` holds the archive, and the `NpmPackageInfo` provider names it. The run step copies the archive into the workspace.
- `npm_publish.zig`: Publishes the validated archive of its `npm_package` dep (exactly one, found through `NpmPackageInfo`) to private GitHub Packages npm with `bun publish`, with privacy checks before and after upload and a lockfile (`scripts/npm-publish.ts` from the `rule_scripts` mount). The scope, registry and GitHub organisation come from the archive's npm policy (`NpmPackageInfo.policy`); the privacy checks also cover every package the policy's `packageNames` export lists: a string array or a (possibly async) function returning one, every name in the policy's scope ([decision 0224](../../../docs/decisions/0224-npm-publish-names-from-the-policy.md)). The rule reads nothing else from the workspace; how the policy finds the names (a list, its own `release-please-config.json`, the package manifests) is the workspace's business. A policy without `packageNames` fails the publish before any lookup, naming the export to add. `sindri run` builds and validates the archive first and the run step uploads that archive as is; nothing is rebuilt at publish time. Arguments after `--` go to the script (`--dry-run`, `--version`, `--tag`, and for a release driver the nonce-bound `--privacy-guard-record`, `--privacy-guard` and `--privacy-guard-verify`, which check every package once before and once after a release instead of in every publish; [decision 0220](../../../docs/decisions/0220-npm-privacy-guard-once-per-release.md)). Re-exports `NpmPackageInfo`.
- `zig_test.zig`: Runs a Zig package's tests (`zig build test --summary all`) in a cached action, like the Bun ones; `hermetic #false` makes it an uncached run target in the workspace. `flags` adds options to `zig build test`, in the action and in the workspace run (`//apps/sindri:toolchain-test` filters the tests with `-Dtest-filter=`). It runs the tests it builds, so it builds for the host only and fails on a `target` attribute. Exposes `TestInfo`. See [Zig tests](#zig-tests).
- `zig_cache.zig`: Runs `zig build <step>` (`step`, default `test`) in a cached action with a fresh Zig cache and writes that global cache to `<package>/<name>.tar.xz`, the seed of the `zig_test` actions that depend on it. Not runnable; `sindri build` builds it. See [Zig tests](#zig-tests).
- `zig_install.zig`: Runs `zig build <step> --prefix <name>` (`step`, `option` and `outs` required; `flags` adds options) in a cached action like `zig_test`'s and declares `outs`, the files it installs under `<package>/<name>`. Its dependents' Zig actions get `-D<option>=<that prefix>` (their uncached `--` re-runs do not). Not runnable; `sindri build` builds it. See [Zig tests](#zig-tests).
- `zig_compile.zig`: Builds the Zig package with `zig build -Doptimize=<optimize>` (default `ReleaseFast`; `flags` adds options) into a temporary `--prefix` and copies its `bin/<binary>` (default: the last component of `output_path`) to `output_path` (workspace-relative, required) with mode 755, built from `Action` steps (`TempDir`, `Run`, and a `Script` for the copy). `srcs` and the files of `deps` are its inputs. Each `rust_static_library` dep becomes `-D<zig_option>=<archive>`, the path relative to the package directory (see [Rust](#rust)). It exposes `ExecutableInfo` for `smoke_test` and `release_asset`. With `target` (a Zig target such as `aarch64-macos.15.0`, usually a `select` on `os` and `arch`) it builds for that target in a cached action instead, which any host can run; see [Cross-compiling Zig binaries](#cross-compiling-zig-binaries).
- `zig_fmt.zig`: Formats `srcs` (`.zig`/`.zon` files, required) with `zig fmt`.
- `zig_fmt_check.zig`: Checks that `srcs` (`.zig`/`.zon` files, required) are formatted (`zig fmt --check`) in a cached action, as `rust_fmt_check` and `go_fmt_check` do.
- `roc_format.zig`: Formats `srcs` (`.roc` files, required) with `roc fmt`.
- `roc_format_check.zig`: Checks that `srcs` (`.roc` files, required) are formatted (`roc fmt --check`).
- `roc_check.zig`: Runs `roc check` on each of `srcs` (`.roc` files, required), then on each argument after `--`, and fails after the last one if any file has problems (an `Action` `RunEach` step).
- `buf_lint.zig`: Runs `buf lint` over the Buf workspace. Cached action over `srcs` (the `.proto` files) and the files of `deps`, which must include `buf.yaml` (`//:buf-workspace`); Buf sees only those inputs. Its output is the action's, which Sindri prints (no log file). Arguments after `--` re-run `buf lint` in the workspace with them, uncached.
- `buf_generate.zig`: Runs `bun <generator>` (default: the rules' `scripts/buf-generate.ts`, from the `rule_scripts` mount; `generator` names a workspace script instead) with `buf` and `bun` from their toolchains and `node_modules` installed. The workspace's values are attributes that become the generator's options, with nothing assumed when they are absent: `scope` (the generated packages' npm scope without `@`), `header` (the line every generated file starts with, as a comment, and every generated `package.json` has as its `description`) and `gen_root` (the workspace-relative directory of the generated tree, without `.` or `..` segments), all three required for the packaged generator, `vendor` (package-relative directory of vendored protos, one subdirectory per upstream) `build_plugins` (workspace packages whose workspace dependencies are built before `buf generate`), `trees` and `plugin_binaries` (below). The generator runs `buf generate` (`buf.gen.yaml`) into a staging tree, routes the output into the committed `<gen_root>/<lang>/<name>` packages and `<gen_root>/BUILD.kdl` (`//<gen_root>:tree`, with one dep per package) (`buf-generate-routing.ts`, the pure part, with its tests) and replaces everything it owns under `<gen_root>/`; `--check` reports drift and writes nothing. A run target, uncached, because it rewrites source files.
  - **Other languages** ([decision 2026-12-12-buf-generate-declared-trees](../../../docs/decisions/2026-12-12-buf-generate-declared-trees.md)). `trees "<lang>/<dir>=<rule>"` (one entry per tree, such as `"zig/proto=zig_library"`) keeps everything the plugins write to `out: <lang>/<dir>` as one package, `<gen_root>/<lang>/<dir>`, unchanged, and writes its `BUILD.kdl`: the header and one `<rule> "<dir>"` target whose `srcs` name every file of the tree. Several plugins may write to one tree; a file the package needs beside a plugin's output (an index, a `build.zig`) comes from a plugin too, so the check covers it. A tree with no output, a `BUILD.kdl` in the output, and a file under a package's `dist/` or `node_modules/` are errors. `//<gen_root>:tree` gets a dep on each tree like on every other package.
  - **Pattern trees** ([decision 2026-12-14-buf-generate-pattern-trees](../../../docs/decisions/2026-12-14-buf-generate-pattern-trees.md)). `trees "<lang>/*"` (no rule) keeps every directory the plugins write under `out: <lang>/<dir>` unchanged as `<gen_root>/<lang>/<dir>`. It writes no `BUILD.kdl` there, so a sync plugin can derive the targets and deps (for Go, add `<gen_root>/go/**` to the go plugin's sync `include`). A committed `BUILD.kdl` under a pattern tree is neither rewritten nor removed nor reported while a generated file lies at or below its directory. Once none does, it is stale: generation removes it and the check reports it. A literal tree of the same language keeps its own directory. A file directly in `<lang>/`, and a `BUILD.kdl` from a plugin, are errors. `//<gen_root>:tree` has deps only on the packages whose `BUILD.kdl` the generator writes; its glob still covers the pattern trees' files. Output that no tree and no built-in router takes fails with `unexpected generated file; no tree takes it`, which names the `trees` entries to add to both targets.
  - **Plugins a target builds.** `plugin_binaries` names workspace-relative files that deps build (a `zig_install`'s `<package>/<name>/bin/protoc-gen-zig`, a `genrule`'s output), for `buf.gen.yaml` to name as `local: <that path>`. The run target copies each from its inputs into the workspace at the same path before generating, so the one path works in the workspace and in the check's sandbox; ignore those paths in Git. The plugin's source is pinned where its target is, in the consuming workspace.
- `buf_generate_check.zig`: Runs the `buf_generate` generator with `--check`, which fails on drift and writes nothing, as a cached action (`sr.bun.cachedTarget` with the offline install) whose inputs must cover everything generation reads: `//:bun-workspace`, `//:buf-workspace`, a workspace `generator` if one is set (the packaged one is the `rule_scripts` mount, part of the action key), the plugins with their workspace dependencies, the targets that build `plugin_binaries` (the action stops with a hint when one is missing), and the committed generated tree (`//<gen_root>:tree`). A committed file missing from the inputs reads as missing and fails the check; a stale file the inputs miss goes unnoticed.
- `buf_breaking.zig`: Runs `buf breaking` against a Git ref: `origin/$GITHUB_BASE_REF` when set, else `origin/main`, or `-- --against <ref>`, and compares with the merge-base of `HEAD` and that ref (the ref itself without shared history), so contracts the ref gained after the branch forked do not read as deleted. The module directory is the target's package. It builds images of the current tree and of the ref's `buf.yaml` and module directory (`git archive`), because Buf refuses to compare workspaces with different module counts, and passes without running Buf while the ref has no `.proto` files there. `paths` limits the comparison (`buf breaking --path`). Its shell is a `Script` step whose lines (`script_lines`) get the module and paths as quoted variables; `buf_breaking.test.mjs` runs those lines as the run step renders them. A run target from the workspace root, uncached: its input is a Git ref, not a file an action can declare.
- `release_config.zig`: Regenerates `release-please-config.json` with `bun <script>`, or checks it for drift with `-- --check`. `script` is required and has no default: the generator encodes the consuming workspace's layout and release types, so the workspace supplies it (here `scripts/release-config.ts`).
- `release_config_check.zig`: Checks `release-please-config.json` for drift (`bun <script> --check`, `script` as for `release_config`). It reads every project's manifest, so it declares `WorkspaceInfo`.

- `cargo_workspace.zig`: A Cargo workspace's files as a source group, plus `CargoWorkspaceInfo` (its own label as `store`) and `StoreInfo` (its label, plugin `rust`); it defines the rust plugin's crate store over the one `Cargo.lock` among its `srcs`, and fails with none or two. See [Rust](#rust).
- `rust_library.zig`: Groups a Cargo library crate's sources (no actions, no run spec), like `zig_library`; the actions of the Rust targets that depend on it build the crate. See [Rust](#rust).
- `rust_binary.zig`: Builds one binary of a Cargo package (`cargo build -p <package> --bin <bin>`) in a cached action whose run step copies it to `output_path`. It exposes `ExecutableInfo` for `smoke_test` and `release_asset`. See [Rust](#rust).
- `rust_test.zig`: Runs a Cargo package's tests (`cargo test`) on the host in a cached action. Exposes `TestInfo`. See [Rust](#rust).
- `rust_clippy.zig`: Lints a Cargo package and all its targets with clippy (`cargo clippy --all-targets -- -D warnings`) on the host in a cached action. See [Rust](#rust).
- `rust_fmt.zig`: Formats `.rs` files with `rustfmt` and the root `rustfmt.toml`. See [Rust](#rust).
- `rust_fmt_check.zig`: Checks that `.rs` files are formatted, in a cached action. See [Rust](#rust).
- `rust_static_library.zig`: Builds a Cargo package's library as a C-ABI `staticlib` for a Zig program, in a cached action whose run step copies the archive to `output_path`. See [Rust](#rust).
- `zig_cc_runtime.zig`: Prebuilds the runtime `zig cc` links into Rust programs (compiler_rt; on Linux also the glibc stubs and libunwind) for every Cargo target, one cached action and archive per target, which Rust actions unpack. See [Rust](#rust).
- `rust_deps.zig`: Prebuilds the crates.io dependencies of every workspace crate for one kind of Rust action (`cargo test`, `cargo clippy` or `cargo build --profile`) in one cached action, archived for the Rust actions of that kind to unpack. See [Rust](#rust).
- `cargo_lockfile.zig`: Checks that `Cargo.lock` matches every workspace crate's manifest (`cargo metadata --offline --locked`) in a cached action. See [Rust](#rust).

- `go_workspace.zig`: A Go workspace root's lock files, the Go builder, its modules' info, the standard library and its third-party packages compiled once (`GoToolsInfo`, `GoThirdPartyInfo`), plus `GoWorkspaceInfo` (its directory, whether it has a `go.work`, and its own label as `store`, or `""` when it defines none) and `StoreInfo` (its label, plugin `go`); when its `srcs` hold a `go.sum` or `go.work.sum` it defines the go plugin's store over them, in `srcs` order. A leftover `store` attribute fails. See [Go](#go).
- `go_third_party.zig`: Names one third-party import path (`importpath`) a Go workspace compiles; no actions, no `srcs`. `./sindri sync` writes one per import path in the workspace root. See [Go](#go).
- `go_library.zig`: Compiles a Go package once into its export data and link archive in a cached action, and exposes them in `GoPackageInfo`; `DefaultInfo` stays its sources. See [Go](#go).
- `go_binary.zig`: Compiles a `package main` and links it from its deps' archives in a cached action whose run step copies it to `output_path` (default `dist/<package>/<name>`); `goos` and `goarch` (both or neither) name its platform: it links from the host's archives when the action runs on that platform, and from the archives the workspace builds for it when its `go_workspace` lists it in `platforms`. It exposes `ExecutableInfo` for `smoke_test` and `release_asset`. See [Go](#go).
- `go_test.zig`: Links a package's test binary from its deps' archives in one cached action and runs it on the target in another, writing no log file: Sindri keeps the output, as for `rust_test`. Exposes `TestInfo`. See [Go](#go).
- `go_vet.zig`: Vets a package against its imports' export data and analysis facts in a cached action. Exposes `CheckInfo`. See [Go](#go).
- `go_fmt.zig`, `go_fmt_check.zig`: Format the `.go` files of `srcs` with `gofmt -l -w` in the workspace, or list the unformatted ones (`gofmt -l`) in a cached action and fail. See [Go](#go).

The Buf rules request the pinned `buf` toolchain and call `buf` by name (`buf_generate` also requests `bun`).

The Zig rules (`zig_test`, `zig_cache`, `zig_fmt`, `zig_fmt_check`, `zig_compile`) request the pinned `zig` toolchain and call `zig` by name. The Roc rules (`roc_format`, `roc_format_check`, `roc_check`) are for a workspace's own Roc code: they request a `roc` toolchain, which that workspace declares and pins itself (this repository has none), and call `roc` by name. `zig_fmt`, `zig_fmt_check`, `zig_compile` and the Roc rules are run targets from the workspace root, and arguments after `--` are passed to the tool (`roc_check` checks them as further files).

### Zig tests

`zig_test`, `zig_cache` and `zig_install` share the rule library's `zig` module (`libs/zig/sindri-rule/src/zig.zig`, `sr.zig`) ([decision 0098](../../../docs/decisions/0098-cached-zig-test-actions.md)), built from `Action` steps ([decision 0126](../../../docs/decisions/0126-typed-command-construction.md)): `zig.prelude` (`Scratch` for `HOME` and the global Zig cache, and an `Untar` per seed), a `Run` of `zig build --fetch` (`zig.fetch`) and one of `zig build <step> --summary all` (`zig.build`) in the package directory, and for `zig_cache` `zig.archiveSteps` (the cache without its `tmp/`, a `Tar`). The run step and the `hermetic #false` run target render the same `zig build` command for the workspace. The run step stops unless it is given `--` arguments, and its run spec says so (`stops_without_args`, set by `sr.action.stopsWithoutArgs` from the steps it renders, as for the cached Bun and Buf rules), so `sindri test` skips it after a cache hit ([decision](../../../docs/decisions/2026-12-16-sindri-test-skips-no-op-run-steps-after-a-cache-hit.md)).

- **Action.** `zig build test --summary all` runs in the package directory of Sindri's sandbox, over `srcs` and the files of `deps`, which must cover everything the build and the tests read: `build.zig`, `build.zig.zon`, the `build.zig.zon` path dependencies' own `build.zig`/`build.zig.zon` (`//libs/zig/kdl:package`), embedded files and fixtures. The tests run again only when an input or a requested toolchain changes, and the remote cache shares the result between machines of one platform. The action writes no log: Sindri prints `zig build`'s output, also on a cache hit (hidden by `--no-action-output`), and reports a failure with the full output in `.sindri/logs/`.
- **Environment.** `HOME` and the global Zig cache (`ZIG_GLOBAL_CACHE_DIR`) are fresh directories in the exec root (the local cache is the package's own `.zig-cache` there), `TMPDIR` is `/tmp` and `PATH` is the toolchains plus `/usr/bin:/bin`. `ZIG_DEBUG_CMD=1` (`zig.debug_tools`) makes Zig build its own tools, the build runner and the translate-c tool, in Debug: Zig always builds them for the host's native CPU, so a seed made on another CPU model never holds them, and Debug builds them several times faster ([decision 2026-12-07-zig-tools-in-debug](../../../docs/decisions/2026-12-07-zig-tools-in-debug.md)). No host variable reaches the tests, so a test gated on one skips (Sindri's live remote cache and remote execution tests report `skip`). Linux actions have no network; loopback works.
- **Seed.** A fresh Zig cache costs a cold compile of the build runner, compiler_rt and the standard library (about 50 s even for a small package). A dep that provides `ZigCacheInfo`, a `zig_cache` target, is unpacked into the global cache first. The repository's seed is `//libs/zig/curl:zig-cache`, built by libs/zig/curl's tests: it also holds the tarballs its `build.zig.zon` pins, so no test action fetches them. Every `zig_test` depends on it. Its action is the only one with `requires_network #true` (a Zig package store, #497, would remove that); a new seed re-runs every Zig test.
- **Prebuilt C libraries.** Zig 0.17's cache cannot reuse a C object across actions: it misses whenever a source file's inode or mtime differs, and each action unpacks the `build.zig.zon` sources afresh. So a package's C libraries come from a `zig_install` dep instead, built once. `//libs/zig/curl:c-libs` installs mbedtls, nghttp2 and curl (`zig build c-libs -Dcpu=baseline`), and `//libs/zig/curl:test` and `//apps/sindri:test` link them through `-Dcurl-prebuilt=<prefix>` ([decision 0108](../../../docs/decisions/0108-prebuilt-curl-c-libraries.md)).
- **Options.** `toolchains` puts further WORKSPACE.kdl toolchains on `PATH` (`roc` for Brokkr's pipeline tests). `toolchain_options "<option>=<toolchain>"` requests a toolchain and passes `-D<option>=<its root>` (`wasmtime-prefix=wasmtime`: Sindri and Brokkr link the pinned Wasmtime C API, not the host's). A `rust_static_library` dep is passed as `-D<zig_option>=<archive>`, as for `zig_compile`, and a `zig_install` dep as `-D<option>=<prefix>` (in the action only; the `--` re-run below builds without it), both paths relative to the package directory, where `zig build` runs.
- **`--`.** Arguments after `--` re-run `zig build test` in the workspace with them, uncached, once the full action has passed (`sindri run` builds it first, as for the Bun rules), with the host's `HOME`, Zig cache, `SINDRI_*` and `ZIG_*`: `./sindri run //apps/sindri:test -- -Dtest-filter=Sandbox`, or a gated test with its variable set.

### Cross-compiling Zig binaries

A `zig_compile` with `target` builds one binary for that Zig target from any host ([decision 2026-12-14-zig-cross-builds-through-target](../../../docs/decisions/2026-12-14-zig-cross-builds-through-target.md)):

- **Action.** `zig build -Doptimize=<optimize> -Dtarget=<target> -Dcpu=baseline --prefix <temporary> <links> <prefixes> <flags>` runs in a cached action like `zig_test`'s (the same prelude, seeds and `zig build --fetch`), then copies `bin/<binary>` to `output_path`; the run step copies it into the workspace. `-Dcpu=baseline` is left out when `flags` sets `-Dcpu=`; a `-Dtarget=` in `flags` fails, naming the attribute. The target is in the action's command, so each target is its own cache entry, and the remote cache shares it between hosts of one platform.
- **Any host.** The action and the run step are `Any`, macOS targets included, unless the target or `-Dcpu=` says `native`. So `./sindri run --os macos --arch aarch64 <release_asset>` builds and stages a darwin binary on Linux, as `//libs/zig/cross-fixture:release-asset` does. What runs the binary stays on the host: a `smoke_test` of it, a `run_binary`, a `zig_test` (which refuses `target`). Under `--os`/`--arch` naming another platform those report `its run step needs <os>-<arch>`, or are skipped with `--skip-incompatible`.
- **Dependencies.** Zig packages the build reaches through `build.zig.zon` (path dependencies such as a `zig_library`, generated code) are compiled by `zig build` for the target with everything else; nothing is prebuilt per platform. A URL dependency needs a `zig_cache` seed that holds its tarball, as for `zig_test`, since the action has no network. A `rust_static_library` or `zig_install` dep is passed as for the host build and must itself be built for the target.
- **libc.** A pure-Zig binary needs no sysroot or SDK on any target; on macOS Zig always links `libSystem` from the stubs it ships. Linking libc (`link_libc`) works without an SDK for Linux glibc (`-gnu.<version>`, against Zig's glibc stubs), Linux musl (`-musl`, static) and macOS (`libSystem` and its headers); `//libs/zig/cross-fixture` builds both kinds. A macOS framework (`CoreFoundation`, `SystemConfiguration`), a system library found through the SDK or `pkg-config`, or a C dependency that expects the SDK's headers does not: build such a binary on its own platform, as `//apps/sindri:native` does with `-Dtarget=` in `flags`, which stays host-only for macOS.

### Rust

The Rust rules follow [decision 0083](../../../docs/decisions/0083-rust-in-sindri.md). Cargo drives each build in a hermetic, cached action (`sr.rust.cachedTarget`) over the target's declared inputs, built from `Action` steps ([decision 0126](../../../docs/decisions/0126-typed-command-construction.md)): the Cargo prelude (`sr.rust.prelude`: the `//:cargo-workspace` `RequireFiles` guard, `Scratch` directories, and `Script` fragments for the environment, the writable lockfile, the sandbox's `members`, `zig_target`, the wrappers, `use_zig`, the runtime unpack and `cargo_offline`), then the rule's `Run` of `cargo_offline` and its copy steps. The action writes no log: Sindri prints Cargo's and the tests' output, also on a cache hit (hidden by `--no-action-output`), and reports a failure with the full output in `.sindri/logs/`. The run step copies the outputs into the workspace.

- **Workspace.** One root Cargo workspace: the root `Cargo.toml`, `Cargo.lock` and `rustfmt.toml`, the `cargo_workspace` target `//:cargo-workspace` (`./sindri sync` writes it). It defines the rust plugin's crate store over its `Cargo.lock`, named by its label ([Target-defined stores](#target-defined-stores)). Every Rust target depends on it, plus the targets of the workspace crates it uses. Crates live in `libs/rust/<name>` or, for an application's crate, under `apps/**`, each place with its own `members` entry. An action sees only some crates, and Cargo fails on a `members` entry that matches none, so the prelude (`sandbox_members`) rewrites `members` in the action's copy of `Cargo.toml` to the entries, as written, that match a directory with a `Cargo.toml` in the exec root ([decision 0196](../../../docs/decisions/0196-rust-workspace-members-per-action.md)); `cargo_lockfile`, which sees every member, fails on an entry that matches none. `rust.test.mjs` runs both.
- **Toolchains and store.** The action requests the toolchains `rust` (rustc, cargo and std for the host and the Linux targets, one merged sysroot) and `zig`, and the crate store under the role `cargo_crates` (`$SINDRI_TOOLCHAIN_CARGO_CRATES`): every crates.io crate the lockfile pins, as a Cargo directory source; see the [plugin's README](../../zig/plugin-rust/README.md#the-crate-store). The store's label comes from the one direct dep that provides `CargoWorkspaceInfo`; a Cargo action fails at analysis without one (`add //:cargo-workspace to this target's deps`) or with two. Each Cargo workspace (another `cargo_workspace` target, such as Sindri's own crate-store fixture) defines its own store, and a target mounts the one it depends on. The Rust rules still run Cargo from the exec root, so they build only the root Cargo workspace; another Cargo workspace's store is mounted by a `genrule` through `stores`, as `//apps/sindri:cargo-crates-fixture` does. `WORKSPACE.kdl` needs only the `plugin "rust"` node.
- **Offline.** Cargo runs with `--offline` and the store as its crates.io source (`--config source.crates-io.replace-with`, so the repository commits no source replacement and a plain `cargo` in a shell stays online). The action sees part of the workspace, so Cargo prunes `Cargo.lock`: it gets a writable copy, and `--locked` is not used. The store holds only the locked versions, so nothing else can resolve.
- **State.** `CARGO_HOME`, `CARGO_TARGET_DIR`, `HOME` and Zig's caches are fresh directories in the exec root, `CARGO_INCREMENTAL=0`, and `--remap-path-prefix` (added by `sindri-rustc`, the `RUSTC_WRAPPER`) keeps the exec root and the store out of the target's debug info and panic messages. Only the declared outputs leave the action. Nothing Cargo fingerprints names the exec root: not RUSTFLAGS, not the linker, and not the `CC_*`, `AR_*` and `PKG_CONFIG` values build scripts track, which name the wrappers bare (found on `PATH`). So a target directory built in one exec root is fresh in another.
- **Prebuilt `zig cc` runtime.** `zig cc` would build compiler_rt (and on Linux the glibc stubs, crt files and libunwind) into every action's fresh Zig cache, about 5 s per action. `zig_cc_runtime "zig-cc-runtime"` in the root BUILD.kdl builds it once per Cargo target: rustc links a program for each profile shape Cargo uses, and for the host a proc macro, through the same wrapper, and the action archives the Zig cache (`zig-cc-runtime/<triple>.tar`, an empty archive where the `rust` toolchain has no std for the target). Every Rust target depends on `//:zig-cc-runtime` (`./sindri sync` adds it), and the prelude unpacks the host's and the target's archives into the action's Zig cache ([decision 0096](../../../docs/decisions/0096-prebuilt-zig-cc-runtime.md)). `cargo_lockfile` links nothing and does not need it.
- **Prebuilt crates.io dependencies.** `rust_deps` targets in the root BUILD.kdl build the crates.io dependencies once per lockfile, member manifests and toolchains: `//:cargo-deps-test` (`mode "test"`), `//:cargo-deps-clippy` (`mode "clippy"`) and `//:cargo-deps-release` (`mode "build"`, `targets` the host and both Linux triples). The action gives each member (its `srcs`, which `./sindri sync` lists) stub sources, runs the mode's Cargo command for each member and each triple alone (features unify per invocation, so a target-only dependency cannot change a shared crate for another triple; decision 0214), keeps only the units of registry packages, and archives them as `<name>.tar.xz` (xz preset 1). `rust_test`, `rust_clippy`, `rust_binary` and `rust_static_library` unpack the archive of the dep whose `RustDepsInfo` mode is theirs, then give every file one modification time; `./sindri sync` adds `-test`, `-clippy` or `-release` by rule, and an action without a matching dep (a `dev`-profile binary) builds its own. `fresh_deps #true` on one of those targets first builds with `--message-format=json` and fails if any crates.io package was compiled: the fixtures set it ([decision 0144](../../../docs/decisions/0144-prebuilt-cargo-dependencies.md)).
- **Linking.** `zig cc` is Cargo's linker for the host (build scripts, proc macros) and for the target (`CARGO_TARGET_<TRIPLE>_LINKER`), and `zig cc`/`zig ar` are the `cc` crate's `CC_<triple>`/`AR_<triple>`. A wrapper picks the zig target (`sr.rust.cargo_targets`; Linux is gnu with glibc 2.31, like Sindri's release binary) and drops `-Wl,--fix-cortex-a53-843419`, `-Wl,-O1` and `--target=…`, which `zig cc` rejects, warns about or which would override it.
- **Targets.** `x86_64-unknown-linux-gnu`, `aarch64-unknown-linux-gnu`, `x86_64-apple-darwin` and `aarch64-apple-darwin`. Cross-compiling to macOS is not supported, and musl waits for a consumer ([decision 0093](../../../docs/decisions/0093-rust-musl-deferred.md), #473).

- **macOS.** The prelude points `DYLD_FALLBACK_LIBRARY_PATH` at the toolchain's `lib/`, as rustup does, so the `rust-objcopy` that strips release binaries finds `libLLVM.dylib` ([decision 0088](../../../docs/decisions/0088-rust-test-package-from-manifest.md)).

A crate's BUILD.kdl has a target for its sources or build (`rust_library`, `rust_binary` or `rust_static_library`), a `rust_test "test"` and the checks `rust_fmt "fmt"`, `rust_fmt_check "fmt-check"` and `rust_clippy "clippy"` (below). Each lists the crate's own files in `srcs` and depends on `//:cargo-workspace`, `//:zig-cc-runtime` and on the targets of the workspace crates it uses. `./sindri sync` derives the `srcs` and `deps` of all but the `rust_fmt` and `rust_fmt_check` targets from `Cargo.toml` ([`libs/zig/plugin-rust`](../../zig/plugin-rust/README.md)):

```kdl
// libs/rust/greet/BUILD.kdl
rust_binary "greet" {
    deps "//:cargo-workspace" "//:zig-cc-runtime" "//libs/rust/greeting"
    srcs "Cargo.toml" {
        glob "src/**/*.rs"
    }
}

rust_test "test" {
    deps "//:cargo-workspace" "//:zig-cc-runtime" "//libs/rust/greeting"
    srcs "Cargo.toml" {
        glob "src/**/*.rs" "tests/**/*.rs"
    }
}
```

`rust_library` is a source group with no action, like `zig_library`: its `DefaultInfo.files` (`srcs` and the files of `deps`) feed the actions of the targets that depend on it, and Cargo builds the crate inside each of them.

`rust_binary` builds `cargo build -p <package> --bin <bin> --profile <profile> --offline --target <target>` and copies the executable to `output_path` with mode 755. It provides `ExecutableInfo`, so `smoke_test` and `release_asset` can depend on it. Attributes:

- `package`: the Cargo package (default: the target name).
- `bin`: the binary (default: the target name).
- `profile`: the Cargo profile (default: `release`; `dev` builds into Cargo's `debug/`).
- `target`: the Cargo target triple (default: the host). Set it with `select`, as for `rust_static_library`.
- `output_path`: where the executable is copied, workspace-relative (default: `dist/<package dir>/<bin>`).

**Cross-compiling and release assets.** Every host builds both Linux targets (the `rust` toolchain has their std), so a Linux binary can be built and checked on darwin arm64; it cannot run there, so a `smoke_test` runs only where `target` is the host. A `rust_binary` whose `target` follows `--os`/`--arch` with `select` is a `release_asset` like a `zig_compile` binary, and `.github/actions/native-build/native-build.mjs --os <os> --arch <arch> --mode check --project <asset_name>` builds it:

```kdl
rust_binary "tool" {
    deps "//:cargo-workspace" "//:zig-cc-runtime"
    srcs "Cargo.toml" { glob "src/**/*.rs" }
    target {
        select {
            os="linux" arch="x86_64" "x86_64-unknown-linux-gnu"
            os="linux" arch="aarch64" "aarch64-unknown-linux-gnu"
            os="macos" arch="x86_64" "x86_64-apple-darwin"
            os="macos" arch="aarch64" "aarch64-apple-darwin"
        }
    }
}

smoke_test "smoke" { deps ":tool"; args "--help"; output_matches "^Usage" }

release_asset "release-asset" {
    deps ":smoke"
    asset_name "tool"
    os { select { os="linux" "linux"; os="macos" "darwin"; } }
    arch { select { arch="x86_64" "x64"; arch="aarch64" "arm64"; } }
}
```

What builds:

- **Pure Rust** crates, build scripts and proc macros, for every target.
- **C sources through the `cc` crate**: `CC_<triple>`, `AR_<triple>` and `RANLIB_<triple>` are `zig cc`, `zig ar` and `zig ranlib` for the target, so C compiles and archives for Linux from any host (a macOS `ranlib` would turn an ELF archive into an empty Mach-O one).
- **Not system libraries.** Actions have none for the target. `PKG_CONFIG` (and `pkg-config` on `PATH`) is a stub that fails with a message naming the library ([decision 0093](../../../docs/decisions/0093-rust-musl-deferred.md)); enable the crate's feature that builds the C library from source (often `vendored` or `bundled`).
- **Apple frameworks and SDK libraries** (`-framework Security`, `-liconv`) on darwin: for an Apple target the `zig cc` wrapper adds the host SDK's (`xcrun`) framework and library directories ([decision 0215](../../../docs/decisions/0215-rust-macos-sdk-from-xcrun.md)).

`rust_test` runs `cargo test --offline --target <host>` (unit, integration and doc tests), on the host only: it has no `target` attribute. It selects the crate whose `Cargo.toml` is in the target's directory (`--manifest-path`), because the target is named after its role; `package` selects one by name (`-p`) instead ([decision 0088](../../../docs/decisions/0088-rust-test-package-from-manifest.md)). Its `srcs` add `tests/`, `benches/` and `examples/`, and its `deps` the workspace crates the `[dev-dependencies]` name. `sindri test` selects it by its `TestInfo`. Sindri prints the test output, also when cached; arguments after `--` are ignored.

`rust_clippy` runs `cargo clippy --offline --all-targets --target <host> -- -D warnings` with the same package selection, inputs and Cargo environment as `rust_test`, so any warning fails it. It lints the crate's library, binaries, tests, benches and examples, so its `srcs` and `deps` are those of the crate's `rust_test`; like it, it has no `target` attribute and `package` selects a crate by name. Lint levels live in the root `Cargo.toml` `[workspace.lints]` (a crate adopts them with `[lints] workspace = true`) and a root `clippy.toml`, part of `//:cargo-workspace` (add it to that target's `srcs` when you create it). `sindri check` selects it by its `CheckInfo`.

`rust_fmt` and `rust_fmt_check` run `rustfmt --config-path rustfmt.toml` over their `srcs`, which must be `.rs` files; the root `rustfmt.toml` sets the edition, which rustfmt does not read from `Cargo.toml`. They need no Cargo and no crates. `rust_fmt` is a run target that rewrites the files in the workspace, as for `zig_fmt`; arguments after `--` are passed to `rustfmt`. `rust_fmt_check` is a cached action (`rustfmt --check`) over `srcs` and `//:cargo-workspace` (which carries `rustfmt.toml`; the action stops without it) that fails with the diff when a file needs formatting; arguments after `--` are ignored.

```kdl
// libs/rust/greet/BUILD.kdl
rust_fmt "fmt" {
    srcs {
        glob "src/**/*.rs" "tests/**/*.rs"
    }
}

rust_fmt_check "fmt-check" {
    deps "//:cargo-workspace"
    srcs {
        glob "src/**/*.rs" "tests/**/*.rs"
    }
}

rust_clippy "clippy" {
    deps "//:cargo-workspace" "//:zig-cc-runtime" "//libs/rust/greeting"
    srcs "Cargo.toml" {
        glob "src/**/*.rs" "tests/**/*.rs"
    }
}
```

`cargo_lockfile` checks that `Cargo.lock` matches the manifests of every workspace crate with `cargo metadata --offline --locked`. The build actions see only part of the workspace, so they cannot use `--locked` and would accept a stale lockfile; this target catches it. Its inputs are `//:cargo-workspace` and every member's `Cargo.toml`, `build.rs` and `src/`; a member missing from them fails the check. The root target is `//:cargo-lock`:

```sh
./sindri run //:cargo-lock   # fails when Cargo.lock is stale: run `cargo metadata` (mise toolchain) and commit Cargo.lock
```

`rust_static_library` builds `cargo build -p <package> --lib --release --offline --target <target>` and copies the package's archive, the one `.a` file in the release directory (`OnlyFile`), to `output_path`; a package whose `crate-type` lacks `staticlib` fails with `no '.a' file in …`. Attributes default from the target, so a target usually needs only `srcs` and `deps`:

- `package`: the Cargo package (default: the target name). Its `[lib] crate-type` must include `staticlib`.
- `target`: the Cargo target triple (default: the host, found when the action runs). Set it with `select` to follow `sindri run --os/--arch`, as `zig_compile`'s `-Dtarget` does.
- `output_path`: where the archive is copied, workspace-relative (default: `dist/<package dir>/lib<name>.a`, `-` in the name as `_`).
- `zig_option`: the `zig build` option a dependent `zig_compile` or `zig_test` sets to the archive's path, relative to its package directory (default: the target name).

Its `RustStaticLibInfo` provider (`sr.rust.staticLibProvider`) names the archive, the option, the target and the system libraries a link adds: `c` and `unwind` for Linux, `c` for macOS (empty for the host default). Never rustc's `native-static-libs` (`-lgcc_s`).

```kdl
// libs/rust/ffi/BUILD.kdl
rust_static_library "ffi" {
    deps "//:cargo-workspace" "//:zig-cc-runtime"
    srcs "Cargo.toml" {
        glob "src/**/*.rs"
    }
    target {
        select {
            os="linux" arch="x86_64" "x86_64-unknown-linux-gnu"
            os="linux" arch="aarch64" "aarch64-unknown-linux-gnu"
            os="macos" arch="aarch64" "aarch64-apple-darwin"
        }
    }
}

// apps/example/BUILD.kdl: `sindri run` builds the archive first.
zig_compile "native" {
    deps ":src" "//libs/rust/ffi"
    output_path "dist/example"
}
```

The Zig package's `build.zig` reads the option and links the archive; Zig declares the Rust functions with hand-written `extern fn` (Zig 0.17 has no `@cImport`, and `translate-c` did not finish on a cbindgen header):

```zig
const ffi = b.option([]const u8, "ffi", "Rust static library") orelse @panic("-Dffi=<archive> is required");
mod.addObjectFile(.{ .cwd_relative = ffi });
mod.link_libc = true;
// Rust's prebuilt std calls `_Unwind_*`, even with `panic = "abort"`; macOS has them in libSystem.
if (target.result.os.tag == .linux) mod.linkSystemLibrary("unwind", .{});
```

**Crate rules** for a library linked into Zig:

- **Panics.** Keep `panic = "unwind"` (the default) and run the body of every exported function in `std::panic::catch_unwind`, returning an error code: a panic must not unwind into Zig or abort the host process.
- **No LTO** in the release profile: two LTO staticlibs in one binary collide on `rust_eh_personality`.
- **One umbrella staticlib per Zig binary.** Each staticlib carries its own copy of std; a second Rust library for the same binary goes into its umbrella crate. All Rust code uses the one pinned rustc.
- **The C ABI** is `#[unsafe(no_mangle)] pub extern "C" fn` with C types; no header is generated.

`libs/rust/binary-fixture` and `libs/rust/library-fixture` are the end-to-end test of `rust_binary`, `rust_library` and `rust_test`: a binary over a workspace library crate and a crates.io crate (`serde_json`; serde's derive macro in the library), with unit and integration tests (`:test` in each; on macOS the binary links CoreFoundation, Security and iconv, and a test calls them) and a `smoke_test` of the binary (`//libs/rust/binary-fixture:smoke`). Every fixture crate also has `:fmt`, `:fmt-check` and `:clippy`, the end-to-end test of `rust_fmt` and `rust_clippy`. `libs/rust/staticlib-fixture` is the end-to-end test of `rust_static_library`: a crate with crates.io dependencies (serde's derive macro and build scripts) and a C source its build script archives with `cc` and indexes with the `cc` crate's ranlib (as openssl-src does), called from the Zig tests in its `zig/` package, built for the host (`:test`, `:smoke`) and cross-linked for both Linux targets (`:check-linux-x64`, `:check-linux-arm64`). `libs/rust/cross-fixture` is the end-to-end test of cross-compiling: a binary with a `cc`-crate C source, staged as a release asset after its smoke test (`:release-asset`), and built for both Linux targets on any host (`:check-linux`). `testdata/rust-member-fixture` is a workspace crate outside `libs/rust`: a `rust_static_library` over `libs/rust/library-fixture` for the host, darwin arm64 and both Linux targets, with `:test`, `:clippy` and `:fmt-check`, so its actions and the `libs/rust` fixtures' each see members in only one of two places (decision 0196).

### Go

The Go rules build Go modules offline against a store of the go plugin ([`libs/zig/plugin-go`](../../zig/plugin-go/README.md)), which `./sindri sync` also uses to derive every Go target. Their shared pieces are the rule library's `go` module (`libs/zig/sindri-rule/src/go.zig`, `sr.go`).

- **Workspace.** Each Go workspace root `<R>` (the directory of a `go.work`, or of a `go.mod` no `go.work` uses) has a `go_workspace "go-workspace"` target whose `srcs` are the lock files (`go.work`, `go.work.sum`, each module's `go.mod` and `go.sum`, and the `go.mod` of each local `replace` target). It defines the go plugin's store over the `go.sum` and `go.work.sum` files among them, in `srcs` order, named by its label ([Target-defined stores](#target-defined-stores)); with none (a module without dependencies) it defines no store. A `store` attribute fails: it was removed. Every other Go rule except `go_fmt` and `go_fmt_check` reads `GoWorkspaceInfo` from the one direct dep that provides it, and fails without one (`add //<R>:go-workspace to this target's deps`) or with two.
- **Third-party packages.** `./sindri sync` writes a `go_third_party` target in `<R>` for each third-party import path a package of the workspace imports (named after the path, `/` as `_`, `-2`, `-3`, ... on a clash), and makes `go-workspace` and every package that imports the path depend on it directly. `go_workspace` compiles all of them, with their closures, in one action over the store and exposes each path's export data (`x:<path>`) and link archives (`a:<path>`) in `GoThirdPartyInfo`; a package reads the ones its `go_third_party` deps name. A missing one fails with `run ./sindri sync`.
- **Per-package builds.** `go_workspace` also builds the Go builder (`libs/zig/sindri-rule/src/go_builder`, a std-only program the rule library embeds), its modules' info (`go.mod`/`go.work`: module paths, Go versions, `godebug`), and the standard library once for the host and toolchain, in actions that do not mount the store (with `platforms`, a list of `GOOS/GOARCH` such as `"linux/arm64" "darwin/arm64"`, its standard library action, its third-party action and every `go_library` compile also build each listed platform, in parallel in the same actions, into `<name>.<goos>_<goarch>.*` outputs), so a `go.sum` change re-runs only the third-party action. `go_library` compiles its package with `go tool compile` against its direct imports' export data into `<package>/<name>.x` (export data) and `<package>/<name>.a` (link archive); a package's dependents rebuild only when its export data changes. `go_binary` and `go_test` link from the closure's archives, and `go_vet` vets from direct export data. None of these mounts the store. [decision 2026-12-14-go-rules-compile-per-package](../../../docs/decisions/2026-12-14-go-rules-compile-per-package.md).
- **Environment.** Every `go` command action requests the `go` toolchain and, when the workspace defines a store, that store under the role `go_modules` (the label from `GoWorkspaceInfo`), and runs Go from `<R>` with exactly the environment of the plugin README's "Using the store in an action": `GOMODCACHE` is the store's mount, `$SINDRI_TOOLCHAIN_GO_MODULES` (a scratch directory when there is none, which leaves only the standard library), `GOPROXY=off GOSUMDB=off GOFLAGS=-mod=readonly GOTOOLCHAIN=local GOENV=off CGO_ENABLED=0`, `GOCACHE` and `GOPATH` are scratch directories, and `GOWORK` is `<R>/go.work` or `off`. A package's pattern is its directory relative to `<R>` (`./a/b`, or `.`).
- **Packages.** `go_binary` writes `<output_path>` (workspace-relative, default `dist/<package>/<name>`, or `dist/<name>` in the root package), and its run step copies the binary into the workspace there, like `rust_binary`, so the `ExecutableInfo` it provides (that path) lets `smoke_test` and `release_asset` run or stage it. With `goos` and `goarch` its one link action checks the platform it runs on: when that is the named one it links from the host's archives like a native build (a `goos`/`goarch` chosen with a `select` on the host's `os` and `arch`, as release binaries are, always does); otherwise it links from the archives its workspace builds for that platform, and fails, naming the fix, when the workspace's `platforms` lacks it. It never mounts the store ([decision 2026-12-14-go-cross-builds-per-package](../../../docs/decisions/2026-12-14-go-cross-builds-per-package.md)). `go_test` builds `<package>/<name>.test` (with an external test package, the workspace packages it reaches that import the package under test are recompiled against the internal test variant, as `go test` does) and runs it in the package directory with `-test.paniconexit0 -test.timeout=10m0s` and `GOROOT` set to the toolchain's (the binary is built with `-trimpath`, so `runtime.GOROOT()` is empty); the run action's inputs are the binary, the package's `srcs` and the files of its deps other than `go-workspace` and `go_third_party` (a test's data deps), so an unchanged binary is a cache hit and a `go.sum` change alone re-runs no test. A `go_library`'s `DefaultInfo` is likewise its sources and its deps' files without the workspace's lock files. `go_vet` writes a stamp `<package>/<name>.stamp` and gives vet its direct imports' analysis facts: each `go_library`'s compile also writes `<package>/<name>.vetx` (vet's `VetxOnly` facts, run beside `go tool compile`), the standard library action `<name>.std.vetx.tar` and the third-party action `<path>.vetx` per import path, as `go vet` does ([decision 2026-12-14-go-vet-facts-from-compiles](../../../docs/decisions/2026-12-14-go-vet-facts-from-compiles.md)). The run steps of `go_test` and `go_vet` do nothing.
- **Formatting.** `go_fmt` runs `gofmt -l -w` over the `.go` files of `srcs` in the workspace (arguments after `--` are passed on; other files, such as `//go:embed` data, are skipped). `go_fmt_check` runs `gofmt -l` over them in a cached action and fails listing the files, naming `//<package>:fmt` as the fix.
- **Affected.** No rule writes a dependency map: the go plugin narrows a lock-file change under `--affected` by reading the imports its packages reach from its own module store, with no generated file to commit ([plugin-go](../../zig/plugin-go/README.md)).

### Terraform / OpenTofu

The `terraform_*` rules below act on the one dep that provides `TerraformModuleInfo` (a `terraform_module`), whose files (the module and the local modules it calls) are their inputs; none or more than one is an error. They request the pinned `opentofu` toolchain and call `tofu`; `toolchain` and `binary` select another tool, for example HashiCorp Terraform from a toolchain the workspace declares (`toolchain "terraform"`, `binary "terraform"`; this repository pins only OpenTofu). A target needs nothing but the dep ([decision 0234](../../../docs/decisions/0234-terraform-rules.md)):

```kdl
terraform_module "live" {
    srcs {
        glob "*.tf"
    }
    deps "//infra/modules/network:network"
}

terraform_fmt_check "fmt-check" {
    deps ":live"
}

terraform_validate "validate" {
    deps ":live"
}

terraform_test "test" {
    srcs {
        glob "tests/**"
    }
    deps ":live"
}

terraform_plan "plan" {
    deps ":live"
}

terraform_apply "apply" {
    deps ":live"
}

terraform_destroy "destroy" {
    deps ":live"
}
```

The [`terraform` sync resolver](../../zig/plugin-terraform/README.md#format-validate-test-plan-apply-and-destroy-targets) creates these targets, and `terraform_fmt` ones, next to each module it finds: `fmt-check`, `fmt` and `validate` (when it can run offline) for every module, `test` for a module with test files in `tests/` that gets `validate`, and `plan`, `apply` and `destroy` for every root module, whenever they are missing; a workspace turns one off with `skip "<rule>"` in the plugin's `sync` block ([decision `2026-12-10-terraform-roots-get-plan-apply-and-destroy`](../../../docs/decisions/2026-12-10-terraform-roots-get-plan-apply-and-destroy.md)).

- `terraform_fmt_check.zig`: `<binary> fmt -check -diff <dir>` in a cached, sandboxed action, which fails with the diff, then, when `<dir>/tests` is among the action's inputs, `<binary> fmt -check -diff -recursive <dir>/tests` (test files, test helper modules and fixtures; the sync resolver puts the formatted files under `tests/` in the target's `srcs`). Only the module's own directory and its `tests` are checked; a called module has its own target. Declares `CheckInfo`.
- `terraform_fmt.zig`: `<binary> fmt [args after --] <dir>`, then `<binary> fmt [args after --] -recursive <dir>/tests` when that directory exists, a run target that rewrites the files in the workspace. Declares `FixInfo`.
- `terraform_validate.zig`: `<binary> -chdir=<dir> init -backend=false -input=false` with an empty `-plugin-dir` and a scratch `TF_DATA_DIR`, then `validate`, in a cached, sandboxed action with no network: `HTTP(S)_PROXY` point at a closed port and `GIT_ALLOW_PROTOCOL=none` (best effort where the sandbox has network: loopback addresses bypass the proxy). Without a store on its module, it passes for modules whose providers are all built in (`terraform_data`) and whose module calls are all local; a module that needs a downloaded provider or a remote module fails in `init`, followed by a line saying the rule does not download them. Declares `CheckInfo`.
  - `modules "<dir>"` takes the module's remote modules (registry, git, HTTP sources) from a tree vendored into `<dir>`, a path relative to the module directory (letters, digits, `.`, `_`, `-` and `/`; no empty component, none starting with `.`, and none named `node_modules` or `sindri-out`, which Sindri's globs skip), by `terraform_modules_vendor`. The action copies `<dir>/modules.json` into its scratch `TF_DATA_DIR` and runs `init` with `-get=false`, so nothing is downloaded and the network stays blocked. The vendored files must be inputs: the module's `srcs` add `glob "<dir>/**"`. A call whose source or version no longer matches the vendored manifest fails with OpenTofu's "Module source has changed" or "Module version requirements have changed", and a call that was never vendored (or a missing manifest) with "Module not installed"; either is followed by a line naming the vendored directory and `sindri run //<dir>:modules-vendor` (`//:modules-vendor` for the root package), with the providers sentence first when the module defines a store. Without `modules` the action is unchanged.
  - **Providers from the module's store.** When the module's `terraform_module` defines a store (its `srcs` hold its own `.terraform.lock.hcl`), the action requests it as role `terraform_providers` ([Store capability](../../../apps/sindri/README.md#store-capability); the [`terraform` plugin](../../zig/plugin-terraform/README.md#store) unpacks every provider the lock pins, for the execution platform, as an OpenTofu filesystem mirror), and `init` runs with `-plugin-dir="$SINDRI_TOOLCHAIN_TERRAFORM_PROVIDERS"` and `-lockfile=readonly` instead of the empty plugin dir. A lock that no longer matches `required_providers` fails with OpenTofu's "the lock file is read-only", and a provider missing from the store with "not found in any of the search locations"; either is followed by a line naming the store's label and lock file and saying to update the lock with `tofu init -upgrade` or `tofu providers lock` and commit it. The lock needs the `zh:` and `h1:` hashes of every platform the store is built for (`tofu providers lock -platform=darwin_arm64 -platform=linux_amd64 ...`). Remote modules are still not downloaded. The `providers "<store>"` attribute was removed, and a target that still sets it fails: delete it, and the module dep brings the store:

```kdl
plugin "terraform" url="<plugin-terraform.wasm release>" sha256="<sha256>"

terraform_module "live" {
    srcs ".terraform.lock.hcl" {
        glob "*.tf"
    }
}

terraform_validate "validate" {
    deps ":live"
}
```

- `terraform_test.zig`: `terraform_validate`'s offline `init`, from the module's store or with an empty plugin directory and with `modules` for vendored remote modules, then `<binary> -chdir=<dir> test -no-color`, in the same cached, sandboxed action with no network; an `init` failure prints the same hint, naming `terraform_test` ([decision `2026-12-15-terraform-test-rule-and-test-only-directories`](../../../docs/decisions/2026-12-15-terraform-test-rule-and-test-only-directories.md)). Its inputs are the module's files and its own `srcs`, which take the test files: `glob "tests/**"` for `tests/*.tftest.hcl`, the helper modules a `run` block loads (`module { source = "./tests/helper" }`, installed by the offline `init`) and the fixtures. `mock_provider` still loads the real provider for its schema, so a module whose tests mock a downloaded provider needs its own lock file, as for `validate`. It does not check formatting (`terraform_fmt_check` does) and passes no arguments to `tofu test`. Declares `TestInfo`, so `sindri test` runs it, and caches its result like any action.
- `terraform_modules_vendor.zig`: Vendors the module's remote modules into the workspace for `terraform_validate`'s `modules` attribute. A run target in the workspace, uncached, with the caller's whole environment (`pass_through_env "*"`) and the network, so registry and git credentials work as for `tofu get`. It runs `TF_DATA_DIR=<temp>/sindri-tf-data <binary> -chdir=<dir> get [args after --]` (output on stderr) in a fresh temporary directory (resolved with `pwd -P`, removed on exit), deletes every entry under the downloaded modules whose name starts with `.` (`.git`, `.github`, dotfiles; Sindri's globs skip hidden paths anyway), fails, naming them and changing nothing, when the downloaded modules hold a symbolic link (a vendored link would make Sindri read files outside the tree), rewrites each absolute `"Dir"` in `modules.json` to `<vendor dir>/...` relative to the module directory (ending in one newline, whatever `sed` does), then moves the result into a hidden staging directory next to `<dir>/<vendor dir>` (`dir`, default `terraform_modules`, validated like `modules`), removed on exit, so the slow copy out of the temporary directory happens before anything is deleted, replaces the vendor directory with it by a rename on the same file system, and prints how many modules it vendored. The tree is reproducible: run twice with no upstream change, it is byte-identical (OpenTofu writes the manifest sorted by key, with no timestamps), so committing it shows only real upstream changes. Anything else in the vendor directory is replaced. It needs only `sh`, `find`, `sed`, `tr`, `grep`, `dirname`, `mktemp` and `mv` besides the tool. Declares `PublishInfo`, so a wildcard skips it, and `sindri run --dry-run` downloads and reports without replacing the tree. The [`terraform` sync resolver](../../zig/plugin-terraform/README.md) names it `modules-vendor`. `terraform_plan`, `terraform_apply` and `terraform_destroy` ignore the vendored tree: they `init` with the network as before.

```kdl
terraform_module "live" {
    srcs {
        glob "*.tf" "terraform_modules/**"
    }
}

terraform_validate "validate" {
    deps ":live"
    modules "terraform_modules"
}

terraform_modules_vendor "modules-vendor" {
    deps ":live"
}
```

- `terraform_plan.zig`, `terraform_apply.zig`, `terraform_destroy.zig`: Run targets from the workspace, uncached, with the caller's whole environment (`pass_through_env "*"`: credentials, `TF_VAR_*`, `TF_WORKSPACE`, `TF_CLI_ARGS_init` for `-backend-config`) and the network. Each runs `<binary> -chdir=<dir> init` (output on stderr), then `plan`, `apply` or `destroy` with the arguments after `--` (`sindri run //infra/live:apply -- -auto-approve -var-file=prod.tfvars`). `.terraform/`, the lock file and any local state are written in the module directory, as Terraform does, so the run step names the Sindri lock `terraform:<dir>`: plan, apply and destroy targets of one module never run at the same time, and those of different modules still do. The rules add no backend, state or credentials of their own. A root module is simply the module these targets point at. `terraform_apply` and `terraform_destroy` declare `PublishInfo`: a wildcard skips them, and `sindri run --dry-run` runs `plan` (`plan -destroy`) with the same arguments minus `-auto-approve` (not `TF_CLI_ARGS_apply`, and not a saved plan file: preview one with `show`). The final command is `exec`ed, so a timeout reaches it; Sindri's run timeout applies, so a long apply sets `timeout` on its target. A workspace may replace `terraform_plan` or `terraform_apply` with its own rule of the same name; decision 0234 lists what it must keep compatible, and `sindri_rule`'s `terraform` module has the pieces to build it from.

`terraform.test.ts` (`//:test-terraform-rules`) runs all of them on the fixture workspace `testdata/terraform` (built-in resources only, local state in a temporary copy). Its `vendored` module calls a registry module vendored by hand (with a badly formatted file `fmt-check` must not see) and checks that `validate` passes offline and fails with the hint when the call is stale or not vendored; another test vendors a module from a local git repository twice and compares the trees byte for byte, checks that `--dry-run` leaves a changed tree alone, and that an upstream symbolic link fails the vendoring and leaves the committed tree as it was. Its `tested` module runs `terraform_test` on plan-only test files, one of which loads a test-only helper module from `tests/helper`, checks that a failing assert fails it and that a second run is cached, and that `fmt-check` fails on a badly formatted test file that `fmt` then rewrites. It also runs `terraform_validate` and `terraform_test` on modules that define a store from their own lock file against a fake registry it serves on `127.0.0.1`: a fake provider (a shell script, so `init` succeeds offline from the store and `validate` stops when OpenTofu starts it), a lock missing a provider the module requires and a lock whose `zh:` does not match the served zip. With `SINDRI_TERRAFORM_NETWORK_TEST=1` it also validates a module using `hashicorp/null` from `registry.opentofu.org`, locked for the current platform with `tofu` from `PATH`, and vendors and validates `cloudposse/label/null` 0.25.0; without the variable that test is skipped, and CI never sets it.


### Toolchains

WORKSPACE.kdl declares pinned, hermetic toolchains (`toolchain "bun" version=... { path "bin"; platform os=... arch=... url=... sha256=... }`). A rule requests them by name with `toolchains` on an `Action` or a run spec; the order is the `PATH` order. Sindri downloads and verifies each requested toolchain once, extracts it read-only, puts its `path` directories on `PATH` ahead of the action's `env` `PATH` (or the forwarded host `PATH`), and sets `SINDRI_TOOLCHAIN_<NAME>` to its root; a sandboxed action sees it at `<exec root>/_toolchains/<name>`. An unknown name fails the build, so rules do not validate names. Rules then call `bun` or `zig` by name:

```zig
return sr.target.runTarget(ctx, input, .{ .entrypoint = &.{ "bun", "test" }, .pass_through_env = &.{"HOME"}, .toolchains = &.{"bun"} });

const action: sr.Action = .{ .argv = &.{ "bun", "build", entry }, .outputs = &.{out}, .toolchains = &.{"bun"} };
```

`sr.bun.runTarget` and `sr.toolchain.runTarget` request their tool, and `sr.exec.runStep` takes the toolchains of the step it runs. From BUILD.kdl, `genrule` and `bun_run` take a `toolchains` attribute:

```kdl
// In the root package: outputs are package-qualified, and `cmd` runs from the exec root.
genrule "bun-version" {
    toolchains "bun"
    cmd "bun --version > bun-version.txt"
    out "bun-version.txt"
}
```

### Target-defined stores

A plugin store is defined by a target, never by `WORKSPACE.kdl`, and is named by that target's label ([decision](../../../docs/decisions/2026-12-10-target-defined-plugin-stores.md)). `go_workspace` defines the Go module store this way, `cargo_workspace` the Cargo crate store, and `bun_workspace` the Bun package store. The rule owning the lock files returns `Output.store` (`{"plugin":"go","lockfiles":["libs/x/go.sum"]}`: the plugin and an ordered subset of its own srcs, as workspace paths, picked by name) and the `StoreInfo` provider (`sr.store.define` and `sr.store.addDefinition`). A consumer depends on that target and requests the store in an action's or run spec's `stores` as a role and the label (`{"role":"go_fixture_single","label":"//libs/zig/plugin-go:fixture-single-store"}`); the role is the mount name, so the action sees `$SINDRI_TOOLCHAIN_<ROLE>` as for a toolchain. `plugin_store` defines one from BUILD.kdl, and `genrule` requests them with `stores`:

```kdl
plugin_store "fixture-single-store" {
    plugin "go"
    srcs "testdata/single/go.sum"
}

genrule "list-store" {
    deps ":fixture-single-store"
    stores "go_fixture_single=:fixture-single-store"
    cmd "ls \"$SINDRI_TOOLCHAIN_GO_FIXTURE_SINGLE\" > list-store.txt"
    out "list-store.txt"
}
```

### Pinned external tools

The repository currently declares no `http_archive` externals; the mechanism remains for rules that need a pinned tool. A rule cannot download anything. Sindri passes every WORKSPACE.kdl `http_archive` in the rule input as `externals`, a map from name to the workspace-relative directory it extracts to (`.sindri/tools/<name>-<sha256 prefix>`). A rule that needs a tool lists the name in its output `externals`. After evaluation, Sindri fetches the archive into its CAS, checks the pinned sha256, and extracts it natively (zip, tar, tar.gz, tar.xz or tar.zst, chosen by URL suffix; see the [Sindri README](../../../apps/sindri/README.md#external-tools-http_archive)), so only archives that are actually used get downloaded. Inputs are plain data, which is what makes evaluation memoizable.

## Execution constraints

Every action and run step says where it may run ([decision 0159](../../../docs/decisions/0159-sindri-execution-platforms.md)): `Any` execution platform, or only the `Target` platform (`--os`/`--arch`, by default the host). `sr.Action` and `sr.RunSpec` carry it as `exec` (`.any` or `.target`). Only `Target` reaches the wire, as `"exec": "target"`; `Any` is left out. The constraint is in no action key. Rules still never see os or arch: they decide from their own attributes.

An action or run step is `Target` when it executes a binary built for the target, or produces output for the machine it runs on: a native compile without an explicit target, or anything producing macOS output other than a `zig_compile` with `target` (cross-compiling Rust to macOS is unsupported, [decision 0083](../../../docs/decisions/0083-rust-in-sindri.md); Zig links macOS without an SDK, [Cross-compiling Zig binaries](#cross-compiling-zig-binaries)). Everything else is `Any`. `sr.action.Action.init` starts `Any` and its `onTarget` marks one action; `sr.target.onTarget` marks a whole result, `sr.target.onTargetIf` does so on a condition, and `sr.target.runOnTarget` marks only the run step. A target overrides its rule with `runs_on "target"` or `runs_on "any"` in `BUILD.kdl` (also through `select`), which is how a `bun_run`, `run_binary`, `run_test` or `genrule` that runs a built binary says so: the rule cannot see what its command does. Flags passed after `--` are not seen by any rule.

| Rule | Actions | Run step | Why |
|---|---|---|---|
| `zig_test` | `Target` | `Target` | `zig build test` builds the tests for the machine it runs on and runs them; so does the `--` re-run and `hermetic #false`. |
| `zig_compile` | (none), or with `target` `Any` unless it or a `-Dcpu=` flag names `native` | `Target` unless `flags` carry a `-Dtarget=` that names neither macOS nor `native`; with `target`, as its action | A native `zig build` in the workspace; with `target`, a cross build any host can run ([Cross-compiling Zig binaries](#cross-compiling-zig-binaries)). |
| `zig_install` | `Target` unless `flags` carry a `-Dtarget=` that names neither macOS nor `native` | (none) | Same rule as `zig_compile`; `//libs/zig/curl:c-libs` builds host libraries. |
| `zig_cache` | `Any` (unsure) | `Any` | Strictly native (its default step runs curl's tests and the archive holds a host build runner), but it is a cache seed made on the build's one execution platform, and `Target` would block its `Any` dependents (the `:wasm` genrules) in a cross build. |
| `zig_cc_runtime`, `rust_deps` | `Any` (unsure) | (none) | Caches valid only on the platform that made them (host proc macros, build scripts), but the build's actions all run on that one platform, and the Linux cross builds depend on them. |
| `rust_binary`, `rust_static_library` | `Target` for the host (no `target` attribute) or an `*-apple-darwin` `target`; `Any` for a Linux `target` | Same as the action | The run step only copies the output, but takes the action's constraint. |
| `rust_test` | `Target` | `Target` | `cargo test` runs the test binaries. |
| `rust_clippy` | `Any` (unsure) | `Any` | Lints for the host's `cfg` and runs build scripts and proc macros, but its output is diagnostics. |
| `rust_fmt`, `rust_fmt_check`, `cargo_lockfile` | `Any` | `Any` | `rustfmt`, `cargo metadata`. |
| `bun_compile` | `Target` unless `flags` carry a `--target` that names no macOS (`bun-darwin-*`) target | Same as the action | `bun build --compile` builds for the machine it runs on; the run step's `--` replay recompiles, and `hermetic #false` compiles in the workspace. |
| `smoke_test` | (none) | `Target` | Runs the built executable. |
| `release_asset` | (none) | `Any` | Reads the binary's header and copies it; it executes nothing, so a Linux asset can be staged on a Mac. Its `smoke_test` deps are `Target`. |
| `bun_test` | `Any` | `Any` | Pure JavaScript; a test that spawns a natively built binary needs `runs_on "target"`. None does today. |
| `bun_run`, `bun_deploy`, `bun_serve` | (none) | `Any` | Runs a script; `//apps/brokkr:vm-test` and `//apps/brokkr/agent:vm-test` build and run host test binaries and set `runs_on "target"`. |
| `run_binary`, `run_test`, `genrule` | `Any` | `Any` | An arbitrary command the rule cannot inspect; override per target. None in this repository runs a binary built for the target. |

A command that builds a helper for the machine it runs on and runs it there, with output that does not depend on that machine, stays `Any`: `//apps/sindri:cargo-crates-fixture` (a host Rust binary whose output is a text file) and `//apps/brokkr/guest:build` and `:smoke` (a host `unxz` used to build the fixed-architecture guest image).
| `bun_build`, `bun_check`, `bun_lint`, `bun_fmt`, `bun_fmt_check`, `bun_install` and the `*_workspace` rules | `Any` | `Any` | Bundles, type checks, lint and formatting. |
| `npm_package`, `npm_publish`, `github_release_asset` | `Any` | `Any` | Packing, checks and uploads. |
| `buf_lint`, `buf_generate`, `buf_generate_check`, `buf_breaking` | `Any` | `Any` | Codegen and checks (plugins run with `bun`; a `plugin_binaries` file is built for the host). |
| `roc_check`, `roc_format`, `roc_format_check`, `zig_fmt`, `zig_fmt_check`, `release_config`, `release_config_check`, `concat_files` | `Any` | `Any` | Checks, formatting and file concatenation. |
| `terraform_fmt`, `terraform_fmt_check`, `terraform_validate`, `terraform_plan`, `terraform_apply`, `terraform_destroy`, `terraform_modules_vendor` | `Any` | `Any` | Formatting, validation and calls to providers' APIs; nothing built for the target runs. |
| `go_workspace`, `go_library` | `Target` | (none) | The standard library, third-party packages and each package are compiled for the machine the action runs on, and they must all match. |
| `go_binary` | `Target` | Same as the action | A native build links for the machine it runs on; with `goos`/`goarch` the action picks the host's archives or the workspace platform's at run time, so it depends on where it runs. |
| `go_test` | `Target` | `Target` | Links against the target's standard library, then runs the test binary. |
| `go_vet` | `Target` | `Any` | Reads the target's export data. |
| `go_fmt`, `go_fmt_check` | `Any` | `Any` | `gofmt`. |
| `filegroup`, `plugin_store`, `ts_library`, `bun_workspace`, `zig_binary`, `zig_library`, `rust_library`, `terraform_module`, `go_third_party`, `cargo_workspace` | (none) | (none) | Source groups. |

`(unsure)` marks a rule left `Any` by the rule "when unsure, leave `Any`": a rule wrongly marked `Target` fails a cross-platform build, one wrongly left `Any` may run on a platform it does not support.

## Writing a rule

A rule is `<rule>.zig` against the rule library [`libs/zig/sindri-rule`](../../zig/sindri-rule/README.md) (module `sindri_rule`), which this directory reaches through the `sindri-rule` symlink:

```zig
const std = @import("std");
const sr = @import("sindri_rule");

pub const declared_providers = .{"DefaultInfo"};

pub fn rule(ctx: *sr.Context, input: sr.Input) sr.Error!sr.Output {
    const entrypoint = try sr.attr.stringList(ctx, input, "entrypoint");
    return sr.target.runTarget(ctx, input, .{ .entrypoint = entrypoint, .pass_through_env = &.{"PATH"} });
}
```

- `declared_providers` is a list of string literals in one top-level `pub const` declaration: Sindri parses it from the source to select targets by provider without compiling the rule, and the library fails a result whose providers differ.
- `ctx.fail("...", .{...})` fails the rule; the message fails the build as `rule '<rule>' failed for <label>: <message>`. Allocate from `ctx.arena` (`ctx.list`, `ctx.concat`, `ctx.print`); it lives for one evaluation.
- A rule imports `std`, `builtin` and `sindri_rule` only, never another rule, and embeds no file: Sindri refuses to compile a rule that does ([Sindri README, Rule evaluation caches](../../../apps/sindri/README.md#rule-evaluation-caches)). A family's shared helpers go into the library as `src/<family>.zig`, exported from `root.zig`.
- Tests are `test` blocks in the rule file (`sr.testing.Fixture`), run by `./sindri run //libs/zig/build-rules/zig-tests:test`.

Library modules (`sr.<module>`):

- `protocol`: The `Input` and `Output` types and the rest of the wire records, `protocol_version` and the built-in `behaviours`. `Output.depsets` declares depset nodes, each with `direct` artifact ids, `generated` output paths and `transitive` dependency depset ids. Every other depset reference in the output (action inputs, run spec input, `Depset` provider values) is an index into that list.
- `json`: The input decoder (`std.json`, with numbers kept as their source text, so 64-bit artifact and depset ids round-trip exactly) and the output encoder.
- `attr`: Reads BUILD.kdl attributes: `string`, `stringOr`, `strictString`, `requiredString`, `stringList`, `optionalStringList`, `boolOr`, `get`, and `reject`, `checkMoved` and `alwaysChecks` (attributes a rule refuses).
- `target`: Helpers for target inputs: `depFiles`, `depProviders`, `provider` and `providerField` (reading deps' providers), `srcExecPaths`, `workspacePath`, `qualify`, `inputExecPaths`, `inputsDepset`, `externalPath`, `defaultInfo`, `runTarget` (its `locks` become the run spec's, [Sindri: What runs concurrently](../../../apps/sindri/README.md#what-runs-concurrently)), `sourceGroup`, `test_info`/`asTest`, `asCheck` and `asFix` (the built-in behaviours), `asAllPackages` and `asWorkspace` (the `--affected` markers), `onTarget`, `onTargetIf` and `runOnTarget` (the [execution constraint](#execution-constraints)) and `withMarker` (a field-less provider to select by). `runTarget`'s `stores` become the run spec's.
- `store`: [Target-defined stores](#target-defined-stores): the `StoreInfo` provider (`provider`, `decode`), `define` (the `StoreDef` and provider for a plugin and lock files among the target's srcs) with `addDefinition`, and `requests` (an attribute's `role=label` entries, each label `//pkg:name` or `:name` and a dep that provides `StoreInfo`, each role a store name used once).
- `toolchain`: Shared pieces of the toolchain rules run in the workspace: `runTarget(ctx, input, tool, steps)`, which renders `action` steps as a run step (`sr.action.render(ctx, steps, .workspace)`, from the workspace root) with the shared pass-through environment and requests the named toolchain, `formatCmd` and `formatTarget` (`<tool> fmt [--check] <srcs>` and the arguments after `--`, for `zig_fmt`, `roc_format` and their `_check` rules), and `srcArgs` (the required `srcs`).
- `bun`: Shared pieces of the Bun and npm rules, built from `action` steps: `workspace_install` (`bun install --frozen-lockfile` under `scripts/workspace-lock.ts`, its output on stderr through `run_to_stderr`), `runTarget` and `runTargetWithToolchains` (steps run from the workspace root after that install; their run spec requests `rule_scripts` with `runToolchains`), `scriptOrEntryTarget`/`scriptOrEntrySteps` (`bun_run`, `bun_serve`, `bun_deploy`), `scriptTarget` (a run target for a script that needs no install), `cachedTarget` (the sandboxed, cached action: `actionPrelude`, which is a `scratch` of `HOME`, the `//:bun-workspace` `require_files` guard and, with `install`, `bun_offline_install` from the store `installStores` requests, then the rule's steps; its outputs are their `out` arguments plus the extra outputs; its run step copies them into the workspace and, with arguments after `--`, runs the install and the steps again there), `cachedOrRun` (`cachedTarget` or `runTarget` by `hermetic`), `typeCheck` (`bun_check`'s steps), `workspaceCheck` (the uncached whole-tree check of the `bun_*_workspace` rules), `hermetic`, the shared pass-through environment (`PATH`, `HOME`, `TMPDIR`, `TERM`, `NO_COLOR`, `FORCE_COLOR`, `BUN_*`), the `bun` toolchain (`toolchains`), the Bun workspace (`workspaceProvider` and `workspaceOfTarget`, the whole `bun_workspace` output with its store; `workspaceStore`, the one store label the direct deps' `BunWorkspaceInfo` name, or null; `forwardWorkspace`, `ts_library`'s forwarding; `installStores`, the `bun_packages` request an installing action makes, failing without a workspace), and the test helper `commandsOf`.
- `buf`: Shared pieces of the Buf rules: the `buf` toolchain, the pass-through environment of run targets, the `require_files` step that stops an action whose inputs lack `buf.yaml` (`require_workspace`), `generator` (the `bun <generator>` command of `buf_generate`, with its `trees`) with `generatorToolchains`, `pluginBinaries` (the `plugin_binaries` attribute, checked), and `cachedTarget` (the sandboxed, cached `buf` action over `action` steps, whose run step runs the steps again in the workspace with arguments after `--`).
- `rust`: Shared pieces of the Rust rules (see [Rust](#rust)): the toolchains (`toolchains`), the `CargoWorkspaceInfo` provider and its store (`workspaceProvider`, `workspaceOfTarget` for `cargo_workspace`, `workspace`, which finds the one dep providing it, and `stores`, its store under the role `cargo_crates`), the supported Cargo targets and their zig targets (`cargo_targets`), the `target` and `package` attributes (`target`, `packageName`, and `packageSelector` for targets named after their role), `rustfmtCmd` and `rustfmtSrcs` (the formatting rules), `cargo` (a `cargo_offline` command) and `target_arg` (`--target $TARGET`), `cachedTarget` (the Cargo action over `action` steps, `prelude` first, for a `CargoTarget`, `.host` or `.triple`; its prelude sets `$HOST` and `$TARGET` and defines `cargo_offline`; its run step copies the outputs) and `cachedOutput` (the same target shape for any cached action, `rust_fmt_check`'s), `runtimeSteps` (a `zig_cc_runtime` action), and the `RustStaticLibInfo` provider with the Zig side of it (`staticLibProvider`, `linkLibraries`, and `zigLinks`, the `(option, archive)` pairs the Zig rules pass as `-D<option>=<archive>`).
- `zig`: Shared pieces of `zig_test`, `zig_cache` and `zig_install` (see [Zig tests](#zig-tests)): `target` (the cached `zig build <step>` action, or the `hermetic #false` run target), its steps (`prelude`, `fetch`, `build`, `archiveSteps`), `nativeFlags`, the deps' seeds and prefix options (`seeds`, `prefixArgs`), and the `ZigCacheInfo` and `ZigPrefixInfo` providers (`cacheInfo`, `prefixInfo`).
- `go`: Shared pieces of the Go rules (see [Go](#go)): the `GoWorkspaceInfo` provider (`workspaceProvider`, `workspaceOfTarget`, the whole `go_workspace` output with its store, `lockFiles`, and `workspace`, which finds the one dep providing it), `packagePattern`, `stores` (the workspace's store under the role `go_modules`, if it defines one), `goCmd` (a `go` command run from the workspace root), `envSteps` (the offline Go environment, for an action or a run step), `cachedAction` and `cachedOutput` (the cached Go action whose run step does nothing), `cachedActionCopied` and `cachedOutputWith` (one whose run step copies its outputs into the workspace), `goSrcs` and `fixLabel`.
- `go_pkg`: The per-package Go build (see [Go](#go)): the embedded Go builder, the `GoToolsInfo`, `GoThirdPartyInfo`, `GoPackageInfo` and `GoImportInfo` providers, `workspaceOutput` (the `go_workspace` actions), `library`, `binary`, `testTarget`, `vetTarget` and `thirdPartyTarget`, and the fixtures their tests share.
- `npm`: The `NpmPackageInfo` provider that `npm_package` exposes and `npm_publish` reads (`fromDeps`) and re-exports (`addProvider`).
- `release`: The `ReleaseAssetInfo` provider (`path`, `version_file`) that `release_asset` exposes (`addProvider`) and `github_release_asset` reads (`fromDeps`) and re-exports.
- `exec`: The `ExecutableInfo` provider (`path`) that lets runnable rules build on each other: `bun_compile` and `zig_compile` expose their output path (`addProvider`), and `smoke_test` and `release_asset` read it (`fromDeps`), run only their own step (`runStep`: `action` steps rendered for the workspace by `sr.action.render`, with that step's pass-through environment and toolchains) and re-export it. `sindri run` runs every runnable dependency target first (each once, dependencies before dependents), so the executable is built before the dependents check or stage it. No step calls `./sindri`.
- `cmd`: A command built from typed arguments ([decision 0126](../../../docs/decisions/0126-typed-command-construction.md)): a `Cmd` (`Cmd.init(program)`) with a method chain (`arg`, `flag`, `opt`, `optEq`, `input`, `output`, `args`, `rest`, `inDir`) over `Arg` values: `.lit`, `.in` and `.out` (workspace-relative paths, rendered relative to the command's `inDir`), `.env`, `.toolchain` (the toolchain's absolute root), `.toolchain_path`, `.rest` (the arguments after `--`), and `Arg.optOf` and `Arg.optEqOf`. Conditional and repeated arguments are ordinary Zig: build the `[]const Arg` and pass it to `args`. `Cmd.render` gives a command's argv, so a test compares whole commands. `shellQuote` is the library's only shell quoting.
- `action`: An action or run step as a list of named steps (`Step`: `run`, `run_each`, `run_to`, `run_to_stderr` (stdout onto the existing stderr, `>&2`; [decision 0137](../../../docs/decisions/0137-run-to-stderr-step.md)), `scratch`, `temp_dir`, `require_files`, `bun_offline_install`, `untar`, `tar`, `mkdir_parent`, `copy`, `only_file`, `copy_to_workspace`, `stop_unless_args` and `script`, the escape hatch for real shell logic; `scriptLines` turns a `\\` multiline literal into its lines). `render(ctx, steps, .sandbox | .workspace)` gives the argv of the cached action (run from its exec root) or of its run step (from the workspace root; `copy_to_workspace` and `stop_unless_args` render only there): a single `run` that needs no shell (no `inDir`, no variable but `.rest`, and in a run step no path and `.rest` last) is a direct exec, anything else one `/bin/sh -c` script with every rule value quoted, whose last `run` step `exec`s its command unless a `temp_dir` step's cleanup trap must still run or a `script` step may have defined it as a shell function. `Action.init(input_depset).steps(ctx, …).run(ctx, cmd).toolchains(ctx, …).stores(ctx, …).build(ctx)` returns an `sr.Action` whose outputs are the `out` arguments of its steps (each once) plus `extraOutputs`; its inputs are still the depset it names.
- `terraform`: Shared pieces of the `terraform_*` rules (see [Terraform / OpenTofu](#terraform--opentofu)): the `TerraformModuleInfo` provider (`moduleProvider`, and `moduleDir`, which finds the one dep providing it), the tool from the `toolchain` and `binary` attributes (`tool`), `inModule` (`<binary> -chdir=<dir> <subcommand>`), `moduleTarget` (the `terraform_module` output, with its store), `module` (the dep's `Module`, `dir` and `store`), the fmt, validate and test steps (`fmtSteps`, `fmtCheckSteps`, `validateSteps`, `validateStepsWith`, which takes the `Module`, mounting its store when it has one, and the `modules` attribute read by `modules` as `.not_vendored` or `.vendored`, `testStepsWith`, and `offlineInitSteps`, the `init` they share, given the rule name for its hint) with `validateStores` (the module's store requested as `terraform_providers`), `rejectProviders` (or `rejectProvidersFor` a named rule), `cachedCheck` (or `cachedCheckWith`, given the toolchains and store requests), `cachedTestWith` and `offline_env`, `changeSteps` / `changeTarget` (the init-then-plan/apply/destroy run targets with the dry-run plan), and `vendorSteps` / `vendorTarget` (`terraform_modules_vendor`, with `vendorDir` reading its `dir` attribute), for a workspace's own replacement of `terraform_plan` or `terraform_apply` to reuse.
- `entry.zig`: The Wasm ABI, the root module Sindri compiles each rule under. It exports `sindri_alloc` and `sindri_eval`, imports only `sindri.rule_error`, runs the rule, and turns a panic or `ctx.fail` into the error Sindri reports.

`apps/sindri/src/rule_host/wasm_host.zig` documents the wire protocol between Sindri and the rules: the input and output JSON, and the Wasm imports and exports.

These rules declare the protocol version they speak as `pub const protocol_version = 5;` in `sindri-rule/src/protocol.zig`. Sindri parses that declaration from the source before it reads or evaluates any rule, and refuses rules whose version it does not speak, naming both versions ([Sindri README, Rule protocol](../../../apps/sindri/README.md#rule-protocol)). Keep it a plain integer literal in one top-level `pub const`. Bump it, together with the range Sindri accepts (`apps/sindri/src/loader/rule_protocol.zig`), when the Wasm imports or exports, the input fields Sindri sends or the output fields it reads change shape or meaning. Adding a rule, editing the library's internals or changing a script does not bump it.

Compiled rules are cached under `.sindri/cache/rules`. The cache key covers the rule source, the library's `sindri-rule/src/*.zig` and any file it embeds one directory below `src`, and `zig version` ([Sindri README, Rule evaluation caches](../../../apps/sindri/README.md#rule-evaluation-caches)). Sindri compiles each rule's Wasm to native code once per run and keeps the result under `.sindri/cache/modules`. Rule evaluations are memoized under `.sindri/cache/eval`, keyed on the rule and what it can observe in its input (labels, paths, attrs and provider values, not Sindri's internal ids), so a memoized evaluation is reused by any build that reaches the same target with the same inputs.

### Parity goldens

`testdata/parity/<rule>/` holds each rule's recorded outputs: each `<fixture>.json` is a rule input (the wire JSON Sindri sends) and `<fixture>.out` the rule's recorded output, errors included ([decision 2026-12-08-sindri-rules-in-zig](../../../docs/decisions/2026-12-08-sindri-rules-in-zig.md)). `//libs/zig/build-rules/zig-tests:test` runs every Zig rule over its fixtures and fails on any difference, so a change to a rule's output shows up there; when the change is intended, update the `.out` files with it and mark the commit breaking for the rules release.

## Overlay rules

A consuming workspace can add rules of its own beside these, or replace one of them, from a `rules_overlay` directory ([decision 0235](../../../docs/decisions/0235-sindri-workspace-local-rule-overlay.md); [Sindri README, Rule overlay](../../../apps/sindri/README.md#rule-overlay)). Every rule it does not list still comes from these rules.

- An overlay rule is written exactly like a rule here, in Zig against `sindri_rule` ([Writing a rule](#writing-a-rule)). The overlay has no `sindri-rule/` of its own; Sindri compiles its rules against these rules' library, so they speak their protocol.
- File names: a rule is a top-level `<name>.zig` starting with a lowercase letter. A top-level `.zig` starting with an uppercase letter is a helper module the overlay's rules can import (`@import("Plan.zig")`); rules never import other rules.
- A rule with a new name is added. A rule with the name of one here replaces it only when `WORKSPACE.kdl` lists `override "<name>"`; otherwise loading fails. Keeping the name keeps every `BUILD.kdl` and every `sindri sync` resolver working unchanged.
- Scripts: the overlay's rules can request the `rule_scripts` mount like any rule. A script of the workspace's own reaches an action through a label attribute the target sets, as a declared input.

For example, to send `plan` through a Terraform-compatible service CLI (`acme-tf` here, found on the caller's `PATH`) while keeping the rule's name, attributes and `init` step, put a `terraform_plan.zig` in the overlay directory and list it in `WORKSPACE.kdl`. It builds from the same `sr.terraform` pieces as the stock rule ([Terraform / OpenTofu](#terraform--opentofu)); every `terraform_plan` target, generated or not, then runs it:

```kdl
rules_overlay "tools/sindri-rules" {
    override "terraform_plan"
}
```

```zig
const std = @import("std");
const sr = @import("sindri_rule");

pub const declared_providers = .{"DefaultInfo"};

pub fn rule(ctx: *sr.Context, input: sr.Input) sr.Error!sr.Output {
    const dir = try sr.terraform.moduleDir(ctx, input);
    const t = sr.terraform.tool(input);
    const plan = try (try (try sr.cmd.Cmd.init("acme-tf").arg(ctx, "plan")).arg(ctx, try ctx.print("--dir={s}", .{dir}))).rest(ctx);
    const steps = [_]sr.action.Step{
        .{ .run_to_stderr = try sr.terraform.inModule(ctx, t, dir, "init") },
        .{ .run = plan },
    };
    return sr.target.runTarget(ctx, input, .{
        .entrypoint = try sr.action.render(ctx, &steps, .workspace),
        .pass_through_env = &.{"*"},
        .toolchains = try ctx.list([]const u8, &.{t.toolchain}),
    });
}
```

`sindri query --rules` then shows `terraform_plan` as `overlay (overrides base)`, and `sindri build --all-rules` compiles it. When a new base release changes the library under it, the compile error names the overlay rule and says to update it or pin base rules it supports; `sindri pin rules` warns when the new base drops a rule the overlay overrides.

## Verification

This package's `BUILD.kdl` checks the rules themselves; the local suite (`bun scripts/validate.ts`) and CI run the check targets:

```sh
./sindri run //libs/zig/build-rules/zig-tests:test   # the test blocks of every rule, and their parity goldens
./sindri run //libs/zig/build-rules:zig-fmt-check    # zig fmt --check of the rules (:zig-fmt rewrites)
./sindri run //libs/zig/sindri-rule:test             # the rule library's own tests
./sindri run //:test-build-rules                     # tests that run rule scripts
```
