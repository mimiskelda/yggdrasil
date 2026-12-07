# The `terraform` resolver creates fmt-check, fmt, validate, plan and apply targets

- Status: Accepted
- Date: 2026-12-07

## Context

[Decision 0229](0229-terraform-sync-resolver.md) made `sindri sync` create one `terraform_module` per module directory; [decision 0234](0234-terraform-rules.md) added the rules that act on one (`terraform_fmt_check`, `terraform_fmt`, `terraform_validate`, `terraform_plan`, `terraform_apply`, `terraform_destroy`), each needing only `deps ":<module>"`, and left it to the resolver to create them (hoddmimir issue 1067, under hoddmimir issue 1049). Four questions had to be settled: which module is a root, what to do about `validate` for modules that need downloaded providers (it fails offline until hoddmimir issue 1058), what to name the targets, and how existing workspaces move over. `sync` writes only `srcs` and `deps`, appends every target a resolver returns that the `BUILD.kdl` lacks, and leaves alone every target no resolver returns; it has no memory of a target a user deleted.

## Decision

- **Every module gets `terraform_fmt_check "fmt-check"` and `terraform_fmt "fmt"`.** `terraform_fmt` acts on one module, so there is no workspace-wide fixer to write by hand instead, and `fmt` beside `fmt-check` is the fix for its failure. This differs from `sync-rust`, which leaves `rust_fmt` / `rust_fmt_check` hand-written because those list `srcs` of their own; the Terraform pair needs only the dep.
- **`terraform_validate "validate"` only for modules that need nothing downloaded,** with every local module they call. The parser now also reads, besides `module` blocks: top-level `resource`, `data` and `ephemeral` blocks (the provider is the type's prefix up to the first `_`, as Terraform infers it), `provider "<name>"` blocks, the entries of `terraform { required_providers { ... } }` (an entry named `terraform` counts as built-in only as a bare version string or with `source = "terraform.io/builtin/terraform"`), and `data` blocks inside `check` blocks; `.tf.json` files the same in JSON form. Any provider other than the built-in `terraform` (`terraform_data`, `terraform_remote_state`) disqualifies the module. So does any module call that is not a local module in scope: a remote or non-literal `source`, a local path that leaves the workspace or the resolver's scope, a call of the module itself, or a call cycle. A module calling a disqualified module is disqualified. A `provider` meta-argument naming another provider for a resource is not read; the type's prefix already needs a download in practice.
- **Roots get `terraform_plan "plan"` and `terraform_apply "apply"`.** A root is a module no other module in scope calls, as 0234 proposed. They are created only when the directory has none of the generated kinds yet (`terraform_fmt_check`, `terraform_fmt`, `terraform_validate`, `terraform_plan`, `terraform_apply`, `terraform_destroy`): in the first `sync` that sees a new module, or the first after upgrading. Afterwards the resolver never adds them again, so **deleting a `plan` or `apply` target is respected**; it keeps returning the ones that exist, so their `deps` stay in line. The other three kinds are returned on every run, like `sync-rust`'s `rust_test` and `rust_clippy`, and come back if deleted.
- **`terraform_destroy` is never created.** It is the one target whose mistaken run is unrecoverable; it is written by hand.
- **Names, per kind, as for `terraform_module`:** the directory's target of that kind named after the default (`fmt-check`, `fmt`, `validate`, `plan`, `apply`), else its first target of that kind, else a new one with the default name. A hand-written target of a kind is returned whether or not the kind would be created (an existing `validate` of a module that now needs a provider stays, and its deps are kept in line). A default name that another target in the `BUILD.kdl` holds, or that the module target itself has (a directory called `plan`), is skipped: no target of that kind is created, and `sync` does not fail.
- **Only the rule kind, the name and `deps ":<module>"`.** No `srcs`, no `files` (so `sync` never touches `srcs` of these targets), no `toolchain` or `binary`. A workspace on HashiCorp Terraform adds those two attributes by hand and `sync` leaves them, and a workspace that replaces `terraform_plan` / `terraform_apply` by name through a rule overlay gets exactly what 0234's replacement contract promises.
- **Migration.** The first `sync` after the upgrade adds the targets to every module; `sync --check` prints one `//<dir>:<name>: + <rule> target` line and one `+ dep //<dir>:<module>` line per target. The resolver's README carries a migration note, including that the new targets need the `opentofu` toolchain declared in `WORKSPACE.kdl` (or `toolchain` / `binary` set by hand). The one case where deleting `plan` / `apply` is not respected is a root whose other kinds are all suppressed (both format names taken by other targets and no `validate`): nothing then shows the module was set up.

## Alternatives rejected

- **Creating `plan` / `apply` on every run, opting out by `package { sync #false }` or `(keep)`:** a deleted target would come back on the next `sync`; `sync #false` also stops `srcs` and `deps` of the module itself, and `(keep)` protects a target, it does not remove one.
- **A list of target names `sync` must not create (a tombstone in `package { }` or in a state file):** an engine change for one resolver, and the `BUILD.kdl` already records whether the module was set up.
- **An attribute on `terraform_module` marking roots or opting out:** 0234 rejected a second source of truth for what the presence of a plan target says.
- **Skipping `examples/` and `tests/` directories as roots:** a naming heuristic; an example module gets `plan` and `apply` like any root, which do nothing until someone runs them, and deleting them sticks.
- **Treating a module called only from outside the resolver's `include` as a child:** the resolver sees only its scope; such a module looks like a root, and widening `include` or deleting the targets fixes it.
- **`validate` for every module:** in a real workspace most modules need a provider, so `sindri check //...` would fail everywhere until hoddmimir issue 1058.
- **Reading `.terraform.lock.hcl` to decide `validate`:** the lock lists providers of a root's whole tree, not what a module needs, and modules without a lock still need providers.
- **Failing `sync` when a default name is taken (as for `terraform_module`):** a clash on an optional companion target should not stop every resolver in the workspace.
- **Creating `terraform_destroy`:** see above.

## Consequences

- The `sync-terraform` module and its output change (a minor release); no rule and no part of Sindri changes.
- When hoddmimir issue 1058 lands, a module whose providers are all pinned by the workspace's lock files will no longer be disqualified, and the next `sync` creates its `validate`. Until then a module that gains a provider keeps any `validate` it has, which then fails; deleting it is the fix, and it is not recreated.
- A module that becomes a root after it was set up (its caller removed) gets no `plan` / `apply`; add them by hand and `sync` keeps them in line.
- `sindri run //...` runs every `terraform_plan` (it declares no behaviour and so is not skipped by a wildcard) and every `terraform_fmt`; `apply` declares `PublishInfo` and is skipped.

## Links

- hoddmimir issues 1049, 1058 and 1067
- [0229](0229-terraform-sync-resolver.md), [0234](0234-terraform-rules.md), [0235](0235-sindri-workspace-local-rule-overlay.md) (the rule overlay)
- [`libs/zig/sync-terraform/README.md`](../../libs/zig/sync-terraform/README.md)
