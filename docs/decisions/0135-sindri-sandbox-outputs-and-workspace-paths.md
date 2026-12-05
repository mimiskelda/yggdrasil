# 0135. Sindri ingests no output from outside an action's sandbox, and rejects unsafe `WORKSPACE.kdl` paths and names at load

- Status: Accepted
- Date: 2026-12-02

## Context

The owner's audit of `apps/sindri` (#663) found four ways a value could escape the place it belongs:

- On macOS and on Linux without `bwrap`, an action runs in a temp-dir sandbox on the host filesystem. A declared output that is a symlink (or sits under a symlinked directory) to a host file was followed, and the host file was stored in the CAS, cached and copied to `sindri-out/`.
- A toolchain `path` became a `PATH` entry unchecked for `:`, so `path "bin:/tmp/evil"` put a host directory on every action's `PATH`. `\` and NUL were not rejected either.
- `http_archive` names went unchecked into `.sindri/tools/<name>-<sha12>`, so `../` in a name extracted outside `.sindri/tools`.
- Mounting only stores without `path` dirs (`bun_packages`, `cargo_crates`) produced `PATH=":<old>"`, whose empty first entry searches the current directory.

## Decision

- A declared output is resolved with `realpath` after the action exits. It is accepted only when the resolved path lies inside the sandbox; the file is then read through that in-sandbox path. Anything else fails the action with `OutputEscapesSandbox` and a message naming the output and where it points. A symlink inside the sandbox (a tool writing a relative link within its own output tree) is followed as before.
- `WORKSPACE.kdl` values are checked at load, with a message naming the offending value: a toolchain `path` and a `bun_packages`/`cargo_crates` `lockfile` must be `.` or relative without empty, `.` or `..` components, `:`, `\` or NUL; an `http_archive` or `git_repo` name must be one component of `[A-Za-z0-9_.-]` not starting with `.` or `-`; a `git_repo` `url` or `rev` must not start with `-` (both reach `git` as positional arguments).
- `PATH` is changed only when a mounted toolchain contributes a directory.

## Alternatives rejected

- Refusing every symlinked output: legitimate rules write relative links within their own outputs, and in-sandbox links cost nothing to keep.
- Storing the symlink itself as an output (REAPI `output_symlinks`): no rule needs it today and it changes the action result format.
- Opening outputs with `O_NOFOLLOW`: covers only the last component; a symlinked parent directory still escapes.
- Denylisting only `/`, `..` and NUL in external names: an allowlist also covers `\`, `:` and option-like names, and no existing name falls outside it.

## Consequences

- One `realpath` per declared output after a local execution (none on a cache hit).
- The check runs after the action has exited. A background process the action left running could still swap a path between the check and the read; closing that needs reading through the resolved descriptor, not a path.
- A workspace that relied on such paths or names no longer loads; this repository's `WORKSPACE.kdl` and the test fixtures load unchanged.

## Links

- #663 (audit findings 1.10 to 1.13)
- `apps/sindri/src/engine/executor.zig`, `apps/sindri/src/loader/workspace.zig`, `apps/sindri/src/engine/toolchains.zig`
