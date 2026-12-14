# Go sync keeps the srcs of embedding and hand-written targets in line

- Status: Accepted
- Date: 2026-12-14

## Context

`plugin-go` sync saw only `.go` files, so it could not list the files a `//go:embed` pattern names. For a target whose files embed something it wrote the patterns as globs (`p` and `p/**`) when it created the target and from then on returned no `files`, so Sindri left that target's `srcs` alone. A Go target that sync did not create, such as hoddmimir's `go_binary "native"` (the same package as the binary sync derives, with `goos`/`goarch`), was never returned at all. In hoddmimir (HM-366, HM-192) a new `.go` file in `apps/regent/cmd/regent`, which embeds `version.json`, had to be added to `regent`, `test`, `vet` and `native` by hand, and `sindri sync --check` stayed green when one was missing; only the build failed.

## Decision

- **A sync plugin can ask for paths.** The sync declaration takes an optional `paths`, globs of files whose paths but not contents the plugin needs. The resolve request then carries `paths`: every file in the plugin's `include`/`exclude` that matches, with the ignore rules `files` follows. Sindri already lists those files to pick the `files` it reads, so the listing costs nothing. The field is additive within sync protocol 3: a plugin that does not declare it gets no `paths`, and an older Sindri ignores the declaration and sends none.
- **plugin-go resolves `//go:embed` as Go does** (`src/embed.zig`): `path.Match` per path element against files and directories, a directory's files without names starting with `.` or `_` unless `all:`, and nothing below a nested `go.mod`. Every library, binary, test and vet target then returns `files` (its `.go` files plus what its files embed), so Sindri keeps its `srcs` in line like any other target: it adds a missing `.go` or embedded file, removes a stale entry, keeps a glob that still matches and anything marked `(keep)`. A pattern that names a file becomes a literal, one that matches through a directory `p/**`, and one with `*` the glob itself.
- **plugin-go maintains every Go target of a package.** It reads the package's `BUILD.kdl`, and a `go_library`, `go_binary`, `go_test`, `go_vet`, `go_fmt` or `go_fmt_check` target under a name sync does not derive gets the `srcs` and `deps` of its rule's own target (never `provides`). `(keep)` on the target keeps sync out of it, as before; a skipped rule's targets are left alone.
- **Without a listing** (an older Sindri) plugin-go keeps the old behaviour for embedding targets, so a new plugin with an old Sindri never drops an embedded file from `srcs`.

Measured on a workspace shaped like hoddmimir's `cmd/regent` (`main.go` embedding `version.json`, a synced target plus a hand-written `go_binary "native"`), after adding `stale.go` and running `sync`, with `stale.go` then deleted from the binary, vet and `native` targets: `sindri sync --check` exits 0 with `origin/main`'s Sindri and plugin, and 1 with this change, naming each target (`//cmd/tool:native: + src stale.go`). `//libs/zig/plugin-go:sync-test` holds the same case end to end; it fails on `origin/main`.

## Alternatives rejected

- **Declare every file as a sync input (`**`):** Sindri would read and send every file's contents, and a binary file fails sync.
- **A target field of globs Sindri expands itself** (the plugin names `p` and `p/**`, Sindri adds the matching workspace files to `files`): Sindri would apply its own glob rules, not Go's, so hidden files, `all:` and nested modules would come out wrong, and a created target would get a glob that matches nothing. The path listing keeps Go's rules in the plugin.
- **A second resolve round in which the plugin asks for the names under given directories:** exact, but a new request kind for no gain over one listing Sindri already has.
- **Make `sync --check` only flag a package `.go` file missing from such targets:** the file would still be added by hand, and embedded files would stay unchecked.
- **Bump sync protocol to 4:** every plugin pin (Go, Rust, TypeScript, Terraform) would have to move with Sindri, for one optional field.
- **Maintain only the targets sync creates, and tell users to mark the others `(keep)`:** that is today's behaviour, which is the bug.

## Consequences

- A hand-written Go target with a deliberate subset of files (an integration test over some `_test.go` files) must now be marked `(keep)`, or sync widens it to the package.
- Existing embed globs stay while they match a file: Sindri's `p/**` also matches `p`, so the `glob "version.json" "version.json/**"` sync used to write is kept as it is.
- hoddmimir picks this up by pinning the new Sindri and `plugin-go` and running `./sindri sync`, which adds the missing deps and files to its `native` targets.

## Links

- HM-366, HM-192
- [Sindri README, Writing a sync plugin](../../apps/sindri/README.md#writing-a-sync-plugin)
- [plugin-go README, Sync](../../libs/zig/plugin-go/README.md#sync)
