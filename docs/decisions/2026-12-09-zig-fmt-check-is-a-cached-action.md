# zig_fmt_check is a cached action

- Status: Accepted
- Date: 2026-12-09

## Context

A review of Sindri's rules (HM-220) found that `bun_fmt_check`, `rust_fmt_check`, `go_fmt_check` and `terraform_fmt_check` are cached, sandboxed actions, while `zig_fmt_check` was an uncached run step in the workspace. [0114](0114-sindri-built-in-behaviours.md) split `zig_fmt` into a fix rule and a check rule, and both kept sharing `Toolchain.format_target`, the run step that `zig_fmt` needs because it rewrites files in the workspace. No record gives a reason for the check to stay a run step; the shared helper is the only one written down. `zig fmt --check` reads only the files it is given and needs no cache, network or host state, so nothing ties it to the workspace.

## Decision

- `zig_fmt_check` runs `zig fmt --check <srcs>` in a cached action with the `zig` toolchain, then prints `<file> is formatted` for each file, as `rust_fmt_check` and `go_fmt_check` do. Its inputs are its `srcs` and the files of its deps. `sr.toolchain.formatCheck` builds it.
- `zig_fmt` stays a run step in the workspace: it rewrites files there.
- `roc_format_check` keeps the run step. Roc is leaving Sindri ([2026-12-08-remove-roc-from-sindri](2026-12-08-remove-roc-from-sindri.md)), and nothing here runs it.
- `go_test` stops writing `<package>/<name>.log`, as [0126](0126-typed-command-construction.md) ("Logs") already requires of every action: Sindri captures and replays the streams.

## Alternatives rejected

- Keep the run step and document why: no reason was found, and a run step re-runs on every `sindri check` while a cached action is skipped when its files did not change.
- Make `toolchain.formatTarget`'s check mode a cached action: it would change `roc_format_check` too, which is being retired.

## Consequences

- A `zig_fmt_check` target whose files did not change is a cache hit, and it runs in parallel with other actions instead of as a run step.
- Arguments after `--` no longer reach `zig fmt --check`: the target is an action, not a run step. Nothing passed any.
- The rules' parity goldens for `zig_fmt_check` and `go_test` change, so the rules release marks the change breaking.

## Links

- HM-220 (section 4.4 of the Sindri review).
- `libs/zig/build-rules/zig_fmt_check.zig`, `libs/zig/build-rules/go_test.zig`, `libs/zig/sindri-rule/src/toolchain.zig`.
