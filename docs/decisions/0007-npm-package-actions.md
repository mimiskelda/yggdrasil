# 0007. npm archives: a pack action, a separate validation action, and publish from the validated archive

- Status: Accepted
- Date: 2026-11-28

## Context

#42 moves `npm_package` from a run target to a hermetic, cached action, adds a validation action that reuses `scripts/npm-package-checks.js`, and makes `npm_publish` depend on the validated archive. Dependencies are installed as in [decision 0003](0003-bun-actions-network-install.md). Rules are pure and must declare action outputs up front, but `bun pm pack` names the archive after the version in `package.json`, which a rule cannot read.

## Decision

- `npm_package` declares two actions. The pack action installs, builds and packs into `dist/<package dir>/<scope>-<name>.tgz` (the version-free name of `bun pm pack`'s file). The validation action runs `scripts/npm-package-checks.js` on that archive offline.
- The checks script is its own target, `//:npm-package-checks`, a required dep of every `npm_package`. Only the validation action reads it, so a change to the checks revalidates every archive without repacking.
- `DefaultInfo.files` of `npm_package` is the archive plus both logs. `NpmPackageInfo` names the archive. `npm_publish` depends on the `npm_package` target and uploads that archive from its run directory without rebuilding.
- `scripts/npm-publish.js` still runs the same checks before uploading, because it can be pointed at any archive.
- Read-only sandbox inputs are replaced by writable copies before `bun pm pack`, which keeps file modes. Otherwise `package.json` in the archive is read-only and `--version` cannot rewrite it.

## Alternatives rejected

- A separate validation rule and target per package: one more target in 13 `BUILD.kdl` files, with nothing gained over a second action in the same rule.
- Adding the checks script to `//:bun-workspace`: every Bun action in the repository would rerun when the checks change.
- Keeping the version in the archive name: the rule would need to read `package.json`, which a pure rule cannot do.

## Consequences

- An `npm_package` target lists every file the archive ships beyond its `ts_library` and build output in `srcs` (today `README.md`). A missing input is dropped from the archive without an error, so check the file list when a package starts shipping a new kind of file.
- A cache miss on the pack action downloads dependencies (0003).

## Links

- Issue #42, parent #35; PR #117
- [`libs/roc/build-rules/README.md`](../../libs/roc/build-rules/README.md)
