# Sandboxed actions on NixOS hosts take the system profile as their base system

- Status: Accepted
- Date: 2026-12-21

## Context

Sindri's local executor (`apps/sindri/src/engine/executor.zig`) assumed an FHS host. It looked for `bwrap` only at `/usr/bin`, `/bin` and `/usr/local/bin`, bound `/usr`, `/bin` and `/lib` into every sandbox, and actions run with the `PATH=/usr/bin:/bin` that the rule SDK (`libs/zig/sindri-rule/src/action.zig`) puts in their environment. On NixOS `/usr/bin` holds only `env`, `/bin` only `sh`, there is no `/lib`, and the tools live under `/nix/store`, linked from `/run/current-system/sw/bin`. So `bwrap` was not found, and actions in the unsandboxed fallback failed on the first `mkdir` (HM-564).

## Decision

- Sindri decides each bind from what the host's paths provide, once per process beside the `bwrap` probe, not from the distribution or an empty directory:
  - Base tools: when `/nix/store` exists and the system profile's `/run/current-system/sw/bin` provides `sh`, `mkdir`, `cat`, `cp`, `rm` and `tar`, the sandbox binds that directory at both `/usr/bin` and `/bin`, so the actions' `PATH=/usr/bin:/bin` and `#!/bin/bash` shebangs work unchanged. Otherwise it binds the host's `/usr` and `/bin` as before. The profile wins even when `/usr/bin` holds links of its own: dev's stopgap (HM-567) puts 55 tools there but not, for example, `mkfifo` or `yes`, which Sindri's own tests use, and actions should see the same tools before and after it is removed.
  - `/lib` is bound only when it exists. `/nix/store` and `/run/current-system/sw` (nix-ld's default library path) are bound read-only when they exist, and `/etc/static` for networked actions, since NixOS's `/etc/resolv.conf`, `/etc/hosts` and `/etc/ssl` link into it.
  - On an FHS host without `/nix` (the CI runners) the arguments are exactly those of before; a unit test holds them.
- `bwrap` is looked up at the three FHS paths, then at `SINDRI_BWRAP`, then in the system profile's tools directory when chosen, then in each absolute directory of Sindri's own `PATH`. A `bwrap` found outside the FHS paths is resolved to its real path, bound there read-only and named to the action in `SINDRI_BWRAP` (set at spawn, outside the key, like `SINDRI_SANDBOX`), so a nested Sindri (`//apps/sindri:test`) finds it as it finds `/usr/bin/bwrap` on an FHS host.
- Outside bwrap (the fallback, and run steps, which always run on the host), the profile's tools directory is appended to a `PATH` that names `/usr/bin` or `/bin`.
- A process whose environment has no `PATH` (a run step without `pass_through_env "PATH"`, an action whose rule replaced the default environment) gets one when `/bin/sh` resolves into `/nix/store`: `/usr/bin:/bin` under bwrap, the profile's tools directory outside it. Nix's bash otherwise searches `/no-such-path`, whatever `/usr/bin` holds; on an FHS host the shell's built-in default finds the base tools, and nothing is set.
- Action keys do not change, on any host: the action's declared environment is not touched, only the sandbox's mounts and the spawned process's environment.

## Alternatives rejected

- Changing the actions' `PATH` in the rule SDK (for example to add `/run/current-system/sw/bin`): it changes every action key on every host and invalidates every cache entry, for a host-specific concern.
- Switching on the distribution (`/etc/os-release`), or treating a host as NixOS when `/usr/bin` holds only `env`: a NixOS host may put tools in `/usr/bin` (HM-567), and deciding from what each path provides is as simple.
- Binding the whole of `/run` or the user's home for the Nix profiles: it exposes sockets, secrets and per-user state to actions.
- Making actions hermetic over their base tools (a pinned base toolchain in the sandbox): the right end state, but a larger design than making NixOS hosts work.

## Consequences

- On a NixOS host, actions see the system profile's tools, which are whatever the host's configuration installs; an action that needs a tool the profile lacks fails there, as it would on an FHS host without it. Links a host adds to `/usr/bin` do not change what sandboxed actions see.
- An FHS host with Nix installed also gets `/nix/store` bound read-only, which only matters for tools in `/usr` that link into it.
- Actions remain non-hermetic over their base tools; a pinned base toolchain is HM-568.

## Links

- HM-564
