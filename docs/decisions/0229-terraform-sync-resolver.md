# 0228. A `terraform` sync resolver and the `terraform_module` source-group rule

- Status: Accepted
- Date: 2026-12-07

## Context

The owner asked for Terraform and OpenTofu support in `sindri sync`: a minimal parser that finds module sources, so that module dependencies are inferred and `BUILD.kdl` files are created automatically (hoddmimir issue 1056, under hoddmimir issue 1049). `sync` needs a rule kind to write, and the build rules had none for Terraform. Neither this repository nor its private consumer has any `.tf` file yet, so the design is proven with fixtures.

## Decision

- **A new resolver, `libs/zig/sync-terraform` (name `terraform`),** built and released like `sync-typescript` and `sync-rust` ([decision 0034](0034-sindri-sync-resolvers.md), [decision 0222](0222-pinned-sync-resolver-modules.md)). It is not enabled for this repository's own tree, which has no modules; its end-to-end test runs `sync`, `build` and `--affected` on a temporary workspace.
- **A module is a directory** holding at least one `.tf`, `.tofu`, `.tf.json` or `.tofu.json` file, which is how Terraform defines one. One target per directory; subdirectories are separate modules. JSON files were cheap to support with the standard JSON parser, so they are included.
- **Only literal local sources become deps.** A hand-written scanner tokenizes HCL (comments, quoted strings with nested `${ }` / `%{ }` templates, heredocs) and walks the block structure, reading the first top-level `source` attribute of each top-level `module "<name>"` block. A `source` that is a plain string literal starting with `./` or `../` resolves against the calling module's directory to another module in scope, whose target becomes a dep. Registry, git, HTTP and other remote sources produce no dep, nor does a non-literal `source` (Terraform requires a literal) or a local path that leaves the workspace or names no module: that matches how the other resolvers treat an unresolvable relative import (no dep, no error). Malformed HCL never fails `sync`; invalid JSON or KDL does, naming the file.
- **The rule is `terraform_module`,** one name for both tools since they share the language. It is a source group like `ts_library` and `rust_library` (`Target.source_group`: no actions, no toolchain, no network), so `sindri build` of it works offline and its `DefaultInfo.files` (its `srcs` plus its deps' files) make a change in a called module affect its callers.
- **The target is named after the directory** (`root` at the workspace root), unless the directory's `BUILD.kdl` already has a `terraform_module`, whose name is kept. Created targets glob each extension in use (`*.tf`); `sync` keeps `srcs` in line through `files` ([decision 0059](0059-sindri-sync-manages-srcs.md)).
- **Resolver publishing lists resolvers from `release-please-config.json`** (every `libs/zig/sync-<name>` package with component `sync-<name>`), so a further resolver needs no edit to `.github/actions/sync-resolvers` or the release pipeline.

## Alternatives rejected

- A full HCL parser, or a dependency on one: the resolver needs only module blocks and literal sources; Terraform's own grammar requires a literal `source`, so expression evaluation buys nothing, and the repository's resolvers carry no third-party dependencies.
- Separate `terraform_module` and `tofu_module` rules: the languages and module semantics are the same; a toolchain choice belongs to the future `validate` / `plan` rules, not to a source group.
- One target per `.tf` file or per module call: Terraform's unit of composition is the directory; module calls name directories, not files.
- Failing `sync` on a local source that names no module: the other resolvers add no dep for an unresolvable relative import, and a missing directory is a `terraform init` error the owner sees there.
- Deps on remote modules (registry or git) through `{"import": ...}` keys: nothing in the workspace provides them and they are fetched at `init` time; lock handling is deferred.

## Consequences

- Deferred, each filed under hoddmimir issue 1049: `fmt` / `validate` / `plan` rules and an OpenTofu toolchain; provider and remote-module lock handling (`.terraform.lock.hcl`); Terragrunt; telling root modules from child modules beyond what the deps say.
- A file a module reads that is not Terraform (a template) must be added to `srcs` as `(keep)`.
- Adding the rule changes the rules directory's digest as adding any rule does; the rule protocol is unchanged.

## Links

- [`libs/zig/sync-terraform/README.md`](../../libs/zig/sync-terraform/README.md)
- [`libs/roc/build-rules/terraform_module.roc`](../../libs/roc/build-rules/terraform_module.roc)
- hoddmimir issues 1049 and 1056
