# Sindri

Hermetic, Bazel-inspired build system written in Zig with declarative KDL build files (`WORKSPACE.kdl` and `BUILD.kdl`).

Sindri contains no build rules. Every rule is a pure Zig program: a target with rule `<rule>` is evaluated by compiling `<rules_dir>/<rule>.zig` (`zig build-exe -target wasm32-freestanding` against the rule library `<rules_dir>/sindri-rule/`, [decision](../../docs/decisions/2026-12-08-sindri-rules-in-zig.md)) to Wasm and running it in Wasmtime. `WORKSPACE.kdl` names exactly one base rules source, `rules_dir` or a pinned `rules` archive (below), and optionally a [workspace-local overlay](#rule-overlay). There is no default and no fallback, so a rule without a `.zig` file is a hard error that names the rule and the directory searched:

```kdl
workspace "example"
rules_dir "libs/zig/build-rules"
```

`rules_dir` is resolved against the workspace root and may point outside it, either as an absolute path or as a relative path with `..` components. A nested workspace, such as a benchmark fixture, can reuse its parent repository's rules instead of copying them:

```kdl
workspace "bench"
rules_dir "../../libs/zig/build-rules"
```

The rule caches under `<store>/cache/` (see [The store](#the-store)) are keyed on contents, not paths. A rule's compile key is a hash of its source together with the rules context digest (defined under [Rule evaluation caches](#rule-evaluation-caches)), which covers only what the rule compile reads, by path relative to `rules_dir`, and the `zig version` output. Its evaluation memo key is a hash of the compiled Wasm and the rule input. Moving the workspace, another worktree of it, spelling `rules_dir` differently, or a copy of the rules without their tests therefore keeps the caches warm. Two rule directories that hold a same-named rule with different contents never share an entry. Rule sources are read directly; they are not ingested into the CAS as action inputs.

Instead of a local directory, a workspace can pin a rules archive by URL and sha256 ([decision 0148](../../docs/decisions/0148-sindri-rules-from-a-pinned-archive.md)):

```kdl
rules {
    http_archive url="https://example.com/sindri-rules-<hash>.tar.gz" sha256="<64 lowercase hex>"
}
```

- The archive holds its entries at its root, sources only: the `*.zig` rules, `sindri-rule/src/` (the rule library) and `scripts/`. Sindri compiles its rules with the workspace's `zig`.
- The first command that needs rules (rule declarations in selection, or the rule engine) fetches it, verifies it against the sha256 before extracting anything, and extracts it once per machine into `<store>/rules/<sha256>/`, read-only. Every worktree sharing the store uses that tree.
- Warm, finding the tree costs one `stat`. Offline, the extracted tree, or the archive still in the CAS, is enough. Otherwise the command fails, naming the URL and the override.
- The override, `--rules-dir <dir>` or else `SINDRI_RULES_DIR`, points Sindri at a local rules checkout instead of either source in `WORKSPACE.kdl`. A relative path resolves against the workspace root, and Sindri prints one line naming the override. Actions and run steps never see the variable.

This repository's rules live in [`libs/zig/build-rules`](../../libs/zig/build-rules/README.md).

## Rule overlay

A workspace can add rules of its own, or replace single base rules, from a directory in the workspace ([decision 0235](../../docs/decisions/0235-sindri-workspace-local-rule-overlay.md)):

```kdl
rules { http_archive url="..." sha256="..." }
rules_overlay "tools/sindri-rules" {
    override "terraform_plan"
}
```

- It needs a base source (`rules_dir`, `rules`, or the `--rules-dir`/`SINDRI_RULES_DIR` override, which replaces only the base); without one, loading fails. At most one `rules_overlay`; its path is a directory inside the workspace, relative to the root (not absolute, not `.`, no `..` escape), reached without a symlink, and neither inside nor around the base rules directory. Its only children are `override "<rule>"` lines, each a distinct rule name (lowercase letters, digits, `_`, starting with a letter).
- Each top-level `<name>.zig` with a lowercase first letter is a rule; a top-level `.zig` with an uppercase first letter is a helper module the overlay's rules can import. Dot files and other files are ordinary workspace files. A `sindri-rule` entry, or a symlinked `.zig` file, is an error (`--affected` sees only the overlay's own paths).
- Every rule comes from the base unless listed. An overlay rule the base lacks is added. One with a base rule's name replaces it only with an `override` line; without one, loading fails naming the rule. So does an `override` with no overlay file, or one naming a rule the base does not have.
- Overlay rules are written like base rules (against `sindri_rule`; see the [build rules](../../libs/zig/build-rules/README.md#overlay-rules)). Sindri compiles them from `<store>/rules/overlay-<hex>/`, a content-keyed copy of the overlay's `.zig` files with a `sindri-rule` link to the base's, so they speak the base's protocol. When a base bump breaks one, the error names the overlay rule, the target and the base, followed by zig's output pointing at the overlay file.
- Keys: base rules keep their compile keys. An overlay rule's context is the base context digest plus the overlay's helper modules, so editing one overlay rule recompiles only it, and editing a helper module recompiles every overlay rule. A workspace without an overlay computes nothing extra.
- Overlay rules use the base's `rule_scripts` mount; files of their own reach actions as ordinary inputs through label attributes.
- `sindri query --rules` shows where each rule comes from ([Listing rules](#listing-rules)).

## The store

Sindri keeps everything it can share in one store directory (`src/cas/store_dir.zig`, [decision 0112](../../docs/decisions/0112-sindri-shared-local-store.md)): the CAS (`cas/blobs`), the action cache (`cas/ac`), the rule caches (`cache/{rules,modules,eval}`), the pin indexes of plugin stores (`cache/pins/sha512`, `cache/pins/checked`), and the extracted toolchains and package stores (`toolchains/`). Locally that is one directory per machine, so a new worktree builds what another worktree already built from the cache:

| Setting | Store |
|:--|:--|
| `SINDRI_CACHE_DIR=<dir>` | `<dir>` (relative to the workspace root when relative) |
| `SINDRI_CACHE_DIR=workspace` | `<workspace>/.sindri`, the per-worktree layout |
| `CI` set (not `false`/`0`), or `--ci` | `<workspace>/.sindri`, the layout CI's caches restore |
| otherwise | `${XDG_CACHE_HOME:-~/.cache}/sindri/store/v1` |

Without `HOME` and `XDG_CACHE_HOME` (inside an action or a run target, which inherit neither), the store is `<workspace>/.sindri`. The source stat cache, sandboxes, run directories, logs, externals (`.sindri/tools`) and `sindri-out/` always stay in the workspace.

Every key is a content hash with no workspace path in it, and every write is a temp file or directory renamed into place, so builds from several worktrees and Sindri versions can use the store at once; an entry in a format another version does not know reads as a miss. Each input is cloned from `cas/blobs` into the sandbox on macOS (copy-on-write, so keep the store on the same APFS volume as the worktrees; otherwise Sindri copies it) and copied with `copy_file_range` on Linux, so every sandbox file has its own inode ([decision](../../docs/decisions/2026-12-09-sandbox-inputs-are-cloned-not-hard-linked.md)).

One store may be shared between platforms, such as a macOS host and a Linux container, or machines on a network share. An action that mounts a toolchain or a [target-defined store](#stores-defined-by-targets) is keyed on its digest, which covers the execution platform's os and arch; every other action (a `genrule` running the host's `/bin/sh`, or one whose only mount is `rule_scripts`) has the [execution platform](#choosing-the-execution-platform) in its local action key, so a result is only served to the platform that ran it (`localActionKey` in `src/ir/action_key.zig`; [decision](../../docs/decisions/2026-12-16-local-action-keys-name-the-execution-platform.md)). That is the host locally, and under `--remote-executor` the chosen remote platform; never the target platform of `--os`/`--arch`. The platform is in the local key only: the remote-cache key and the REAPI action digest are made from the action digest as before. Host tools outside the toolchains (`/usr`, `/bin`) are in no key, so two hosts of one platform with different system tools can still share a result.

Nothing is evicted automatically:

```sh
./sindri cache info                 # the store's path and size by area
./sindri cache gc --max-size=40G    # delete least recently used entries until it fits
```

`cache gc` waits until no other Sindri process has the store open (each holds a shared lock on `<store>/lock`), removes what interrupted runs left behind, then deletes entries by last use. A deleted entry is rebuilt or downloaded again when it is next needed. Deleting the whole store while no build runs is also safe.

## Architecture

- `src/loader/`: Functional core for label parsing (`label.zig`, including `@repo//pkg:target`), target patterns (`pattern.zig`: `//pkg/...`, `*` segments, relative forms, exclusions), selection tags, the tag vocabulary, path-derived tags and the `--tags` filter (`target_tags.zig`), glob pattern matching (`glob_match.zig`), `WORKSPACE.kdl` `rules_dir`, visibility & `external` parsing (`workspace.zig`), `BuildConfig`/`select` resolution (`select.zig`), `BUILD.kdl` target evaluation and the parse-only selection index (`build_file.zig`, which expands globs through the `GlobExpander` it is given), and the workspace file names and pure path predicates (`path.zig`). Its one I/O module is `fs.zig`: workspace root discovery and `Io.Dir.walk` glob expansion, including the `DirGlob` expander that reads a package directory.
- `src/engine/`: Target selection (`selection.zig`: the I/O shell that walks directories, index-parses packages and runs git; `affected.zig`: the pure `--affected` core over a changed-file list and the dependency graph), query expressions (`query_expr.zig`: the pure parser and evaluator; `query_graph.zig`: the pure graph functions and DOT output; `query.zig`: the I/O shell, see [Graph queries](#graph-queries)), lazy, parallel multi-root package graph loader (`graph.zig`), hermetic `SandboxExecutor` (`executor.zig`, Linux `bwrap --unshare-net` with isolated temp-dir fallback on macOS; mounts requested toolchains at `/sindri/toolchains/<name>` under bwrap, linked from `_toolchains/<name>`), parallel DAG `Scheduler` of actions and run steps (`scheduler.zig`: the I/O shell, `-j` concurrency; `schedule_graph.zig`: the pure action graph, run-step lock table and ready selection), pinned `http_archive` tool resolution for rules (`externals.zig`: rules request tools by name in their output and the engine fetches and extracts them after evaluation), pinned hermetic toolchains (`toolchain_key.zig`: the pure `Platform`, toolchain, plugin store and `rule_scripts` digests; `toolchains.zig`: platform selection, lazy install into `<store>/toolchains/` and the action `PATH`, see [Toolchains](#toolchains)), the plugin store install (`plugin_store_protocol.zig`: the pure store protocol codec and plan checks; `plugin_store.zig`: its I/O shell, see [Store capability](#store-capability)) and its install, fetch and verify code (`package_store.zig`), native zip / tar / tar.gz / tar.xz / tar.zst extraction with path-traversal guards (`archive.zig`), plugin capability discovery (`plugin.zig`, see [Plugins](#plugins)), `sindri sync` (`sync.zig`: the pure sync protocol, label mapping and span-based `BUILD.kdl` rewriter; `sync_runner.zig`: its I/O shell, see [Sync](#sync)), failed-action reports, `.sindri/logs/` and the renderer that streams a report file into a diagnostic message where `writeInclude` marked it (`failure_report.zig`), the rules root resolver and its rule directory listing (`rules_source.zig`), and end-to-end `build`/`run` orchestrator (`pipeline.zig`).
- `src/cas/`: REAPI v2-compatible SHA-256 `Digest` (`digest.zig`), the store directory and `sindri cache` (`store_dir.zig`, see [The store](#the-store)), atomic `LocalCas` under `<store>/cas/` (`local_cas.zig`; files are hashed before anything is written, so storing a blob that already exists writes nothing), source ingestion cache (`source_cache.zig`, see [Source ingestion](#source-ingestion)), deterministic Merkle tree builder (`merkle.zig`), `ActionCache` under `<store>/cas/ac/` (`action_cache.zig`), the hash-pinned `http_archive` `Fetcher` (`fetch.zig`), and the read-only tree helpers the store and installs share (`read_only_tree.zig`: seal, make read-only, force-delete).
- `src/diagnostic/`: The user-facing error message container (`diagnostic.zig`); it does no I/O.
- `src/ir/`: Canonical Action Graph IR (`ir.zig`), the action key (`action_key.zig`) and the artifact registry that maps artifact ids to paths and digests (`artifact_registry.zig`).
- `src/http/`: The process-wide `libcurl` easy-handle pool, CA bundle and bearer-token helpers that `cas/fetch.zig` and `src/remote/` share (`curl_pool.zig`).
- `src/depset/`: Immutable persistent `depset` DAG (`depset.zig`) with O(1) creation/union and deduplicated post-order/pre-order flattening.
- `src/rule_host/`: Wasmtime host for pure Wasm rules (`wasm_host.zig`, the [rule protocol](#rule-protocol): JSON in and out, depsets declared as data, the only import is `sindri.rule_error`, and every other import traps) and `LocalCas`-backed `.zig`->`.wasm` compilation cache, compiled-module cache (one Cranelift compile per rule per process, serialized modules reused across processes) and content-addressed evaluation memoization (`rule_cache.zig` and `eval_pack.zig`, under `<store>/cache/{rules,modules,eval}`, keyed by the pure `rule_keys.zig`; `zig_version.zig` runs `zig version`).
- `src/remote/`: Zero-dependency REAPI v2 Protobuf wire codec (`proto.zig`), `libcurl` gRPC (HTTP/2) and gRPC-web (any HTTP version, bearer token, connect and total timeouts) transport (`grpc.zig`; libcurl is built from source by [`libs/zig/curl`](../../libs/zig/curl/README.md)), the action-cache and blob client both remote modes share (`cache_client.zig`), the streamed HTTP blob path for gRPC-web (`http_blobs.zig`), the [remote cache](#remote-cache) `CachingExecutor` (`caching_executor.zig`), and "Build Without the Bytes" `RemoteExecutor` (`executor.zig`).
- `src/cli/main.zig`: CLI entrypoint (`sindri query`, `sindri build`, `sindri run`, `sindri test`, `sindri sync`, including `--remote-executor`, `--remote-instance-name`, `--download-outputs`, the `--remote-cache` flags, and `--ci`).

### Source ingestion

During analysis each target's `srcs` are stored in `LocalCas`. Each workspace path is ingested at most once per run, however many targets list it: one `lstat` (which also gives the executable bit), then a cache lookup. A source must resolve inside the workspace: a path with `..` or a leading `/`, or one whose symlink or directory resolves outside, fails analysis; a symlink within the workspace is followed ([decision](../../docs/decisions/2026-12-09-sindri-srcs-stay-inside-the-workspace.md)). The persistent stat cache `.sindri/cache/source-stat` maps a path plus its size, mtime, ctime and inode to the file's digest. It is loaded once when analysis starts and, if it changed, rewritten atomically (temp file + rename, last writer wins) when analysis ends. A cached digest is used only when every stat field matches and the blob is still in the CAS. Otherwise the file is hashed, and its content is copied into the CAS only if the blob is missing.

A file whose mtime or ctime is not at least 2 s older than the start of the run is never recorded, because a later write in the same timestamp tick could leave its stat unchanged (the "racily clean" case, as in git). Such files are hashed again on each run until they are old enough. A cache file with an unknown version, a malformed or duplicate line, or a bad entry count or checksum in its footer is ignored. Deleting `.sindri/cache/source-stat` is always safe.

### Materializing outputs

A build copies each root output into `sindri-out/<package>/<output>` and leaves alone a file there that already holds the built bytes. That file must be a regular file with the right size and executable bit, and either match an entry in `.sindri/cache/out-stat` (the source stat cache's format and racy rule, keyed by its path under `sindri-out/`) or hash to the built digest. A file kept by hashing is recorded once its stat is old enough, so later builds keep it with one `stat`. Any other file is rewritten. An edit to a file in `sindri-out/` changes its ctime, so the next build restores it ([decision](../../docs/decisions/2026-12-09-sindri-out-skips-unchanged-outputs.md)). Deleting `.sindri/cache/out-stat` is always safe.

### Rule evaluation caches

- **Rules context digest:** SHA-256 over the rule library under `rules_dir`, then the `zig version` output. A library input is a `sindri-rule/src/*.zig` file (through the `sindri-rule` symlink) or a file one directory below `sindri-rule/src/` that the library embeds (`sindri-rule/src/<dir>/<file>`, except a `testdata` directory and names containing `_test.`; none exist today): what the archive ships. Entries whose name starts with `.` are skipped. Inputs are hashed after the recipe string `sindri-zig-rules-v2`, in byte order of their relative path, each as `"file\0"`, the path and the contents (each prefixed by its length as a little-endian u64), followed by `"zig-version\0"` and the length-prefixed `zig version` output. A rule's compile key is `sha256(rule source || context digest)`. So editing a rule recompiles only that rule, editing a library source or upgrading `zig` recompiles every rule, and tests, `README.md`, `CHANGELOG.md`, `BUILD.kdl`, the parity goldens and the helper scripts rules run recompile none. Those scripts are action inputs: a rule's action sees them only through the [`rule_scripts`](#rule-scripts) mount. Zig's own compile cache for rules is `<store>/cache/zig-rules`.
- **Import check:** the key holds only because a rule reads nothing but its own source and the library. Before compiling a rule, Sindri reads its tokens (so strings and comments, `zig fmt: off` regions included, neither hide nor fake one) and refuses it, as a compile failure naming the file and line, when it has an `@import` of anything but `std`, `builtin` and `sindri_rule`, an `@import` without a string literal, an `@embedFile` or a `@cImport`. An overlay rule may also import the overlay's uppercase helper modules (`Helper.zig`, no directory), whose imports are checked the same way, transitively; the overlay context covers every helper. A cached rule passed the check when it compiled, so the check costs nothing on a warm build ([decision](../../docs/decisions/2026-12-09-sindri-rule-key-covers-only-the-library.md)).
- **`zig version`:** asked once per binary, not once per build. When `zig` (`SINDRI_ZIG`, else the first executable `zig` on `PATH`) is a native executable whose real path is named `zig` (not a `#!` script, not a version manager's shim such as mise's), its output is kept in `<store>/cache/rules/zig-version-<sha256 of the real path>` with the binary's size, modification and change times and inode, and reused while those are unchanged and were at least 2 s old when recorded. Any other `zig` is asked on every build.
- **Compiled rules in the remote cache:** with `--remote-cache`, a rule missing from `<store>/cache/rules/` is looked up in the remote cache before `zig build-exe` runs, under the SHA-256 of a blob holding a key version and the rule's compile key, as an action result whose one output, `rule.wasm`, is the Wasm. The Wasm is downloaded into `LocalCas`, checked against its digest and validated as a Wasm module, then indexed locally. An entry that fails either check is a miss. A rule compiled locally is uploaded the same way when uploads are on, so a read-only client gets rules and stores none. The key has no host os or arch, because Wasm is portable. Native code is never shared: modules are compiled by Cranelift locally (below). Lookups and uploads follow the [remote cache](#remote-cache)'s failure, pause and upload rules ([decision 0141](../../docs/decisions/0141-sindri-compiled-rules-in-the-remote-cache.md)). Before analysis, Sindri looks up every locally missing rule of the run in the remote cache, up to 16 at once, and does not ask again for a rule that missed ([decision 0142](../../docs/decisions/0142-sindri-prefetch-compiled-rules.md)).
- **Compiling every rule:** `sindri build --all-rules` compiles every rule in the rules root (each top-level `<name>.zig`; `sindri-rule/` and dot-files are not rules), and every overlay rule (an overridden rule compiles from the overlay), along with the selected targets' rules, prefetching from and uploading to the remote cache like any other compile, and fails when one does not compile. It needs no selector: alone it builds nothing. A rules publisher runs it with an uploading remote cache so consumers of the pinned archive ([decision 0148](../../docs/decisions/0148-sindri-rules-from-a-pinned-archive.md)) fetch compiled rules instead of compiling them.
- **Compiled modules:** each rule's `.wasm` is compiled by Cranelift once per process and shared by every target of that rule. The native code is serialized into the CAS and indexed under `<store>/cache/modules/` by the Wasm digest, the Wasmtime version and the target, so later processes skip compiling too. The CAS verifies the bytes' digest before Wasmtime deserializes them, and Wasmtime rejects an artifact from another version or engine configuration. Any failure falls back to compiling. Compilation keeps Wasmtime's default parallel mode: analysis is serial, so a single-threaded compile only made each first evaluation slower (about 20 ms more per rule).
- **Evaluation memo:** keyed on the rule's Wasm digest and its canonical input JSON. Sindri's process-local artifact and depset ids are renumbered by first appearance before the rule sees them, and mapped back afterwards. The key then depends only on what the rule can observe (labels, paths, attrs, provider values), so it hits across root targets, single-target builds and added or removed targets. Source contents are not part of the key, because rules never see them; actions hash their inputs separately. The per-key index under `<store>/cache/eval/` is batched into one `eval/pack` file that a run loads once and rewrites atomically only if it used entries the pack lacked. A missing or corrupt pack only costs speed.
- **Rule sources:** each `<rule>.zig` is read and looked up once per process.

### Rule protocol

The rule protocol is the contract between Sindri and the rules: the Wasm imports and exports, the input JSON Sindri sends and the output JSON it reads (`src/rule_host/wasm_host.zig`). Rules declare the version they speak in `<rules_dir>/sindri-rule/src/protocol.zig`, as the line `pub const protocol_version = 5;`. Sindri speaks exactly one version, `supported` in `src/loader/rule_protocol.zig` (5) ([decision](../../docs/decisions/2026-12-08-sindri-speaks-only-current-protocols.md)).

- Each action and the run spec of a rule's output take an optional `exec` field: `"any"` (the default when absent) or `"target"`, the [execution constraint](#execution-constraint). Any other value fails the evaluation, naming the target.
- A rule's output takes an optional `store` field, `{"plugin": "<name>", "lockfiles": ["<path>", …]}`, and each action and the run spec an optional `stores` field, `[{"role": "<role>", "label": "<label>"}, …]` (protocol 5): a store defined by a target and the stores an action requests ([Stores defined by targets](#stores-defined-by-targets)). Absent means none.
- The run spec takes an optional `locks` field: a list of lock names (non-empty strings; Sindri sorts them and drops duplicates). Run steps that name the same lock never run at the same time ([What runs concurrently](#what-runs-concurrently)). Absent means none. The `sindri-rule` library sets it as `RunSpec.locks`.

- Sindri parses the declaration from the source (`std.zig.Ast`, no compile) when it opens the rules: before it reads any rule's `declared_providers` and before it compiles or evaluates any rule. The file must have exactly one top-level `pub const protocol_version = <integer>;`, with or without a type annotation. Builds, runs, tests and every selection or query that reads rule declarations (`--provides`, `provides()`, `sindri test`, wildcards, `--affected`) check it; a selection that names every target reads no rule file and checks nothing.
- The check costs one read of a small file per opened rules tree (a build with a wildcard pattern opens it twice: once in selection, once in the build), no compile and no evaluation.
- Any other version fails with both versions and the side to update: newer rules get `rules at libs/zig/build-rules speak rule protocol 6; this Sindri speaks 5: update Sindri, or pin rules for protocol 5`, older rules `update the rules pin (or rules_dir) to rules for protocol 5`.
- A missing `sindri-rule/src/protocol.zig`, or one without the declaration, fails as `rules at <rules_dir> declare no rule protocol: ...`, naming the file. A malformed declaration (not one integer literal, or several declarations) fails naming the file and the expected form. Sindri never guesses a version.

Bump `protocol_version` in `protocol.zig` and `supported` in `rule_protocol.zig` together when the Wasm imports or exports, the input fields Sindri sends or the output fields it reads change shape or meaning. Adding a rule, editing the library's internals or changing a helper script does not bump it. The design is [decision 0148](../../docs/decisions/0148-sindri-rules-from-a-pinned-archive.md), point 7.

Analysis evaluates targets on one thread. At 20,263 targets (the 2,700-stack OpenTofu benchmark) a memoized analysis takes about 0.3 s and one that evaluates every rule about 2 s (plus the rule compiles when the rules themselves changed), against minutes of action execution, so parallel evaluation is not worth its complexity yet. See [Profiling](#profiling) for the per-phase breakdown.

## Requirements

Rules are compiled with `zig`, taken from `SINDRI_ZIG` or else from `PATH` (compiles share `<store>/cache/zig-rules`). The repo-root `./sindri` launcher resolves `zig` from the mise-pinned toolchain (`mise.toml`).

Compiling Sindri needs `zig` and the Wasmtime C API ([below](#linking-wasmtime)), nothing else from the host: libcurl, nghttp2 and Mbed TLS are built from the source archives `libs/zig/curl/build.zig.zon` pins, which the first build downloads into Zig's package cache.

The tools actions run with (here Bun, Zig, Rust and Buf) do not come from the host: rules request them as [toolchains](#toolchains) pinned in `WORKSPACE.kdl`, and Sindri downloads them itself. This repository pins the same versions in `mise.toml` for interactive shells and the launcher; `scripts/toolchain-pins.test.ts` keeps the two in sync.

### Linking Wasmtime

Sindri links the Wasmtime C API from `-Dwasmtime-prefix` (default: on macOS the first of `/opt/homebrew/opt/wasmtime`, `/usr/local/opt/wasmtime` and `/usr/local` that has `include/wasmtime.h`, elsewhere `/usr/local`). When `<prefix>/include/wasmtime.h` is missing, the build fails before translate-c with a message naming the path, whether it came from `-Dwasmtime-prefix` or the host's defaults, and how to install Wasmtime or set the prefix ([decision](../../docs/decisions/2026-12-07-sindri-build-checks-wasmtime-header.md)). `-Dwasmtime-link=dynamic` (the default, used by `zig build test` and dev builds) links `libwasmtime`'s shared library with an rpath to it. `-Dwasmtime-link=static` links `<prefix>/lib/libwasmtime.a` and fails if it is missing rather than falling back to the shared library; on Linux it also links `pthread`, `dl` and `m` (glibc) and Zig's bundled `libunwind`, for Rust's `_Unwind_*` symbols. The resulting binary needs only system libraries: libc (libSystem on macOS; there also the CoreFoundation and SystemConfiguration frameworks, which curl uses).

`wasmtime.version` pins the Wasmtime C API release (`wasmtime-v<version>-<arch>-<os>-c-api`) that CI downloads to build release binaries; the `./sindri` launcher hashes it with the sources. `//apps/sindri:test` (and Brokkr's) does not use the host's Wasmtime: its cached action links the same release from the `wasmtime` toolchain in `WORKSPACE.kdl` (`-Dwasmtime-prefix`), and `scripts/toolchain-pins.test.ts` fails when the two versions differ.

### Release binary

`./sindri run //apps/sindri:release-asset` builds the release binary (`:native`, rule `zig_compile`: `ReleaseFast`, `-Dwasmtime-link=static`, a baseline CPU and a pinned OS floor, written to `dist/sindri`), smoke-tests it in an empty home with `PATH=/usr/bin:/bin` (`--help` prints the usage; an unknown command exits 2 with nothing on stdout), and stages it as `dist/release-assets/sindri-<os>-<arch>` with a `.sha256` for the platform `--os`/`--arch` select (the host by default).

A release binary has to run on every machine of its platform, not only on the runner that built it, so `:native` never compiles for the build machine's CPU (the `blacksmith-4vcpu-ubuntu-2404-arm` label mixes Ampere-1a and Neoverse-N1 hosts; sindri-v2.0.0's linux-arm64 binary used the SHA3 and LRCPC2 instructions of the host that built it and was killed with `SIGILL` on N1). It passes `-Dcpu=baseline` and a `-Dtarget` that pins the oldest supported system:

| Platform | CPU (`-Dcpu=baseline`) | Minimum system |
| --- | --- | --- |
| `linux-x64` | generic x86-64 | glibc 2.31 (`x86_64-linux-gnu.2.31`) |
| `linux-arm64` | generic ARMv8-A | glibc 2.31 (`aarch64-linux-gnu.2.31`) |
| `darwin-arm64` | Apple M1 | macOS 15.0 (`aarch64-macos.15.0`, Zig 0.17's minimum) |

The statically linked `libwasmtime` adds no CPU requirement: the official Linux C API archives and Homebrew's macOS build target the same baselines and select newer instructions (AES, SHA, LSE atomics) at run time. libcurl, nghttp2 and Mbed TLS are compiled for the same target and CPU as Sindri.

### Prebuilt binaries

The repo-root `./sindri` launcher hashes Sindri's sources: `build.zig`, `build.zig.zon` and `src/` of `apps/sindri` and of the Zig path dependencies its `build.zig.zon` declares (transitively), `wasmtime.version`, `apps/sindri/BUILD.kdl` (the release build flags) and the `zig_compile` rule (`libs/zig/build-rules/zig_compile.zig`, with `libs/zig/sindri-rule/src/rust.zig`, whose `zigLinks` gives its Rust link arguments), and the zig version pinned in `mise.toml`. `./sindri --launcher-hash` prints the hash. `prebuilt.json` maps one hash to the release assets built from those sources (`platform`, `sha256`, `url`). It is not part of the hash.

- **Match:** when `prebuilt.json` lists the hash and this platform (`linux-x64`, `linux-arm64` or `darwin-arm64`), the launcher downloads the asset, checks its sha256, and checks that it runs (`--help`). GitHub release URLs are resolved through the API with `GH_TOKEN`, `GITHUB_TOKEN` or `gh auth token` (a token also lets a private fork's assets download); the token is sent to the GitHub API only.
- **By source hash:** when `prebuilt.json` does not list the hash (or its asset cannot be used, as in a release PR before its release exists), the launcher asks the GitHub API for the release `sindri-prebuilt-<hash>` of `mimiskelda/yggdrasil` (`SINDRI_PREBUILT_REPO` overrides), downloads `sindri-<platform>` and its `.sha256` sidecar, checks the binary against the sidecar, and checks that it runs. The lookup needs a token (it is skipped without one) and gives up within seconds when the API is unreachable, so offline it costs nothing noticeable before compiling.
- **Miss:** otherwise, as whenever Sindri's sources differ from main (developing Sindri, locally or in CI), it compiles `apps/sindri` with `:native`'s flags: `ReleaseFast`, `-Dwasmtime-link=static` (`SINDRI_WASMTIME_LINK=dynamic` overrides), `-Dcpu=baseline` and the platform's `-Dtarget` from the [release binary](#release-binary) table (none on other platforms, or on a Linux host without glibc). So the compiled binary is the release binary and does not depend on the machine that built it, and a later `./sindri run //apps/sindri:native` in the same checkout hits Zig's cache instead of compiling Sindri again ([decision 0036](../../docs/decisions/0036-sindri-launcher-compiles-the-release-binary.md)). `scripts/sindri-launcher.test.ts` checks the flags against `BUILD.kdl`. Any download or verification problem also falls back to compiling, silently; `SINDRI_VERBOSE=1` says why: curl's error, a sha256 mismatch, or the `--help` check's exit status or signal (`SIGILL` for a binary built for a newer CPU) and stderr. CI's `setup-sindri` sets it for the fetch.
- **Cache:** both kinds of binary are cached by hash and platform under `${XDG_CACHE_HOME:-~/.cache}/sindri/launcher/` (`SINDRI_LAUNCHER_CACHE` overrides), shared by every worktree; the 8 newest entries are kept (`SINDRI_LAUNCHER_KEEP`).
- **Hash releases:** every binary is built once per source hash and kept in `sindri-prebuilt-<hash>`, a published prerelease (never "latest") whose tag points at the commit it was built from. On every push to main, the main pipeline (`pipeline-release.yaml`, jobs `sindri-hash-build` and `sindri-hash-upload`) builds `//apps/sindri:release-asset` for main's hash on `PER_HASH_PLATFORMS` in `.github/actions/sindri-prebuilt/sindri-prebuilt.mjs`, linux-x64 and linux-arm64, unless the hash release already holds them. macOS is left out on purpose (runner cost; CI checks run on Linux): a Mac whose sources match no release compiles Sindri. The pipeline keeps the 5 newest hash releases and every hash a `prebuilt.json` on main or the release PR, or a running plan, still needs, and deletes the rest with their tags.
- **Trust:** without a committed manifest the checksum comes from the release itself. Both are in this repository, and its release assets are written only by its pipeline (`contents: write`); the checksum guards against a corrupted or truncated download, the `--help` check against a binary that cannot run here, and anything wrong falls back to compiling.
- **Gap:** the per-hash build takes a few minutes after a Sindri change merges (about 2 minutes on x64, 5½ on arm64). Pull requests checked in that window compile Sindri, as before.
- **Releases:** the release workflow keeps `prebuilt.json` inside the release-please PR, so the merged release commit carries it with the version bump and changelog. While a release PR bumps `apps/sindri`, every run builds the platforms its hash release lacks from the PR head (usually only darwin-arm64: the per-hash build covers Linux, and a platform both need is built once). It then commits the hash release's checksums and the `sindri-v<version>` asset URLs to the PR branch, which it re-adds whenever release-please rewrites the branch. The release pipeline then dispatches the pull request checks on that branch, whose pushes start no workflow, so the release PR gets its required check, and the release's `verify` job checks the release commit before anything is published ([0221](../../docs/decisions/0221-ci-on-every-branch-push-gates-merges.md)). When the release is created, the same files are copied from the hash release to it, never rebuilt.
- `SINDRI_LAUNCHER_OPTIMIZE=Debug` (default `ReleaseFast`) makes a compile on a miss build `-Doptimize=Debug` with `-Dwasmtime-link=dynamic` (`SINDRI_WASMTIME_LINK` overrides; static Wasmtime does not link in Debug), `:native-debug`'s flags, cached apart as `sindri-compiled-debug`, so neither mode ever runs the other's compiled binary. A matching prebuilt release binary is still used without compiling. Branch checks in CI set it; main, releases and the benchmark do not ([decision](../../docs/decisions/2026-12-08-debug-sindri-for-branch-checks.md)). The Debug binary needs the Wasmtime C API's shared library at run time.
- `SINDRI_BUILD_FROM_SOURCE=1` ignores prebuilt binaries. `./sindri --launcher-fetch` readies a cached or prebuilt binary without compiling and exits 1 when Sindri would have to be compiled; CI's `setup-sindri` uses it to skip installing Wasmtime.

## External tools (`http_archive`)

`WORKSPACE.kdl` pins downloadable tools by archive digest. The name becomes a directory name, so it is one path component of letters, digits, `_`, `.` and `-` that does not start with `.` or `-`; `WORKSPACE.kdl` fails to load otherwise, naming the value:

```kdl
external {
    http_archive "tofu_linux_amd64" {
        url "https://github.com/opentofu/opentofu/releases/download/v1.8.8/tofu_1.8.8_linux_amd64.zip"
        sha256 "<sha256 of the archive file>"
    }
}
```

`url` and `sha256` are given either as properties (`http_archive "<name>" url="..." sha256="..."`) or as the children shown, each exactly once. `sha256` is 64 lowercase hex digits, checked when `WORKSPACE.kdl` loads, and any other key (such as `strip_components`, which `http_archive` does not have) fails the load, naming it ([decision](../../docs/decisions/2026-12-09-workspace-blocks-validate-alike.md)).

`http_archive` is the only kind of `external`: a `git_repo` external no longer loads, and the error names it ([decision](../../docs/decisions/2026-12-09-sindri-retire-git-repo-externals.md)).

Only archives a rule asks for are downloaded, with libcurl, following redirects and honouring `https_proxy` and `no_proxy`; `https://` is verified against the system CA bundle (see [TLS](#tls)). A download never waits forever: the connection, TLS handshake included, must be up within 10 s, and a transfer slower than 1 KiB/s for 30 s is abandoned as stalled, the remote cache's [blob limits](#remote-cache). There is no total deadline, so a large archive on a slow link still arrives ([decision 0127](../../docs/decisions/0127-sindri-fetch-stall-limits.md)). A download stops once it passes 16 GiB, before its hash is checked, and is not tried again ([decision](../../docs/decisions/2026-12-10-sindri-pinned-downloads-within-a-byte-limit.md)). A failed download (a connection or DNS error, a stall, or a non-2xx status) is tried again, up to 3 attempts with a short pause between them, for toolchain archives too, and the partial file is deleted; after the last attempt the error names the URL and, for a stall, the bytes received (`failed to fetch toolchain 'zig' from <url>: FetchStalled (the server stalled: under 1024 bytes/s for 30 s after 1769222 bytes received; 3 attempts)`). A sha256 mismatch fails at once. The archive is stored in `LocalCas` after its sha256 is checked, hashed again from the CAS blob it is extracted from (a corrupted cache entry is removed and nothing is extracted), and unpacked by Sindri itself with Zig's standard library, so no `tar` or `unzip` is needed and Linux and macOS behave the same:

- Formats: `.zip`, `.tar`, `.tar.gz` / `.tgz`, `.tar.xz` / `.txz`, `.tar.zst` / `.tzst`. The URL suffix (ignoring `?query` and `#fragment`) picks the format. For a URL without a known suffix, the archive's magic bytes decide.
- Executable bits are kept for tar entries and for zip entries made on Unix (mode in the external attributes), so release binaries such as `tofu` or Terraform providers stay runnable. Symlinks are recreated.
- Extraction fails, with the offending entry named in the error, on an absolute entry path, a `..` component, an entry written below a symlink, a symlink whose target is absolute or climbs out of the tool directory (including `x/..` where `x` could itself be a link), and hard links or device files.
- The archive is unpacked into a temporary directory under `.sindri/tools/`, then renamed to `.sindri/tools/<name>-<sha256 prefix>/` together with its `.extracted` marker, so a tool directory is either complete or absent. Archive contents land at the top of that directory as stored. There is no `strip_prefix`, so a rule addresses `<dir>/<top-level dir>/bin/tool` when the archive has a top-level directory.

## Toolchains

`WORKSPACE.kdl` pins the hermetic toolchains that actions run with, one archive (or several, merged into one tree) per execution platform:

```kdl
toolchain "bun" version="1.4.5-canary.20261128.1" strip_components=1 {
    path "bin"    // dirs put on PATH, relative to the stripped archive root (default ".")
    platform os="macos" arch="aarch64" url="https://registry.npmjs.org/@oven/bun-darwin-aarch64/-/bun-darwin-aarch64-1.4.5-canary.20261128.1.tgz" sha256="<64 lowercase hex>"
    platform os="linux" arch="x86_64" url="..." sha256="..."
}
```

- The name starts with a lowercase letter, uses only lowercase letters, digits and `_`, and is unique. `version` is required. `strip_components` (0 to 16, default 0) drops that many leading path components from every archive entry, as `tar --strip-components` does.
- `path` lists directories, relative to the stripped root, to put on `PATH`: no absolute paths, no empty, `.` or `..` components, and no `:` (the `PATH` separator), `\` or NUL; `WORKSPACE.kdl` fails to load otherwise, naming the value. Without `path`, the root itself is used.
- Each `platform` gives `os` and `arch` in Zig's builtin names (`linux` / `macos`, `x86_64` / `aarch64`), the same vocabulary as `BUILD.kdl` `select` and the `execution` block, plus `url` and the archive's `sha256` (64 lowercase hex digits). A name Zig does not know (`darwin`, `amd64`) fails the load, naming it. An os/arch pair appears at most once. Archive formats are those of [`http_archive`](#external-tools-http_archive).

A toolchain shipped as several archives lists them as `archive` children of the `platform` instead of `url`/`sha256` (the two forms do not mix on one platform). This is how the `rust` toolchain merges rustc, cargo, rust-std, rustfmt and clippy into one sysroot ([decision 0083](../../docs/decisions/0083-rust-in-sindri.md)):

```kdl
toolchain "rust" version="1.100.0" strip_components=2 {
    path "bin"
    exclude "manifest.in"    // every archive of every platform
    platform os="macos" arch="aarch64" {
        archive url="https://static.rust-lang.org/dist/2026-11-12/rustc-1.100.0-aarch64-apple-darwin.tar.xz" sha256="..." {
            exclude "share/doc/**"    // this archive only
        }
        archive url="https://static.rust-lang.org/dist/2026-11-12/cargo-1.100.0-aarch64-apple-darwin.tar.xz" sha256="..."
    }
}
```

- The archives are extracted in order, each with the toolchain's `strip_components`, into one read-only tree.
- A path that two archives write (or one archive writes twice) is an error naming the archive and the entry, unless an `exclude` glob ([Globs](#globs)) drops it. Directories may be shared.
- `exclude` globs match entry paths after `strip_components`. One on an `archive` applies to that archive; one directly under the `toolchain` applies to every archive of every platform, single-archive platforms included, after the archive's own. Each archive's digest includes its resulting globs, so moving an `exclude` from every archive to the toolchain keeps the same key.

### Requesting a toolchain

Rules request toolchains by name: `.toolchains = &.{"bun"}` on a rule's `Action` or `RunSpec`, and BUILD.kdl `genrule` targets take a `toolchains` attribute. See [`libs/zig/build-rules`](../../libs/zig/build-rules/README.md) for the rule API. A name that `WORKSPACE.kdl` does not declare is a hard error, and so is a toolchain with no `platform` entry for the build's [execution platform](#choosing-the-execution-platform):

- local execution uses the host's os/arch;
- REAPI remote execution uses the platform chosen from what the executor offers (an [`execution` block](#execution-platforms), or `--remote-platform=<os>-<arch>` such as `linux-x86_64`). When it offers none, a remote action that requests a toolchain fails. Sindri never falls back to sending the host's binary, nor to the next offered platform.

Run targets (`sindri run`) always use the host's pins.

### Keys and `--affected`

A toolchain's digest is a sha256 over its name, version, the execution platform's os, arch and archive sha256s with their `exclude` globs (in order), `strip_components` and `path` list. Archive URLs are not part of it, so a mirror with the same bytes keeps cache hits. It is part of the action key of every action that requests the toolchain, so changing a pin re-runs those actions, and a cache hit needs nothing downloaded. For remote execution the toolchain tree is also part of the REAPI input root (see below).

`WORKSPACE.kdl` is a [global input](#affected-targets) compared structurally, so any toolchain pin change marks every target affected, like a change to Sindri's own sources.

### Installation and cache layout

Toolchains are installed lazily, the first time an action that needs one executes (once per process, under a lock):

- `<store>/cas/blobs/<sha256>`: each downloaded archive, stored after its sha256 is verified.
- `<store>/toolchains/<digest>/`: the archive (or the platform's archives, merged in order) extracted natively (no `tar` needed) with `strip_components` applied, every file and directory read-only. It is extracted into a temporary directory, marked with `.extracted`, and renamed into place, so it is either complete or absent. The install holds `<store>/toolchains/.lock-<digest>`, so concurrent Sindri processes sharing the store extract it once.
- `<store>/rules/<sha256>/`: an extracted rules archive (see the top of this file), installed the same way. `sindri cache gc` evicts it like a toolchain.
- `<store>/rules/overlay-<hex>/`: a composed [rule overlay](#rule-overlay) tree, created once per content (marker `.extracted`, holding the content key) and evicted the same way.
- `<store>/toolchains/<digest>.tree`: the cached root digest of its Merkle tree, ingested into `LocalCas` for REAPI.

### What actions see

Each requested toolchain appears at `<exec root>/_toolchains/<name>`, a symlink to its root:

- Linux with `bwrap`: the root is the fixed path `/sindri/toolchains/<name>` (`--ro-bind <store>/toolchains/<digest> /sindri/toolchains/<name>`), the same in every action and on every machine. Zig keys the C parts of its caches (glibc stubs, crt files, libunwind) on the absolute path of `zig`, so archived Zig caches (`zig_cc_runtime`, `zig_cache`) hit only from a path that does not change ([decision 0102](../../docs/decisions/0102-fixed-toolchain-mount-path.md)).
- macOS (no sandbox yet; actions run in a staged exec root and can read host paths) and Linux without `bwrap`: the root is `<exec root>/_toolchains/<name>` itself, linking to the read-only installed tree.

Each toolchain's `path` dirs are prepended to the action's `PATH`, in request order (`PATH` is left as it is when the requested toolchains add none, as with package stores), and `SINDRI_TOOLCHAIN_<NAME>` (name uppercased) is set to the toolchain root. A bare `argv[0]` such as `bun` is resolved against that `PATH`, not the host's. The root is not part of the action key (the toolchain digests are); a rule that writes it into an archived Zig cache bumps `SINDRI_ZIG_CACHE_EPOCH` when it moves.

Run targets (`sindri run`) are not sandboxed: they get absolute `PATH` entries and `SINDRI_TOOLCHAIN_<NAME>` values pointing into `<store>/toolchains/`.

### Remote execution

For a remotely executed action, each requested toolchain's tree (the merged tree, for a multi-archive toolchain) is grafted into the REAPI input root at `_toolchains/<name>`. Its blobs are content-addressed like any other input, so the remote CAS stores them once. REAPI has no mounts and the client does not know the worker's exec root, so the action's command runs through a launcher, `/bin/sh -c <launcher> sindri-toolchains <argv…>`, that sets `SINDRI_TOOLCHAIN_<NAME>` to `$PWD/_toolchains/<name>` and puts the `path` dirs under it on `PATH`, as above, then `exec`s the action. The values are absolute, so a process that changes directory (Cargo's `RUSTC_WRAPPER`, a `#!/usr/bin/env bun` script) still finds the tools, and the command names no machine path, so the action digest is the same on every client and worker ([decision 0146](../../docs/decisions/0146-sindri-remote-toolchain-launcher.md)). The worker's exec root differs per action, so Zig's C runtime objects rebuild there as they did locally before decision 0102.

### Rule scripts

`rule_scripts` is a reserved mount name: an action or run spec that lists it in `toolchains` gets the rules root's `scripts/` directory (`<rules_dir>/scripts`, or the pinned archive's `scripts/`; `rules_source.Root.scriptsDir`) at `_toolchains/rule_scripts`, with `SINDRI_TOOLCHAIN_RULE_SCRIPTS` set to it by an absolute path, locally, in a run target (the directory in place) and remotely (grafted like a toolchain tree). It adds nothing to `PATH` and resolves for every execution platform. Its key is the Merkle root of the directory (relative paths, contents and executable bits, through the [source stat cache](#source-ingestion)), hashed at analysis only when something requests it, so editing a script re-runs only the actions that request the mount. A missing `scripts/` directory fails analysis naming the target, and a symlink in it is refused. `WORKSPACE.kdl` may not use the name for a `toolchain`, and a [store request](#stores-defined-by-targets) may not use it as a role ([decision 0148](../../docs/decisions/0148-sindri-rules-from-a-pinned-archive.md), point 5).

### Limits

- Remote toolchains cannot contain symlinks (the input tree carries files and directories only); a toolchain archive with symlinks fails for remote execution.
- macOS has no real sandbox yet. A `sandbox-exec` profile that hides host paths is follow-up work.
- A declared output is accepted only when it resolves inside the action's sandbox. A symlink to a file the action wrote in the sandbox is followed; one that leads out of it (the output itself, or a directory on its path) fails the action with `OutputEscapesSandbox`, naming the output and its target, so a host file is never read into the CAS or `sindri-out/` ([decision 0135](../../docs/decisions/0135-sindri-sandbox-outputs-and-workspace-paths.md)).

## Bun packages

The npm packages `bun.lock` pins come from a store of the typescript plugin, not from Sindri itself ([libs/zig/plugin-typescript/README.md](../../libs/zig/plugin-typescript/README.md#store), [decision](../../docs/decisions/2026-12-10-bun-workspace-defines-the-package-store.md)). A `bun_workspace` target at the workspace root owns `package.json`, `bun.lock` and `bunfig.toml` and [defines the store](#stores-defined-by-targets) from `bun.lock`:

```kdl
bun_workspace "bun-workspace" {
    srcs "package.json" "bun.lock" "bunfig.toml"
}
```

The Bun rules that install find the workspace in their deps (`BunWorkspaceInfo`, forwarded by `ts_library`), request its store as role `bun_packages` (`$SINDRI_TOOLCHAIN_BUN_PACKAGES`) and install with `bun install --frozen-lockfile --offline` from it ([Store capability](#store-capability)).

## Cargo crates

The crates.io crates `Cargo.lock` pins come from a store of the rust plugin, not from Sindri itself. A `cargo_workspace` target defines it from its `Cargo.lock` ([Target-defined stores](../../libs/zig/build-rules/README.md#target-defined-stores)); `WORKSPACE.kdl` has only the plugin node ([libs/zig/plugin-rust/README.md](../../libs/zig/plugin-rust/README.md#the-crate-store), [decision](../../docs/decisions/2026-12-07-cargo-crates-from-the-rust-plugin.md)):

```kdl
// BUILD.kdl
cargo_workspace "cargo-workspace" {
    srcs "Cargo.toml" "Cargo.lock" "rustfmt.toml"
}
```

The Rust rules request it as the role `cargo_crates` (`{"role":"cargo_crates","label":"//:cargo-workspace"}`) beside their toolchains `rust` and `zig` ([`libs/zig/build-rules`](../../libs/zig/build-rules/README.md#rust)), and `//apps/sindri:cargo-crates-check` builds a test crate with serde's derive macro offline from the store of a second Cargo workspace, `//apps/sindri:cargo-crates-workspace`, mounted as `sindri_cargo_fixture`. The store is a read-only Cargo directory source at `$SINDRI_TOOLCHAIN_CARGO_CRATES`, so Cargo builds from it with no network and an empty `CARGO_HOME` ([Store capability](#store-capability)):

```sh
cargo build --offline \
  --config 'source.crates-io.replace-with="sindri"' \
  --config "source.sindri.directory=\"$SINDRI_TOOLCHAIN_CARGO_CRATES\""
```

The repository commits no source replacement, so a plain `cargo` in a shell still works online. A lockfile change is a new store; `--affected` sees it only through the targets that list the lockfile in their `srcs`.

## Network

Actions run without the network on Linux (`bwrap --unshare-net`), seeing `/usr`, `/bin`, `/lib`, `/lib64` and `/etc/alternatives` (Debian's tool links, such as `awk`) read-only besides their inputs. Every action also gets its own PID, IPC and UTS namespaces (`--unshare-pid`, `--unshare-ipc`, `--unshare-uts`): its `/proc` lists only the sandbox's processes, so it cannot read the environment or command line of Sindri or any other host process. The sandbox dies with Sindri (`--die-with-parent`), even when Sindri is SIGKILLed, and runs in its own process group (`--new-session`), to which a [timeout](#timeouts) sends SIGTERM, so outer bwrap survives the grace period; then SIGKILL ([decision 2026-12-15-bwrap-sandboxes-die-with-sindri](../../docs/decisions/2026-12-15-bwrap-sandboxes-die-with-sindri.md)). On macOS and without bwrap, Sindri's [lifeline](#timeouts) kills the action instead. An action that must download asks for it with the platform property `requires-network` set to `true` (Bazel's name): bwrap then keeps the host network namespace and binds `/etc/resolv.conf`, `/etc/hosts`, `/etc/nsswitch.conf` and the CA directories (`/etc/ssl`, `/etc/ca-certificates`, `/etc/pki`) read-only when they exist. Like every platform property it is part of the action key. Use it only where the download is pinned by content; otherwise a cached result could hide a changed download. Only `zig_cache` sets it in this repository (`//libs/zig/curl:zig-cache`, which fetches the tarballs `build.zig.zon` pins by hash). Bun actions install offline from the [Bun package store](#bun-packages) and Cargo builds use the [Cargo crate store](#cargo-crates), both plugin stores, whose fetch steps run in Sindri, outside every sandbox.

On a NixOS host, Sindri decides each bind from what the host's paths provide, once per process. When `/nix/store` exists and the system profile's `/run/current-system/sw/bin` holds the base tools (`sh`, `mkdir`, `cat`, `cp`, `rm`, `tar`), the sandbox binds that directory at both `/usr/bin` and `/bin` instead of the host's `/usr` and `/bin`, whatever those hold, so actions see the same tools with or without links a host adds there. `/lib` is bound only when it exists; `/nix/store` and `/run/current-system/sw` (for nix-ld) are bound read-only when they exist, and a networked action also gets `/etc/static`, where NixOS's `/etc` files link. A `bwrap` found outside `/usr/bin`, `/bin` and `/usr/local/bin` is bound at its real path and named to the action in `SINDRI_BWRAP`, which Sindri reads as a candidate, so a nested Sindri finds it. Outside bwrap (the fallback and run steps, which run on the host), a `PATH` that names `/usr/bin` or `/bin` gets the profile's tools directory appended. A process whose environment has no `PATH` gets one when `/bin/sh` resolves into `/nix/store`, because Nix's bash then searches `/no-such-path`: `/usr/bin:/bin` under bwrap, the profile's tools directory outside it (on an FHS host the shell's built-in default finds the base tools, and nothing is set). None of this changes the action key ([decision 2026-12-21-sandbox-base-system-on-nixos-hosts](../../docs/decisions/2026-12-21-sandbox-base-system-on-nixos-hosts.md)).

Linux uses bwrap only when it can create the sandbox: once per process, when the first action runs locally (a build whose actions all hit the cache never probes), Sindri looks for `bwrap` in `/usr/bin`, `/bin` and `/usr/local/bin`, then at `SINDRI_BWRAP`, in the host's tools directory (below) and in each absolute directory of its own `PATH`, and runs a no-op action under it with the same mounts. When `bwrap` is missing, or fails (for example, Ubuntu 24.04 restricts unprivileged user namespaces through AppArmor, and a container may forbid them), actions run in the temp-dir sandbox without network isolation, and Sindri warns once with the reason: where it looked, or the path and bwrap's own error ([decision 0233](../../docs/decisions/0233-sindri-probes-bwrap-before-using-it.md), [lazy probe](../../docs/decisions/2026-12-09-sindri-probes-bwrap-on-first-action.md)). `SINDRI_REQUIRE_SANDBOX` set to anything but empty or `0` turns the fallback into an error: a command that would run actions outside the sandbox (on Linux without a usable `bwrap`, and always on macOS) fails before the first action, naming the same reason (a command with no action to run is unaffected). CI's `setup-sindri` installs bubblewrap on Linux runners and sets it, so CI never passes on the fallback ([decision 2026-12-07-ci-runs-actions-under-bwrap](../../docs/decisions/2026-12-07-ci-runs-actions-under-bwrap.md)). Under bwrap an action sees `SINDRI_SANDBOX=bwrap`, set when the process is spawned (like `ZIG_PROGRESS`, outside the action key); `//apps/sindri:test`'s bwrap test skips, logging why, on Linux without a usable `bwrap`, but fails when it sees that variable, since bwrap then demonstrably works on the host.

macOS has no sandbox yet, so actions there can always reach the network. REAPI workers receive the property unchanged; what a worker must do with it is part of the [worker contract](#worker-contract).

## Usage

```sh
zig build run -- query //apps/api:server --os linux --arch x86_64
zig build run -- build //apps/c:out -j 4
zig build run -- build //apps/c:out --remote-executor=http://127.0.0.1:50051 --remote-instance-name=main --ci
zig build run -- build //apps/c:out --remote-cache=https://cache.example.com --remote-cache-transport=grpc-web
zig build run -- run //stacks/demo:deploy -- preview
zig build run -- test //libs/... --affected
zig build run -- query --rules
```

`sindri --help` lists every flag; `sindri <command> --help` (or `sindri help <command>`) prints one command's usage and the sections that apply to it. A usage error names the offending flag or value and points at `sindri help <command>` instead of printing the full usage.

A `WORKSPACE.kdl` or `BUILD.kdl` that fails to load is reported with its path, line and column and the offending line, whether it is a KDL syntax error or a target, attribute or node Sindri rejects:

```text
error: libs/zig/kdl/BUILD.kdl:4:5: zig_test "test": `timeout`: invalid attribute value
        timeout "soon"
        ^
```

`WORKSPACE.kdl` accepts only the top-level nodes this README describes (`workspace`, `rules_dir`, `rules`, `rules_overlay`, `tags`, `plugin`, `affected`, `timeout`, `flaky_attempts`, `visibility`, `execution`, `toolchain`, `external`); any other one, a typo or a node an older Sindri read, fails the load naming it ([decision](../../docs/decisions/2026-12-09-sindri-rejects-unknown-workspace-nodes.md)). A dependency on a missing package or target names the target that depends on it, and a dependency cycle prints the chain of labels that closes it.

## Globs

A `glob` node inside a list attribute (`srcs { glob "src/**/*.ts" "*.json" }`) expands to the package-relative files its patterns match, each pattern's matches sorted. `*` and `?` stay within one path segment and a `**` segment matches any number of segments. An `exclude` child drops the files any of its patterns match, for every pattern of that `glob`:

```kdl
srcs {
    glob "**" {
        exclude "*/*/dist/**" "**/*.tsbuildinfo"
    }
}
```

A glob never enters `node_modules/` or `sindri-out/`, and never matches a symlink to a directory (a directory cannot be hashed as an input). It walks only beneath the pattern's literal leading directories and no deeper than its segments reach (`.github/workflows/*` reads one directory; only a `**` segment walks a whole subtree), so a glob in the root package does not walk the repository. A glob also enters subpackages: the files it matches there are still this target's inputs.

## Selecting targets

`query`, `build`, `run` and `test` accept any number of selectors. **Patterns** choose the universe; **filters** (`--provides`, `--tags`, `--affected`, and the deprecated `--kind`) narrow it. With filters but no pattern, the universe is `//...`. Without either, the command is an error. Selection reads declarations only; a selected target that must run on a target platform the build does not execute on fails the build after analysis, or is skipped with `--skip-incompatible` (see [Incompatible actions](#incompatible-actions)).

### Patterns

| Pattern | Selects |
|:--|:--|
| `//pkg:target` | one target (`//pkg` is short for `//pkg:<basename>`) |
| `//pkg:all`, `//pkg:*` | every target in `pkg` (a target literally named `all` or `*` can't be selected by name) |
| `//pkg/...` | every target in `pkg` and every package beneath it (also `//pkg/...:all`); `//...` is the whole workspace |
| `//pkg/...:name` | targets named `name` in `pkg` or beneath it |
| `//stacks/projects/*/aws/prod/...` | `*` matches exactly one path segment; partial wildcards (`foo*`) and `**` are rejected |
| `:t`, `sub/pkg:t`, `sub/...`, `*/x:y` | relative to `--cwd` (default: the current directory) |
| `-<pattern>`, `--exclude <pattern>` | excluded; the result is the union of includes minus the union of excludes, so order does not matter. A `-<pattern>` must hold a `/`, `:` or `*` or be `-...`: a bare single-dash word such as `-ci` or `-foo` is an unknown flag, so exclude a single-segment relative package with `--exclude foo` or `-foo:foo` ([decision](../../docs/decisions/2026-12-09-sindri-exclusions-need-a-separator.md)) |

Packages are discovered by walking only the directories a pattern can still match (hidden directories, `node_modules` and `sindri-out` are skipped), and excluded subtrees are never opened. A literal package without a `BUILD.kdl`, a literally named target that doesn't exist, and a wildcard pattern matching no package are errors, the last unless `--allow-empty` is given.

### Tags

Tags are selection metadata handled by Sindri, not by rules. They are literal strings (no `select`, no `glob`), so reading them only needs a parse of `BUILD.kdl`, never rule evaluation. They are not passed to rules and are not part of any cache key, so retagging never invalidates cached outputs. Tags are either plain (`slow`) or `key=value` (`owner=payments`), using letters, digits and `_ - . / :`.

```kdl
// BUILD.kdl
package {
    tags "owner=payments"        // defaults for every target in this file
}
tofu_stack "plan" {
    srcs "main.tf"
    tags "tier=1" "slow"         // added to the package defaults
}
```

Tags must be declared in `WORKSPACE.kdl`. An undeclared tag on a target fails at load time, and an undeclared tag in a `--tags` filter fails too, so typos never select silently:

```kdl
// WORKSPACE.kdl
tags {
    tag "slow" "flaky"                  // plain tags
    key "owner"                         // key=value, any value
    key "tier" "1" "2" "3"              // key=value, listed values only
    key "project"
    key "env" "dev" "staging" "prod"
    key "region"
    derive "stacks/projects/{project}/aws/{env}/{region}"
}
```

`derive` gives every package whose path starts with the template the captured tags, without repeating them in each `BUILD.kdl` (`stacks/projects/ledger/aws/prod/us-east-1` gets `project=ledger env=prod region=us-east-1`). Every placeholder must be a declared key. Path segments are usually the better selector for dimensions the layout already encodes (`//stacks/projects/*/aws/prod/...`); use tags for those it doesn't, such as owner, tier or compliance.

`--tags` filter syntax:

- `,` ANDs terms, `!` negates a term, and `|` ORs alternatives within a term. A bare word after a `key=value` alternative is another value of that key: `--tags 'tier=1|2,owner=payments,!slow'` means (tier=1 OR tier=2) AND owner=payments AND NOT slow.
- A bare `env` matches the plain tag `env` or any `env=<value>`.
- Repeating `--tags` ANDs the filters.

No tag is reserved, and no tag changes what Sindri does with a target: that comes from the providers its rule declares ([decision 0121](../../docs/decisions/0121-sindri-retire-behavioural-tags.md)). Wildcards skip publish and serve targets by their `PublishInfo` or `ServeInfo` declaration, `AllPackagesInfo` and `WorkspaceInfo` steer `--affected`, and `sindri test` and `sindri check` select tests and checks by `TestInfo` and `CheckInfo` ([Providers](#providers)).

### Providers

`--provides <Provider>` keeps the targets whose rule declares that provider; repeating it ORs the providers ([decision 0109](../../docs/decisions/0109-sindri-rule-declared-providers.md)):

```sh
./sindri query --provides PublishInfo //...          # every publish target (npm, release asset, deploy)
./sindri query --provides ReleaseAssetInfo //apps/...  # the release_asset targets
./sindri query --provides PublishInfo 'provides(NpmPackageInfo, //libs/ts/result:all + //apps/regent:all)'  # their npm publishes
./sindri query 'provides(PublishInfo, provides(ReleaseAssetInfo, //apps/...))'  # their release asset uploads
./sindri run --provides TestInfo --affected          # as sindri test selects, without its summary
```

Every rule declares, in its source, the exact set of providers each of its targets carries: a top-level `pub const declared_providers = .{ "DefaultInfo", "TestInfo" };` list of string literals, which may also be written `&.{ ... }` with a type annotation (see the [build rules](../../libs/zig/build-rules/README.md)). Sindri parses that literal from `<rules_dir>/<rule>.zig` with `std.zig.Ast`, once per distinct rule, without compiling or evaluating anything, so selecting by provider stays parse-only like tags. A rule whose source lacks the literal, or has anything but string literals in it, fails selection with an error naming it. Every evaluated (or memoized) rule result is checked against the declaration: a result that carries a provider the rule does not declare, or lacks one it does, fails the build.

Provider names are open: anything a rule provides can be selected. Five of them are built-in behaviours that Sindri acts on ([decision 0114](../../docs/decisions/0114-sindri-built-in-behaviours.md)); a rule declares at most one of them (a declaration with two fails, naming both), and a rule with none builds:

| Behaviour | Rules (in `libs/zig/build-rules`) | What Sindri does with it |
|:--|:--|:--|
| `TestInfo` | `bun_test`, `zig_test`, `rust_test`, `smoke_test`, `run_test` | `sindri test` runs them ([Running tests](#running-tests)). |
| `CheckInfo` | `*_check` (format and drift checks), `bun_lint`, `bun_check`, `bun_*_workspace`, `roc_check`, `rust_clippy`, `buf_lint`, `buf_breaking`, `cargo_lockfile` | A verdict that is not a test. `sindri check [selectors]` runs the selected ones (as `sindri run`, without `-- args`) and fails on a selection without one unless `--allow-empty`. |
| `FixInfo` | `bun_fmt`, `roc_format`, `zig_fmt`, `rust_fmt`, `buf_generate`, `release_config` | Writes into the source tree; its run step runs alone ([What runs concurrently](#what-runs-concurrently)). |
| `PublishInfo` | `npm_publish`, `github_release_asset`, `bun_deploy` | Changes the outside world: its run step runs alone, a wildcard skips it, and `sindri run --dry-run` (which needs a selected publish target) passes `SINDRI_DRY_RUN=1` to its run step; a `bun_deploy` without `dry_run #true` refuses it. |
| `ServeInfo` | `bun_serve` | Never finishes: a wildcard skips it, it runs alone (a `sindri run` with another run step fails before running anything), and the workspace default timeout does not apply to it (its own or its rule's does). |

Two further built-in providers are markers that `--affected` reads ([Affected targets](#affected-targets); [decision 0121](../../docs/decisions/0121-sindri-retire-behavioural-tags.md)). They are not behaviours: a rule may declare either beside any one behaviour.

| Marker | Rules | What Sindri does with it |
|:--|:--|:--|
| `AllPackagesInfo` | `bun_install` | The target acts on every Bun workspace package, so a lockfile or root manifest change in any package affects it. |
| `WorkspaceInfo` | `bun_lint_workspace`, `bun_fmt_check_workspace`, `bun_check_workspace`, `release_config_check` | The target reads workspace files no `srcs` can list, so `--affected` always selects it (and its dependents). |

A wildcard pattern (`:all`, `...`, `*`, inclusion or exclusion) skips publish and serve targets unless the selection asks for that behaviour by provider: `sindri run //...` never publishes, while `sindri query --provides PublishInfo //libs/...` lists every publish target there. In a query expression, `provides(PublishInfo, ...)` anywhere lets every pattern of the expression match publish targets. Naming a target (`//libs/ts/result:publish`) always selects it, and so does the deprecated `--kind` naming its rule (`--kind npm_publish //libs/...`). To know which targets to skip, a selection with a wildcard reads the declaration of each rule its universe uses (a missing or malformed rule source hides nothing: its build fails); a selection that only names targets reads none.

```sh
./sindri run --dry-run //libs/ts/result:publish   # the publish run step sees SINDRI_DRY_RUN=1
```

`--kind <rule>` (deprecated) keeps targets whose rule name matches (a `glob_match` pattern such as `ts_*`); repeating it ORs the kinds. It prints a warning naming the provider to select instead and will be removed. The `kind()` query function stays.

### Affected targets

`--affected[=<ref>]` keeps the targets affected by the changes between `git merge-base <ref> HEAD` and the working tree (committed, staged, unstaged and untracked files). Only the `=` form takes a ref. Without one, the base is `origin/$GITHUB_BASE_REF` on GitHub pull requests (also GitLab `CI_MERGE_REQUEST_TARGET_BRANCH_NAME` and Buildkite `BUILDKITE_PULL_REQUEST_BASE_BRANCH`), otherwise `origin/main`. When git is missing, the directory isn't a repository, or the base ref doesn't exist, the command fails.

A target is **directly affected** in any of these cases:

- One of its declared `srcs` changed.
- Its definition in `BUILD.kdl` changed, compared structurally against the base version. Formatting, comments, target order and `tags` (including the `package` block) are ignored.
- A file was deleted from its package (the nearest enclosing `BUILD.kdl`).
- A deleted file matches one of its `srcs` globs as written: a pattern matches the path relative to the target's package, no `exclude` does, and the path is not under `node_modules/` or `sindri-out/`. Globs are expanded against the current tree, where a deleted file no longer is, so this is what selects a target whose glob reaches into other packages (`//:test-stacks`, `glob "stacks/*/*/*"`) when one of their files is deleted ([decision 0133](../../docs/decisions/0133-sindri-affected-deleted-glob-match.md)). A rename is a deletion plus an addition: the old path is matched this way, the new one through the expanded `srcs`.
- Its rule declares `WorkspaceInfo` (see below): always.

A target is **affected** when it, or any of its transitive dependencies, is directly affected.

Sindri has no ecosystem knowledge of its own here: a `bun.lock` or root `package.json` change is narrowed to the workspace packages whose resolved dependencies changed only by the typescript plugin's `affected` capability, when the workspace claims those files (`affected "bun.lock" "package.json"`, [libs/zig/plugin-typescript/README.md](../../libs/zig/plugin-typescript/README.md), [decision](../../docs/decisions/2026-12-10-bun-workspace-defines-the-package-store.md)). Unclaimed, they are ordinary `srcs`: every target that reads them (Bun targets do through `//:bun-workspace`) is affected.

A change to a file a [plugin](#plugins) **claims** in its `affected` child (`go.sum`, `**/go.mod`) is narrowed by that plugin the same way: it is not treated as a change to the `srcs` that list it, and the plugin says which of the targets that read it it really affects ([decision](../../docs/decisions/2026-12-09-sindri-affected-plugin-capability.md); the protocol is in [Writing an affected plugin](#writing-an-affected-plugin)):

- **When.** Only when no global input already marked every target, and only for a changed file that matches some plugin's claims. A changed file goes to the first plugin, in `WORKSPACE.kdl` order, whose claims match it. Each plugin is called once per run, with all its changed claimed files. Claims are read from `WORKSPACE.kdl`, so when no changed file matches one, no plugin module is loaded or built. A `wasm="//pkg:target"` module is built on demand, through the same builder as `sync`, and only then; a `wasm=` file or `url=`/`sha256=` module is loaded directly.
- **Store.** The plugin may read files from a [store a target defines](#stores-defined-by-targets) for it, over several rounds. Sindri learns a target-defined store by analysing, and only analysing, the targets that read one of the plugin's changed claimed files and whose rule declares `StoreInfo` (`go_workspace`, `plugin_store`): it evaluates those targets' rules and their dependencies' and runs no action, so a change to `go.sum` or `go.work` analyses `//:go-workspace` alone. Sindri materialises the store on its first read, exactly as a build for the host platform would (same key, same install), and only then: a store is never touched unless a claimed file changed and the plugin asks to read it.
- **Directly affected targets.** The plugin answers with workspace packages and target labels. A target is directly affected when it reads a changed claimed file (lists it in `srcs`, or a transitive dependency does) and it, or a transitive dependency, is named in the answer, belongs to a package at or below an answered package, or has a rule that declares `AllPackagesInfo`. The usual rule then adds dependents. A plugin can only remove targets from what the change would affect without it, never add one.
- **Fallback.** When the plugin answers `global` or `error`, cannot be loaded or built, does not offer `affected` at protocol 3, traps or breaks the protocol, exceeds a read limit, or when a file it needs cannot be read (git cannot show a base version, a file or store file is not UTF-8 or is larger than 16 MiB, a target that defines its store cannot be analysed, its store cannot be installed), its changed claimed files are ordinary changed `srcs`: every target that reads them is affected, with a note on stderr. They are not global inputs.

Narrowing changes only which targets are selected; action keys are untouched. The notes name the plugin, its changed files and the answer:

```
note: --affected: plugin "go": go.sum, apps/a/go.mod: dependencies changed for apps/a //tools:x (2 targets directly affected)
note: --affected: plugin "go": go.sum: no target's dependencies changed
note: --affected: plugin "go": go.sum: <reason>; every target that reads it is affected
```

`--output=json` lists each plugin called under `affected.plugin_inputs`: `{"plugin": "go", "files": [...], "packages": [...], "named_targets": [...], "targets": [...], "fallback": null, "rounds": 3, "store_files": 120, "store_bytes": 48211}`, with its changed claimed files, the packages and labels it answered, the directly affected targets, the fallback reason (`null` when it narrowed), and the store read rounds it took and the store files and bytes it read.

A target whose rule declares **`WorkspaceInfo`** reads workspace files no `srcs` can list (a whole-tree lint, format or type check, `release_config_check`), so it is directly affected whatever changed ([decision 0121](../../docs/decisions/0121-sindri-retire-behavioural-tags.md)). In this repository these are `//:lint`, `//:fmt-check`, `//:check` and `//:release-config-check`. `--output=json` lists them under `affected.workspace_targets`.

A change to a **global input** marks every target in the universe:

- `mise.toml`
- under `rules_dir`, what can change a rule's evaluation or a rule action's tools: top-level `.zig` files, the `sindri-rule` entry and the Zig rule library's sources `sindri-rule/src/**/*.zig` and `sindri-rule/src/*/*` (and, when it is a symlink into the workspace, the same sources under its target) and `scripts/**` (the `rule_scripts` toolchain); any other file there is an ordinary package source ([decision 0225](../../docs/decisions/0225-sindri-affected-rules-dir-global-inputs.md)). When `rules_dir` lies outside the workspace, or the `--rules-dir` / `SINDRI_RULES_DIR` override is set, git cannot see the rules' changes, so every target is affected. A rules archive's changes show as a change of its pin in `WORKSPACE.kdl`.
- under a `rules_overlay` directory, any `.zig` file other than a top-level rule (a helper module, or anything nested). A changed top-level `<overlay>/<name>.zig` is not global: it affects the targets whose rule is `<name>` and their dependents. Other files there are ordinary package sources; an `override` line is part of `WORKSPACE.kdl`.
- `WORKSPACE.kdl`, compared structurally. Edits to its `tags` block, to a plugin's `sync` and `affected` children, and a newly added plugin are ignored. Any `toolchain` pin change counts, and so do a plugin's module pin changing (`wasm=`, or `url=`/`sha256=`) and a plugin being removed, because every [target-defined store](#stores-defined-by-targets) keys on its plugin's module.
- the patterns in `WORKSPACE.kdl`'s `affected { global_inputs "..." }`. This repository lists the `./sindri` launcher and the source files Sindri is built from there: the `build.zig`, `build.zig.zon` and Zig sources of `apps/sindri`, `libs/zig/kdl` and `libs/zig/curl`, the build-event fixtures `apps/sindri/src` embeds, `apps/sindri`'s `BUILD.kdl`, `prebuilt.json` and `wasmtime.version`, and the Zig rule library's sources ([decision](../../docs/decisions/2026-12-08-inputs-name-source-files.md)).

`.sindri/` and `sindri-out/` are never inputs.

Cost: `--affected` loads (parses, never rule-evaluates) the graph of the candidate roots and their transitive dependencies only, and the pipeline reuses that graph. The one exception is a plugin's store-defining readers, above, which are analysed when that plugin is called. Git runs concurrently with package discovery. A plugin runs, and its store is installed or read, only when one of its claimed files changed.

### Composition, roots and outputs

Filters select **roots**. A selected target's dependencies are always built, even when they are untagged, excluded, or do not provide the selected providers. `sindri query` prints the selected roots:

- `--output=label` (default): sorted, one per line.
- `--output=json`: `{"targets":[...],"stats":{...},"affected":{"base_ref","merge_base","global_input","plugin_inputs":[{"plugin","files","packages","named_targets","targets","fallback"}],"workspace_targets":[...],"changed_files":[...]}}`.
- `--output=graph`: the resolved graph JSON of the roots and their dependencies.
- `--output=dot`: [Graphviz DOT](https://graphviz.org/doc/info/lang.html) of the roots and the dependency edges between them (`| dot -Tsvg > graph.svg`).

An empty selection is an error unless `--allow-empty` is passed. With it, `query` prints nothing and `build`/`run` do nothing and exit 0, saying so on stderr (`no targets selected; nothing to build`).

`sindri query` never enforces the `visibility` block, for any output, for selectors and expressions, and with `--affected`: it describes the declared graph, so it stays usable on a graph with a violation, which is when one needs it. `build`, `run`, `check` and `test` enforce it ([decision 2026-12-07-sindri-query-never-enforces-visibility](../../docs/decisions/2026-12-07-sindri-query-never-enforces-visibility.md)).

`sindri build` builds every root in one scheduler invocation and materializes each root's outputs to `sindri-out/`. `sindri run` checks that every root is runnable (otherwise it lists the ones that aren't and builds and runs nothing), then builds every root and runs their entrypoints in the same scheduler invocation:

1. Runnable dependencies. Every runnable target reachable from a root through `deps` (transitively) runs once per invocation, before the run steps that depend on it. A dependency shared by several roots still runs once, and dependency run targets never receive the `-- args`. Cycles are already rejected when the graph loads.
2. The roots, each with the `-- args`.

A run step starts as soon as the actions of its target and of every target it depends on (transitively) have finished and every runnable target it depends on has run; it does not wait for the rest of the build. The run order (topological, ties broken by label: dependencies first, then the roots in label order) decides only the order of results and which failure sets the exit code.

Without `-k`, the first failed or timed-out run step, like the first failed action, starts nothing further (no action, no run step); what is already running finishes and prints its output. The exit code is that of the first failed run step in the run order, and a timed-out one fails the run as a timed-out run target does. When more than one run step was selected, Sindri names the failed one on stderr (`error: run target //pkg:t exited with code 3`). A run step killed by a signal is always named (`error: run target //pkg:t was killed by signal 15`), and Sindri exits with 128 plus the signal number, as a shell does.

#### What runs concurrently

Run steps run in the scheduler beside the actions ([decision 2026-12-08-sindri-run-steps-in-the-scheduler](../../docs/decisions/2026-12-08-sindri-run-steps-in-the-scheduler.md)). `-j` (the CPU count by default) bounds actions and run steps together: at most that many run at once, of either kind. This holds for `sindri run`, `sindri check` and `sindri test`. Every run step may run at the same time as actions and as other run steps, except:

- **Locks.** Run steps that name the same lock in their run spec (`locks`, see [Rule protocol](#rule-protocol)) never run at the same time. A step holds its locks while it runs, all its attempts included, and releases them when it ends. A ready step whose lock is held waits, and other ready work starts meanwhile.
- **`workspace`.** A run step whose rule declares `WorkspaceInfo` holds the built-in lock `workspace` (the whole-tree checks, which run `bun install` into the shared `node_modules`, and `release_config_check`), so those run one at a time, beside everything else. A rule that names `workspace` in `locks` takes the same lock.
- **Alone.** A run step whose rule declares `FixInfo`, `PublishInfo` or `ServeInfo`, and a run step given the `-- args`, runs alone: it starts when nothing else runs, and nothing else (no action, no run step) starts until it ends.
- **The terminal.** In `sindri run` and `sindri check`, a run step has the terminal (stdin, stdout and stderr inherited; the progress tree stops first) and runs alone when it runs alone for a reason above, when it is a root whose rule declares neither `CheckInfo` nor `TestInfo` (`sindri run //apps/x:dev` keeps the terminal), or when it is the invocation's only run step. Every other run step runs captured: checks, tests, and runnable dependencies. In `sindri test` every run step runs captured, also one that runs alone.

These are the only built-in rules; Sindri knows no tool. A run step that writes shared state in the workspace must name a lock, and steps that write the same state must name the same one (rules set `RunSpec.locks`). A run step that only reads may overlap anything.

- A captured run step has stdin closed and its stdout and stderr captured (spooled to `.sindri/run/` past 64 KiB, as for tests). In `sindri run` and `sindri check` it is printed to stderr when it finishes, whole, under `From <label>:`, like action output, so the output of steps that overlap never interleaves; a step that prints nothing prints no block. The output is no terminal, so tools print no colours. `sindri test` keeps it for the report.
- The progress tree lists the running captured steps beside the actions; it stops before the first run step that has the terminal.
- Each run step keeps its own `timeout` and process-group kill.

With `--build-event-file`, Sindri saves the output of a failed or timed-out run step to `.sindri/logs/<target>=run.log` and names it in the step's `run_step_finished` event ([decision 2026-12-07-sindri-run-and-check-step-logs](../../docs/decisions/2026-12-07-sindri-run-and-check-step-logs.md)). A captured step saves the output it captured. A step with the terminal does so only when neither stdout nor stderr is a terminal (CI, a redirect): its output then goes through pipes that Sindri copies, as it arrives, to its own stdout and stderr and to the log, one pipe for both when they are the same file, so the order is kept; the log is deleted when the step succeeds. With a terminal the step keeps it and no log is saved.

### Keep going

By default the first failed action stops the build, and the first non-zero exit stops `sindri run`. With `-k` (`--keep-going`, as in Bazel and Buck2), `build` and `run` keep going ([decision 0097](../../docs/decisions/0097-sindri-keep-going.md)):

- A failed or timed-out action skips only the actions that depend on it, transitively. Every other action still runs, also under `--remote-cache` and `--remote-executor`.
- `sindri build -k` still materializes the outputs of the roots that built.
- `sindri run -k` skips a run target when an action of it or of any target it depends on failed or was skipped, or when a runnable target it depends on failed or was skipped. Every other target runs, in the usual order, and a failed or timed-out run target does not stop the others.
- After the build (and the runs), Sindri prints each failed action's report, in action order (each also written to `.sindri/logs/`, as usual), then a summary:

  ```text
  error: --keep-going: 2 actions failed, 1 skipped; 1 run target failed, 1 skipped
    build failed:  //a:bad
    build failed:  //b:bad
    build skipped: //c:top (a dependency failed)
    run failed:    //r:deploy (exit code 7)
    run skipped:   //r:smoke (its build or a runnable dependency failed)
  ```

- With `--skip-incompatible`, the summary also counts the [incompatible](#incompatible-actions) actions and run targets and lists them as `build incompatible:` and `run incompatible:`; they do not fail the build.
- The exit code is non-zero when anything failed: the first failed run target's exit code (128 plus the signal number for one killed by a signal, listed as `(killed by signal N)`), else 1.

### Graph queries

`sindri query` also takes an expression, in the style of Bazel's `query` and Buck2's `uquery`, for graph questions: what depends on this target, why does A depend on B, what does this target pull in. An argument with whitespace or a parenthesis, or an operator word (`+`, `-`, `^`, `union`, `except`, `intersect`), makes the arguments an expression (they are joined with spaces, so quote it once or not at all); without one, the arguments are plain selectors as above and nothing changes. Rationale and rejected alternatives: [decision 0099](../../docs/decisions/0099-sindri-query-expressions.md).

```sh
./sindri query "rdeps(//..., //libs/zig/kdl:lib)"                  # everything that depends on kdl
./sindri query "rdeps(//..., //libs/zig/kdl:lib, 1)" --provides TestInfo
./sindri query "somepath(//apps/sindri:native, //libs/zig/kdl:lib)" --output=dot
./sindri query "kind('ts_*', deps(//apps/draupnir:draupnir)) - //libs/ts/..."
./sindri query "owner(apps/sindri/src/engine/query.zig)"
./sindri query "tags('owner=payments,!slow', //stacks/...) ^ affected(origin/main)"
```

| Expression | Value |
|:--|:--|
| a pattern (`//pkg/...`, `:t`, ...) | its targets, by the rules of [Patterns](#patterns) (relative to `--cwd`; a wildcard skips publish and serve targets); a pattern matching nothing is empty, a missing named target an error |
| `deps(x[, depth])` | `x` and everything it depends on, transitively, or up to `depth` edges (`0` is `x`) |
| `rdeps(universe, x[, depth])` | the targets in the transitive closure of `universe` that depend on `x`, `x` included |
| `somepath(a, b)` | one shortest dependency path from a target of `a` to one of `b`; at the top level it prints in path order, from `a` |
| `allpaths(a, b)` | every target on some dependency path from `a` to `b` |
| `owner(file, ...)` | the targets of the file's package (its nearest `BUILD.kdl`) that list it in `srcs`, publish and serve targets included; paths are relative to `--cwd`, or to the workspace root with a leading `//`, and may use `.` and `..` ([decision 0232](../../docs/decisions/0232-sindri-query-owner-and-leading-exclusion.md)) |
| `kind(glob, x)` | the targets of `x` whose rule matches the glob |
| `provides(Provider, x)` | the targets of `x` whose rule declares the provider (see [Providers](#providers)) |
| `tags(filter, x)` | the targets of `x` that match a `--tags` filter (quote it when it has commas) |
| `attr(name, glob, x)` | the targets of `x` whose attribute `name` (or `srcs`, `deps`, `rule`) matches the glob; a list matches when one element does |
| `affected([ref])` | the targets of `//...` that `--affected[=ref]` selects |
| `a + b`, `a union b` / `a ^ b`, `a intersect b` / `a - b`, `a except b`, `a -pattern` | set operations; left-associative, all of the same precedence, so parenthesize to group; `-pattern` needs a set on its left (`//... -pattern`), so a term that starts with one is an error |

Words are runs of characters other than whitespace, `(`, `)` and `,`, or `'`/`"`-quoted strings. `--provides`, `--kind`, `--tags`, `--exclude` and `--affected` apply to the expression's result (`provides(...)`, `kind(...)`, `tags(...)`, `- pattern`, `^ affected(...)`), and `--allow-empty` accepts an empty one. `--output=json` prints `{"targets":[...],"stats":{"selections","packages_loaded","rule_declarations_read"}}`; `--output=dot` prints the result and the edges between its targets (for `somepath`, the path).

Cost: every pattern is resolved like a plain selector. The dependency graph of the patterns' targets is loaded (parsed, never rule-evaluated) only when the expression uses a function other than `affected` or the output is DOT; plain selectors never load it for `label` or `json`. Queries see the graph as declared: the `visibility` block is not enforced (a build still enforces it), so `rdeps(//..., x)` also lists a dependent that a build would reject.

### Listing rules

`sindri query --rules` lists every rule the workspace can use, base and [overlay](#rule-overlay), sorted by name, one per line as `<rule>\t<source>\t<file>`. The source is `base`, `overlay (added)` or `overlay (overrides base)`; the file is relative to the workspace, or the base root's path for an archive. `--output=json` prints `[{"rule","source","file"}]` with source `base`, `overlay` or `override`. It takes no target patterns.

```sh
./sindri query --rules
./sindri query --rules --output=json
```

### Running tests

`sindri test [selectors] [-- args]` builds and runs the test targets among the selected ones ([decisions 0101](../../docs/decisions/0101-sindri-test-command.md) and [0109](../../docs/decisions/0109-sindri-rule-declared-providers.md)). A target is a test when its rule declares the `TestInfo` provider (see [Providers](#providers)). `bun_test`, `zig_test`, `rust_test`, `smoke_test` and `run_test` do; check, lint and format rules do not ([build rules](../../libs/zig/build-rules/README.md)). The selectors are the usual ones (patterns, `--provides`, `--tags`, `--affected`, `--allow-empty`); Sindri keeps the tests while it selects, from the declarations alone, then evaluates and builds only their cone, so `./sindri test //...` evaluates no rule of a lint or format check. A selection without a test is an error naming how many targets it dropped, unless `--allow-empty` is given.

- It always keeps going, as `-k` does: a failure skips only what depends on it.
- Each test then runs as `sindri run` would run it: its runnable dependencies first, then its run step, with its output captured. A run step starts as soon as its own dependencies have finished, beside the remaining actions and the other tests, within `-j` ([What runs concurrently](#what-runs-concurrently)). Arguments after `--` go to every test's run step, as with `sindri run`; a cached test then re-runs, uncached, in the workspace, and each test's run step then runs alone.
- A test fails when one of its own actions fails or its run step exits non-zero, times out when either is killed at its [timeout](#timeouts), and is skipped when a target it depends on failed (its action or run step). It passes from the cache when every action it owns was an action cache hit (locally or remotely) and no `--` arguments were given.
- A run step whose run spec says `stops_without_args` (it does nothing unless given arguments: the cached `zig_test`, `bun_test` and `buf` rules' re-runs) is not run at all when every action its target owns was a cache hit, no `--` arguments reach it and `--always-run` is not given: its result is its actions' cached pass, and the summary says `PASSED (cached, run step skipped)` (the build event log has `run_step_skipped` with reason `cached`). A target without an action (`hermetic #false`, a `smoke_test`), a miss, a flaky retry or `--` arguments still run the step ([decision](../../docs/decisions/2026-12-16-sindri-test-skips-no-op-run-steps-after-a-cache-hit.md)).
- Sindri prints, on stderr, each failed action's report (as `build -k` does, with its log under `.sindri/logs/`) and the output of each failed or timed-out run step (stdout, then stderr), then, on stdout, one line per test in label order and the totals:

  ```text
  //apps/sindri:test          PASSED (cached, run step skipped)
  //apps/sindri:smoke         FAILED (exit code 1)
  //libs/ts/result:test       FAILED
  //libs/zig/kdl:test         TIMED OUT
  //libs/zig/plugin-rust:test   SKIPPED (a dependency failed)
  5 tests: 1 passed (1 cached), 2 failed, 1 timed out, 1 skipped
  ```

- The exit code is 1 when any test did not pass, else 0.
- A run step's output is captured as an action's is (see [Action output](#action-output)): up to 64 KiB of each stream in memory, the rest in an unlinked spool file in `.sindri/run/`. When a failed run step printed more than that, Sindri saves its whole output to `.sindri/logs/<test>=run.log` and the failure log above streams it from there, so a test may print any amount with bounded memory ([decision 2026-12-07-sindri-bound-run-step-and-ci-report-memory](../../docs/decisions/2026-12-07-sindri-bound-run-step-and-ci-report-memory.md)).
- A test with an action that must run on the target platform, when the build executes on another one, fails the run at analysis; with `--skip-incompatible` it is reported as `INCOMPATIBLE (needs the target platform)`, counted as `N incompatible` in the totals, and does not change the exit code (see [Incompatible actions](#incompatible-actions)). So `sindri test --os <other> --arch <other>` no longer runs such tests on the host, as it did before: it fails at analysis, or skips them with `--skip-incompatible`.

#### Flaky tests

A test may run more than once when it fails ([decision 0103](../../docs/decisions/0103-sindri-flaky-test-attempts.md)). Its attempt count comes from `--flaky-attempts=<n>` on `sindri test`, else the target's own `flaky_attempts` child, else its rule's entry in WORKSPACE.kdl's `flaky_attempts` block, else that block's default, else 1 (no retry):

```kdl
// WORKSPACE.kdl
flaky_attempts 1 {
    rule "smoke_test" 2
}

// BUILD.kdl
bun_test "test" {
    flaky_attempts 3
}
```

- Like `timeout`, `flaky_attempts` belongs to Sindri: it never reaches a rule and is not part of any action key, local or remote, so changing it re-runs nothing. It applies only to the tests `sindri test` selects; `build` and `run`, and a test's dependencies, always run once.
- A test's action that fails or times out runs again, up to the count, and so does its run step. A retry skips every cache: the local action cache, the remote cache, and, under `--remote-executor`, the worker's own lookup (`skip_cache_lookup`), so it is never served the failed result. Only a passing attempt is cached.
- A test that passes after a failed attempt is `FLAKY (<n> failed attempts)` in the summary and counts as a pass (exit 0). Sindri warns about it on stderr and lists each failed attempt's log, kept under `.sindri/logs/` (`<action>.attempt-<n>.log`, `<test>=run.attempt-<n>.log` for a run step). A test that fails every attempt is reported as before, its report naming its last attempt's log.

### CI

```sh
# What does this branch affect? (inspect in CI logs or feed to a matrix)
./sindri query --affected --allow-empty
./sindri query --affected=origin/main --output=json

# Test everything affected by this branch compared to its target branch.
./sindri test --affected=origin/main --allow-empty

# Plan the prod stacks of one project.
./sindri run //stacks/projects/ledger/aws/prod/...:plan -- -lock=false
```

CI needs enough history for the merge base: check out with `fetch-depth: 0` (or fetch the base branch, e.g. `git fetch origin "$GITHUB_BASE_REF"`).

### Performance

Measured on a synthetic workspace of 3,020 packages: 3,000 stacks at `stacks/projects/<p>/aws/<env>/<region>` (250 projects × 4 envs × 3 regions), each with a package default tag, path-derived tags, and a dependency on one of 20 modules. ReleaseFast build on Apple silicon, warm filesystem cache, `hyperfine`. "Before" is the previous single-label CLI, where reaching every stack meant an aggregator target depending on all 3,000.

| Command | Time |
|:--|--:|
| before: `query //:all` (load the whole graph) | 83 ms |
| `query //stacks/projects/p7/...` (12 packages) | 7 ms |
| `query //stacks/projects/*/aws/prod/us-east-1:plan` (250 packages, pruned walk) | 31 ms |
| `query //...` (walk + parse-only index of all 3,020 packages) | 105 ms |
| `query --tags owner=team-a,env=prod` | 150 ms |
| `query --affected=HEAD //stacks/projects/p3/...` | 180 ms |
| `query --affected=HEAD` (whole workspace; 157 of 3,020 affected) | 315 ms |
| before: `build //:all`, cold | 76 s |
| `build --affected=HEAD`, cold (157 targets) | 4.5 s |
| before: `build //:all`, warm | 1.02 s |
| `build --affected=HEAD`, warm | 0.40 s |

Notes:

- Wildcard discovery is bounded by directory reads. A plain `find` over the same tree takes about 55 ms, nearly all of it system time.
- The parse-only index of all 3,020 `BUILD.kdl` files takes about 40 ms in parallel and is dominated by reading the files. A tag index cached by `BUILD.kdl` content hash would still have to read every file to hash it, so it isn't implemented; a stat-keyed cache is possible follow-up work.
- `git ls-files --others` (untracked files) accounts for most of the `--affected` floor (about 175 ms here). `--affected` runs a fixed number of git processes however many files changed: `merge-base`, `diff`, one `ls-files -t` that lists the untracked files and, for the affected plugins, every working-tree file, and at most one `cat-file --batch` that reads every merge-base content it needs (a path with a carriage return or newline, which cannot be one line of its input, is read with `cat-file blob` on its own).

### Profiling

Two environment variables report where one `query`, `build`, `run`, `test` or `sync` spent its time. Both are off by default; with them unset Sindri only keeps a few integer counters it would update anyway.

- `SINDRI_PROFILE=1` prints one `sindri-profile:` line on stderr.
- `SINDRI_PROFILE_JSON=<path>` writes the same profile as one JSON document to `<path>` (created or truncated, relative to the current directory):

```json
{"version":1,"command":"build","counters":{"targets":3000,"actions":1500,"actions_executed":0,"action_cache_hits":1500,"files_ingested":1500,"files_hashed":0,"rule_compile_hits":2,"rule_compile_misses":0,"rule_eval_hits":3000,"rule_eval_misses":0,"module_compiles":0,"module_loads":0},"phases_ms":{"load_graph":43.966,"analysis":424.418,"ingest_srcs":54.891,"depset_files":55.051,"rule_compile":0.283,"rule_eval":100.098,"externals":8.119,"execute":82.63},"peak_rss_bytes":63651840}
```

A `build`, `run` or `test` profile also names the [chosen execution platform](#choosing-the-execution-platform): `execution_platform` in the JSON (`{"os":"linux","arch":"x86_64"}`) and `execution_platform=linux-x86_64` at the end of the line. Both are left out when the remote executor offers none; it is not a counter. `phases_ms` is wall time per phase (`build`/`run`: `load_graph`, `analysis` and, inside it, `ingest_srcs` (the concurrent `ingest_srcs_all` and each target's own lookups), `depset_files`, `rule_compile`, `rule_eval`, `externals`; then `execute`. `query`: `select`. `sync`: the build phases of its plugin build, then `walk` (listing the files the plugins' scopes cover), `build_plugins` (building the plugins named by a label, the whole build), `load_plugins` (reading or fetching each module, loading it and asking for its capabilities), `resolve` (the plugins' calls), `read_sources` (reading the files a plugin asks for), `plan` (reading each `BUILD.kdl` and computing its rewrite) and `write`). `peak_rss_bytes` is the process's peak resident memory. `counters` depend only on the workspace and the cache state, so two runs of the same binary from the same state report identical counters (`src/engine/profile_e2e_test.zig` checks this with parallel workers):

| Counter | Meaning |
|:--|:--|
| `targets`, `actions` | Targets in the loaded graph; actions scheduled. |
| `actions_executed`, `action_cache_hits` | Actions run versus served from the action cache. Identical actions (same digest) in one build would make this order-dependent; Sindri's outputs are package-qualified, so only literal duplicate targets could produce them. |
| `actions_incompatible` | With `--skip-incompatible`: actions not run because they, or an action they depend on, are [incompatible](#incompatible-actions). |
| `files_ingested`, `files_hashed` | Source files stat'ed; of those, files read and hashed because the stat cache had no usable entry. Sources modified less than 2 s before the run are always re-hashed (racily clean), so a fresh checkout reports more. |
| `rule_compile_hits`, `rule_compile_misses` | Rules found in the compile cache versus compiled with `zig`. |
| `rule_compile_remote_hits` | With `--remote-cache`: rules whose Wasm came from the remote cache (neither a local hit nor a local compile). |
| `rule_eval_hits`, `rule_eval_misses` | Rule evaluations served from the memo versus run in Wasm. |
| `module_compiles`, `module_loads` | Cranelift compiles of rule modules versus native modules loaded from `<store>/cache/modules`. The compiles of a run's rules happen before analysis evaluates any target, so their time counts in `rule_compile`, not `rule_eval`. |
| `remote_cache_hits`, `remote_cache_uploads` | With `--remote-cache`: actions served from the remote cache (also counted in `action_cache_hits`) versus action results uploaded to it. |
| `remote_blobs_downloaded`, `remote_blobs_uploaded` | With `--remote-cache`: blobs fetched into `LocalCas` on remote hits versus blobs uploaded. |
| `label_plugins_built` | `wasm="//label"` plugin modules built before scheduling because an action of the build requests a store they serve ([Stores defined by targets](#stores-defined-by-targets)); 0 for a build that requests none. |
| `actions_repeated` | Actions executed a second time in one invocation, nested plugin builds included; always 0 unless the [in-invocation reuse](#stores-defined-by-targets) regresses. |
| `query`: `targets`, `packages_indexed`, `universe_targets`, `packages_loaded` | Selected roots, `BUILD.kdl` files index-parsed, targets in the pattern universe, packages fully parsed for `--affected`. |
| `sync`: the build counters, `plugins`, `source_files`, `packages`, `build_files_changed`, `changes` | The counters of the plugin build (0 when no plugin is named by a label); sync plugins; files sent to them; packages they resolved; `BUILD.kdl` files out of date and the changes to them. |

### Tracing

`--trace <file>` on `query`, `build`, `run`, `test` and `sync` writes a [Chrome trace event](https://docs.google.com/document/d/1CvAClvFfyA5R-PhYUmn5OOQtYMH4h6I0nSsKchNAySU) file (created or truncated, relative to the current directory) once the command finishes, also when it fails. Open it at [ui.perfetto.dev](https://ui.perfetto.dev) ("Open trace file") or in `chrome://tracing`. It is meant for diagnosis. The CI checks job traces each step and keeps the traces, with the profiles, as the artifact `sindri-trace-<attempt>` for 7 days ([decision 2026-12-07-sindri-sync-profile-and-ci-traces](../../docs/decisions/2026-12-07-sindri-sync-profile-and-ci-traces.md)). Without the flag nothing is recorded.

```sh
./sindri build //libs/... --trace dist/trace.json
```

Every span is a complete event (`"ph":"X"`) with `ts` and `dur` in microseconds since the process started. The `main` thread holds the phases and the analysis. Actions and run steps run on `worker <n>` threads.

| `cat` | `name` | `args` |
|:--|:--|:--|
| `phase` | `select`, `load_graph`, `analysis`, `execute`, `materialize` (`build`); inside `analysis`, `rule_prefetch` (with a remote cache: the remote lookups of the run's missing rules), `rule_compile_all` (the remaining rule compiles and Cranelift compiles, run concurrently) and `ingest_srcs_all` (stat-checking and, where the stat cache cannot vouch for them, hashing the sources of every target the run analyzes, concurrently, before the first target is analyzed) | |
| `target` | the target's label: its analysis, after its deps are analyzed | `target` |
| `target` | `ingest_srcs`, `depset_files`, `rule_compile`, `rule_eval`, `externals`, nested in the target's span | `target` |
| `action` | `<label>#<index>`, from the cache lookup to the end of the action | `target`, `cache` (`hit` or `miss`; absent when the action failed), `queue_ms` (ready until a worker started it), `run_ms` |
| `run` | the label of each run step `sindri run`, `check` and `test` run (one span per attempt), on the worker thread that ran it | `target` |
| `phase` | `sync` around the whole `sync`; inside it `walk`, `build_plugins` (with the plugin build's phases and actions), `plan`, `write`, and per plugin `load_plugins`, `resolve` (twice: the files request, then the resolve call) and `read_sources` | `target`: the plugin's name, on the per-plugin spans |

`otherData.dropped_events` counts spans lost to allocation failure (normally 0). `src/engine/trace_e2e_test.zig` checks the spans of a small build.

### Build events

`--build-event-file <file>` (or `--build-event-file=<file>`) on `query`, `build`, `run`, `check`, `test` and `sync` writes the command's events as they happen, one JSON object per line: the invocation (command, arguments, workspace, the SHA-256 of the Sindri executable), the targets selected, each action started, retried, finished (cached locally or remotely, or executed locally or remotely; duration, exit status, stdout and stderr digests, failure log) or skipped, run steps, test results, `sync`'s result and the exit code. The file is created or truncated, relative to the current directory. Events are encoded in memory and written by a background task, so a worker never waits for the disk, and `tail -f` sees them promptly; a crashed or interrupted command leaves a valid prefix without the final `invocation_finished`. Without the flag nothing is recorded. The stream is experimental; every event carries the schema version `v`. Its first consumer, the [`sindri-build-events`](../../.github/actions/sindri-build-events/action.yml) action, turns the files into CI annotations and a job summary. The events, fields and guarantees are in [docs/build-events.md](docs/build-events.md), and the design is [decision 2026-12-07-sindri-build-event-stream](../../docs/decisions/2026-12-07-sindri-build-event-stream.md). The profile and `--trace` summarize a command for the benchmark and for a person; the event stream records what happened, for programs.

### CPU profiles

Phase and action spans show where the wall time goes. To find the hot functions inside a phase, sample a release build with a profiler. Build it with frame pointers and debug info, so stacks unwind and symbolize:

```sh
cd apps/sindri
zig build -Doptimize=ReleaseFast -Dframe-pointers   # writes zig-out/bin/sindri
```

`-Dframe-pointers` keeps frame pointers in Sindri's own code (Zig omits them in release modes by default). `ReleaseFast` keeps debug info, because nothing strips it. On Linux the DWARF is in the binary. On macOS the binary only points at Zig's cached object file (`nm -pa zig-out/bin/sindri | grep OSO`); run `dsymutil zig-out/bin/sindri` to keep it in a `.dSYM` next to the binary. The release asset (`:native`) is built without `-Dframe-pointers`, so profiling it needs DWARF unwinding. Then:

- **macOS or Linux, [samply](https://github.com/mstange/samply):** `samply record ./zig-out/bin/sindri build //libs/... -j 8` records the process and opens the profile in the Firefox Profiler.
- **Linux, `perf`:** `perf record --call-graph fp -F 999 -- ./zig-out/bin/sindri build //libs/...`, then `perf report` (or `perf script` into a flame graph tool). `--call-graph dwarf` works without frame pointers but writes far larger files.

Run profiled commands from a warm state (one build first) unless the cold path is what you want to see; actions run in child processes, so a build that executes actions mostly profiles the children's wait time.

### Benchmarks

`//apps/sindri:bench` measures a Sindri binary on a generated workspace and writes one JSON result:

```sh
./sindri run //apps/sindri:bench                                  # the binary ./sindri runs
./sindri run //apps/sindri:bench -- --sindri /path/to/sindri --out base.json
./sindri run //apps/sindri:bench -- --targets 500 --runs 3 --scenario warm-noop-build
```

Options: `--sindri <path>` (default: the binary the launcher runs for the checked-out sources), `--out <path>` (default `dist/sindri-bench.json`), `--base-root <dir>` with `--base-out <path>` and optionally `--base-sindri <path>` (also measure checkout `<dir>` as the base, alternating with this one run by run; see "Benchmark gate"), `--runs <n>` (default 5), `--quick-runs <n>` (default 30; runs of the millisecond scenarios, `cold-query`, `cold-query-provides`, `affected-query` and `launcher-startup`), `--targets <n>` (default 3,000), `--seed <n>` (default 1), `--scenario <name>` (repeatable), `--jobs <n>`, `--work-dir <dir>`, `--keep`. Because the binary is an argument, one checkout can measure two binaries (for example a base and a head build) with the same harness and fixture.

The fixture is generated in a temporary directory on every run and never committed (`bench/fixture.ts`). It is a pure function of the seed and the size: packages `l<layer>/p<index>` in 8 layers that grow towards the top, each with a `ts_library "lib"` (no action) and a `genrule "gen"` that runs `cat | cksum` over its source and its deps' outputs. Each package depends on 1 to 4 packages (sometimes up to 10), mostly in the layer just below; choices are skewed so a few packages get most of the fan-in. Its `WORKSPACE.kdl` also declares a label plugin, `plugin "bench" wasm="//plugin:wasm"`, built by one more genrule from a layer-0 package's output; no target requests a store it serves, so a build that builds it anyway shows in `label_plugins_built` ([decision](../../docs/decisions/2026-12-10-label-plugins-built-on-demand.md)). It needs no toolchain and no network: its `WORKSPACE.kdl` points `rules_dir` at this repository's `libs/zig/build-rules` (the rules are not copied), so `zig` must be available as it is for `./sindri` (`SINDRI_ZIG` or `PATH`). The harness commits it as the one commit of a new git repository (placeholder identity, fixed dates, the host's git configuration ignored), the base `affected-query` diffs against; `.sindri/` and `sindri-out/` are excluded in `.git/info/exclude`. `git` must be on `PATH`.

Each scenario runs `--runs` times (`--quick-runs` for `cold-query`, `cold-query-provides`, `affected-query` and `launcher-startup`); untimed preparation happens before each run, and, where marked, one untimed build first brings the fixture into the scenario's state once its sources are older than the stat cache's 2 s racy margin:

| Scenario | Runs | Prepared by | Measures |
|:--|:--|:--|:--|
| `cold-query` | `query //...` | deleting `.sindri/` and `sindri-out/` | Workspace discovery, the parse-only index of every `BUILD.kdl`, and reading each used rule's declaration, which a wildcard needs to skip publish and serve targets. |
| `cold-query-provides` | `query --provides DefaultInfo //...` | deleting `.sindri/` and `sindri-out/` | `cold-query` plus reading each used rule's declared providers and filtering every target by them. Both fixture rules declare `DefaultInfo`, so every target matches. |
| `affected-query` | `query --affected=HEAD //...` | a new edit of one mid-layer source before each run, left uncommitted | Git's diff against the merge base, loading (never evaluating) the dependency graph of every target and keeping the targets that depend on the changed file (252 of 3,001 at the default size). `HEAD` is passed because the default base, `origin/main`, does not exist in the fixture's repository. |
| `warm-test-select` | `test --allow-empty //...` | a settling build | How `sindri test` picks its tests: from the rules' declared providers, without evaluating a rule. The fixture has no test, so nothing runs. |
| `warm-noop-build` | `build //...` | a settling build | Graph load, stat-cache checks of every source, memoized rule evaluations and action cache hits: the floor of every build. |
| `rebuild-one-source` | `build //...` | a settling build, then a new edit of one mid-layer source before each run | Re-hashing that file and re-running the actions downstream of it. |
| `rule-change-analysis` | `build //...` | a settling build, then deleting `.sindri/cache/{rules,eval,modules}` before each run | What a `rules_dir` edit costs: a compile of every rule used, Cranelift compiles and every rule evaluation; actions still hit the action cache. The repository's rules are shared, so the caches are dropped instead of editing a rule. |
| `launcher-startup` | `./sindri --help` from the repository root | a launcher cache whose entry for the current source hash is the binary under test | The launcher's source hashing, binary lookup and the binary's start-up. |

The result holds the binary's path and sha256, digests of the other inputs the checkout supplies (see "Benchmark gate"), the host, the fixture's statistics and, per scenario, wall time (`median`, `min`, `max`, `mad` = median absolute deviation, and every sample, in ms), peak RSS (same spread and samples), the median of each profile phase, and the counters once. The harness fails if any run's counters differ from the first run's, or if a counter that proves the scenario did its work (for example `files_hashed` for `rebuild-one-source`) is zero. A scenario that uses a newer command or flag (`skipIfUnsupported` in `bench/scenarios.ts`: `cold-query-provides` and `warm-test-select`) is skipped, with a note on stderr, when its first run exits with status 2 and reports the command or flag as unknown (`error: UnknownCommand` or `error: UnknownFlag` from an older binary; `error: unknown command`, `error: unknown flag` or ``error: `<flag>` is not a flag of`` from a newer one); it is left out of the result instead of failing the run. Every other failure, and an unknown command or flag after the first run, still fails it. `//apps/sindri:bench-test` tests the generator and the result shape (`bun test`).

### Benchmark gate

The benchmark compares a base with a head on one Linux x64 runner (`.github/workflows/reusable-sindri-bench.yaml`; decisions [0023](../../docs/decisions/0023-sindri-benchmark-gate.md), [0071](../../docs/decisions/0071-sindri-bench-wall-time-noise.md), [0118](../../docs/decisions/0118-sindri-bench-launcher-startup-inputs.md), [0138](../../docs/decisions/0138-sindri-bench-paired-runs.md) [0157](../../docs/decisions/0157-sindri-bench-reuse-passed-result.md) and [0221](../../docs/decisions/0221-ci-on-every-branch-push-gates-merges.md)). It runs on pull request branches:

- **Pull requests, automatically.** Every push to a branch other than `main` benchmarks the branch against its merge base with main when the branch changes the launcher (`sindri`), `apps/sindri`, `libs/zig` or `libs/zig/build-rules`, other than their Markdown, tests and test data (`.github/actions/sindri-bench-reuse/inputs.pathspec`), and posts the comparison on the branch's open pull request. `Required checks`, the required status check on main, fails when the `Sindri performance gate` fails. Other branches, and runs dispatched with `affected=false` on the release-please branch, skip it. A run that starts before the pull request is opened finds it when the benchmark job starts. When the pull request's last benchmark passed the gate (no regression; a sign-off does not count) with the same key, the run reuses it instead of benchmarking: the gate passes and the comment names the reused run. The key covers the launcher's source hash, those files, `mise.toml`, `WORKSPACE.kdl`, the workflow and its `BENCH_*`, `WALL_*` and `RSS_*` settings, and is recorded in the comment ([decision 0157](../../docs/decisions/0157-sindri-bench-reuse-passed-result.md)).
- **Sign-off.** A regression fails the gate until the owner, and only the owner, adds the `perf-regression-accepted` label to the pull request and re-runs the run's failed jobs (`gh run rerun <run-id> --failed`), which re-runs the gate and `Required checks`. The gate reads the labels live and, when the run started before the pull request was opened, looks the branch's pull request up. A new benchmark run removes an earlier label. Agents report a failed gate to the owner and wait.
- **Main.** Main is not benchmarked: every change to those paths is gated against its merge base before it merges ([decision 0221](../../docs/decisions/0221-ci-on-every-branch-push-gates-merges.md)). To compare a branch with main again, dispatch `on-pull-request.yaml` on it.

- **Binaries.** The benchmark job compiles the head binary itself, with the launcher's command (ReleaseFast, static Wasmtime, baseline CPU), in parallel with the `checks` job, and the base binary is the base's prebuilt release (`sindri-prebuilt-<hash>`). The base is compiled only when it has no prebuilt binary. Zig's caches and the launcher's binary per source hash are kept in the Actions cache (`.github/actions/sindri-compile-cache`, [decision 0237](../../docs/decisions/0237-sindri-branch-checks-in-parallel-with-compile-caches.md)).
- **Runs.** The head's harness measures both sides, each with its own checkout's binary, build rules, launcher and mise tools. With `--base-root <base checkout> --base-out <file>` one harness run measures both: each side gets its own copy of the fixture, and every scenario alternates the sides run by run (base, head, then head, base, ...), so each head run has a base run next to it. Both result files carry the same `pair` id. The workflow runs `BENCH_ROUNDS` (4) such rounds. A harness without `--base-root` is run once per side per round instead (`SINDRI_WORKSPACE_ROOT` selects the checkout), the sides alternating by round. Each round runs every scenario `BENCH_RUNS` times (5), except the millisecond scenarios (`quick` in `bench/scenarios.ts`: `cold-query`, `cold-query-provides`, `affected-query` and `launcher-startup`), which run `BENCH_QUICK_RUNS` times (30) because their runs cost only milliseconds, after one untimed run per side (the first run after the fixture is written is about 14% slower). The fixture's files are committed with a fixed old mtime: with fresh ones, the git Linux distributions ship re-reads every file written in the same second as the index on each `git diff`, which made `affected-query` differ by 20% between two fixtures of one binary.
- **New scenarios.** A base binary that rejects a scenario's flag skips it in every round (see "Benchmarks"), so its rounds still agree, and the comparison shows that scenario's rows as new in head. They are not gated until the base can run the scenario.
- **Identical inputs.** Each result records the sha256 of the binary and digests of what its tree supplies: the launcher script, the launcher's source hash, `libs/zig/build-rules`, `libs/zig/sindri-rule`, `mise.toml` and `WORKSPACE.kdl` (`measuredInputs` in `bench/main.ts`). When every round of both sides agrees on all of them, the wall time is not compared: any difference is runner noise. The comment says so, and shows the wall times as not gated. Counters and peak RSS are still gated. An input a round does not record counts as different, so the sides are measured whenever identity is in doubt. A pull request that changes only docs, tests or the harness therefore never fails on wall time.
- **Launcher inputs.** `launcher-startup` (`./sindri --help`) spends nearly all its time in the launcher script: hashing the sources, finding the cached binary and starting it. Its wall time is gated only when the launcher (`sindri`) or `mise.toml` differs between the sides (`wallInputs` in `bench/scenarios.ts`), not when only the binary or the sources it hashes do; the binary's process start is gated by the `cold-query` scenarios. With the launcher identical, the scenario's 10th percentile differed by up to +16.9 ms (+47.7%) between base and head on the runner, and 3 of 54 such runs cleared the threshold and the floor; 30 runs per round instead of 5 did not narrow it, because the noise shifts whole rounds ([decision 0118](../../docs/decisions/0118-sindri-bench-launcher-startup-inputs.md)). The comment says when the scenario's wall time was not compared for this reason. A changed launcher is gated as before.
- **Comparison.** `bench/compare-main.ts` pools the rounds of each side. It fails when the rounds disagree on a counter, or when the sides ran a different number of rounds, a different fixture or a different number of runs. It writes one PR comment, updated in place, with every counter, wall time, peak RSS and phase, base against head. The comparison and the rule are the pure functions in `bench/compare.ts`.
- **Regression rule.** Any counter that grows is a regression, except the `*_hits` counters and `targets`/`universe_targets`: a lost hit shows up as a miss or an executed action. A wall time more than 10% (`WALL_THRESHOLD`) and more than 5 ms (`WALL_FLOOR_MS`) slower than the base's is also a regression, unless the inputs it depends on are identical (see above), and so is a median peak RSS more than 5% (`RSS_THRESHOLD`) above it. Phase times are reported but not gated. How the wall time is compared (`wallChange` in `bench/compare.ts`):
  - **Paired rounds** (every base round and head round `i` share a `pair` id): the change is the median, over every run, of head's wall time divided by that of the base run next to it, and the floor applies to the median difference in ms. The comment shows each side's median ± median absolute deviation.
  - **Unpaired rounds:** the change is that of the pooled 10th percentile (`wallQuantile`), and it counts only when each round's own 10th percentile, head against base, moved past the threshold in the same direction.
- **Noise.** The thresholds come from base-against-base runs on the runner (the same binary on both sides). The first calibration (#151) had every wall time within ±9.1% on the median of 4 rounds of 5 runs, and peak RSS within ±1.2%. The runner later became noisier: in 10 gate runs whose two sides had the same binary, the median wall time differed by up to 30.3% (`cold-query`) and 20.9% (`launcher-startup`), while the 10th percentile stayed within 12.5% and the minimum within 11.4% ([decision 0071](../../docs/decisions/0071-sindri-bench-wall-time-noise.md)). Three base-against-base runs with the 30 runs per round of the millisecond scenarios (in the pull request for #376) kept the 10th percentile within 6.7% for `cold-query` and `launcher-startup` and within 12.2% for the others, against up to 19.4% on the median. A busy runner only makes runs slower, so the fastest runs are the stable estimate; the 10th percentile does not rest on one lucky run as the minimum does. The comment still shows each side's median ± median absolute deviation. The 5 ms floor keeps the millisecond scenarios from tripping the gate on a few milliseconds of jitter. Those numbers are from the Blacksmith runners the gate first ran on. On GitHub's `ubuntu-24.04` runner (4 CPUs), four base-against-base runs of the paired gate (2026-12-05, runs 47549386623, 47549393176, 47549400001 and 47549406942) kept every scenario's wall-time change within ±1.2%, except `rebuild-one-source` at +3.5% once, and peak RSS within ±0.2%. The thresholds were tightened from 20% to 10% (wall time) and from 10% to 5% (peak RSS) for that runner, about three times the largest change seen; the 5 ms floor and the rounds and runs are unchanged ([decision 0218](../../docs/decisions/0218-ci-on-github-hosted-runners.md)).
- **Why paired.** On 2026-12-02 the gate failed four pull requests on wall time that their changes could not explain, and a base-against-base control moved `affected-query` by −24.1% (#689). In the 49 retained gate runs of 2026-11-29 to 2026-12-02, a noisy runner ran a whole harness run (about a minute, every scenario) 20–60% faster or slower than the next: the 10th percentile of one round of one side differed from another round of the same side by up to 2.3× for the same binary, while quiet runners stayed within 2%. Base and head of a scenario ran a minute apart, so they were measured on different machine speeds, and the same binary differed by up to 45.7% on the pooled 10th percentile. Splitting each of those 392 result files' runs into alternating halves, as paired runs would be, leaves at most 2.8% (`cold-query`, 120 pairs), 2.3% (`affected-query`), 3.3% (`launcher-startup`), 5.8% (`warm-noop-build`, 20 pairs), 7.5% (`rebuild-one-source`), 3.1% (`rule-change-analysis`) and 8.2% (`warm-test-select`) on the median paired ratio, well inside the 20% threshold ([decision 0138](../../docs/decisions/0138-sindri-bench-paired-runs.md)). Replaying the 49 runs through the unpaired rule passes all six wall-time failures among them and keeps the counter regressions.
- **Sign-off.** On a pull request regression, the `Sindri performance gate` job fails. The owner signs off by adding the `perf-regression-accepted` label to the pull request and re-running the failed gate job, which reads the labels live. A new benchmark run removes the label, so a sign-off covers only the numbers the owner saw. Agents never add the label (see `AGENTS.md`). Improvements and unchanged results pass.

To compare two binaries locally, alternating them run by run:

```sh
bun apps/sindri/bench/main.ts --base-root . --base-sindri /path/to/base --base-out base.json --sindri /path/to/head --out head.json
bun apps/sindri/bench/compare-main.ts --base base.json --head head.json
```

## Plugins

A plugin is one Wasm module per ecosystem, declared once in `WORKSPACE.kdl`, that gives Sindri one capability or more. Three exist: `sync`, which derives `BUILD.kdl` deps from the sources ([Sync](#sync)), `store` ([Store capability](#store-capability)), and `affected`, which narrows the targets a change to an ecosystem's lock or manifest files affects under `--affected` ([Writing an affected plugin](#writing-an-affected-plugin)). A plugin node configures the capabilities the workspace uses as children; `store` needs none, since its stores are defined by targets:

```kdl
plugin "terraform" url="https://example.com/plugin-terraform.wasm" sha256="<64 lowercase hex>" {
    sync {
        include "infra/**"
        exclude "infra/vendor/**"
    }
    affected "infra/**/.terraform.lock.hcl"
}
```

- A plugin node's children are only `sync` and `affected`, and it may have none. Any other child fails loading with ``plugin "<name>": '<child>' is not `sync` or `affected` ``; a `store` child fails with ``plugin "<name>": WORKSPACE.kdl no longer declares stores; delete `store "<store>"` and let the target that owns the lock files define it in BUILD.kdl (…), then request it by role and that target's label`` ([Stores defined by targets](#stores-defined-by-targets)).
- The module comes from `wasm=`, a workspace-relative `.wasm` file or the label of a target whose only `.wasm` output is the module, or from `url=` with `sha256=`, a released module. A plugin takes one or the other. Plugin names are unique.
- The module says what it offers through a required export, `sindri_plugin(ptr: i32, len: i32) -> i64`, with the ABI of `sindri_resolve` ([Writing a sync plugin](#writing-a-sync-plugin)). Sindri sends `{"protocol": 1, "request": "plugin"}` and the module answers `{"protocol": 1, "capabilities": {"sync": 3, "store": 4, "affected": 3}}`: each capability it offers and the protocol version it speaks for it. Sindri ignores a capability it does not know. A module without `sindri_plugin` fails with ``plugin "<name>" does not export `sindri_plugin`, so it is not a Sindri plugin`` ([decision](../../docs/decisions/2026-12-08-sindri-speaks-only-current-protocols.md)).
- Each capability is versioned on its own. Before using one, Sindri checks that the module offers it at the version this Sindri speaks (`sync` 3 behind `sindri_resolve`, `store` 4 behind `sindri_store`, `affected` 3 behind `sindri_affected`), and otherwise fails naming both sides: ``plugin "tf" offers `sync` protocol 2, but this Sindri speaks sync protocol 3; update the plugin``, or ``plugin "tf" has no `sync` capability, which this Sindri needs at protocol 3``. `affected` is the exception: `--affected` never fails for a plugin, and falls back to the un-narrowed result instead ([Affected targets](#affected-targets)).
- `affected`, at most once per plugin node, takes one or more workspace-relative [globs](#globs), the files the plugin **claims**; `**` matches zero or more segments, so `**/go.mod` also claims the root `go.mod`. It takes no properties or children, and an empty or absolute pattern is an error. Claims live in `WORKSPACE.kdl` so that `--affected` knows them without loading the module.
- `sindri pin plugin <name>` moves a plugin pinned by `url=` to another release and prints the capabilities the new module offers ([Pin](#pin)).

### Store capability

A plugin with the `store` capability turns lock files into a package store without Sindri knowing the ecosystem; the typescript plugin's [`bun_packages`](#bun-packages) and the rust plugin's [`cargo_crates`](#cargo-crates) are two. The plugin reads the lock files and the registry's answers and says what to download; Sindri downloads, verifies and unpacks it. `WORKSPACE.kdl` declares only the plugin node; every store is defined by the target that owns its lock files ([decision](../../docs/decisions/2026-12-10-target-defined-plugin-stores.md)).

#### Stores defined by targets

A store is defined by a target and identified by that target's label:

```kdl
// WORKSPACE.kdl
plugin "go" wasm="//libs/zig/plugin-go:wasm"
plugin "terraform" url="https://example.com/plugin-terraform.wasm" sha256="<64 lowercase hex>"
```

```kdl
// BUILD.kdl at the root: the go plugin's store of the modules go.work.sum and the go.sum files pin
go_workspace "go-workspace" {
    srcs "go.work" "go.work.sum" "app/go.mod" "app/go.sum" "lib/go.mod" "lib/go.sum"
}
```

```kdl
// infra/live/BUILD.kdl: the terraform plugin's store of the providers the module's own lock pins
terraform_module "live" {
    srcs ".terraform.lock.hcl" {
        glob "*.tf"
    }
}
```

```kdl
// a store with no natural owner, and a genrule that mounts it
plugin_store "fixture-single-store" {
    plugin "go"
    srcs "testdata/single/go.sum"
}

genrule "fixture-single" {
    srcs "testdata/single/go.mod" "testdata/single/go.sum" "testdata/single/main.go"
    deps ":fixture-single-store"
    toolchains "go"
    stores "go_fixture_single=:fixture-single-store"
    outs "fixture-single.txt"
    cmd "export GOMODCACHE=\"$SINDRI_TOOLCHAIN_GO_FIXTURE_SINGLE\"; …"
}
```

- **Definition.** The owning rule returns `store`: the plugin (a `plugin` node of `WORKSPACE.kdl`) and an ordered subset of its own srcs that are the lock files, as workspace paths ([Rule protocol](#rule-protocol)). It picks them by name and never reads them. The owning rules are `go_workspace`, `cargo_workspace`, `bun_workspace`, `terraform_module` and the generic `plugin_store` (its srcs, in order) ([`libs/zig/build-rules`](../../libs/zig/build-rules/README.md#target-defined-stores)). A lock file that is not one of the target's srcs, or a plugin `WORKSPACE.kdl` does not declare, fails the analysis of the owning target. A rule that defines a store declares `StoreInfo`, or `--affected` never learns its store.
- **Key.** Computed when the owning target is analysed, from digests Sindri already has: `sha256("sindri-target-store-v1\0" ++ length-prefixed(plugin module sha256, number of lock files, path 1, sha256 1, …, execution os, execution arch))`, so editing, adding, removing or reordering a lock file changes the key. The label is not in the key, so targets with the same lock set share one install. Computing it runs no plugin; registry answers are not in it. Every lock file is checked again at install, which fails with "changed during the build" if one changed since. A plugin pinned by `url`/`sha256` contributes the pinned sha256; a `wasm="<workspace path>"` plugin is hashed and checked like a lock file. A store is registered once per label, in the host set and, under remote execution, in the execution platform's set.
- **Label plugins.** A `wasm="//label"` plugin is built only when the build needs it: analysis registers a store it serves without its key, and if an action or run spec of the build requests such a store, Sindri builds those plugins' labels in one nested build after analysis and before any action runs, hashes each one `.wasm` output and keys the store from it. A build that requests no such store (most builds, and every build of the plugin modules themselves) builds no plugin. The nested build shares the invocation's record of executed actions with the build that started it, so an action both need runs once even under `--ci` or a remote backend ([Remote cache](#remote-cache), point 1). That nested build cannot use a store whose plugin is a label; an action in it that requests one fails at analysis, naming the store's label and role and asking for the plugin to be pinned by `url=`/`sha256=` or a workspace file path ([decision](../../docs/decisions/2026-12-10-label-plugins-built-on-demand.md)).
- **Request.** An action or run spec requests `{"role", "label"}` in `stores`; a `genrule` takes `stores "role=label"` entries, whose labels must be deps that provide `StoreInfo`. The role is the mount name: the store is read-only at `<exec root>/_toolchains/<role>` with `SINDRI_TOOLCHAIN_<ROLE>` set to it, and nothing is added to `PATH`. Mounting, the action key and REAPI grafting work as for [toolchains](#what-actions-see). The owning target reaches the consumer through `deps` (its `StoreInfo` provider carries the label), and Sindri fails the analysis when the label is neither the target nor in its deps closure, defines no store, or its store is unusable (a label plugin inside the nested build, an unreadable plugin module, no remote execution platform); when two requests of one action share a role; and when a role is not a lowercase letter then `[a-z0-9_]`, or is a `WORKSPACE.kdl` toolchain name, `rule_scripts` or one of the action's toolchains. A rule cannot name a store in `toolchains`. The action key covers each request's role and store key, in order, not the label.
- **Platform.** A store is per execution platform: the plugin sees the os and arch and may pick per-platform archives. With remote execution and no execution platform chosen, a request for the store fails at analysis with the same hint as a toolchain. An unreadable lock file or plugin file fails at analysis naming it.
- **Install.** It runs the first time an action that requests the store executes (once per process, under the toolchain lock), in a temp directory that is made read-only (unless the plan sets `"read_only": false`) and renamed into place with its `.extracted` marker, so the store is complete or absent. An action-cache hit needs only the key, so it never installs the store; remote execution grafts the store's tree under its role. The plugin module goes through the CAS, and its compiled code is cached under `<store>/cache/modules/`, as a sync plugin's is.
- **`--affected`** learns the store by analysing the owning target when one of its plugin's changed claimed files is among the target's srcs, and sends it to the plugin named by the label ([Affected targets](#affected-targets)). A change to one of the target's lock files is therefore an ordinary change of that target, not a global input.

**Store protocol 4.** Before the first call Sindri reads the plugin's capabilities (`sindri_plugin`) and requires `store` at protocol 4. Sindri speaks only protocol 4: a module that offers `store` protocol 3 fails with ``plugin "tf" offers `store` protocol 3, but this Sindri speaks store protocol 4; update the plugin``. Sindri then calls the export `sindri_store`, with the ABI of `sindri_resolve` ([Writing a sync plugin](#writing-a-sync-plugin)):

```json
{"protocol": 4, "request": "store",
 "lockfiles": [{"path": "go.work.sum", "contents": "<the lock file>"},
               {"path": "app/go.sum", "contents": "<the lock file>"}],
 "platform": {"os": "linux", "arch": "x86_64"},
 "round": 0, "responses": []}
```

The request names no store: the plugin sees only the lock files, so two targets with the same lock set get the same answer. `lockfiles` holds every lock file in the order the owning target gives them. `os` and `arch` are Zig's names (`linux` / `macos`, `x86_64` / `aarch64`). A lock file that is not UTF-8 fails the install, naming it. The plugin answers with exactly one of:

- `{"protocol": 4, "fetch": ["https://…", …]}`. Sindri GETs every URL (http or https only), up to 16 at a time with up to 3 attempts on a transport failure, and calls again with `round` + 1 and `responses: [{"url", "status", "body"}, …]` in the same order. A non-2xx status is passed to the plugin, not treated as an error; a transport failure after the retries fails the install, naming the store's label and the URL.
- `{"protocol": 4, "store": {"archives": [{"url", "sha256" or "integrity" or "checked", "format", "strip_components", "dest", "normalize"}, …], "files": [{"path", "contents", "executable"}, …], "check": false, "read_only": true}}`. An archive is pinned by exactly one of `sha256` (64 lowercase hex digits), `integrity`, a W3C Subresource Integrity string of which only `sha512-<standard base64 of the 64-byte digest>` is accepted (npm's form), and `checked`, a non-empty string that the plugin verifies itself in the check round (Go's `h1:` hashes, which hash a module's unpacked files, not its zip); none or several, a malformed `integrity` or an empty `checked` breaks the protocol, and so does a `checked` archive in a plan without `"check": true` (`archive <url> is pinned by "checked", which needs "check": true`). `format` is `zip`, `tar`, `tar_gz`, `tar_xz`, `tar_zst` or `file`; `strip_components` (0 to 16, default 0) drops leading path components as for toolchains; `dest` is the directory, relative to the store, the archive is unpacked into. A `file` archive is not unpacked: the download is written unchanged to `dest`, which names a file (mode 0644 until the store is sealed), and it needs `strip_components` 0 and `normalize` false, else it breaks the protocol. With `"normalize": true` (default false) only regular files are unpacked (directory entries, symlinks and hard links are skipped), a later entry for the same path replaces an earlier one, and each file's mode becomes `((mode & 0o777) | 0o666) & 0o755` (0644 or 0755 under the usual umask), as npm and Cargo tarballs need. Each file is written after every archive is unpacked, with its UTF-8 `contents`, executable if `executable` is true, and replaces an unpacked file at the same path. `"read_only": false` (default true) keeps the unpacked modes: Sindri does not clear the write bits of the store's files and directories (the store root and its marker are still sealed, and the read-only bind mount still protects the store from actions). `archives`, `files`, `check` and `read_only` may be omitted.
- `{"protocol": 4, "error": "<message>"}`. The install fails with `store "<label>" (plugin "<plugin>"): <message>`.

Verification stays in Sindri:

- **Hash-in-lock rule.** Every archive's pin, the `sha256` hex string, the whole `integrity` string or the `checked` string, must occur verbatim in one of the store's lock files. Otherwise Sindri refuses the store before downloading anything, naming the URL and the pin. A registry answer can therefore never introduce a pin: the lock files, which are reviewed and committed, pin every byte that enters the store, directly or through the check round.
- **Download.** Each archive is looked up in the CAS by its sha256 first (no network). The CAS names blobs by sha256, so an `integrity` pin goes through the engine's pin index instead: `<store>/cache/pins/sha512/<128 lowercase hex of the sha512>` holds the CAS digest of the blob with that sha512. A missing archive is fetched, 16 at a time with up to 3 attempts, waiting 500 ms times the attempt number between them (an HTTP 4xx response is not retried), and checked against its pin as it streams in, before it enters the CAS, and unpacked from that file; a blob already in the CAS is checked against its pin again before it is unpacked, and a cached blob that fails the check is fetched again (for an `integrity` pin its index entry is dropped first). A mismatching download fails the install, keeps the download out of the CAS and publishes nothing.
- **Checked pins.** Sindri does not check a `checked` archive's bytes. Because the check round lists only regular files, a `checked` archive may unpack only regular files and directories: a symlink in it fails the install before the check round with `archive <url> is pinned by "checked" but holds the link <entry>; …`, and nothing is published or indexed (hard links and other entry types are refused for every archive). A `checked` archive also downloads and unpacks within a budget, since its bytes are not yet verified: a download of at most 500 MiB (Go's own module zip limit), at most 500 MiB unpacked (each file's declared size is charged before the file is created, and a tar's decompressed stream counts in full, skipped entries included), 2^18 entries and the directories they create, a zstd window of 128 MiB and 1 GiB of xz decompressor memory. Going over fails the install with `archive <url> is pinned by "checked" and is unpacked before it is checked, so it may download and unpack at most … ; it went over at <entry> (ArchiveTooLarge)` ([decision](../../docs/decisions/2026-12-09-checked-archives-unpack-within-a-budget.md)). Its index, `<store>/cache/pins/checked/<64 lowercase hex of sha256("sindri-checked-pin-v2\0" ++ length-prefixed(checked string, format, url))>`, holds the CAS digest of a blob the check round accepted; an entry whose blob is in the CAS and still hashes to its own sha256 is used with no network, and otherwise the archive is fetched into the CAS with the retries above (unverified: nothing names that blob without an index entry). Entries are written only after the check round verified the archive; when the check fails, or an indexed blob fails to unpack, the entries the install used are deleted, so a cached blob the plugin rejected is fetched again next time. `sindri cache gc` treats both indexes as cache files.
- **Paths.** `dest` and file paths are relative, with no empty, `.` or `..` components, no leading `/`, and no `\` or NUL (a `:` is allowed: OpenTofu's mirror layout puts a provider host's port in a directory name); `.extracted` at the root is reserved. Archive dests, of any format, are distinct and not nested in each other; a file may lie inside a directory archive's dest (it replaces an unpacked file at that path), but nothing may equal or lie inside a `file` archive's dest, and a file is no other file and no directory of another file.
- **Check round.** With `"check": true`, after unpacking and writing the files, Sindri calls `sindri_store` once more with `"request": "check"` (same lock files and platform, `round` the next number) and `"listing": [{"path", "sha256", "executable"}, …]`: every regular file of the store, a `file` archive's included, `/`-separated, sorted bytewise by path. Symlinks an archive created are not followed and not listed. The plugin answers `{"protocol": 4, "ok": true, "verified": ["<dest>", …]}` or `{"protocol": 4, "error": "…"}`. `verified` (optional, default empty) lists the dests of the archives the plugin verified; every `checked` archive's dest must be in it, else the install fails with `check failed: the plugin did not verify archive <url> (dest "<dest>")`. An error fails the install with `check failed: <message>`; either way nothing is published. This is how a plugin verifies unpacked contents, for example Terraform's and Go's `h1:` dirhash.

**Limits.** At most 4 fetch rounds (a fifth `fetch` fails) and 64 URLs per round; each response body at most 1 MiB and UTF-8; at most 100000 archives and 100000 files, and 16 MiB of file contents in all. A reply that breaks the protocol fails with `store "<label>" (plugin "<plugin>"): broke store protocol 4: …`. Fetch round URLs and archive URLs may not reach a link-local address (`169.254.0.0/16`, `fe80::/10`, checked on the address connected to, for every redirect hop), and a fetch that starts on https is only redirected to https ([decision](../../docs/decisions/2026-12-15-store-plugin-fetches-refuse-link-local-addresses.md)). The test plugin [`src/engine/testdata/store_fixture_plugin.zig`](src/engine/testdata/store_fixture_plugin.zig) is a complete example: a fake registry whose index maps package names to zip URLs, pinned by `sha256`, `integrity` or `checked`, written as `file` archives or unpacked, from one lock file or several.

### Writing an affected plugin

A plugin with the `affected` capability tells `--affected` which of the targets that read a changed claimed file really depend on the change ([Affected targets](#affected-targets)). **Affected protocol 3.** Sindri speaks only protocol 3: a module that offers `affected` 2 falls back with ``plugin "go" offers `affected` protocol 2, but this Sindri speaks affected protocol 3; update the plugin``.

- **Exports:** `memory`, `sindri_alloc`, `sindri_plugin` listing `"affected": 3`, and `sindri_affected(ptr: i32, len: i32) -> i64`, all with the ABI of `sindri_resolve` ([Writing a sync plugin](#writing-a-sync-plugin)): a UTF-8 JSON request in, `(out_ptr << 32) | out_len` of a UTF-8 JSON reply out. The only import is the optional `sindri.rule_error`. Each call gets a fresh instance: keep no state in the module, and carry what a later round needs in `state`.
- **Claims:** the `affected` child of the plugin node ([Plugins](#plugins)). The plugin is called only when a changed file (between the merge base and the working tree, untracked files included) matches them.
- **Stores:** the stores defined for this plugin by the targets that read a changed claimed file ([Stores defined by targets](#stores-defined-by-targets)), each named by its defining target's label. The plugin may read their files; a store of another plugin is out of reach.

Sindri calls `sindri_affected`:

1. **Files.** `changed` lists the plugin's changed claimed files, sorted by path; `kind` is `added`, `modified` or `deleted`.

   ```json
   {"protocol": 3, "request": "files", "changed": [{"path": "go.sum", "kind": "modified"}]}
   ```

   Answer with exactly one of `{"protocol": 3, "files": ["**/go.mod", "apps/**/*.go"]}`, the workspace-relative globs of the other files you need at both revisions (`[]` is fine; a pattern is non-empty and not absolute, as in a sync `files` reply), `{"protocol": 3, "global": "<reason>"}`, or `{"protocol": 3, "error": "<message>"}`. `global` and `error` end the exchange with the fallback.

2. **Affected**, round 0.

   ```json
   {"protocol": 3, "request": "affected", "round": 0,
    "changed": [{"path": "go.sum", "kind": "modified"}],
    "files": [
      {"path": "apps/a/go.mod", "kind": "unchanged", "head": "<contents>"},
      {"path": "apps/b/new.go", "kind": "added", "head": "<contents>"},
      {"path": "apps/c/old.go", "kind": "deleted", "base": "<contents>"},
      {"path": "go.sum", "kind": "modified", "base": "<contents>", "head": "<contents>"}
    ],
    "stores": [{"label": "//:go-workspace", "lockfiles": ["go.sum"]}],
    "targets": [
      {"label": "//apps/a:test", "package": "apps/a", "rule": "go_test",
       "srcs": ["main.go", "main_test.go"], "reads": ["go.sum"]}
    ]}
   ```

   - `changed` is the same as in the first request.
   - `files` holds every changed claimed file and every workspace file that matches one of your globs, either present in the working tree (tracked, or untracked and not git-ignored) or deleted since the merge base. Each path appears once, sorted. `kind` is `unchanged`, `added`, `modified` or `deleted`. `base`, the contents at the merge base, is present for `modified` and `deleted`; `head`, the working-tree contents, for `unchanged`, `added` and `modified`. An `unchanged` file is the same at both revisions, so it has only `head`.
   - `stores` lists every store a candidate defines for this plugin, sorted by `label`, the defining target's label, each with its lock files in order (`[]` when there is none). A `read` names a store by its label.
   - `targets` are the candidates, sorted by label: every loaded target that reads a changed claimed file, by listing it in `srcs` or through a transitive dependency that does. This is exactly what the change would affect directly without the plugin. `package` is the target's package (`""` is the root), `rule` its rule name, `srcs` its sources relative to `package`, and `reads` the changed claimed files it reads, directly or through its dependencies.

   Answer with exactly one of:

   ```json
   {"protocol": 3, "packages": ["apps/a", "libs/go/x"], "targets": ["//tools:go-mod-download"]}
   {"protocol": 3, "read": {"store": "//:go-workspace", "paths": ["golang.org/x/text@v0.14.0/go.mod", "golang.org/x/text@v0.14.0/unicode/*.go"]}, "state": {"seen": []}}
   {"protocol": 3, "global": "go.work changed"}
   {"protocol": 3, "error": "<message>"}
   ```

   `packages` are normalized workspace-relative directories (`""` is the root) whose code the change affects; `targets` are labels taken from the request's `targets`. Either may be omitted (as `[]`), and both empty means the change affects no target. A `read` reply has no `packages` or `targets`. Sindri ignores keys it does not know. `reads` and `changed` name only this plugin's claimed files.

3. **Affected**, round _n_ + 1, after a `read`. Sindri calls again with the same `changed`, `files`, `stores` and `targets`, `round` one higher, `state` the previous reply's `state` re-serialised verbatim (`null` when it had none; numbers keep their text), and `store`, holding only what that read asked for:

   ```json
   {"protocol": 3, "request": "affected", "round": 1, "changed": […], "files": […], "stores": […], "targets": […],
    "state": {"seen": []},
    "store": {"label": "//:go-workspace",
              "files": [{"path": "golang.org/x/text@v0.14.0/go.mod", "contents": "<utf-8>"}],
              "missing": ["golang.org/x/text@v0.14.0/unicode/*.go"]}}
   ```

   The answers are those of round 0. Rounds go on until a final answer.

**Read patterns.** A path is store-relative and `/`-separated: non-empty, not absolute, with no empty, `.` or `..` segment and no `\` or NUL. Wildcards (`*`, `?`, `[`) may appear only in the last segment, matched as in [globs](#globs) (`[` has no special meaning there and only marks the pattern as a wildcard); `**` is not allowed. A pattern without wildcards names one file. A pattern with wildcards lists its directory, not recursively, and returns every regular file whose name matches the last segment. Symlinks and directories are never returned or followed, and the store's `.extracted` marker is never returned. `files` is sorted by path, each path once however many patterns match it. A pattern is `missing` when its directory does not exist or, without wildcards, when it names no regular file; a directory with no matching file adds nothing and is not missing.

**Materialisation.** The first read of a store in a run installs it if it is not already on disk, exactly as a build for the host execution platform would: the same key (the [target store key](#stores-defined-by-targets) of the plugin module sha256, the working-tree lock files and the host os and arch in Zig's names) and the same install, with its fetches, pin checks, check round, `.extracted` marker and install lock. The module sha256 is the pinned one for `url=`/`sha256=`, else the sha256 of the loaded `.wasm` (for a `wasm="//label"` plugin, its built output). A run installs each store at most once. Nothing loads a module, or installs or reads a store, unless a changed file is claimed by a plugin.

**Limits.** At most 64 read rounds per plugin, 4096 patterns per read, 100000 store files and 256 MiB of store file contents per run, 16 MiB per store file, and 64 MiB of serialised `state`. Exceeding one falls back, naming the limit.

**Decision.** A candidate is directly affected when it is in your `targets`, its package is at or below one of your `packages`, its rule declares `AllPackagesInfo`, or it depends, transitively, on a target that meets one of these. Dependents are added as usual. Your answer can therefore only remove targets: name the packages whose code reaches the change, and a target by label only when no package describes it.

**Fallback.** Every target that reads a changed claimed file is directly affected, with the reason in a note and in `plugin_inputs[].fallback`, when:

- a reply is `global` or `error`;
- the module cannot be loaded or built (a fetch that fails, a label plugin the command cannot build), has no `sindri_plugin`, or does not offer `affected` at protocol 3;
- the module traps, replies with JSON that is invalid, has another `protocol` or a field of the wrong type, names a label that is not a candidate, gives a package path that is absolute or not normalized, reads a store that is not in `stores`, or gives a malformed read pattern (`broke the affected protocol 3: …`);
- a read exceeds a limit above;
- git cannot show the merge-base contents of a `modified` or `deleted` file, or a claimed, requested or store file is not UTF-8, is larger than 16 MiB or cannot be read;
- a candidate whose rule declares `StoreInfo` cannot be analysed (its rule fails, or the command has no analyser), or a store's lock file cannot be read, or its install fails.

**Example.** A Go workspace declares the plugin and its claims, and its `go_workspace` target defines the module store from its `go.sum` ([libs/zig/plugin-go](../../libs/zig/plugin-go/README.md)):

```kdl
plugin "go" wasm="//libs/zig/plugin-go:wasm" {
    affected "**/go.work" "**/go.work.sum" "**/go.mod" "**/go.sum"
}
```

```kdl
go_workspace "go-workspace" {
    srcs "go.mod" "go.sum"
}
```

A module bump changes `go.mod` and `go.sum`. Sindri analyses `//:go-workspace`, which reads both, and sends its store as `{"label": "//:go-workspace", "lockfiles": ["go.sum"]}`. The plugin asks for `**/*.go` and the Go lock files, then reads the package directories its imports reach from its own module store, round by round, and answers the packages whose import closure reaches a module that changed. A change to `go.work`'s `use` list answers `global`. With a `go.work`, a change to `apps/a/go.sum` reaches only the targets that read that file.

The test plugin [`src/engine/testdata/affected_fixture_plugin.zig`](src/engine/testdata/affected_fixture_plugin.zig) is a complete example: a toy `deps.lock` per module directory and a `uses.txt` per package, with the module-per-lockfile shape of a `go.work`; and a `store.lock` whose store holds each module's dependencies (`name@version/deps.txt`), which it follows round by round, carrying what it learnt in `state`.

## Sync

`sindri sync [patterns] [--check] [--strict] [remote cache flags]` brings `BUILD.kdl` deps in line with the sources: the [plugins](#plugins) with a `sync` capability read the code, return the targets that should exist and what each one depends on, and Sindri edits the `BUILD.kdl` files. Patterns are the ones `build` takes (`-<pattern>` and `--exclude` subtract); with none, `sync` covers `//...`. A pattern selects which targets are written; sync plugins always read their whole scope, so a dep on a target outside the patterns still resolves. `sync` never runs as part of `build`, `run` or `query`. Rationale and rejected alternatives: [decision 0034](../../docs/decisions/0034-sindri-sync-resolvers.md).

```sh
./sindri sync                 # rewrite every BUILD.kdl that a sync plugin covers
./sindri sync //libs/ts/...   # only targets under libs/ts
./sindri sync --check         # CI: print what would change, write nothing, exit 1 on drift
```

Each changed file is printed with one line per change (`//libs/b:b: + dep //libs/a:a`, `- dep ...`, `+ <rule> target`).

### The sync capability

Nothing runs unless `WORKSPACE.kdl` declares a plugin with a `sync` child; without one, `sync` fails with ``WORKSPACE.kdl declares no plugin with a `sync` capability``.

```kdl
plugin "typescript" wasm="//libs/zig/plugin-typescript:wasm" {
    sync {
        include "apps/**" "libs/ts/**" "infra/**" "stacks/**"
        exclude "apps/legacy/**"
    }
}
```

- `wasm` is a workspace-relative `.wasm` file, or the label of a target whose only `.wasm` output is the module. `sync` first builds every label, together in one scheduler run (so the modules build concurrently), through the normal cached pipeline. It takes the remote cache configuration of `build` (`--remote-cache` and its flags, `SINDRI_REMOTE_CACHE*`), so a module another machine built is a remote cache hit, and an unreachable cache only means a local build. `SINDRI_PROFILE`, `SINDRI_PROFILE_JSON` and `--trace` cover that build and the rest of `sync` ([Profiling](#profiling), [Tracing](#tracing)). The module's compiled code is cached under `<store>/cache/modules/` like a rule's.
- A repository without the plugin's sources pins a released module instead: `url="https://example.com/plugin-typescript.wasm" sha256="<64 lowercase hex>"` in place of `wasm`. The URL serves the `.wasm` file itself. `sync` downloads it (three attempts), checks its sha256 and keeps it in the store's CAS, so later runs, in every worktree sharing the store, read it from there without the network. A download that does not match its pin fails `sync` with the expected and actual sha256 and is neither used nor kept; a failed download names the plugin and the URL. A plugin takes either `wasm` or `url` with `sha256`.
- Before asking for files, `sync` checks the module's capabilities ([Plugins](#plugins)): a module that does not offer `sync` at protocol 3 fails `sync`.
- `sync` needs the workspace's rules (`rules_dir`, a `rules` archive or `--rules-dir`), because it checks each plugin's rules against them; without a rules source it fails.
- `include` and `exclude`, in the plugin's `sync` child, are workspace-relative globs. They limit both the files the plugin may read and the package directories whose `BUILD.kdl` it may edit; `exclude` wins. `**` covers the root package. A package directory is also in scope when an `include` pattern names a file directly in it (`include "package.json"` covers the root package), unless `exclude` drops that pattern.
- Files the workspace's `.gitignore` files ignore never reach a sync plugin, so git-ignored build output (`dist/*.d.ts` after a local build) cannot make `sync --check` drift. Sindri reads the `.gitignore` at the root and in every directory it enters, with gitignore(5)'s rules (negation, directory-only and anchored patterns, `**`, a deeper file overriding its parents), and does not enter an ignored directory. `.gitignore` files above the workspace root, `.git/info/exclude` and `core.excludesFile` are not read, and `git` is not run, so every clone gets the same answer; a tracked file a `.gitignore` matches is skipped too. Hidden directories, `node_modules` and `sindri-out` are never entered ([decision 0079](../../docs/decisions/0079-sindri-sync-skips-git-ignored-files.md)).
- The repository declares three: `typescript` ([`libs/zig/plugin-typescript`](../../libs/zig/plugin-typescript/README.md)), which derives deps from imports, `rust` ([`libs/zig/plugin-rust`](../../libs/zig/plugin-rust/README.md)), which derives the Rust targets' `srcs` and `deps` from `Cargo.toml`, and `go` ([`libs/zig/plugin-go`](../../libs/zig/plugin-go/README.md)), which derives the Go targets from `go.mod`, `go.work` and imports.
- **Rules and skips** ([decision](../../docs/decisions/2026-12-10-sync-plugins-declare-their-rules.md)). Each plugin declares every rule it can emit ([Writing a sync plugin](#writing-a-sync-plugin)). The `sync` block can turn rules off, for the whole scope or in a glob of package directories (as `include` matches them, so `infra/modules/**` covers `infra/modules` itself), and set the options the plugin declares:

  ```kdl
  plugin "terraform" wasm="..." {
      sync {
          include "infra/**"
          skip "terraform_apply"
          skip "terraform_plan" "terraform_validate" in="infra/modules/**"
          option "<name>" "<value>"
      }
  }
  ```

  A `skip` of a rule the plugin does not declare, a `skip` of a rule the plugin cannot work without (its `required` rules; use `exclude` instead), an option it does not declare, an option set twice or a value of the wrong type fails `sync`, naming the plugin. Before resolving, Sindri compares the declared rules with the workspace's rules (base plus [overlay](#rule-overlay)): a `required` rule the workspace lacks fails `sync`; a `default` rule it lacks is skipped everywhere with `warning: plugin "<plugin>" emits rule "<rule>", which the workspace's rules do not provide, so sync skips it; add the rule, or add `skip "<rule>"` to the plugin's `sync` block` on stderr; an `existing` rule it lacks, or any skipped rule, is skipped silently. Warnings never fail `sync` or `sync --check`; `--strict` turns them into an error before any plugin resolves.
- The plugin receives the skip set and leaves skipped targets, and deps on them, out of its reply; Sindri fails `sync` naming the plugin when a reply holds a target whose rule the plugin did not declare or that is skipped in its directory. A target of a skipped rule that a `BUILD.kdl` already has is left alone, as if hand-written: `sync` neither updates nor removes it.
- Sync plugins run in the order of their `plugin` nodes. Two plugins that return the same target, or two targets that `provide` the same key, are an error.
- A plugin's `sync` and `affected` children do not count as a `WORKSPACE.kdl` change for `--affected`, and neither does a newly added plugin. A change to a plugin's module pin (`wasm=`, or `url=`/`sha256=`) counts, and so does removing a plugin, because every target-defined store keys on its plugin's module ([Affected targets](#affected-targets)).

### What sync edits

For each target a sync plugin returns (in the selected patterns):

- **Existing target:** its top-level `deps` become the derived deps plus every dep marked `(keep)` and every dep inside a `select` block. Other deps are removed; missing ones are appended after the last kept dep, in label order, as `:name` within the package and `//pkg:name` otherwise. A target without `deps` gets a `deps` line after its last child. A rule kind that differs from the plugin's is an error.
- **Existing target's `srcs`,** when the plugin returns the target's `files`: a `srcs` literal stays if it is one of those files, and a `glob` pattern stays if it matches at least one. An entry marked `(keep)` always stays. Other entries are removed, with a `glob` or `srcs` node they empty. A file that no entry covers is added through the first of the plugin's `globs` that matches it, appended after the last kept pattern, or else as a literal after the last kept one. Hand-tuned patterns such as `src/*/*.ts` therefore stay as long as they match. Without `files`, `srcs` are left alone.
- **Missing target:** appended to the file (the file is created if needed) with the plugin's `srcs`, `glob`s, `attrs` and deps.
- **Everything else** (targets no sync plugin returns, other attributes, comments, formatting) stays byte-identical. The same sources give the same bytes on every machine, and a second run changes nothing.

Markers, all KDL type annotations or nodes that the build loader accepts:

```kdl
package {
    sync #false                // opt the whole BUILD.kdl out
}

(keep)ts_library "legacy" {    // leave this target alone
    deps "//libs/ts/a:a"
}

bun_test "test" {
    deps (keep)"//:bun-workspace" ":lib"   // keep a hand-written dep
}

ts_library "lib" {
    srcs "package.json" (keep)"schema.graphql" {   // keep a hand-written src
        glob "*.ts" (keep)"lua/*.lua"               // and a hand-written glob
    }
}
```

Any other annotation on a target, a dep, a `srcs` entry or a `glob` pattern (a misspelt `(kep)`) fails `sync` and `sync --check`.

### Writing a sync plugin

A sync plugin is a Wasm module with no access to the disk, network, clock or environment. Sindri reads the files, and the plugin only computes. **Sync protocol 3:**

- **Exports:** `memory`; `sindri_alloc(len: i32) -> i32`, which returns a pointer to `len` writable bytes; and `sindri_resolve(ptr: i32, len: i32) -> i64`, which reads a UTF-8 JSON request at `[ptr, ptr + len)` and returns `(out_ptr << 32) | out_len` of a UTF-8 JSON response. It also exports `sindri_plugin` with the same ABI, listing `"sync": 3` among its capabilities ([Plugins](#plugins)).
- **Imports:** only `sindri.rule_error(ptr: i32, len: i32)`, optional, called with a message just before trapping. Every other import traps when called.
- **Errors:** any response may be `{"protocol": 3, "error": "<message>"}`, the envelope of the other capabilities. Sindri still accepts it without `"protocol"`, which plugins released before this envelope send. `sync` then fails with `plugin "<name>" failed: <message>`, and a trap after `rule_error` is reported the same way.
- **In Zig:** [sindri-plugin](../../libs/zig/sindri-plugin/README.md) exports these entry points from a plugin's handlers, answers `sindri_plugin`, and reports a panic through `rule_error`.

Sindri calls `sindri_resolve` twice, each time on a fresh instance:

1. `{"protocol": 3, "request": "declare"}`. Answer with the workspace-relative globs of the files you read, every rule you can emit and the options you accept:

```json
{"protocol": 3,
 "files": ["**/package.json", "**/*.ts"],
 "rules": [
   {"rule": "ts_library", "kind": "required", "when": "every directory with a package.json"},
   {"rule": "ts_fmt", "kind": "default", "name": "fmt", "when": "every library"},
   {"rule": "*", "kind": "existing", "when": "an existing target whose srcs name TypeScript sources"}
 ],
 "options": [{"name": "mode", "type": "string", "about": "what it changes"}]}
```

   - `paths` (optional) holds workspace-relative globs of files whose paths, but not contents, you need: a Go plugin resolves `//go:embed` patterns against them ([decision](../../docs/decisions/2026-12-14-go-sync-keeps-embed-srcs-in-line.md)). Omit it if you need none.
   - `kind` is `required` (a rule you cannot work without, such as the source group other targets import through; it cannot be skipped, and a workspace without it cannot sync), `default` (a target you create by default) or `existing` (a rule you only maintain: you return its targets only when the `BUILD.kdl` already has them, and `sync` fails if one is missing there). `"rule": "*"` with kind `existing` covers targets of any rule that already exist. `name` is a `default` rule's target name, when it has a fixed one; `when` is for people. `options` may be omitted; a `type` is `string`, `strings` or `bool`.
2. `{"protocol": 3, "request": "resolve", "files": [{"path": "libs/ts/a/package.json", "contents": "..."}], "skip": [{"rule": "ts_fmt", "in": ["**"]}], "options": {"mode": "fast"}}`. The request carries every UTF-8 file that matches your globs and the declared `include`/`exclude`, sorted by path; a non-UTF-8 match fails `sync`. When the declaration has `paths`, the request also has `"paths": ["libs/go/a/version.json", …]`: every file within `include`/`exclude` that matches one of them, of any content, sorted by path, with the same ignore rules as `files`; otherwise it has no `paths` field. `skip` lists each skipped rule with the globs of package directories it is skipped in (`**` for the whole scope; match them with [sindri-plugin](../../libs/zig/sindri-plugin/README.md)'s `sync.Skips`), and `options` the options the workspace set (a string, an array of strings or a boolean); both are always present. Leave every skipped target, and every dep on one, out of the answer. Answer:

```json
{"protocol": 3, "packages": [
  {"dir": "libs/ts/a", "targets": [
    {"rule": "ts_library", "name": "a",
     "srcs": ["package.json"], "globs": ["*.ts"],
     "files": ["index.ts", "package.json"],
     "provides": ["@mimiskelda/a"],
     "deps": [{"import": "@mimiskelda/b"}, {"dir": "", "name": "bun-workspace"}]}
  ]}
]}
```

- `dir` is a normalized workspace-relative package directory (`""` is the root) inside your `include`/`exclude`. `rule` is a bare KDL identifier and `name` a valid target name.
- `srcs` (paths), `globs` and `files` (paths) are package-relative. `srcs` and `globs` are what a created target gets. `files`, every file the target owns, makes `sync` also keep an existing target's `srcs` in line (see [What sync edits](#what-sync-edits)); a plugin that omits it leaves `srcs` alone after creation. `provides`, `deps`, `srcs`, `globs`, `files` and `attrs` may be omitted.
- `attrs`, an object of string values (`"attrs": {"edition": "2024"}`), are attributes a created target gets: one line each, `edition "2024"`, after `srcs` and before `deps`, in the object's order. Like `srcs` and `globs`, they are written only when `sync` creates the target; on an existing target they are never added, replaced or removed. A key is a bare KDL identifier other than `rule`, `name`, `srcs`, `glob`, `globs`, `files`, `provides` and `deps`; another key, or a value that is not a string, breaks the protocol.
- A dep `{"import": key}` resolves to whichever target, from any sync plugin, lists `key` in `provides`. An import that nothing provides is skipped, as a third-party package is. `{"dir", "name"}` names a target directly. Sindri maps both to labels and drops a target's dep on itself.
- A response with another `protocol`, a missing field or a `dir` outside the scope fails `sync` with `plugin "<name>" broke protocol 3: ...`.

Any language that compiles to such a module works. The test plugin [`src/engine/testdata/sync_fixture_plugin.zig`](src/engine/testdata/sync_fixture_plugin.zig) is Zig built for `wasm32-freestanding` (`entry = .disabled`, `rdynamic = true` in `build.zig`), exports `sindri_plugin` reporting `{"sync":3}`, and is the smallest complete example. The protocol is the `sync` capability's version, separate from the rule protocol: an incompatible change bumps `protocol` and the number a plugin gives for `sync`, and Sindri rejects a plugin or a response from another version.

## Pin

`sindri pin` moves a pin in `WORKSPACE.kdl` to another published file without anyone copying a sha256 by hand ([decision 0226](../../docs/decisions/0226-sindri-pin-command.md)):

```sh
sindri pin rules <source> [--from=<URL template>]
sindri pin plugin <name> <source> [--from=<URL template>]
```

- `pin rules` rewrites `rules { http_archive url=... sha256=... }`; `pin plugin <name>` rewrites the top-level `plugin "<name>"` node, which must already be pinned by `url=` and `sha256=`. A workspace on `rules_dir`, or a plugin built from `wasm=`, fails before anything is downloaded. The values being replaced may be placeholders, so a new block starts as `http_archive url="..." sha256="..."` (or `plugin "<name>" url="..." sha256="..."`) and `sindri pin` fills it in.
- `<source>` is a URL, either of the file itself or of a checksum file. A checksum file holds one `sha256sum` line, `<sha256>  <file name>`, and the file it names sits beside it (same URL up to the last `/`). A file's URL is checked against its sidecar, `<URL>.sha256`, which must name that file.
- With `--from`, `<source>` is a version or a digest (letters, digits, `.`, `-`, `_`, `+`) that replaces every `{}` in the template. Sindri knows no host and no release layout; the workspace keeps its templates (in a task runner, for example) and passes them in.
- Sindri downloads the checksum file and then the file, with the fetcher every pin uses, and checks the file against the published sha256. A missing checksum file (an unknown version), a mismatch, or a plugin that is not a Wasm module, does not compile or breaks the `sindri_plugin` protocol fails and leaves `WORKSPACE.kdl` untouched.
- For rules it extracts the archive into the store, exactly as a build would (so the next build is offline), reads `sindri-rule/src/protocol.zig` and prints the [rule protocol](#rule-protocol) the new rules speak. When this Sindri does not speak it or the rules declare none, it warns on stderr and says which side to update; it still writes the pin.
- For a plugin it loads the module, asks it for its capabilities and prints each with its protocol version (`  capabilities: sync protocol 3, store protocol 4`). For each capability whose version this Sindri does not speak, and when it offers none this Sindri knows, it warns on stderr (``warning: the new plugin "terraform" offers `sync` protocol 4; this Sindri speaks sync protocol 3: update Sindri before using it``); it still writes the pin.
- It rewrites only the two property values, `url=` and `sha256=`, in place: comments, spacing, line endings, property order and every other node stay byte for byte. Pinning what is already pinned writes nothing.
- `pin rules` leaves a [`rules_overlay`](#rule-overlay) alone. It warns for each `override` the new rules no longer have: `rules_overlay overrides 'x', but the new rules have no rule 'x'; loading fails until the override line is removed from WORKSPACE.kdl`.
- `--cwd` and `--ci` work as for `cache`.

## Action output

`sindri build` and `sindri run` print the stdout and stderr of every successful action that wrote any, as one block on stderr, whether the action ran or came from a cache. A cached action replays the output it recorded, as Bazel does, so compiler warnings show on every build, not only the first:

```text
From //pkg:lib#0 (cached):
src/lib.c:12:5: warning: unused variable 'n' [-Wunused-variable]
```

The block names the action (`//pkg:target#<n>`) and says `(cached)` for a hit; stdout comes first, then stderr. Each block is written whole, so the output of parallel actions never interleaves within one block. Actions with empty streams print nothing, and their streams are never read, so a warm build of quiet actions costs nothing extra. `--no-action-output` turns this off. The streams are kept in the action cache: the local one stores their digests (`src/cas/action_cache.zig`), the [remote cache](#remote-cache) uploads and fetches them with the outputs, and under [remote execution](#remote-execution-reapi-v2) they come from the `ActionResult`. A remote entry without them (written by an older Sindri, or by another client) is still a hit and prints nothing. The design is [decision 0100](../../docs/decisions/0100-sindri-action-output-replay.md).

Sindri reads both streams while the action runs and keeps up to 64 KiB of each in memory. Past that, the stream continues in a spool file in `.sindri/cas/tmp/` that is unlinked as soon as it is created, so it disappears when Sindri closes it or exits, on success, failure, timeout, Ctrl-C or SIGKILL alike. A successful action's spooled stream is copied into the CAS (a failed action's goes straight to its report), and the replay and the [failure report](#failed-actions) read it back in chunks: a noisy action costs disk, never memory, and nothing is capped or dropped. Most actions print far less than 64 KiB and never touch the disk. A stream over 64 KiB is replayed by copying it from the CAS while holding the output lock, so it still prints as one block. stdout and stderr come through separate pipes, so a block shows all of stdout, then all of stderr; how the two interleaved inside the action is not kept. Run targets that own the terminal (`sindri run`) are not captured. The design is [decision 0134](../../docs/decisions/0134-sindri-spool-action-streams.md).

Build rules write no per-action log: their actions' output is what this section prints ([decision 0126](../../docs/decisions/0126-typed-command-construction.md)).

## Progress

On a terminal, `build`, `run`, `test`, `sync` and `query` draw a live progress tree on stderr with Zig's `std.Progress`:

```text
[412/1500] sindri build: 38 cached, 1 failed
└─ execute
   ├─ //libs/zig/curl:test#0 12s
   ├─ //apps/sindri:sindri#0 3s
   └─ //libs/ts/foo:check#0 attempt 2/3 1s
```

The root counts finished actions out of all scheduled ones and names only the non-zero counts of cached, flaky (passed after a failed try) and failed actions. Below it is the current phase (`load`, `analysis`, `execute`, and `test` for `sindri test`'s run steps), and under `execute` one line per busy worker with the action, its attempt when it is retried, and its elapsed time from one second on. Nothing is drawn in the first 200 ms, so quick commands stay quiet.

[Action output](#action-output), warnings and everything else Sindri prints go through one writer that clears the tree first and lets it redraw below, so nothing interleaves with it; failure reports, the `sindri test` summary and the `built` lines print after the tree has gone. `sindri run` stops the tree before its first run target, which then owns the terminal.

Under `--remote-executor` the actions are grouped by stage instead, since most of a large remote build waits in a queue:

```text
[412/1500] sindri build: 340 queued, 8 executing remotely, 38 cached
└─ execute
   ├─ [3] cache check
   ├─ [12] uploading
   ├─ [340] queued
   └─ [8] executing
      ├─ //libs/zig/curl:test#0 12s (worker-7)
      └─ //apps/sindri:sindri#0 3s (worker-2)
```

`cache check` and `uploading` are Sindri's own action cache lookup and input upload; `queued` and `executing` are the REAPI stages the server streams back from `Execute` as they happen. Only executing actions get a line, with the time since they started executing and the worker when the server names it (`partial_execution_metadata`). NativeLink reports queued and executing but no worker. Nothing inside a remote action is visible, and `--remote-cache` alone runs actions locally, so they show as above.

The tree is off when stderr is not a terminal (or `TERM=dumb`), under `--ci`, with `--no-progress`, or when `SINDRI_NO_PROGRESS` is set to anything but empty or `0`; logs then stay plain and nothing extra runs. Workers only store atomics (`src/engine/progress.zig`); the scheduler's action events (`src/engine/events.zig`), remote stages included, also feed the [build event stream](#build-events). The design is [decision 0105](../../docs/decisions/0105-sindri-live-progress-tree.md); the remote stages are [decision 0107](../../docs/decisions/0107-sindri-remote-execution-stages.md).

While the tree is drawn, each action Sindri runs locally (including under `--remote-cache`) gets a `ZIG_PROGRESS` pipe, so `zig cc` and other tools built on `std.Progress` show their own tree under the action's line while they report:

```text
[3/7] sindri build
└─ execute
   └─ [4] //:zig-cc-runtime#0 27s
      ├─ [1/3] Linking
      ├─ [1] libubsan
      │   └─ [254] AST Lowering
      └─ [1] compiler_rt
```

The variable and the descriptor are added when the process is spawned, not to the action's environment, so they change neither the action key nor the cached output, and a cached action shows no subtree. bwrap sets the variable inside the Linux sandbox and passes the descriptor through; elsewhere the action starts through `/usr/bin/env ZIG_PROGRESS=<fd>`. Sindri relays the child's packets to the line and drops its subtree half a second after its last one. `zig build` of the pinned Zig reports only while it compiles its build runner and starts the runner without the pipe, so `zig_test` and `zig_compile` actions rarely show a subtree; `zig cc` under Cargo does. Bun, Cargo and other tools that do not speak the protocol show name and elapsed time only; there is no pipe under `--remote-executor` or without the tree. The protocol is internal to `std.Progress` of the pinned Zig, so subtrees are best-effort; `//apps/sindri:test` runs the toolchain's `zig` with a pipe and fails if its packets stop grafting. The hand-off is [decision 0111](../../docs/decisions/0111-sindri-zig-progress-pipe-handoff.md).

## Failed actions

When an action exits non-zero or runs past its [timeout](#timeouts), the build stops and Sindri prints a report for it: the action (`//pkg:target#<n>`, the target label and the action's index within the target), its command, its exit code or signal, and its stderr and stdout:

```text
error: action //pkg:bad#0 failed (exit code 3)
  command: /bin/sh -c 'cc -c main.c -o main.o'
  stderr:
    … 1520 bytes truncated; full output in the log below
    main.c:7:1: error: expected ';' after expression
  stdout: (empty)
  full output: /path/to/workspace/.sindri/logs/pkg+bad=0.log
```

Each stream shows its last 40 lines, capped at 8 KiB, read from the end of the stream without loading the rest. The complete report, with nothing truncated, is streamed to `.sindri/logs/<label>.log` in the workspace and overwritten when that action fails again. The file name encodes the label so that no two labels share one: a leading `//` is dropped and a leading `@` kept, `/`, `:` and `#` become `_`, `+` and `=`, lowercase letters, digits and `-` stay, and any other byte (uppercase letters, `_` and `.` included) becomes `%` and its two hex digits, so `//a:b_c#0` logs to `a+b%5Fc=0.log` ([decision 2026-12-07-sindri-injective-log-file-names](../../docs/decisions/2026-12-07-sindri-injective-log-file-names.md)). With `--ci`, where the runner usually discards `.sindri/`, the printed report includes both streams in full: it is streamed from that log file when Sindri prints the error, so it is never held in memory ([decision 2026-12-07-sindri-bound-run-step-and-ci-report-memory](../../docs/decisions/2026-12-07-sindri-bound-run-step-and-ci-report-memory.md)). Remote actions report the same way: Sindri uses the stdout/stderr bytes inlined in the REAPI `ActionResult`, or reads them from the CAS by digest. The report comes from `src/engine/failure_report.zig`: executors fill the `ExecuteRequest.failure` out-parameter, and the scheduler renders the first failure into the `Diagnostic`.

## Timeouts

Every action and run target has a wall-clock limit, 10 minutes unless WORKSPACE.kdl or the target says otherwise. When it passes, Sindri sends SIGTERM to the process and every process it started, SIGKILL 10 seconds later to whatever is left, and fails it. The grace period lets a wrapper print what it captured: the `zig_test` action script, which sends Zig's output to a log, exits through its EXIT trap on SIGTERM and prints the log. An action's failure is reported like any [failed action](#failed-actions), with the output it produced before it was killed:

```text
error: action //apps/web:test#0 failed (timed out after 10m; killed with its process group)
  command: ...
```

A run target fails with `error: run target //apps/sindri:test timed out after 10m and was killed`; its output is already on the terminal.

The limit comes from, in order: the target's own `timeout` child in BUILD.kdl, the `rule` entry for its rule in WORKSPACE.kdl's `timeout` block, then that block's default. Durations are a positive whole number of seconds, minutes or hours (`90s`, `10m`, `1h`), or `none` for no limit:

```kdl
// WORKSPACE.kdl
timeout "10m" {
    rule "bun_run" "none"
    rule "release_asset" "25m"
}

// BUILD.kdl
zig_test "test" {
    timeout "20m"
}
```

Like `tags`, `timeout` belongs to Sindri: rules never see it, and it is not part of the action key, so changing a limit re-runs nothing locally. A timed-out action is never written to the local action cache or uploaded to the remote cache.

Under `--remote-executor` the limit is sent to the worker as REAPI `Action.timeout` (omitted for `none`). That field is part of the remote action digest, so changing a limit re-executes the affected actions remotely once, and changing the WORKSPACE.kdl default re-executes every remote action once ([decision 0056](../../docs/decisions/0056-sindri-remote-action-timeout.md)). A worker that stops an action at its deadline (`DEADLINE_EXCEEDED`) fails it with the same report, showing the output the worker returned: `failed (timed out after 10m on the remote worker)`.

To reach the whole tree, Sindri starts each action and run target in its own process group and signals the group. Every action and every run step whose output Sindri captures (`sindri build`, `sindri test`) starts in a new session as well, limit or not, so it has no controlling terminal: it cannot open `/dev/tty` or push input into the developer's terminal ([decision](../../docs/decisions/2026-12-15-captured-actions-run-in-their-own-session.md)). Processes in their own group no longer get the terminal's Ctrl-C, so on SIGINT, SIGTERM or SIGHUP Sindri kills every running group before it exits. When Sindri dies without that handler running (SIGKILL, a crash), a lifeline process kills them: forked before the first such group starts, in its own session, it waits on a pipe whose write end only Sindri holds, and when the pipe closes it SIGKILLs every group still registered, with everything those groups started. A command that starts no action (`query`, a build that only hits the cache) never forks it ([decision 2026-12-16-lifeline-kills-captured-actions-when-sindri-dies](../../docs/decisions/2026-12-16-lifeline-kills-captured-actions-when-sindri-dies.md)). A run target whose stdin is a terminal stays in Sindri's group, so that it can read the terminal and gets Ctrl-C directly; at the limit only its own process is killed. The runner is `src/engine/process_group.zig`; the configuration is `src/loader/timeout.zig`.

## Execution constraint

Each action and run step carries where it may run: `any` execution platform, or only the `target` platform (`--os`/`--arch`, default the host), for actions that execute what they build or produce output for the machine they run on. A rule sets it per action and per run spec with the `exec` field of the [rule protocol](#rule-protocol); absent means `any`. A target overrides it for all its actions and its run step with a `runs_on` child in BUILD.kdl, which accepts `select` like any attribute:

```kdl
zig_test "test" {
    runs_on "target"
}
bun_compile "cli" {
    runs_on {
        select {
            os="macos" "target"
            default "any"
        }
    }
}
```

The resolved value is the target's `runs_on` if it has one, else the rule's `exec`, else `any`. Any other `runs_on` value, a repeated `runs_on` or a `runs_on=` property fails the load. Like `timeout`, `runs_on` belongs to Sindri: rules never see it, so it changes no rule memo key, and `sindri query --output=graph` shows it as `runs_on` on a target that sets it (query evaluates no rule, so it cannot show a rule's `exec`). The constraint decides placement, not output: it is part of no action key, local, remote-cache or REAPI, so changing it re-runs nothing. Every action still runs on the one executor of the build; a `target` action that cannot is [incompatible](#incompatible-actions). The design is [decision 0159](../../docs/decisions/0159-sindri-execution-platforms.md); the parsing is `src/loader/exec_constraint.zig`.

### Incompatible actions

A `target` action is incompatible when the build's [execution platform](#choosing-the-execution-platform) (the host locally; under `--remote-executor` the platform chosen from the `execution` block or `--remote-platform`) is not the target platform, and so is every action that depends on it. Under a remote executor that offers no platform (no block, no `--remote-platform`), every `target` action is incompatible. A local build whose target platform is the host (no `--os`/`--arch`, or ones naming the host) executes on the target platform, so the check is skipped there and costs nothing.

Run steps (`sindri run` targets and the run steps of `sindri test`, such as `smoke_test` and `release_asset`) always run on the host, locally or under `--remote-executor` (see [Worker contract](#worker-contract)). So for `run` and `test`, a `target` run step is incompatible when the target platform is not the host, whatever the executor, and so is every run step that depends on it: under `--remote-executor --os linux --arch aarch64` from a Mac, a smoke test of the Linux binary is refused instead of failing with exit 126 (`cannot execute binary file`). A run step with the default constraint, `any`, runs under any `--os`/`--arch`, as the native-build script's `sindri run --os --arch` on a runner of that platform does. `build` runs no run step, so it never refuses one; `check` runs its targets' run steps as `run` does. When the target platform is the host the check is skipped. The message names such targets apart from those with incompatible actions:

```text
error: 1 target whose run step must run on the target platform linux-aarch64, but run steps run on the host, macos-aarch64:
  //apps/regent:smoke-version (its run step needs linux-aarch64)
Nothing was run. Run steps always run on the host, so build for the host (no --os/--arch) to run them, or pass --skip-incompatible to skip these targets and what depends on them.
```

By default `build`, `run`, `check` and `test` fail at the end of analysis, before any action runs, however the targets were selected (named, wildcard, tag, `--provides`, `--affected`). One message lists every incompatible target, the platform it needs, the platforms offered and the fixes:

```text
error: 2 targets that must run on the target platform macos-aarch64, but this build executes on linux-x86_64 (offered: linux-x86_64, linux-aarch64):
  //a:native (needs macos-aarch64)
  //b:test (needs macos-aarch64)
Nothing was run. Choose a target platform the executor offers with --os/--arch, use an executor that offers macos-aarch64, or pass --skip-incompatible to skip these targets and what depends on them.
```

With `--skip-incompatible`, the incompatible actions and their dependents are skipped instead, named targets included, after a one-line `warning: --skip-incompatible: skipping ...` notice naming them. They are reported as incompatible, not failed, and the exit code is 0 when nothing else failed:

- `sindri build` prints `incompatible <label>` instead of `built <label>` for such a root, and `N incompatible` in the action counts.
- `sindri run` does not run a run target whose build or run step, or a runnable target it depends on, is incompatible. A serve target runs alone among the run targets that are not skipped.
- `sindri test` reports the test as `INCOMPATIBLE` (see [Running tests](#running-tests)); the [`--keep-going` summary](#keep-going) lists `build incompatible:` and `run incompatible:` lines.
- The [profile](#profiling) counts the incompatible actions in `actions_incompatible`; an incompatible run step is not an action and is not counted there.

An incompatible action never runs and never reads or writes any cache, local or remote; the actions of a target whose run step alone is incompatible still build. Selection (`query`, `--provides`, the test selection of `sindri test`) stays declaration-only: incompatibility is decided after analysis, from the resolved constraints of the actions and the analysed run specs. The check is `src/engine/execution_platform.zig` and `executeHermeticPhase` in `src/engine/pipeline.zig`.

## Remote cache

`sindri build --remote-cache=<url>` runs every action locally, reuses results that other machines uploaded, and uploads its own. Its server is Draupnir (`apps/draupnir`); any REAPI v2 action cache and CAS also works over native gRPC (NativeLink in `docker-compose.reapi.yml`, for instance). The design is [decision 0037](../../docs/decisions/0037-sindri-remote-cache-client.md); the wire contract is [decision 0027](../../docs/decisions/0027-draupnir-fan-out-limits.md).

```sh
export SINDRI_REMOTE_CACHE_TOKEN=...   # absent: read only
sindri build //... --remote-cache=https://cache.example.com --remote-cache-transport=grpc-web --remote-instance-name=main
```

| Flag or variable | Meaning |
|:--|:--|
| `--remote-cache=<url>`, `SINDRI_REMOTE_CACHE` | Cache endpoint. The flag wins; the variable is ignored when `--remote-executor` is given. |
| `--remote-cache-transport=grpc\|grpc-web`, `SINDRI_REMOTE_CACHE_TRANSPORT` | Wire framing, default `grpc`. `grpc` is native gRPC over HTTP/2 (prior knowledge on `http://`). `grpc-web` (`application/grpc-web+proto`) negotiates the HTTP version, so it also works over HTTP/1.1; use it for Draupnir. |
| `--remote-cache-max-upload=<size>` | Skip uploading any action with an output larger than this (binary `K`, `M` or `G` suffixes). Default: none for `grpc`, `95M` for `grpc-web` (the Workers request-body cap). |
| `--no-remote-cache-upload` | Read only, even with a token. |
| `--remote-instance-name=<name>`, `SINDRI_REMOTE_INSTANCE_NAME` | Sent with every request; Draupnir scopes action results by it, so a new name gives a clean action cache without re-uploading blobs. |
| `SINDRI_REMOTE_CACHE_TOKEN` | Bearer token (`authorization: Bearer`), never a flag and never logged. Uploads need it. Sent only over `https://`, or `http://` to a loopback host (`localhost`, `127.0.0.0/8`, `[::1]`); a token with any other `http://` endpoint is an error. A run step sees it only when its `pass_through_env` names it exactly; a pattern such as `SINDRI_*` or `*` never passes it. |

Each flag wins over its variable. Under `--remote-executor`, `SINDRI_REMOTE_CACHE`, `SINDRI_REMOTE_CACHE_TRANSPORT` and `SINDRI_REMOTE_INSTANCE_NAME` are ignored; otherwise an invalid `SINDRI_REMOTE_CACHE_TRANSPORT` fails the command. `--remote-cache` and `--remote-executor` are mutually exclusive. `sindri run` takes the same flags and uses the cache for the actions its target needs.

Per action:

1. The local action cache is checked first (unless `--ci`), then the remote one. Under `--ci` or a remote backend the local action cache is still read for an action this invocation already executed or fetched, for example in the nested build of a [label plugin](#stores-defined-by-targets), so one invocation never executes an action twice (`actions_repeated` in the [profile](#profiling)).
2. The remote key is the SHA-256 of a small blob holding a key version, the host os and arch, and the local action digest, so results never cross platforms. Bumping `cache_key_version` in `src/remote/caching_executor.zig` orphans every older entry.
3. On a remote hit every output is downloaded into `LocalCas` and digest-checked before the hit counts; it is then written to the local action cache, under the local key for the platform the cache's key names (always the host from the command line), so a hit made for another platform is never served to a host build. Non-empty stdout and stderr blobs are fetched in the same batch, or taken from the inline bytes of the `ActionResult`, for [replay](#action-output). A missing or corrupt blob, stream blobs included, a non-zero exit code or unexpected outputs make it a miss, and the action runs (and uploads again). An entry without stdout and stderr is a hit that prints nothing.
4. After a successful local run, with uploads on: upload the output blobs and the non-empty stdout and stderr blobs, then `UpdateActionResult` with their digests. A stream over the upload limit is left out of the result, which is still uploaded. To stay within Draupnir's 20 `FindMissingBlobs` calls per token in 10 s, an action whose outputs total over 64 KiB first asks `FindMissingBlobs` which blobs are missing, at most 16 times in any 10 s; smaller actions, and larger ones over that budget, upload every blob (decision 0070). Failed and timed-out actions are never uploaded, nor is an action with an output over the upload limit, one whose result references more than 500 distinct blobs (Draupnir's cap; stdout and stderr count), or one whose blob upload failed.

Compiled rules use the same cache during analysis, before any action runs ([Rule evaluation caches](#rule-evaluation-caches)).

Blobs up to 4 MiB go in `BatchUpdateBlobs`/`BatchReadBlobs` calls of at most 500 entries and 4 MiB (`grpc`, the default receive limit of NativeLink and grpc-go) or 16 MiB (`grpc-web`); the size limit counts the encoded message (each blob's digest and field tags included), as servers do, so a blob that no call can carry with its digest takes the large-blob path. `FindMissingBlobs` sends at most 500 digests per call. Larger blobs use `ByteStream` over `grpc`, and `PUT`/`GET <url>/blobs/sha256/<hex>` over `grpc-web`, streamed from and to files and hashed while downloading. A unary response, or one message of a stream, over 64 MiB fails the call with `ResponseTooLarge` naming the limit and the server, before it is buffered ([decision](../../docs/decisions/2026-12-15-sindri-grpc-responses-within-a-byte-limit.md)).

The cache never fails a build. A failed lookup, download or upload prints one warning per build (`warning: remote cache lookup failed (...); building locally`) and the action runs locally; when libcurl itself failed, the reason names the CURLcode and libcurl's error text (`CurlPerformFailed: curl 35, <text>`), which never includes the token or another request header; after three consecutive failures the cache is off for the rest of the build. Each call times out after 2 minutes (10 s to connect). HTTP blob transfers have no total deadline, so large blobs survive slow links; they give up when slower than 1 KiB/s for 30 s. A permission-denied upload (a read-only token) turns uploads off for the rest of the build, with one warning. A rate-limited call (`RESOURCE_EXHAUSTED` or HTTP `429`) is not a failure: it pauses the cache for 10 s (Draupnir's `retry-after`), during which lookups miss and uploads are skipped, and warns once. Draupnir refuses requests without a token, so there a tokenless build warns once and builds locally; "read only without a token" holds for servers that allow anonymous reads.

`SINDRI_PROFILE` reports the [remote counters](#profiling) `remote_cache_hits`, `remote_cache_uploads`, `remote_blobs_downloaded` and `remote_blobs_uploaded`.

### Limits

- `ByteStream` over `grpc` holds whole blobs in memory; #264 streams it as the HTTP blob path does.
- Results are not shared with a remote-execution cluster: those key on real REAPI `Action` digests.

### Tests

`src/remote/cache_e2e_test.zig` runs builds against an in-process cache (cold build, wipe `.sindri/`, warm rebuild with zero executions; missing and corrupt blobs; a failing cache; read only; platform keys; the gRPC-web HTTP blob path and upload limits). Its gated live test runs against NativeLink (for Draupnir, see [Against a local Draupnir](#against-a-local-draupnir)). `//apps/sindri:test` is a cached action that sees no host variables, so the gated tests report `skip` there and are never cached as passes; arguments after `--` run the tests in the workspace, uncached, with the variable:

```sh
docker compose -f apps/sindri/docker-compose.reapi.yml up -d
SINDRI_TEST_REMOTE_CACHE=http://127.0.0.1:50051 ./sindri run //apps/sindri:test -- -Dtest-filter=gated
```

## Execution platforms

`WORKSPACE.kdl` can declare the platforms the remote executor offers, in order of preference, each with the REAPI platform properties that make the scheduler pick a matching worker (the design is in #846):

```kdl
execution {
    platform os="linux" arch="x86_64" {
        property "OSFamily" "linux"
        property "ISA" "x86-64"
    }
    platform os="linux" arch="aarch64" {
        property "OSFamily" "linux"
        property "ISA" "aarch64"
    }
}
```

- `os` and `arch` are Zig's builtin names (`linux` / `macos`, `x86_64` / `aarch64`), the vocabulary of `select`, `toolchain` platforms and `--os`/`--arch`. An unknown name fails the load, naming it, and an os/arch pair appears at most once.
- Property names are scheduler-specific (these are NativeLink's), so they are configuration. Each `property` takes a non-empty name and a string value; a name appears at most once per platform. A platform may have no properties.
- There is at most one `execution` block, and it declares at least one platform. Any other child (of the block or of a platform) fails the load, naming the node.
- The local host is never declared: local execution always runs on it. The remote endpoint stays a flag (`--remote-executor`).

A remote action is sent the chosen platform's properties ([Platform properties](#worker-contract)). This repository's `WORKSPACE.kdl` declares the two platforms above. `WORKSPACE.kdl` is a [global input](#affected-targets) compared structurally, so editing the block marks every target affected; it also changes every remote action digest, so the next remote build misses the executor's action cache for every action. Local action keys and remote-cache keys do not change.

### Choosing the execution platform

A build has one execution platform, chosen once at analysis from the platforms its executor offers and the target platform (`--os`/`--arch`, default the host). The choice is static: nothing is probed, nothing depends on load, and there is no fallback to local execution.

| Executor | Offered | Chosen |
|:--|:--|:--|
| local | the host | the host |
| `--remote-executor`, `execution` block | the block's platforms, in order | the target platform if offered, else the first declared |
| `--remote-executor`, block and `--remote-platform` | the block's entry the flag names (none: an error listing the block) | that entry |
| `--remote-executor`, `--remote-platform`, no block | the flag's platform, with no properties | that platform |
| `--remote-executor` alone | nothing | none: an action that requests a toolchain fails, and every `target` action is [incompatible](#incompatible-actions) |

Without a block, `--remote-platform` behaves as before: nothing routes by architecture, so the executor must have only workers of that platform. Toolchains resolve for the chosen platform, and a missing pin fails with `ToolchainUnavailableForPlatform`, naming it; Sindri never tries the next offered platform. All of a build's actions are meant for one platform's workers, so a second pool of another architecture stays idle for that build. Remote actions are sent the chosen platform's properties, so the scheduler routes them to its workers. The [profile](#profiling) of a build reports the choice as `execution_platform`. The selection is `src/engine/execution_platform.zig`; the design is [decision 0159](../../docs/decisions/0159-sindri-execution-platforms.md).

## Remote Execution (REAPI v2)

Outputs stay remote (Build Without the Bytes), but a successful action's non-empty stdout and stderr are stored in `LocalCas` from the inline bytes of its `ActionResult` or downloaded by digest, executed or cached, so they [print](#action-output) like local ones; a stream that cannot be fetched prints nothing and does not fail the action.

Outputs are fetched in batches. With `--download-outputs=toplevel` (the default), the root outputs missing from `sindri-out/` that fit a `BatchReadBlobs` call are read together, at most 500 and 4 MiB (16 MiB over `grpc-web`) per call, into `LocalCas` and copied from there. Larger ones stream straight to their file. `--download-outputs=all` reads every output into `LocalCas` the same way, and `sindri run` fetches the files of its run tree the same way before it runs.

An action whose [execution constraint](#execution-constraint) is `target` runs remotely only when the [chosen execution platform](#choosing-the-execution-platform) is the target platform (`--os`/`--arch`, default the host). Otherwise it is [incompatible](#incompatible-actions): the build fails at analysis, or skips it with `--skip-incompatible`. So a Mac building against a Linux-only executor passes `--os linux --arch …`, or skips its native tests.

Inputs are uploaded once per run. An action asks `FindMissingBlobs` only about blobs the run has not yet found in, or put in, the remote CAS. It claims the missing ones 16 MiB at a time, and a blob another action has claimed is waited for, not sent again, so concurrent actions that share a toolchain split its upload between them. When `Execute` fails with `FAILED_PRECONDITION` or `NOT_FOUND`, Sindri asks `FindMissingBlobs` about all of the action's blobs again. If some are missing (the server evicted them after the upload), or another action has meanwhile confirmed an eviction and uploaded its blobs again, the missing blobs are uploaded and the action is submitted again, at most twice. Otherwise the failure stands, with the server's status and message.

A local NativeLink cluster (CAS + Scheduler + Worker; NativeLink 0.7.0 on Debian, so actions have a shell) is provided in `docker-compose.reapi.yml` for end-to-end testing against a live REAPI v2 server:

```sh
docker compose -f apps/sindri/docker-compose.reapi.yml up -d --build
SINDRI_REMOTE_EXECUTOR=http://127.0.0.1:50051 ./sindri run //apps/sindri:test -- -Dtest-filter=gated
```

That cluster's worker image installs the [worker contract](#worker-contract)'s host tools on `debian:bookworm-slim` (running it natively on arm64 with a disk-backed CAS is #754). The gated tests need none of them. Its `nativelink-config.json` matches `OSFamily`, `ISA` and `sindri-worker-contract` `exact`, and its one worker advertises `OSFamily=linux`, `ISA=x86-64` and `sindri-worker-contract=1`; one gated test checks that an action asking for another `ISA` is not run. Build against it with `--remote-executor=http://127.0.0.1:50051 --remote-platform=linux-x86_64`.

### Worker contract

A remote action sees only its input root and what the worker's image ships. Locally, Linux actions see the host's `/usr`, `/bin`, `/lib`, `/lib64` and `/etc/alternatives` read-only through bwrap (plus a private `/tmp`, `/proc` and `/dev`), and macOS actions see the whole host ([Network](#network)). So a host tool that works locally can be missing on a worker. A worker that runs this repository's actions provides the following ([decision 0145](../../docs/decisions/0145-sindri-reapi-worker-contract.md)).

**System.** Linux with glibc, on the os/arch of the [execution platform](#choosing-the-execution-platform). The Bun and Rust toolchain binaries are linked against glibc, so a musl image (Alpine) cannot run them. Actions run in the worker's work directory and may write `/tmp`. They may run as root, as NativeLink's container does: a test that needs a permission error must skip under root, as `libs/ts/regent`'s registry tests do (#768 and #769 track two that do not). No `bwrap` is needed; Sindri's own sandbox tests fall back without it.

**Host tools.** Rules set `PATH=/usr/bin:/bin` (plus the requested toolchains' directories), so each tool must be in `/usr/bin` or `/bin`, not `/usr/local/bin`. On `debian:bookworm-slim`, everything but the last five rows below is in the base image; the image adds `git xz-utils curl ca-certificates procps`.

| Tool | Needed by |
|:--|:--|
| `/bin/sh` | Every action of more than one plain command runs as `/bin/sh -c` (`sindri-rule`'s `action.render`); `genrule` and `concat_files` commands; the launcher of every remote action that requests a toolchain ([decision 0146](../../docs/decisions/0146-sindri-remote-toolchain-launcher.md)). |
| `/bin/bash` | The `sindri-rustc` `RUSTC_WRAPPER` that every Cargo-driven Rust action runs (dash drops the `CARGO_BIN_EXE_*` variables of binaries with a `-` in their name); the bash scripts of `infra/aws/instance` and `apps/github-runners` tests. |
| `/usr/bin/env` | `#!/usr/bin/env bun` scripts that tests run; the remote launcher, for an action `env` name that is not a shell name. |
| coreutils, `sed`, `grep`, `awk`, `find`, `xargs` | The rule preludes (`mktemp`, `mkdir`, `cp`, `ln`, `chmod`, `date`, `touch`, `sort`, `comm`, `wc` in the Rust and Zig rules) and scripts the build-rules tests run (`release_asset`, `smoke_test`: `od`, `sha256sum`, `sed`, `awk`). |
| `tar` with `gzip` | `sindri-rule`'s `untar` and `tar` steps; `npm_package`'s check (`tar -tzf`). |
| `xz` | `zig_cache` and `rust_deps` write `.tar.xz` archives (`tar -cJf`), and every `zig_test`, `zig_install` and Rust action with crate dependencies unpacks one (`tar -xJf`); `//:test-build-rules` (`zig.test.mjs`). |
| CA certificates (`/etc/ssl/certs/ca-certificates.crt`), DNS | Actions with `requires-network`: `//libs/zig/curl:zig-cache` fetches its `build.zig.zon` tarballs over HTTPS (without them it fails with `TlsInitializationFailed`, and every `zig_test` and `zig_install` is skipped). |
| `git` | Tests that make throwaway repositories: `//libs/ts/regent:test`, `//apps/regent:test`, `//:test-build-rules` (`buf_breaking`), `//:test-scripts` (`validate.test.ts`), `//apps/sindri:test` (`cas/fetch.zig`, `engine/selection.zig`), `//apps/brokkr:test`. |
| `curl` | `//:test-scripts`: the `./sindri` launcher tests run the launcher, which downloads with `curl`. |
| `ps` (procps) | `//apps/regent:test` (the listener's pid check reads a process's command line) and `//apps/sindri:test` (`engine/process_group.zig`'s zombie check). |

Two tests skip, rather than fail, without a host tool. `scripts/validate.test.ts` needs `flock` (util-linux, in the base image). `libs/ts/protoc-gen-rex-lua`'s Lua spec needs `luajit` or `lua5.1`, which is not part of the contract: it should become a declared toolchain (#770).

No action uses a host C compiler, linker or archiver: Cargo and Zig link with the `zig` toolchain (`zig cc`, `zig ar`). Zig fetches only https tarballs (no `git+https` dependencies) and unpacks them itself. Run steps (`sindri run` targets, and the run steps of `buf_breaking`, `release_asset`, `smoke_test`, `zig_fmt_check`, `roc_check` and the like) always run on the host, never on a worker, so their tools (`gh`, `shasum`) are not part of the contract. `//:test-build-rules` does run some rendered run-step scripts in its own action, such as `buf_breaking`'s `git archive`; the rows above cover those.

**`requires-network`.** An action with `requires-network=true` must reach the internet over HTTPS (DNS, outbound TLS, and the CA bundle above). Sindri cannot cut the network off for the other actions remotely, as bwrap's `--unshare-net` does locally; a worker should run them without the network, but nothing checks that it does, so an action that downloads without the property can pass remotely and fail on a Linux host.

**Platform properties.** A remote action is sent the properties of the build's [execution platform](#choosing-the-execution-platform), from the `WORKSPACE.kdl` `execution` block, merged with its own (`requires-network`, which rules set), sorted by name, in both `Command.platform` and `Action.platform`. The platform's list is built once per build; local actions never see it. An action that sets a property the platform also sets, with a different value, fails at analysis, naming the target and the property; with the same value it is sent once. `--remote-platform` without a block sends no platform properties, only the action's own, as before. The properties are part of the REAPI action digest, so platforms with different properties never share a remote action-cache entry (two with the same properties, or none, can), and adding the block, or editing the chosen platform's properties, makes every action miss that cache once. Local action keys and [remote-cache](#remote-cache) keys do not include them.

A scheduler must accept every property sent and match the platform's on the worker. In NativeLink 0.7.0 that means listing each in the scheduler's `supported_platform_properties` (an unlisted one fails matching with `Unknown platform property`, and the action stays queued): `"exact"` for `OSFamily` and `ISA`, with the worker advertising the same strings (case-sensitive) under `platform_properties` (`"ISA": {"values": ["x86-64"]}`). `"priority"` does not restrict which worker runs an action; it only requires the worker to declare the key, so the dev cluster lists `requires-network` that way, its worker having the network (newer NativeLink also has `"ignore"`). NativeLink queues an action no worker matches until the client gives up; it does not fail it. `container-image` is not sent.

**`sindri-worker-contract`.** Every platform of this repository's `execution` block sets `property "sindri-worker-contract" "<version>"`, so every remote action asks for a worker that meets this contract, and a scheduler that matches it `exact` sends actions only to workers that advertise that version ([decision 0209](../../docs/decisions/0209-sindri-worker-contract-property.md)). The version is a whole number, bumped by one whenever the contract grows (a new host tool or system requirement above), in the same change that adds the requirement. A worker advertises every version it meets. Bumping it changes every REAPI action digest once, as any edit to the `execution` block does; local action keys and remote-cache keys do not move. `scripts/worker-contract.test.ts` (`//:test-worker-contract`) checks that every platform sets the same value, that it is the last row below, and that the dev cluster's `nativelink-config.json` matches it `exact` and its worker advertises it.

| Value | Contract |
|:--|:--|
| `1` | The system and host tools above as of #767: glibc Linux, `/bin/sh`, `/bin/bash`, `/usr/bin/env`, coreutils, `sed`, `grep`, `awk`, `find`, `xargs`, `tar` with `gzip`, `xz`, CA certificates and DNS, `git`, `curl`, `ps`. |

**Toolchain trees.** Toolchains arrive in the input root under `_toolchains/<name>` and cannot contain symlinks ([Limits](#limits)). The engine's launcher puts them on `PATH` and in `SINDRI_TOOLCHAIN_<NAME>` by absolute paths under the worker's exec root ([Remote execution](#remote-execution)).

### TLS

`https://` endpoints, and `https://` downloads of archives, Bun tarballs and crates, are verified against the system CA bundle. libcurl's TLS backend (Mbed TLS, linked statically) has no built-in trust store, so Sindri passes libcurl the file named by `SSL_CERT_FILE`, else the first that exists of `/etc/ssl/certs/ca-certificates.crt` (Debian, Ubuntu, Arch), `/etc/pki/tls/certs/ca-bundle.crt` (Fedora, RHEL), `/etc/ssl/ca-bundle.pem` (openSUSE), `/etc/pki/tls/cacert.pem`, `/etc/pki/ca-trust/extracted/pem/tls-ca-bundle.pem` and `/etc/ssl/cert.pem` (macOS, Alpine). On macOS that file holds the system roots only; a root added to the keychain (a corporate proxy, say) needs `SSL_CERT_FILE`.

### Against a local Draupnir

Draupnir, the remote cache this repository's CI uses, is a Cloudflare Worker on R2 that speaks gRPC-web. Its source, its local Miniflare setup and its end-to-end test with Sindri live in hoddmimir, not here. Pointed at a local Draupnir, a build passes `--remote-cache=http://localhost:8787 --remote-cache-transport=grpc-web` and a token in `SINDRI_REMOTE_CACHE_TOKEN`. With a read-only token the build reads the cache and its first upload is refused (one warning, then no uploads for the rest of the build).

## Verification

```sh
zig build test
```
