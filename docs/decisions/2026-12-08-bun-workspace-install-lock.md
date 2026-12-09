# Bun run steps install the workspace under a file lock

- Status: Accepted
- Date: 2026-12-08

## Context

Sindri 5.0.0 runs run steps concurrently in the scheduler ([2026-12-08-sindri-run-steps-in-the-scheduler](2026-12-08-sindri-run-steps-in-the-scheduler.md)); a run step that writes shared workspace state must name a lock. Every Bun run target in build-rules 7.0.0 (`bun_run`, `bun_fmt`, `bun_install`, `buf_generate`, a `hermetic #false` `bun_test`, the replay of a cached Bun target given `--` arguments) runs `bun install --frozen-lockfile` in the workspace before its command, and names no lock. Only the `WorkspaceInfo` checks hold the built-in `workspace` lock. On a fresh checkout with no `node_modules` (hoddmimir's CI after its bump to Sindri 5.0.0, hoddmimir issue 1136), about 30 installs started at once, one deleted another's package directory and a postinstall failed. The owner's rule: Sindri parallelizes everything that can be parallelized, so only the install may be serialized, never the commands after it. Sindri stays generic, and the fix should ship as a rules release that Sindri 5.0.0 loads.

## Decision

The install step runs `bun "$SINDRI_TOOLCHAIN_RULE_SCRIPTS"/workspace-lock.ts bun install --frozen-lockfile`. The script takes an exclusive `flock(2)` (through `bun:ffi`) on `${XDG_CACHE_HOME:-~/.cache}/sindri/workspace-locks/<hash of the workspace root>.lock` (a private directory, not the shared temp directory, where another user could hold or block the file), runs the install, forwards signals to it and exits with its status; the kernel releases the lock when the process exits, however it exits, so no stale lock is left. The install is serialized, per workspace and across Sindri processes, and the commands after it run in parallel. Every install after the first finds `node_modules` current and is a fast no-op. Where Bun cannot load `flock`, the script warns and installs without the lock. The run specs request the `rule_scripts` mount. Rules only; no engine or protocol change.

The same review found one other unlocked write of shared state before a command: `terraform_plan`, `terraform_apply` and `terraform_destroy` run `init` in the module directory, writing `.terraform/` and the lock file. Their run steps now name the Sindri lock `terraform:<module dir>` (`sr.target.RunTarget` gained `locks`). It holds for the whole step, which serializes only targets of the same module: their commands share that module's state anyway. Cargo runs only in sandboxed actions; the other replays (`copy_to_workspace`) write only the target's own outputs.

## Alternatives rejected

- A Sindri lock (`RunSpec.locks`, say `bun-install`) on every Bun run step: the lock holds for the whole step, so every Bun test and command would run one at a time.
- The install as its own locked run step that Bun targets depend on (`bun_install "install"` with a lock, a runnable dependency that runs once per invocation): rules cannot add deps, so every consumer would have to add it to every Bun target, and a target without it would still race. It also changes nothing for the cached targets' replays.
- A lock scoped to part of a run step, or an engine-run setup step: a new generic engine capability and a protocol change, for what a rules release can do with Sindri 5.0.0.
- A `mkdir` or `O_EXCL` lock file: a step killed mid-install (a timeout's process-group kill) leaves it behind, and stale-lock recovery by pid is racy. `flock(1)` is missing on macOS; Perl's `flock` adds a host dependency Bun's FFI does not.
- A lock file in the workspace (`node_modules/`, the root): it pollutes the tree, and `node_modules` is what the install rewrites. `.sindri/` is not always in the workspace (`SINDRI_CACHE_DIR`), and run steps are not told where it is.

## Consequences

- Concurrent installs in one workspace wait for each other while holding a `-j` slot; after the first, each is a short no-op.
- Bun run specs request `rule_scripts` in addition to their toolchains; the parity goldens changed with them.
- `consumer.test.ts` runs four `hermetic #false` `bun_test` targets with `-j 4` on a workspace without `node_modules` whose postinstall fails when two installs overlap; it fails on build-rules 7.0.0 and checks that the four tests overlap in time.

## Links

- `libs/zig/build-rules/scripts/workspace-lock.ts`, `libs/zig/sindri-rule/src/bun.zig`, `libs/zig/sindri-rule/src/terraform.zig`
- `apps/sindri/README.md`, "What runs concurrently"
