# 0137. A `RunToStderr` step sends a command's stdout to the run step's stderr

- Status: Accepted
- Date: 2026-12-02

## Context

[0126](0126-typed-command-construction.md) builds rule commands from typed arguments and a closed list of named `Action` steps. Migrating the Bun rules (#635) found one shell idiom that no step expresses. The Bun run targets run `bun install --frozen-lockfile >&2` before their command, and with `package_name` `bun run --filter '<pkg>^...' --if-present build >&2`. PR #653 sends Bun's own output to stderr so that a run step's stdout carries only the program's: `sindri run //apps/heimdall:dev -- render map/shape.json --format svg > out.svg` must write a clean file. `RunTo(cmd, dest)` writes stdout to a file named by an argument, not to an existing descriptor.

## Decision

`Action.Step` gains one step, `RunToStderr(Cmd)`. It runs the command with its stdout duplicated onto the existing stderr, rendered as `<command> >&2` (in a subshell when the command has a working directory). `Bun.workspace_install` and the `package_name` dependency build use it. It is not a general descriptor-redirection API, and no other step changes.

## Alternatives rejected

- `RunTo(cmd, Lit("/dev/stderr"))`, with no API change: `>/dev/stderr` opens the file again instead of duplicating descriptor 2. On Linux that truncates a file stderr was redirected to (`sindri run x 2>log` loses what Sindri wrote there first), and it fails when stderr is a socket.
- `Script(["bun install --frozen-lockfile >&2"], [])`, with no API change: a `Script` step keeps the shell, so the script no longer `exec`s its last command. Every Bun run target (dev servers, deploys) would run its program as a child of `/bin/sh` instead of in its place, which changes signal delivery and the exit status seen on a signal.

## Consequences

- The Bun run targets keep PR #653's clean stdout and still `exec` their command.
- 0126's Step list is no longer closed at sixteen steps; a further step needs its own record, as this one does.

## Links

- Issue #635; PR #653; [0126](0126-typed-command-construction.md).
- `libs/roc/build-rules/platform/Action.roc`, `platform/Bun.roc`.
