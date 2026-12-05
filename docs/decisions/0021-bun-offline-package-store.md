# 0021. Bun actions install offline from a package store that Sindri fetches from `bun.lock`

- Status: Accepted
- Date: 2026-11-28

## Context

Under [decision 0003](0003-bun-actions-network-install.md), each Bun action that needs `node_modules` runs `bun install --frozen-lockfile` with the `requires-network` property. Every cache miss downloads from the registry, and REAPI workers need outbound network. #110 asks for the hermetic option B that 0003 deferred: Sindri reads `bun.lock`, fetches each tarball by integrity into its CAS, and gives actions a read-only offline store. 0003 recorded the costs of B as a lockfile parser, about 240 fetches, and an offline install path "that Bun does not really support today".

Before the fetcher was built, an experiment with the pinned Bun (1.4.6 canary) on this repository's lockfile settled the last of those costs. The test used `sandbox-exec` with the network denied:

- `bun install --frozen-lockfile --offline --cache-dir <dir>` installs from a directory that holds each package unpacked under the name Bun's cache uses. Neither patching Bun nor writing a custom installer was needed.
- The resulting `node_modules` matched an online install file for file: path, mode and sha256 of every file, and every symlink. That held for the whole workspace and for a subset of workspace packages. It included workspace links, `.bin` links, workerd's `postinstall` (which replaces `bin/workerd` with the native binary), and the platform packages `@cloudflare/workerd-darwin-arm64` and `@img/sharp-*`. With the default clonefile backend it took 1.6 to 1.8 s. A missing package fails with `--offline: "<name>" is not in the cache`.

## Decision

- **The store.** `WORKSPACE.kdl` declares `bun_packages "bun_packages" lockfile="bun.lock"`. Its digest covers a layout version, the name, the execution os and arch, the registry and the lockfile's sha256. It is installed lazily into `.sindri/toolchains/<digest>/` the first time an action that requests it runs, like a toolchain, and is mounted at `_toolchains/bun_packages`. That makes it read-only under bwrap and part of the REAPI input root.
- **The fetch step** (`bun_store.zig`):
  - `bun_lock.zig` parses the lockfile. It accepts trailing commas, takes npm entries only (it skips workspace, link and file entries and rejects git and tarball-URL ones), and requires `sha512` integrity.
  - It keeps the packages whose npm `os` and `cpu` match the execution platform. libc is ignored.
  - It downloads each tarball, 16 at a time, and checks the sha512 before the tarball enters the CAS. An index under `.sindri/cache/bun-packages/` maps each integrity to its CAS blob, so a later lockfile change downloads only new packages.
  - It checks every blob's sha512 again, then unpacks it the way Bun does: regular files only, the first path component dropped, file mode `(mode | 0o666) & 0o755`. Each package goes under Bun's cache folder name, `<name>@<major>.<minor>.<patch>[-<hex wyhash11(pre)>][+<HEX wyhash11(build)>]@@@1`. Wyhash11 is Bun's legacy wyhash, ported.
- **Actions.** An installing action requests the `bun` and `bun_packages` toolchains and has no platform properties. Bun refuses a cache directory it cannot write to, so the script links the store's top-level entries into `$PWD/.sindri-bun-cache` with one `ln -s` and runs `bun install --frozen-lockfile --offline --cache-dir` on it.
- **What stays as it was.** `requires-network` remains in Sindri for other actions, but no Bun action sets it. Run targets (`sindri run` in the workspace) still run a normal `bun install`.

## Alternatives rejected

- **A loopback registry inside each action** (a small server over the CAS tarballs, with `BUN_CONFIG_REGISTRY` pointed at it). Bun would unpack and name the cache itself, but every action would start a server and unpack every tarball again.
- **Building the store with `bun pm cache pack`/`unpack` or `bun pm fetch`.** Both formats are just as internal to Bun, and `bun pm fetch` downloads from the network itself.
- **Passing the read-only store as the cache directory.** Bun exits with `cannot write files to cache directory`, because it probes the directory with a temp-file rename.
- **Read-only modes inside the store.** With read-only directories, workerd's `postinstall` cannot replace `bin/workerd`. With read-only files, `node_modules` differs from an online install, because clonefile keeps modes. The store keeps Bun's modes, and protection comes from the bind mount.
- **Fetching every platform's packages.** That is 303 tarballs and 1.4 GB instead of 276 and 488 MB for darwin-arm64, mostly workerd builds for other systems.

## Consequences

- No Bun action needs the network, and a cache miss on an install action costs a local install of about 2 s instead of a download.
- The first build after a lockfile change fetches the whole store: on a 2026 Mac, 276 tarballs in about 27 s. It then unpacks 488 MB, only for platforms that execute actions.
- Sindri now depends on Bun's internal cache layout: folder names, the `@@@1` cache version and the extraction rules. If a Bun upgrade changes them, installs fail loudly with "not in the cache". Bump `bun_store.layout_version` when the layout changes.
- The store does not support registries configured per scope, git or tarball-URL dependencies, or non-sha512 integrity. Each is a build error that names the package.
- macOS still has no sandbox, so an action there can write into the store. Clonefile keeps Bun's own writes to `node_modules` from reaching it.
- Linux was not covered by the experiment. CI's bwrap runs are the first check there, with Bun's default hardlink backend and a read-only bind-mounted store.

## Links

- #110 (follow-up to #41); supersedes [0003](0003-bun-actions-network-install.md) for Bun actions
- `apps/sindri/src/engine/bun_lock.zig`, `apps/sindri/src/engine/bun_store.zig`, `libs/roc/build-rules/platform/Bun.roc`
- [`apps/sindri/README.md`](../../apps/sindri/README.md) (Bun packages)
