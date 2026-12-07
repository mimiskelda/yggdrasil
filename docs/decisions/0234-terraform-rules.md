# 0234. Terraform / OpenTofu rules: fmt, validate, plan, apply, destroy and a pinned OpenTofu

- Status: Accepted
- Date: 2026-12-07

## Context

[Decision 0229](0229-terraform-sync-resolver.md) added the `terraform_module` source group and deferred everything that runs the tool: formatting, `validate`, `plan`, a toolchain, provider locking and telling root modules from child modules (hoddmimir issues 1057, 1058 and 1060). The owner asked for format, validate, plan and apply. In his own workspace, plan and apply will go through a Terraform-compatible service CLI, replacing only those two rules by name (a workspace-local rule overlay is being built separately); module, fmt and validate stay stock. HashiCorp Terraform's licence is not open source; OpenTofu is.

## Decision

- **Toolchain.** `WORKSPACE.kdl` pins `toolchain "opentofu"` (1.13.11, the four official `tofu_<version>_<os>_<arch>.tar.gz` release archives, sha256 from the release's `SHA256SUMS`; `tofu` sits at the archive root), and `mise.toml` pins the same version (`opentofu`), checked by `scripts/toolchain-pins.ts` like the other pins. Nothing pins or downloads HashiCorp Terraform.
- **The tool is two attributes, not a rule name.** Every `terraform_*` rule (except `terraform_module`) takes `toolchain` (default `opentofu`) and `binary` (default `tofu`). A workspace that prefers Terraform, or a drop-in compatible CLI, declares its own toolchain and sets `toolchain "terraform"` and `binary "terraform"`. The rule names stay `terraform_*`, as 0229 chose for the shared language. The Terraform path is covered by rule tests of the generated commands only.
- **Which module.** A rule acts on the one dep that provides `TerraformModuleInfo` (field `dir`, the module's package directory, `.` at the root), which `terraform_module` now exposes besides `DefaultInfo`. None or more than one is an error naming the provider. Its `DefaultInfo.files` (the module and the local modules it calls) are the inputs. So a target needs only `deps ":<module>"`, and a resolver can emit one per module with no other attribute.
- **`terraform_fmt_check` is a cached, sandboxed, offline action** (`CheckInfo`): `<binary> fmt -check -diff <dir>`, which reads only that directory's files (subdirectories are other modules with their own targets). **`terraform_fmt` is a run target** (`FixInfo`) that rewrites the files in the workspace: `<binary> fmt [args after --] <dir>`. They follow `rust_fmt_check` / `rust_fmt`.
- **`terraform_validate` is a cached, sandboxed, offline action** (`CheckInfo`): `<binary> -chdir=<dir> init -backend=false -input=false -plugin-dir=<empty dir>`, then `validate`. `TF_DATA_DIR` is a scratch directory, so nothing is written next to the sources. It works when the module and the modules it calls need only built-in providers (`terraform_data`) and local modules. Otherwise it fails, never silently fetches: the empty `-plugin-dir` stops provider installation ("provider ... was not found in any of the search locations"), and the action's environment points `HTTP(S)_PROXY` at a closed local port and sets `GIT_ALLOW_PROTOCOL=file`, so a registry, HTTP or git module source fails at once even where the sandbox has network. A failed `init` is followed by one line saying that `terraform_validate` runs offline and does not download providers or remote modules.
- **`terraform_plan`, `terraform_apply` and `terraform_destroy` are run targets** from the workspace, uncached: they need the network, the caller's credentials and the real state. The run step passes the whole caller environment (`pass_through_env "*"`): credentials take too many forms (`AWS_*`, `GOOGLE_*`, `ARM_*`, `TF_VAR_*`, `TF_CLI_ARGS_*`, `TF_WORKSPACE`, files under `HOME`) for a list. Each runs `<binary> -chdir=<dir> init` (its output on stderr), then `plan`, `apply` or `destroy` with the arguments after `--` (`-var-file`, `-target`, `-auto-approve`). Local module deps are at their real relative paths because the commands run in the workspace. The rules add no backend, state location or credentials handling: backend configuration lives in the module or in `TF_CLI_ARGS_init` (`-backend-config=...`), and `TF_WORKSPACE` selects a workspace.
- **`init` is part of every plan/apply/destroy, not its own rule.** A fresh checkout must plan in one command; `init` is idempotent and quick once the providers are installed; and a separate target that every plan depends on would still have to run every time, since run targets are uncached.
- **Dry run.** `terraform_apply` and `terraform_destroy` declare `PublishInfo`, so a wildcard skips them and `sindri run --dry-run` gives them `SINDRI_DRY_RUN=1`. They honour it with Terraform's own dry run: `plan` (or `plan -destroy`) with the same arguments, minus `-auto-approve`, which `plan` rejects. As `github_release_asset` does, a dry run performs everything but the change. `terraform_plan` changes nothing and declares no behaviour.
- **Root modules (hoddmimir issue 1060).** Nothing marks a root. A root module is whatever a `terraform_plan` / `terraform_apply` / `terraform_destroy` target is pointed at; Terraform itself has no other definition. `terraform_fmt_check` and `terraform_validate` apply to every module. A resolver that wants to create plan/apply targets can treat a module no other module in scope calls as a root, as a default the owner overrides by deleting or adding targets.
- **A workspace that replaces `terraform_plan` / `terraform_apply` with its own rule of the same name** must keep compatible: the rule names; the attributes `deps` (exactly one dep providing `TerraformModuleInfo`, whose `dir` field it acts on), `toolchain` and `binary` (it may ignore the last two but must accept them); being a run target that accepts arguments after `--`; `terraform_apply` declaring `PublishInfo` and honouring `SINDRI_DRY_RUN=1` by not changing anything; `terraform_plan` declaring no behaviour. `platform/Terraform.roc` exposes the pieces (`module_dir`, `tool`, `in_module`, `change_steps`, `change_target`) for such a rule to import.

## Proposal for providers and remote modules (hoddmimir issue 1058, not built here)

`validate` is offline only for modules without downloaded providers; most real modules have some (`aws`, `google`, `kubernetes`), so until this lands `terraform_validate` is useful for built-in-only modules and the module's own syntax, and real modules need it. The proposal follows the Rust crate store ([decision 0083](0083-rust-in-sindri.md)) and Bun's package store:

- **The lock file is the pin.** `.terraform.lock.hcl` already lists every provider with its version and per-platform `h1:` / `zh:` hashes. A workspace declares `terraform_providers "<name>" lockfile="infra/live/.terraform.lock.hcl"` (one node per lock file, or one merged lock) in `WORKSPACE.kdl`, as it declares `bun_packages`.
- **Sindri fetches them into its store**, like `bun_packages` and the crate store: for the execution platform, each provider's zip from the registry's download URL, checked against the lock's `zh:` hash, laid out as a filesystem mirror (`<host>/<namespace>/<type>/<version>/<os>_<arch>/`). This is a generic "fetch pinned archives listed in a lockfile" engine feature with a Terraform lock parser, so it belongs in Sindri's fetcher, not in a rule; it needs the owner's decision on the engine change.
- **Rules request it as a toolchain** and pass `-plugin-dir=$SINDRI_TOOLCHAIN_<NAME>/<...>` (or a CLI config with a `filesystem_mirror`) and `-lockfile=readonly` to `init`, so a lock that does not match the configuration fails instead of being rewritten. The module's `.terraform.lock.hcl` must be in its `srcs` (the resolver adds it).
- **Remote modules** get the same treatment from a module lock Sindri derives (registry modules resolved to a version and archive hash, git modules to a commit), vendored into the store and handed to `init` through a module source override; or, simpler and first, they stay unsupported in cached actions and the resolver vendors nothing. That part is the larger design and should be decided after providers.

## Alternatives rejected

- **Separate `tofu_*` rules, or a rule per tool:** 0229 already rejected them; the attributes select the tool, so one set of names serves both.
- **Pinning HashiCorp Terraform here:** its licence is not open source.
- **A per-workspace default tool instead of per-target attributes:** rules see only their target; a workspace-wide default would need an engine feature. Two attributes the resolver can emit are enough.
- **`fmt` / `validate` targets that list `srcs` themselves (as `rust_fmt_check` does):** a second list to keep in line with the module's; the dep's files are already the module.
- **`validate` with the network:** a cached action must not depend on what a registry serves today; offline-or-clear-failure is the honest middle until 1058.
- **`init -get=false` in `validate`:** it also skips local modules, which `validate` then reports as not installed.
- **A separate `terraform_init` run rule:** see above; every plan would need it first and it caches nothing.
- **Running plan/apply in a writable copy of the module tree:** would need an engine feature and would lose `.terraform/` and local state between runs; Terraform expects to run in the working directory.
- **A dry-run apply that refuses:** `plan` is exactly the dry run of `apply`, so refusing would only push the user to a second target.
- **A listed `pass_through_env` for plan/apply:** every cloud provider and backend has its own variables; the run step is the caller's own terminal session.
- **Marking roots with an attribute on `terraform_module`:** a second source of truth for what the presence of a plan target already says.

## Consequences

- CI and every worker download the OpenTofu archive (one per platform) when a `terraform_*` rule runs; `//:test-terraform-rules` runs `fmt-check`, `validate`, `fmt`, `plan`, a dry-run `apply` and `destroy`, `apply` and `destroy` on a fixture workspace under `testdata/terraform` (only `terraform_data`, outputs and variables; the local backend in the temporary copy), with no provider download and no network beyond the toolchain.
- `terraform_module` exposes `TerraformModuleInfo`; adding the platform module and rules changes the rules directory's digest, as any rule does. The rule protocol is unchanged.
- The `terraform` resolver can create, per module, `terraform_fmt_check "fmt-check"` and `terraform_validate "validate"` with `deps ":<module>"`, and for root modules `terraform_plan "plan"` and `terraform_apply "apply"` (and `terraform_destroy`, `terraform_fmt`) the same way; a workspace preferring Terraform would have the resolver add `toolchain` and `binary`. That is the next task.
- Deferred: providers and remote modules offline (hoddmimir issue 1058, proposal above).

## Links

- hoddmimir issues 1057, 1058 and 1060
- [0229](0229-terraform-sync-resolver.md), [0083](0083-rust-in-sindri.md)
- `libs/roc/build-rules/platform/Terraform.roc`, `libs/roc/build-rules/terraform_*.roc`, `libs/roc/build-rules/terraform.test.ts`
