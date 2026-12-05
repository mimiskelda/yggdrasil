# 0159. Sindri execution platforms: an action that must run on the target platform runs only on a matching one

- Status: Accepted
- Date: 2026-12-04

## Context

Sindri has a target platform, the `BuildConfig` set by `--os`/`--arch` (default: the host), but no notion of where an action may run. Every action runs on the build's one executor: locally on the host, or under `--remote-executor` on whatever worker the scheduler picks. `--remote-platform=<os>-<arch>` only chooses which toolchain pins to resolve ([0146](0146-sindri-remote-toolchain-launcher.md)); the only platform property sent to REAPI is an action's own `requires-network` ([0145](0145-sindri-reapi-worker-contract.md)). So nothing stops a native test or a native-output build from running on the wrong architecture. #751 is the result: under `--remote-executor --remote-platform=linux-aarch64` from a Mac, run steps such as `//apps/regent:smoke-version` ran a Linux ELF on macOS and failed with exit 126.

The owner's words: "If I have an amd64 compile that's required, that should run on an amd64 instance", and "you'd want the ability to select a node that's appropriate for the workload." He approved the plan in #846 on 2026-12-04; #847 to #853 implement it.

## Decision

- **The workload rule.** An action or run step must run on the target platform (`target`) if it executes a binary built for the target or produces output for "the machine it runs on": `zig_test`, `rust_test`, `bun_compile`, `zig_compile` without an explicit `-Dtarget`, anything producing macOS output (cross-compiling to macOS is unsupported, [0083](0083-rust-in-sindri.md)), and run steps that execute a built binary. Everything else runs anywhere (`any`): Zig and Rust cross-compiles with an explicit target, type checks, lint, codegen, pure-JS Bun tests. Linux compiles are not moved to native machines: cross-compiling costs nothing and keeps local cross-builds working. The rules audit (#849) classifies each action against its actual command and, when unsure, leaves it `any`.
- **Vocabulary: os and arch only**, spelled as `select` and `toolchain` pins spell them. The target platform stays `BuildConfig`; there is no new flag for it.
- **Declaring the requirement.** Rule protocol 3 adds an optional `exec` field (`"any"` or `"target"`, absent means `any`) to each `Action` and `RunSpec`; Sindri accepts protocols 2 to 3, so rules still never see os/arch (#848, #849). A target overrides its rule with an engine-level `runs_on "target"` or `runs_on "any"` child in `BUILD.kdl`, accepted where `timeout` is and usable with `select`. The constraint is in no action key: it decides placement, not output. There are no `runs_on os=… arch=…` pins in the first version (rationale not recorded).
- **Declaring platforms.** The local host is implicit. A remote executor's platforms are an ordered `execution` block in `WORKSPACE.kdl`, each with the REAPI properties to send for it (#847). Property names are scheduler-specific, so they are configuration, like Bazel's `exec_properties`; this repository uses NativeLink's `OSFamily` and `ISA`:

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

  The endpoint stays a flag or environment variable: one endpoint, and the scheduler routes by property. Without the block, `--remote-platform` keeps working as one offered platform with no properties, so nothing routes by architecture and the executor must have only workers of that platform. #852 adds the block to this repository and lists the properties in `apps/sindri/nativelink-config.json`, which today lists only `cpu_count` and `OSFamily` (as `priority`) and has workers advertise `OSFamily=Linux` and no `ISA`.
- **One execution platform per build**, chosen at analysis, static and deterministic (#850). Without `--remote-executor` it is the host. With it, it is the target platform if offered, otherwise the first declared platform; with both a block and `--remote-platform`, the flag restricts the offer to that entry. `any` actions run on the chosen platform; `target` actions only when it equals the target platform. Toolchains resolve for the chosen platform, and a missing pin stays `ToolchainUnavailableForPlatform`. The offered list belongs to the executor, not to the REAPI code, so another backend (Brokkr) can offer its own.
- **Incompatible actions fail the build by default** (the owner, 2026-12-04; #851, #853). A `target` action or run step on a platform other than the target platform is never run, and neither are its dependents. However its target was selected (named, wildcard, tag, `--provides` or `--affected`), the build fails at the end of analysis, before any action runs, with one message listing every incompatible target, the platform it needs, the platforms offered and the fixes (`--os`/`--arch`, an executor that offers the platform, or the flag). `--skip-incompatible` (on `build`, `test` and `run`) skips them instead, named targets included (with a notice), and reports them with an `incompatible` status and a count; the build then exits 0 if nothing else failed. Run steps always run on the host, so a `target` run step is incompatible when the target platform is not the host.
- **REAPI properties** (#852). A remote action is sent the chosen platform's properties plus its own (`requires-network`), sorted, in `Command.platform` and `Action.platform`. A name both set with different values is an analysis error. The worker-contract property proposed in 0145 (#767) becomes one more `property` line.
- **Cache keys.** Local action keys and remote-cache (Draupnir) keys do not change: local execution is always on the host, and the remote-cache key already carries the host os/arch ([0037](0037-sindri-remote-cache-client.md)). REAPI action digests change once, when properties are configured. That also closes a gap: an action with no toolchain had the same REAPI digest on every platform.
- **#755 must key the local action cache by execution platform** once it serves remote results. Today a local entry is always the host's; a result made on a remote platform stored under the same key would be served to a local build on another one.

### Not in the first version

- **Mixed local and remote execution in one build, and several target platforms in one invocation.** Both need a multi-executor scheduler, a platform-keyed local action cache (#755), and handling of outputs valid only on the platform that made them (`rust_deps` with host proc macros, `zig_cache`, `zig_cc_runtime`): Bazel's exec configurations and transitions. So a Mac against a Linux-only cluster runs `any` actions remotely and fails on its native tests (or skips them with `--skip-incompatible`) unless it passes `--os linux --arch …`. Even then, run steps that execute the built binary (such as `smoke_test`) stay incompatible, because run steps run on the Mac.
- **The CI native-build matrix** (`reusable-native-build.yaml`) is unchanged: it already is node selection, and no worker fleet exists to replace it. The fleet (amd64, arm64 and Mac workers) is separate, unfiled work.
- **Brokkr**: no work now; see the offered list above.

### Bazel and Buck2

- **Taken:** an ordered list of execution platforms with properties (Bazel's `platform` with `exec_properties`, Buck2's `ExecutionPlatformInfo` with `remote_execution_properties`); first-match static selection, with toolchains resolved for the chosen platform (a missing pin is an error, not a reason to try the next platform); properties forwarded to REAPI; the notion of an incompatible target (Bazel's `target_compatible_with`), but failing by default where Bazel skips on a wildcard.
- **Left out:** extensible `constraint_setting`/`constraint_value`; configurations and exec transitions; exec groups; Buck2's hybrid executor and Bazel's dynamic execution; per-action `local_only`; toolchain-type resolution, since resolving a toolchain's pin for the chosen platform by name already does that job.

## Alternatives rejected

- **Bazel's rule: skip an incompatible target reached by a wildcard, fail when it is named.** A silent skip hides a wrongly marked rule and lets a cross-config run pass without its native tests.
- **Always fail, with no flag to skip.** Cross-config runs over `//...` (a Mac against a Linux-only cluster, the planned remote mode of `scripts/validate.ts`, #757) need a deliberate way to proceed.
- **Moving Linux compiles to native machines.** Cross-compiling costs nothing and works locally.
- **Constraint in the action key.** It decides where an action runs, not what it produces; putting it in the key would change every key for no output difference.
- **A CI matrix change** in place of worker selection: see "Not in the first version".

## Consequences

Once #847 to #853 have landed:

- An action marked `target` by mistake fails a cross-platform build (or is skipped under `--skip-incompatible`) instead of running wrongly; one left `any` by mistake behaves as today.
- `sindri test --os <other> --arch <other>` on a host of another platform runs native tests on the host today; it will fail at analysis instead, or skip them with `--skip-incompatible`.
- All of a build's actions go to one platform's workers, so a second pool of another architecture stays idle for that build.
- One-off costs: every rule recompiles once (and compiled-rule cache entries are rebuilt) when the rules move to protocol 3; every REAPI digest changes once when properties are configured, so the first remote build afterwards misses the cluster's action cache; editing the `execution` block marks every target affected, because `WORKSPACE.kdl` is a global input.
- Performance: no benchmark scenario uses a remote executor or a toolchain, so the gate sees only parsing, the protocol-3 field, the per-action constraint and the incompatible check, which is skipped when the execution platform equals the target platform. Each implementing issue dispatches the gate.

## Links

- #846 (the plan and the owner's decisions), #847 to #853 (its issues), project #345 (Sindri).
- #751 (native run steps on the wrong platform), #755 (local action cache under `--remote-executor`), #757 (remote mode of `validate.ts`), #767 (worker-contract property).
- [0037](0037-sindri-remote-cache-client.md), [0083](0083-rust-in-sindri.md), [0086](0086-local-checks-gate-merges.md) (no native-build matrix in pull request CI), [0145](0145-sindri-reapi-worker-contract.md), [0146](0146-sindri-remote-toolchain-launcher.md).
- `apps/sindri/src/loader/rule_protocol.zig` (`supported`), `loader/select.zig` (`BuildConfig`), `engine/pipeline.zig` (`ToolchainSets.init`), `remote/executor.zig` (`prepareRequest`), `remote/caching_executor.zig` (`cacheKey`), `apps/sindri/nativelink-config.json`.
