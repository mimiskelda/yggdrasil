# A terraform_module defines its provider store from its own lock file

- Status: Accepted
- Date: 2026-12-10
- Supersedes: [2026-12-07-terraform-providers-from-a-plugin-store](2026-12-07-terraform-providers-from-a-plugin-store.md) (the `WORKSPACE.kdl` store per lock file, `terraform_validate`'s `providers` attribute, and the resolver reading the plugin's stores from the sync request)

## Context

Story 5 of the target-defined stores series (Regent issue HM-276) moves Terraform to the model of [2026-12-10-target-defined-plugin-stores](2026-12-10-target-defined-plugin-stores.md). A Terraform workspace declared one `store` per module lock file in `WORKSPACE.kdl`, named it again in the `providers` attribute of that module's `terraform_validate`, and the sync resolver created such a `validate` only when the request listed a store whose lock file was exactly `<module dir>/.terraform.lock.hcl`.

## Decision

- **Definition.** `terraform_module` defines the `terraform` plugin's store when its `srcs` hold `.terraform.lock.hcl` itself (the module's own lock, which `sync` already lists in `srcs`); a lock in a subdirectory defines nothing. The store is named by the module's label. `TerraformModuleInfo` gains `store` (that label, or empty), and the rule declares and always returns `StoreInfo`, as `go_workspace` does, so `--affected` learns the store when the lock changes.
- **Consumption.** `terraform_validate` reads the store from its module dep and requests it as role `terraform_providers` (`$SINDRI_TOOLCHAIN_TERRAFORM_PROVIDERS`). The `providers` attribute is removed and fails with a message saying so.
- **Sync.** The resolver creates `validate` for a module that needs downloaded providers when the module has its own lock file, which it already sees; it no longer reads `stores` from the request or writes `providers`.
- **Plugin name.** The store's plugin is the `plugin "terraform"` node, as Go's is `plugin "go"`. A workspace with a lock-file module must declare it; otherwise analysis of the module fails naming the undeclared plugin.

## Alternatives rejected

- **Keeping `providers` as an optional override** naming another store label: the module's own lock already covers the whole configuration, and a second way to name the store is what this series removes.
- **Defining a store only when a `validate` exists:** the rule cannot see its consumers, and the store is lazy, so defining it costs nothing until an action requests it.

## Consequences

- Breaking for workspaces: delete the Terraform `store` nodes from `WORKSPACE.kdl` and `providers` from `terraform_validate` targets; keep a `plugin "terraform"` node for any module with a `.terraform.lock.hcl` in `srcs`. Validate actions' keys change (they request the store by role).
- Breaking for overlay rules built on `sr.terraform`: `Providers`, `providers`, `validateToolchains` and `validateStepsFrom` are gone; `validateStepsWith` takes a `Module`, `cachedCheckWith` takes store requests.

## Links

- Regent issue HM-276 (parent HM-199).
- `libs/zig/sindri-rule/src/terraform.zig` (`moduleTarget`, `module`, `validateStores`), `libs/zig/plugin-terraform/src/resolve.zig`, `libs/zig/plugin-terraform/README.md#store`.
