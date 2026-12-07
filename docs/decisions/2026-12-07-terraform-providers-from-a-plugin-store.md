# Terraform / OpenTofu providers offline from a plugin store

- Status: Accepted
- Date: 2026-12-07
- Supersedes: [0234](0234-terraform-rules.md) (its proposal for providers, and `terraform_validate`'s "built-in providers only"), [2026-12-07-terraform-resolver-creates-check-and-plan-targets](2026-12-07-terraform-resolver-creates-check-and-plan-targets.md) (`validate` only for modules that need nothing downloaded, and lock files not read)

## Context

`terraform_validate` runs offline in a cached action, so until now it passed only for modules whose providers are all built in. Real modules use downloaded providers (aws, google, kubernetes), so `validate` was useless for them (hoddmimir issue 1058). [`2026-12-07-sindri-plugins-sync-and-store`](2026-12-07-sindri-plugins-sync-and-store.md) gave Sindri store plugins, and Terraform providers are the first one.

OpenTofu 1.13 was tested by hand before choosing a layout:

- `tofu init -backend=false -lockfile=readonly -plugin-dir=<dir>` accepts both the unpacked mirror (`<host>/<namespace>/<type>/<version>/<os>_<arch>/`, which `init` symlinks into `TF_DATA_DIR`) and the packed one (the zip, which `init` copies and unpacks).
- With either layout, `validate` then needs the platform's `h1:` hash in the lock. A lock with `zh:` only passes `init`, then fails when OpenTofu loads the provider.
- `-lockfile=readonly` turns a lock that no longer matches `required_providers` into OpenTofu's own error, instead of rewriting the lock.

## Decision

**The plugin.** `libs/zig/plugin-terraform` gains the store capability:

```kdl
plugin "terraform" url="…/plugin-terraform.wasm" sha256="…" {
    sync { include "infra/**" }
    store "tf_live" lockfile="infra/live/.terraform.lock.hcl"
}
```

- It reads the lock's `provider "<host>/<namespace>/<type>"` blocks: version, `zh:` and `h1:` hashes.
- It asks Sindri to fetch, in two rounds:
  1. the service discovery document on each provider's own host (`/.well-known/terraform.json`);
  2. each provider's download endpoint for the execution platform.

  No host is hard-coded.
- It returns each zip, pinned by the registry's `shasum`, unpacked into the mirror layout.
- **Missing `zh:`.** A `shasum` that is not one of the lock's `zh:` hashes fails the install with `provider <address> <version>: <lock> has no zh: hash for <os>_<arch>; run `tofu providers lock -platform=<os>_<arch>` (add every platform you build on) and commit the lock`. Sindri also refuses any archive hash the lock does not contain, so an unverified download is never used.
- **Missing `h1:`.** In the check round the plugin computes each unpacked provider's `h1:` (Go dirhash) from the listing Sindri sends, and fails the same way when the lock lacks it, because OpenTofu would fail later anyway.
- **Platforms.** The store is built for the execution platform only. Another platform needs its own hashes in the lock.
- **Loopback hosts.** A provider host on the loopback interface (`127.0.0.1[:port]`, `localhost`) is discovered over plain http, so tests serve a fake registry. Store paths may contain `:`, since a host with a port is a directory name in OpenTofu's layout.

**The rules.** `terraform_validate` takes an optional `providers "<store>"`.

- With it, the action requests the store, and `init` runs with `-plugin-dir=$SINDRI_TOOLCHAIN_<STORE>` and `-lockfile=readonly`. Network stays blocked as before.
- A failed `init` adds one line naming the store and how to update the lock.
- Without it, the action is unchanged, byte for byte, so its key is unchanged too.
- The module's `.terraform.lock.hcl` must be in its `srcs`.
- **Plan, apply and destroy are unchanged.** They are networked run targets in the workspace with the user's own `.terraform`. Pointing them at the mirror is not free: a provider missing from the store, or a second platform, would break a plan that works today. They gain nothing a normal `init` does not already give them.

**Which lock.** Terraform uses only the root module's lock, and `init` in a module directory installs the providers of the whole configuration, including local child modules. So a module's store is the store whose lockfile is that module's own `.terraform.lock.hcl`.

- A child module with downloaded providers and no store for its own lock gets no `validate` from the resolver, as before.
- It is still validated as part of each root that calls it.

**The resolver.**

- A sync request now lists the stores declared under the same plugin node (`"stores":[{"name","lockfile"}]`). The field is omitted when there are none, so existing requests are unchanged, and sync stays protocol 1.
- A resolver target may carry `"attrs"`, which sync writes only when it creates the target, as `srcs` and globs already are ([0034](0034-sindri-sync-resolvers.md)). An existing target is never edited.
- The Terraform resolver:
  - puts `.terraform.lock.hcl` in each module's `srcs`;
  - creates `terraform_validate "validate" { deps ":<module>"; providers "<store>" }` for a module whose own lock a store pins, when downloaded providers are the only reason it is not offline;
  - keeps everything else from [`2026-12-07-terraform-resolver-creates-check-and-plan-targets`](2026-12-07-terraform-resolver-creates-check-and-plan-targets.md) as it was.

**Tests.**

- The plugin's Zig tests cover the lock parser, the rounds, the hashes and the messages.
- `//:test-terraform-rules` serves a fake registry and a fake provider zip from a local HTTP server. Because `validate` starts the provider binary, it checks:
  - `init` succeeds offline from the store, and a fake provider gets as far as being started;
  - a stale lock fails with OpenTofu's read-only message;
  - a lock without the zip's `zh:` fails the store install with the plugin's message.
- A test against the real `hashicorp/null` provider on registry.opentofu.org, where `validate` fully passes, runs only with `SINDRI_TERRAFORM_NETWORK_TEST=1`. It is never required, because checks must not depend on a public registry. It passed locally when this was written.

## Alternatives rejected

- **The packed layout (zips in the plugin dir):** OpenTofu copies and unpacks every zip into `TF_DATA_DIR` on each `validate`, which is hundreds of megabytes for aws. It also needs `h1:` anyway, so it buys nothing over the symlinked unpacked mirror.
- **Trusting `h1:` only:** `h1:` hashes the unpacked contents, so the archive would have to be unpacked before anything was verified. `zh:` checks the download first, and `h1:` is then checked as OpenTofu requires.
- **Letting `init` use the network in a cached action:** a cached result must not depend on what a registry serves today, and credentials and proxies do not belong in a sandbox. 0234 already rejected it.
- **Vendoring providers into the repository:** they are hundreds of megabytes per platform and version, and binaries in git; the lock already pins them.
- **A pin step outside the engine with a generic archive-set fetcher:** rejected by the owner in favour of the store precedent (see the plugins record).
- **A store found by convention (a name derived from the module directory):** a rule cannot tell whether such a store is declared, and requesting an undeclared one fails analysis. An explicit attribute, written by the resolver from the stores it is told about, cannot drift.
- **Sync editing attributes of existing targets:** it would reverse 0034's "sync keeps only `srcs` and `deps` in line" for one rule. Writing them only on creation is enough for a target the resolver creates.
- **Using the store for plan/apply:** see above.

## Consequences

- A workspace adds `store "<name>" lockfile="<root>/.terraform.lock.hcl"` under its `terraform` plugin, and the next `sindri sync` creates `validate` for that root. The lock needs `zh:` and `h1:` for every platform builds run on: `tofu providers lock -platform=linux_amd64 -platform=darwin_arm64 …`.
- A `validate` created before a store existed keeps no `providers` attribute. Delete it and let `sync` create it again, or add the attribute by hand.
- Remote modules (registry, git and HTTP `source`s) are still not supported offline: they have no lock file. That half of hoddmimir issue 1058 is split into its own issue under 1049.

## Links

- hoddmimir issues 1058, 1070, 1049.
- [`2026-12-07-sindri-plugins-sync-and-store`](2026-12-07-sindri-plugins-sync-and-store.md), [0234](0234-terraform-rules.md), [0229](0229-terraform-sync-resolver.md), [`2026-12-07-terraform-resolver-creates-check-and-plan-targets`](2026-12-07-terraform-resolver-creates-check-and-plan-targets.md).
- `libs/zig/plugin-terraform/src/store.zig`, `libs/zig/plugin-terraform/src/lock.zig`, `libs/roc/build-rules/platform/Terraform.roc`, `libs/roc/build-rules/terraform.test.ts`.
