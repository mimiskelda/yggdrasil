# Terraform / OpenTofu remote modules vendored for offline validate

- Status: Accepted
- Date: 2026-12-07
- Supersedes: [2026-12-07-terraform-providers-from-a-plugin-store](2026-12-07-terraform-providers-from-a-plugin-store.md) (its consequence that remote modules stay unsupported offline)

## Context

`terraform_validate` runs offline in a cached action. A module that calls a registry, git or HTTP `source` therefore failed `init`, and the resolver created no `validate` for it (hoddmimir issue 1099, split from 1058). Providers are pinned by `.terraform.lock.hcl` and served from a plugin store ([`2026-12-07-terraform-providers-from-a-plugin-store`](2026-12-07-terraform-providers-from-a-plugin-store.md)). Remote modules have no lock: a registry version constraint is resolved at `init`, and a git `ref` may be a branch.

OpenTofu 1.13 was tested by hand first:

- `init -backend=false -get=false` succeeds offline when `$TF_DATA_DIR/modules/modules.json` lists every module call. Its `Dir` entries may be relative to the module directory.
- With `-get=false`:
  - a call missing from the manifest fails with OpenTofu's "Module not installed";
  - a changed version constraint fails with "Module version requirements have changed".
- `tofu get` into a scratch `TF_DATA_DIR` installs modules only, with no providers.
- registry.opentofu.org resolves a registry module to a GitHub git URL pinned to a commit (`git::https://github.com/…?ref=<sha>`).

The owner (through the orchestrator) chose between two pins.

## Decision

**Modules are vendored into the workspace and committed.** Git history is the pin.

- **Vendoring.** A new rule, `terraform_modules_vendor` (created as `modules-vendor`), is a networked run target in the workspace, like `plan`:
  - it runs `tofu get` into a scratch data directory, with the user's network and credentials;
  - it writes the installed tree to `<module>/<dir>` (attribute `dir`, default `terraform_modules`), with every hidden entry (`.git`, `.github`, dotfiles) removed and `modules.json` rewritten to `Dir`s relative to the module.
  - The output is deterministic: a second run with no upstream change gives a byte-identical tree.
  - It carries `PublishInfo`, so `sindri run //...` skips it. A `--dry-run` downloads and reports, but leaves the tree alone.
  - It refuses a downloaded tree that holds a symbolic link: Sindri would read the files it points to, outside the tree.
  - It replaces the tree by a rename from a staging directory next to it, so a failed copy never leaves the module without its tree.
  - `dir` may hold only letters, digits, `.`, `_`, `-` and `/`, with no empty component, none starting with `.` and none named `node_modules` or `sindri-out`. This keeps the script's quoting and its `modules.json` rewrite simple, and keeps the tree visible to Sindri's globs, which skip those names.
- **Validating.** `terraform_validate` takes an optional `modules "<dir>"`. With it, the action copies `<dir>/modules.json` into its `TF_DATA_DIR` and runs `init -get=false`, and network stays blocked.
  - A missing, partial or stale manifest fails with OpenTofu's own error plus one line naming `sindri run //<module>:modules-vendor`.
  - Without `modules`, the action is unchanged byte for byte, so its key is unchanged.
- **The resolver** (libs/zig/plugin-terraform):
  - It reads the vendor directory from the module's `terraform_modules_vendor` target (`dir`), and uses the same default. Only a directory with Terraform files owns a vendor directory.
  - It treats the tree as third-party code: no targets, deps or locks come from inside it.
  - It adds `glob "<dir>/**"` to the module's `srcs` while `<dir>/modules.json` exists.
  - It tells remote calls apart from unresolvable local paths, which still block `validate`.
  - It creates `validate` with `modules "<dir>"` when the vendored manifest exists and remote calls are the only download left, or remote calls plus providers that a store pins. A store that pins the module's lock is named with `providers` whenever there are remote calls too, since the vendored modules may need providers the resolver cannot see.
  - It creates `modules-vendor` for a root module whose local call closure has remote calls.
- **This repository's checks skip the vendored tree.** `terraform_fmt_check` formats the module directory without recursing. The comment ratchet scans no `.tf` file, and sync creates nothing inside the tree.
- **Plan, apply and destroy are unchanged.** They are networked and use the user's own `.terraform`.

## Alternatives rejected

- **A store fed by a module lock:** a committed lock lists each remote package as an https archive URL and its sha256, and a plugin store installs it. It fits the store contract (every archive hash pinned) and changes no engine code, but:
  - a plugin cannot write files, so the lock would come from a networked run target. That target would be a large host shell script: `tofu get`, then git, curl, sha256 and JSON handling;
  - registry modules resolve to GitHub commits, so the store would fetch `codeload.github.com` archives, whose bytes GitHub does not guarantee to keep stable. A change would break every cold install on the hash;
  - store fetches are GET-only without authentication, so private repositories, ssh, git hosts other than GitHub, and s3 or gcs sources could not be supported.

  Hash pinning of this kind stays possible later, as a second mode, for a consumer that cannot commit third-party modules.
- **An engine command that lets a plugin write a derived lock:** it would grow the engine, and it has the same archive and authentication limits.
- **Letting `validate` download modules:** a cached result must not depend on what a registry serves today ([0234](0234-terraform-rules.md)).

## Consequences

- **Size.** Measured with `cloudposse/label/null` 0.25.0:
  - one package is about 440 KB once `.git` is removed (10 MB with it, from three installs of the same repository);
  - a git source copies its whole repository, so a large module such as `terraform-aws-modules/eks` is a few MB.

  The target is opt-in per root, so each consumer weighs that cost per root.
- A workspace runs `sindri run //<root>:modules-vendor`, commits `<root>/terraform_modules`, and runs `sindri sync`. Sync then adds the `srcs` glob and creates `validate` with `modules`. A `validate` created before keeps no `modules` attribute: delete it and let `sync` create it again, or add the attribute by hand.
- Changing a module's `source` or `version` needs a new vendoring run; `validate` says so until then.

## Links

- hoddmimir issues 1099 and 1058.
- [`2026-12-07-terraform-providers-from-a-plugin-store`](2026-12-07-terraform-providers-from-a-plugin-store.md), [`2026-12-07-sindri-plugins-sync-and-store`](2026-12-07-sindri-plugins-sync-and-store.md), [0234](0234-terraform-rules.md).
- `libs/roc/build-rules/terraform_modules_vendor.roc`, `libs/roc/build-rules/platform/Terraform.roc`, `libs/zig/plugin-terraform/src/resolve.zig`.
